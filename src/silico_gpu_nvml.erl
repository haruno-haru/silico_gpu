-module(silico_gpu_nvml).

-export([
    enrich/2,
    enrich/3,
    format_cuda_driver_version/1,
    architecture_name/1
]).

-define(MAX_U64, 16#ffffffffffffffff).
-define(MAX_MHZ_FOR_KHZ, (?MAX_U64 div 1000)).
-define(NVML_MAX_SLOTS, 64).

%% Opt-in read-only NVML enrichment for Linux NVIDIA PCI GPUs.
%% Base sysfs/procfs probe remains the sole enumeration authority.
-spec enrich(map(), boolean()) -> map().
enrich(Snap, NifAvailable) ->
    enrich(Snap, NifAvailable, fun silico_gpu_nif:nvml_query/1).

-spec enrich(map(), boolean(), fun(([binary()]) -> {ok, map()} | {error, term()})) -> map().
enrich(#{host := #{os := linux}, devices := Devices} = Snap, NifAvailable, QueryFn)
  when is_boolean(NifAvailable), is_function(QueryFn, 1) ->
    IndexedDevices = lists:zip(lists:seq(1, length(Devices)), Devices),
    {HasCandidate, EligibleIdxMap, TargetSlots0, SkipWarnings} =
        partition_devices(IndexedDevices, false, #{}, [], []),
    case HasCandidate of
        false ->
            Snap;
        true when not NifAvailable ->
            add_warnings(Snap, [<<"nvml_unavailable:nif_not_loaded">>]);
        true ->
            TargetSlots = lists:usort(TargetSlots0),
            case TargetSlots of
                [] ->
                    add_warnings(Snap, SkipWarnings);
                _ ->
                    Chunks = chunk_list(TargetSlots, ?NVML_MAX_SLOTS),
                    {DevMap, CudaVerBin, QueryWarns} = query_chunks(Chunks, QueryFn, #{}, undefined, []),
                    UpdatedDevices = [
                        maybe_merge_device(Idx, D, EligibleIdxMap, DevMap, CudaVerBin)
                        || {Idx, D} <- IndexedDevices
                    ],
                    Snap1 = Snap#{devices => UpdatedDevices},
                    add_warnings(Snap1, SkipWarnings ++ QueryWarns)
            end
    end;
enrich(Snap, _NifAvailable, _QueryFn) ->
    Snap.

-spec format_cuda_driver_version(term()) -> binary() | undefined.
format_cuda_driver_version(V) when is_integer(V), V >= 1000 ->
    Maj = V div 1000,
    Min = (V rem 1000) div 10,
    iolist_to_binary(io_lib:format("~B.~B", [Maj, Min]));
format_cuda_driver_version(_) ->
    undefined.

-spec architecture_name(term()) -> binary() | undefined.
architecture_name(2) -> <<"kepler">>;
architecture_name(3) -> <<"maxwell">>;
architecture_name(4) -> <<"pascal">>;
architecture_name(5) -> <<"volta">>;
architecture_name(6) -> <<"turing">>;
architecture_name(7) -> <<"ampere">>;
architecture_name(8) -> <<"ada">>;
architecture_name(9) -> <<"hopper">>;
architecture_name(10) -> <<"blackwell">>;
architecture_name(13) -> <<"rubin">>;
architecture_name(_) -> undefined.

%% ---------------- Internal Helpers ----------------

is_nvml_candidate(Dev) when is_map(Dev) ->
    maps:get(family, Dev, undefined) =:= <<"nvidia">> andalso
        maps:get(driver, Dev, undefined) =:= <<"nvidia">> andalso
        maps:get(bus, Dev, unknown) =:= pci andalso
        maps:get(state, Dev, unknown) =:= ready andalso
        is_valid_slot(device_pci_slot(Dev));
is_nvml_candidate(_) ->
    false.

device_pci_slot(#{pci := #{slot := Slot}}) when is_binary(Slot) -> Slot;
device_pci_slot(_) -> undefined.

%% Matches PCI BDF hex{4,8} ":" hex{2} ":" [01]hex "." [0-7] (device 0x00..0x1f).
is_valid_slot(Slot) when is_binary(Slot), byte_size(Slot) >= 12, byte_size(Slot) =< 16 ->
    case binary:split(Slot, <<":">>) of
        [Dom, <<B0, B1, $:, D0, D1, $., Fn>>]
          when byte_size(Dom) >= 4, byte_size(Dom) =< 8,
               (D0 =:= $0 orelse D0 =:= $1),
               Fn >= $0, Fn =< $7 ->
            all_hex_bin(Dom) andalso all_hex_bin(<<B0, B1, D1>>);
        _ ->
            false
    end;
is_valid_slot(_) ->
    false.

all_hex_bin(<<>>) ->
    true;
all_hex_bin(<<C, Rest/binary>>)
  when (C >= $0 andalso C =< $9);
       (C >= $a andalso C =< $f);
       (C >= $A andalso C =< $F) ->
    all_hex_bin(Rest);
all_hex_bin(_) ->
    false.

partition_devices([], HasCand, EligibleIdxMap, SlotsAcc, WarnsAcc) ->
    {HasCand, EligibleIdxMap, lists:reverse(SlotsAcc), lists:reverse(WarnsAcc)};
partition_devices([{Idx, Dev} | Rest], HasCand, EligibleIdxMap, SlotsAcc, WarnsAcc) ->
    case is_nvml_candidate(Dev) of
        false ->
            partition_devices(Rest, HasCand, EligibleIdxMap, SlotsAcc, WarnsAcc);
        true ->
            Slot = device_pci_slot(Dev),
            Details = maps:get(details, Dev, #{}),
            case maps:find(<<"linux.power_runtime_status">>, Details) of
                {ok, Status} when Status =/= <<"active">> ->
                    Warn = <<"nvml_skipped:", Slot/binary, ":suspended">>,
                    partition_devices(Rest, true, EligibleIdxMap, SlotsAcc, [Warn | WarnsAcc]);
                _ ->
                    case has_accessible_nvidia_device_node(Dev) of
                        true ->
                            partition_devices(
                                Rest,
                                true,
                                EligibleIdxMap#{Idx => Slot},
                                [Slot | SlotsAcc],
                                WarnsAcc
                            );
                        false ->
                            Warn = <<"nvml_skipped:", Slot/binary, ":inaccessible">>,
                            partition_devices(Rest, true, EligibleIdxMap, SlotsAcc, [Warn | WarnsAcc])
                    end
            end
    end.

%% Require confirmed /dev/nvidia<N> (+ /dev/nvidiactl) provenance so DRM render-node
%% accessibility (/dev/dri/renderD*) never admits NVML when /dev/nvidiaN is missing.
has_accessible_nvidia_device_node(#{device_path := <<"/dev/nvidia", Rest/binary>>, accessible := true}) ->
    is_nonempty_digits_bin(Rest);
has_accessible_nvidia_device_node(_) ->
    false.

is_nonempty_digits_bin(<<C, Rest/binary>>) when C >= $0, C =< $9 ->
    all_digits_bin(Rest);
is_nonempty_digits_bin(_) ->
    false.

all_digits_bin(<<>>) ->
    true;
all_digits_bin(<<C, Rest/binary>>) when C >= $0, C =< $9 ->
    all_digits_bin(Rest);
all_digits_bin(_) ->
    false.

chunk_list([], _Size) ->
    [];
chunk_list(List, Size) ->
    {Head, Tail} = split_n(List, Size, []),
    [Head | chunk_list(Tail, Size)].

split_n(Rest, 0, Acc) ->
    {lists:reverse(Acc), Rest};
split_n([], _N, Acc) ->
    {lists:reverse(Acc), []};
split_n([H | T], N, Acc) ->
    split_n(T, N - 1, [H | Acc]).

query_chunks([], _QueryFn, DevAcc, CudaAcc, WarnsAcc) ->
    {DevAcc, CudaAcc, WarnsAcc};
query_chunks([Chunk | Rest], QueryFn, DevAcc, CudaAcc, WarnsAcc) ->
    case QueryFn(Chunk) of
        {ok, NvmlRes} when is_map(NvmlRes) ->
            ChunkWarns = [
                W || W <- maps:get(warnings, NvmlRes, []),
                     is_binary(W), byte_size(W) > 0
            ],
            ChunkDevs =
                case maps:get(devices, NvmlRes, #{}) of
                    M when is_map(M) -> M;
                    _ -> #{}
                end,
            NextDevs = maps:merge(DevAcc, ChunkDevs),
            NextCuda =
                case CudaAcc of
                    undefined ->
                        format_cuda_driver_version(maps:get(cuda_driver_version, NvmlRes, undefined));
                    Existing ->
                        Existing
                end,
            NextWarns = WarnsAcc ++ ChunkWarns,
            case has_unavailable_warning(ChunkWarns) of
                true ->
                    {NextDevs, NextCuda, NextWarns};
                false ->
                    query_chunks(Rest, QueryFn, NextDevs, NextCuda, NextWarns)
            end;
        {error, nif_not_loaded} ->
            {DevAcc, CudaAcc, WarnsAcc ++ [<<"nvml_unavailable:nif_not_loaded">>]};
        {error, _} ->
            {DevAcc, CudaAcc, WarnsAcc ++ [<<"nvml_unavailable:query_failed">>]}
    end.

has_unavailable_warning(Warnings) ->
    lists:any(
        fun(<<"nvml_unavailable:", _/binary>>) -> true;
           (_) -> false
        end,
        Warnings
    ).

maybe_merge_device(Idx, Dev, EligibleIdxMap, DevMap, CudaVerBin) ->
    case maps:find(Idx, EligibleIdxMap) of
        {ok, Slot} ->
            case maps:find(Slot, DevMap) of
                {ok, Info} when is_map(Info) ->
                    merge_device_info(Dev, Info, CudaVerBin);
                _ ->
                    Dev
            end;
        error ->
            Dev
    end.

merge_device_info(Dev0, Info, CudaVerBin) ->
    CcMajor = maps:get(cc_major, Info, undefined),
    CcMinor = maps:get(cc_minor, Info, undefined),
    {ArchSlug, CcStr} =
        case {CcMajor, CcMinor} of
            {Maj, Min} when is_integer(Maj), Maj >= 1, is_integer(Min), Min >= 0 ->
                {
                    iolist_to_binary(io_lib:format("sm_~B~B", [Maj, Min])),
                    iolist_to_binary(io_lib:format("~B.~B", [Maj, Min]))
                };
            _ ->
                {undefined, undefined}
        end,

    VramTotal =
        case maps:get(memory_model, Dev0, unknown) of
            dedicated -> opt_pos_int(maps:get(vram_total_bytes, Info, undefined));
            _ -> undefined
        end,

    MaxSmMhz = opt_pos_int(maps:get(max_clock_sm_mhz, Info, undefined)),
    MaxFreqKhz =
        case MaxSmMhz of
            Mhz when is_integer(Mhz), Mhz =< ?MAX_MHZ_FOR_KHZ -> Mhz * 1000;
            _ -> undefined
        end,

    Dev1 = put_if_undefined(Dev0, architecture, ArchSlug),
    Dev2 = put_if_undefined(Dev1, vram_bytes, VramTotal),
    Dev3 = put_if_undefined(Dev2, max_freq_khz, MaxFreqKhz),

    ArchEnum =
        case maps:get(arch_enum, Info, undefined) of
            AE when is_integer(AE), AE >= 0, AE < 16#ffffffff -> AE;
            _ -> undefined
        end,
    ArchName = architecture_name(ArchEnum),

    NvlinkMax = opt_pos_int(maps:get(nvlink_max_links, Info, undefined)),
    NvlinkActive =
        case {NvlinkMax, maps:get(nvlink_active_links, Info, undefined)} of
            {MaxL, ActL} when is_integer(MaxL), is_integer(ActL), ActL >= 0, ActL =< MaxL -> ActL;
            _ -> undefined
        end,

    Details0 = maps:get(details, Dev3, #{}),
    Details1 = maybe_put_detail(Details0, <<"nvml.architecture">>, ArchName),
    Details2 = maybe_put_detail(Details1, <<"nvml.architecture_enum">>, ArchEnum),
    Details3 = maybe_put_detail(Details2, <<"nvml.compute_capability">>, CcStr),
    Details4 = maybe_put_detail(Details3, <<"nvml.cuda_driver_version">>, CudaVerBin),
    Details5 = maybe_put_detail(Details4, <<"nvml.gpu_cores">>, opt_pos_int(maps:get(gpu_cores, Info, undefined))),
    Details6 = maybe_put_detail(Details5, <<"nvml.max_clock_mem_mhz">>, opt_pos_int(maps:get(max_clock_mem_mhz, Info, undefined))),
    Details7 = maybe_put_detail(Details6, <<"nvml.pcie_device_max_gen">>, opt_pos_int(maps:get(pcie_device_max_gen, Info, undefined))),
    Details8 = maybe_put_detail(Details7, <<"nvml.pcie_system_max_gen">>, opt_pos_int(maps:get(pcie_system_max_gen, Info, undefined))),
    Details9 = maybe_put_detail(Details8, <<"nvml.pcie_system_max_width">>, opt_pci_width(maps:get(pcie_system_max_width, Info, undefined))),
    Details10 = maybe_put_detail(Details9, <<"nvml.power_limit_default_mw">>, opt_pos_int(maps:get(power_limit_default_mw, Info, undefined))),
    Details11 = maybe_put_detail(Details10, <<"nvml.power_limit_enforced_mw">>, opt_pos_int(maps:get(power_limit_enforced_mw, Info, undefined))),
    Details12 = maybe_put_detail(Details11, <<"nvml.mig_mode">>, format_mode(maps:get(mig_mode, Info, undefined))),
    Details13 = maybe_put_detail(Details12, <<"nvml.ecc_mode">>, format_mode(maps:get(ecc_mode, Info, undefined))),
    Details14 = maybe_put_detail(Details13, <<"nvml.nvlink_max_links">>, NvlinkMax),
    Details15 = maybe_put_detail(Details14, <<"nvml.nvlink_active_links">>, NvlinkActive),
    Dev3#{details => Details15}.

add_warnings(Snap, []) ->
    Snap;
add_warnings(#{probe := Probe} = Snap, NewWarnings) ->
    Existing = maps:get(warnings, Probe, []),
    Merged = lists:usort(Existing ++ NewWarnings),
    Snap#{probe => Probe#{complete => false, warnings => Merged}}.

put_if_undefined(Map, _Key, undefined) ->
    Map;
put_if_undefined(Map, Key, Val) ->
    case maps:get(Key, Map, undefined) of
        undefined -> Map#{Key => Val};
        _ -> Map
    end.

maybe_put_detail(Map, _Key, undefined) -> Map;
maybe_put_detail(Map, Key, Val) -> Map#{Key => Val}.

format_mode(0) -> <<"disabled">>;
format_mode(1) -> <<"enabled">>;
format_mode(_) -> undefined.

opt_pos_int(N) when is_integer(N), N > 0 -> N;
opt_pos_int(_) -> undefined.

opt_pci_width(1) -> 1;
opt_pci_width(2) -> 2;
opt_pci_width(4) -> 4;
opt_pci_width(8) -> 8;
opt_pci_width(12) -> 12;
opt_pci_width(16) -> 16;
opt_pci_width(32) -> 32;
opt_pci_width(_) -> undefined.
