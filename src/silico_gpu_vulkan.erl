-module(silico_gpu_vulkan).

-export([
    enrich/2,
    enrich/3,
    format_pci_bdf/4
]).

%% Opt-in read-only Vulkan 1.1+ capability enrichment for Linux/Android GPUs.
%% Base sysfs/procfs probe remains the sole enumeration authority.
-spec enrich(map(), boolean()) -> map().
enrich(Snap, NifAvailable) ->
    enrich(Snap, NifAvailable, fun silico_gpu_nif:vulkan_query/0).

-spec enrich(map(), boolean(), fun(() -> {ok, map()} | {error, term()})) -> map().
enrich(#{host := #{os := linux}, devices := Devices} = Snap, NifAvailable, QueryFn)
  when is_boolean(NifAvailable), is_function(QueryFn, 0) ->
    Indexed = lists:zip(lists:seq(1, length(Devices)), Devices),
    {HasCandidate, EligibleList, SkipWarnings} =
        partition_devices(Indexed, false, [], []),
    case HasCandidate of
        false ->
            Snap;
        true when not NifAvailable ->
            add_warnings(Snap, [<<"vulkan_unavailable:nif_not_loaded">>]);
        true ->
            case EligibleList of
                [] ->
                    add_warnings(Snap, SkipWarnings);
                _ ->
                    case QueryFn() of
                        {ok, VkRes} when is_map(VkRes) ->
                            VkWarns = [
                                W || W <- maps:get(warnings, VkRes, []),
                                     is_binary(W), byte_size(W) > 0
                            ],
                            VkDevs0 =
                                case maps:get(devices, VkRes, []) of
                                    L when is_list(L) -> L;
                                    _ -> []
                                end,
                            VkDevs = [V || V <- VkDevs0, is_map(V), maps:get(device_type, V, undefined) =/= <<"cpu">>],
                            MatchedMap = match_devices(EligibleList, VkDevs),
                            UpdatedDevices = [
                                case maps:find(Idx, MatchedMap) of
                                    {ok, VkInfo} -> merge_vulkan_info(Dev, VkInfo);
                                    error -> Dev
                                end
                                || {Idx, Dev} <- Indexed
                            ],
                            Snap1 = Snap#{devices => UpdatedDevices},
                            add_warnings(Snap1, SkipWarnings ++ VkWarns);
                        {error, nif_not_loaded} ->
                            add_warnings(Snap, SkipWarnings ++ [<<"vulkan_unavailable:nif_not_loaded">>]);
                        {error, _} ->
                            add_warnings(Snap, SkipWarnings ++ [<<"vulkan_unavailable:query_failed">>])
                    end
            end
    end;
enrich(Snap, _NifAvailable, _QueryFn) ->
    Snap.

-spec format_pci_bdf(non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    binary() | undefined.
format_pci_bdf(Dom, Bus, Dev, Fn)
  when is_integer(Dom), Dom >= 0, Dom =< 16#ffffffff,
       is_integer(Bus), Bus >= 0, Bus =< 16#ff,
       is_integer(Dev), Dev >= 0, Dev =< 16#1f,
       is_integer(Fn), Fn >= 0, Fn =< 7 ->
    DomHex = silico_gpu_linux_pure:format_pci_domain_hex(Dom),
    iolist_to_binary(io_lib:format("~s:~2.16.0b:~2.16.0b.~1.16.0b", [DomHex, Bus, Dev, Fn]));
format_pci_bdf(_, _, _, _) ->
    undefined.

%% ---------------- Partitioning & Zero-Wake Guard ----------------

partition_devices([], HasCand, EligibleAcc, WarnsAcc) ->
    {HasCand, lists:reverse(EligibleAcc), lists:reverse(WarnsAcc)};
partition_devices([{Idx, Dev} | Rest], HasCand, EligibleAcc, WarnsAcc) ->
    case maps:get(state, Dev, unknown) of
        ready ->
            Ident = device_ident(Dev),
            Details = maps:get(details, Dev, #{}),
            case maps:find(<<"linux.power_runtime_status">>, Details) of
                {ok, Status} when Status =/= <<"active">> ->
                    Warn = <<"vulkan_skipped:", Ident/binary, ":suspended">>,
                    partition_devices(Rest, true, EligibleAcc, [Warn | WarnsAcc]);
                _ ->
                    case maps:is_key(device_path, Dev) andalso maps:get(accessible, Dev, undefined) =:= false of
                        true ->
                            Warn = <<"vulkan_skipped:", Ident/binary, ":inaccessible">>,
                            partition_devices(Rest, true, EligibleAcc, [Warn | WarnsAcc]);
                        false ->
                            partition_devices(Rest, true, [{Idx, Dev} | EligibleAcc], WarnsAcc)
                    end
            end;
        _ ->
            partition_devices(Rest, HasCand, EligibleAcc, WarnsAcc)
    end.

device_ident(#{pci := #{slot := Slot}}) when is_binary(Slot), byte_size(Slot) > 0 ->
    Slot;
device_ident(#{name := Name}) when is_binary(Name), byte_size(Name) > 0 ->
    Name;
device_ident(_) ->
    <<"unknown">>.

%% ---------------- Deterministic Device Matching ----------------

match_devices(EligibleList, VkDevs) ->
    IndexedVk = lists:zip(lists:seq(1, length(VkDevs)), VkDevs),
    {M1, RemE1, RemV1} = match_pass(EligibleList, IndexedVk, fun match_by_pci_bdf/2, #{}),
    {M2, RemE2, RemV2} = match_pass(RemE1, RemV1, fun match_by_pci_vid_did/2, M1),
    {M3, RemE3, RemV3} = match_pass(RemE2, RemV2, fun match_by_vendor_or_name/2, M2),
    case {RemE3, RemV3} of
        {[{Idx, _Dev}], [{_VIdx, VkInfo}]} ->
            M3#{Idx => VkInfo};
        _ ->
            M3
    end.

match_pass(Eligible, AvailVk, Pred, Matched0) ->
    lists:foldl(
        fun({Idx, Dev}, {AccM, AccRemE, AccVk}) ->
            case take_first_match(Dev, AccVk, Pred, []) of
                {ok, VkInfo, RestVk} ->
                    {AccM#{Idx => VkInfo}, AccRemE, RestVk};
                none ->
                    {AccM, AccRemE ++ [{Idx, Dev}], AccVk}
            end
        end,
        {Matched0, [], AvailVk},
        Eligible
    ).

take_first_match(_Dev, [], _Pred, _Seen) ->
    none;
take_first_match(Dev, [{_VIdx, VkInfo} = Entry | Rest], Pred, Seen) ->
    case Pred(Dev, VkInfo) of
        true ->
            {ok, VkInfo, lists:reverse(Seen) ++ Rest};
        false ->
            take_first_match(Dev, Rest, Pred, [Entry | Seen])
    end.

match_by_pci_bdf(#{pci := #{slot := Slot}}, VkInfo) when is_binary(Slot) ->
    case vk_pci_bdf(VkInfo) of
        undefined -> false;
        VkBdf -> ascii_lower(Slot) =:= ascii_lower(VkBdf)
    end;
match_by_pci_bdf(_, _) ->
    false.

vk_pci_bdf(#{pci_domain := D, pci_bus := B, pci_device := Dev, pci_function := Fn}) ->
    format_pci_bdf(D, B, Dev, Fn);
vk_pci_bdf(_) ->
    undefined.

match_by_pci_vid_did(#{pci := #{vendor_id := Vid, device_id := Did}}, #{vendor_id := VkVid, device_id := VkDid})
  when is_integer(Vid), is_integer(Did), is_integer(VkVid), is_integer(VkDid) ->
    Vid =:= VkVid andalso Did =:= VkDid;
match_by_pci_vid_did(_, _) ->
    false.

match_by_vendor_or_name(Dev, VkInfo) ->
    Family = maps:get(family, Dev, undefined),
    VkVid = maps:get(vendor_id, VkInfo, undefined),
    VkName = maps:get(device_name, VkInfo, undefined),
    Model = maps:get(model, Dev, undefined),
    vendor_matches_family(VkVid, Family) orelse
        name_matches(Model, VkName) orelse
        name_matches(Family, VkName).

vendor_matches_family(16#13b5, <<"mali">>) -> true;
vendor_matches_family(16#14e4, <<"videocore">>) -> true;
vendor_matches_family(16#5143, <<"adreno">>) -> true;
vendor_matches_family(16#10de, <<"nvidia">>) -> true;
vendor_matches_family(16#1002, <<"amdgpu">>) -> true;
vendor_matches_family(16#8086, <<"intel-gpu">>) -> true;
vendor_matches_family(16#106b, <<"agx">>) -> true;
vendor_matches_family(16#1010, <<"powervr">>) -> true;
vendor_matches_family(16#1af4, <<"virtio-gpu">>) -> true;
vendor_matches_family(16#15ad, <<"vmwgfx">>) -> true;
vendor_matches_family(_, _) -> false.

name_matches(A, B) when is_binary(A), byte_size(A) >= 3, is_binary(B), byte_size(B) >= 3 ->
    LA = ascii_lower(A),
    LB = ascii_lower(B),
    binary:match(LB, LA) =/= nomatch orelse binary:match(LA, LB) =/= nomatch;
name_matches(_, _) ->
    false.

%% ---------------- Details Merging ----------------

merge_vulkan_info(Dev0, Info) ->
    Dev1 = put_if_undefined(Dev0, model, opt_nonempty_bin(maps:get(device_name, Info, undefined))),
    D0 = maps:get(details, Dev1, #{}),
    D1 = maybe_put_detail(D0, <<"vulkan.api_version">>, opt_nonempty_bin(maps:get(api_version, Info, undefined))),
    D2 = maybe_put_detail(D1, <<"vulkan.driver_name">>, opt_nonempty_bin(maps:get(driver_name, Info, undefined))),
    D3 = maybe_put_detail(D2, <<"vulkan.driver_info">>, opt_nonempty_bin(maps:get(driver_info, Info, undefined))),
    D4 = maybe_put_detail(D3, <<"vulkan.device_type">>, opt_nonempty_bin(maps:get(device_type, Info, undefined))),
    D5 = maybe_put_detail(D4, <<"vulkan.subgroup_size">>, opt_pos_int(maps:get(subgroup_size, Info, undefined))),
    D6 = maybe_put_detail(D5, <<"vulkan.min_subgroup_size">>, opt_pos_int(maps:get(min_subgroup_size, Info, undefined))),
    D7 = maybe_put_detail(D6, <<"vulkan.max_subgroup_size">>, opt_pos_int(maps:get(max_subgroup_size, Info, undefined))),
    D8 = maybe_put_detail(D7, <<"vulkan.ray_query">>, opt_bool(maps:get(ray_query, Info, undefined))),
    D9 = maybe_put_detail(D8, <<"vulkan.ray_tracing_pipeline">>, opt_bool(maps:get(ray_tracing_pipeline, Info, undefined))),
    D10 = maybe_put_detail(D9, <<"vulkan.acceleration_structure">>, opt_bool(maps:get(acceleration_structure, Info, undefined))),
    D11 = maybe_put_detail(D10, <<"vulkan.bc_compression">>, opt_bool(maps:get(bc_compression, Info, undefined))),
    D12 = maybe_put_detail(D11, <<"vulkan.astc">>, opt_bool(maps:get(astc, Info, undefined))),
    D13 = maybe_put_detail(D12, <<"vulkan.fp16">>, opt_bool(maps:get(fp16, Info, undefined))),
    D14 = maybe_put_detail(D13, <<"vulkan.int64">>, opt_bool(maps:get(int64, Info, undefined))),
    D15 = maybe_put_detail(D14, <<"vulkan.bda">>, opt_bool(maps:get(bda, Info, undefined))),
    D16 = maybe_put_detail(D15, <<"vulkan.coop_matrix">>, opt_bool(maps:get(coop_matrix, Info, undefined))),
    D17 = maybe_put_detail(D16, <<"vulkan.mesh_shader">>, opt_bool(maps:get(mesh_shader, Info, undefined))),
    D18 = maybe_put_detail(D17, <<"vulkan.max_shared_memory_bytes">>, opt_pos_int(maps:get(max_shared_memory_bytes, Info, undefined))),
    D19 = maybe_put_detail(D18, <<"vulkan.max_push_constant_bytes">>, opt_pos_int(maps:get(max_push_constant_bytes, Info, undefined))),
    Dev1#{details => D19}.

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

opt_nonempty_bin(B) when is_binary(B), byte_size(B) > 0 -> B;
opt_nonempty_bin(_) -> undefined.

opt_pos_int(N) when is_integer(N), N > 0 -> N;
opt_pos_int(_) -> undefined.

opt_bool(B) when is_boolean(B) -> B;
opt_bool(_) -> undefined.

ascii_lower(Bin) when is_binary(Bin) ->
    << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= Bin >>.
