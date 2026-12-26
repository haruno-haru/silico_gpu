-module(silico_gpu_darwin_pure).

-export([
    probe_raw/0,
    parse_ioreg_accelerators/1,
    parse_ioreg_accelerators/2,
    parse_ioreg_gpu_parents/1,
    parse_perf_states_bytes/1,
    extract_le_data_prop/3
]).

-define(IOREG_PATH, "/usr/sbin/ioreg").
-define(UNAME_PATH, "/usr/bin/uname").
-define(CMD_TIMEOUT_MS, 2500).

-spec probe_raw() -> {ok, map()} | {error, term()}.
probe_raw() ->
    case os:type() of
        {unix, darwin} ->
            case filelib:is_file(?IOREG_PATH) of
                false ->
                    {error, ioreg_unavailable};
                true ->
                    Host = silico_gpu_normalize:detect_host(),
                    KernelRel = read_uname_release(),
                    {Devs, Warnings, Complete} =
                        case run_cmd(?IOREG_PATH, ["-t", "-r", "-c", "IOAccelerator", "-d", "1", "-w", "0"]) of
                            {ok, AccelBin} ->
                                {ParentMap, Wp, Cp} = fetch_gpu_parents(AccelBin),
                                {parse_ioreg_accelerators(AccelBin, ParentMap), Wp, Cp};
                            {error, _} ->
                                {[], [<<"ioreg_gpu_probe_failed">>], false}
                        end,
                    Base = #{
                        os => maps:get(os, Host),
                        arch => maps:get(arch, Host),
                        complete => Complete,
                        warnings => Warnings,
                        raw_devices => Devs
                    },
                    {ok, maybe_put(Base, kernel_release, KernelRel)}
            end;
        _ ->
            {error, unsupported_os}
    end.

fetch_gpu_parents(AccelTreeBin) ->
    Blocks = split_ioreg_blocks(AccelTreeBin, leaf_with_props),
    BareNames = lists:usort(lists:filtermap(
        fun(#{parent := {ParentSeg, _}}) ->
                case strip_at_location(ParentSeg) of
                    <<>> -> false;
                    Bare -> {true, binary_to_list(Bare)}
                end;
           (_) ->
                false
        end,
        Blocks
    )),
    lists:foldl(
        fun(BareName, {MapAcc, WAcc, CAcc}) ->
            case run_cmd(?IOREG_PATH, ["-r", "-n", BareName, "-d", "1", "-w", "0"]) of
                {ok, PBin} ->
                    Parsed = parse_ioreg_gpu_parents(PBin),
                    {maps:merge(MapAcc, Parsed), WAcc, CAcc};
                {error, _} ->
                    {MapAcc, [<<"ioreg_gpu_parent_probe_failed">> | WAcc], false}
            end
        end,
        {#{}, [], true},
        BareNames
    ).

%% ---------------- Monitored Isolated Port Execution ----------------

read_uname_release() ->
    case filelib:is_file(?UNAME_PATH) of
        true ->
            case run_cmd(?UNAME_PATH, ["-r"]) of
                {ok, Bin} ->
                    case string:trim(binary_to_list(Bin)) of
                        "" -> undefined;
                        S -> list_to_binary(S)
                    end;
                _ ->
                    undefined
            end;
        false ->
            undefined
    end.

run_cmd(Exec, Args) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        Parent ! {Ref, exec_cmd(Exec, Args)}
    end),
    receive
        {Ref, Result} ->
            demonitor(MonRef, [flush]),
            Result;
        {'DOWN', MonRef, process, Pid, Reason} ->
            {error, {worker_exit, Reason}}
    after ?CMD_TIMEOUT_MS + 500 ->
        exit(Pid, kill),
        receive {'DOWN', MonRef, process, Pid, _} -> ok end,
        receive {Ref, _} -> ok after 0 -> ok end,
        {error, cmd_timeout}
    end.

exec_cmd(Exec, Args) ->
    try
        Port = erlang:open_port(
            {spawn_executable, Exec},
            [{args, Args}, binary, exit_status, hide, use_stdio]
        ),
        collect_port(Port, [])
    catch
        _:Reason ->
            {error, {spawn_failed, Reason}}
    end.

collect_port(Port, Acc) ->
    receive
        {Port, {data, Chunk}} ->
            collect_port(Port, [Chunk | Acc]);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, Status}} ->
            {error, {exit_status, Status}}
    after ?CMD_TIMEOUT_MS ->
        try erlang:port_close(Port) catch _:_ -> ok end,
        {error, cmd_timeout}
    end.

%% ---------------- Pure Text ioreg Parsers ----------------

-spec parse_ioreg_gpu_parents(binary()) -> map().
parse_ioreg_gpu_parents(Bin) when is_binary(Bin) ->
    Blocks = split_ioreg_blocks(Bin, any),
    lists:foldl(
        fun(#{entry_name := EntryName, class_name := ClassName, reg_id := RegId, props := PropsBin}, Acc) ->
            Info0 = maybe_put(#{}, class_name, ClassName),
            Info1 = maybe_put(Info0, name, extract_data_string_prop(PropsBin, <<"name">>)),
            Info1b = maybe_put(Info1, model, extract_data_string_prop(PropsBin, <<"model">>)),
            Info2 = maybe_put(Info1b, compatible, extract_data_string_prop(PropsBin, <<"compatible">>)),
            Info3 =
                case extract_raw_data_bytes(PropsBin, <<"perf-states">>) of
                    undefined ->
                        Info2;
                    PsBytes ->
                        case parse_perf_states_bytes(PsBytes) of
                            {ok, MinK, MaxK} -> Info2#{perf_states => {MinK, MaxK}};
                            error -> Info2
                        end
                end,
            ParentPci = extract_parent_pci(PropsBin),
            IsIntel =
                case ParentPci of
                    #{vendor_id := 16#8086} -> true;
                    _ -> false
                end,
            ParentVram =
                case IsIntel of
                    true -> undefined;
                    false -> extract_parent_vram_bytes(PropsBin)
                end,
            ParentTunnelled =
                case extract_bool_prop(PropsBin, <<"IOPCITunnelled">>) of
                    true -> true;
                    _ -> undefined
                end,
            ParentExternal = extract_bool_prop(PropsBin, <<"IOPCIExternal">>),
            Info4 = maybe_put(Info3, pci, ParentPci),
            Info5 = maybe_put(Info4, vram_bytes, ParentVram),
            Info6 = maybe_put(Info5, pci_tunnelled, ParentTunnelled),
            Info7 = maybe_put(Info6, pci_external, ParentExternal),
            Acc1 =
                case RegId of
                    undefined -> Acc;
                    _ -> Acc#{{reg_id, RegId} => Info7}
                end,
            case EntryName of
                <<>> -> Acc1;
                _ -> Acc1#{{seg, EntryName} => Info7}
            end
        end,
        #{},
        Blocks
    ).

extract_parent_pci(PropsBin) ->
    Vid = extract_le_data_prop(PropsBin, <<"vendor-id">>, 2),
    Did = extract_le_data_prop(PropsBin, <<"device-id">>, 2),
    case is_integer(Vid) andalso is_integer(Did) of
        false ->
            undefined;
        true ->
            P0 = #{vendor_id => Vid, device_id => Did},
            P1 = maybe_put(P0, subsystem_vendor_id, extract_le_data_prop(PropsBin, <<"subsystem-vendor-id">>, 2)),
            P2 = maybe_put(P1, subsystem_device_id, extract_le_data_prop(PropsBin, <<"subsystem-id">>, 2)),
            P3 = maybe_put(P2, revision, extract_le_data_prop(PropsBin, <<"revision-id">>, 1)),
            maybe_put(P3, pci_class, extract_le_data_prop(PropsBin, <<"class-code">>, 3))
    end.

extract_parent_vram_bytes(PropsBin) ->
    case extract_int_or_le_prop(PropsBin, <<"VRAM,totalsize">>) of
        V when is_integer(V), V > 0 ->
            V;
        _ ->
            case extract_int_or_le_prop(PropsBin, <<"ATY,memsize">>) of
                V2 when is_integer(V2), V2 > 0 ->
                    V2;
                _ ->
                    case extract_int_or_le_prop(PropsBin, <<"VRAM,totalMB">>) of
                        Mb when is_integer(Mb), Mb > 0, Mb =< (16#ffffffffffffffff div (1024 * 1024)) ->
                            Mb * 1024 * 1024;
                        _ -> undefined
                    end
            end
    end.

extract_int_or_le_prop(PropsBin, Key) ->
    case extract_int_prop(PropsBin, Key) of
        V when is_integer(V) -> V;
        _ ->
            case extract_raw_data_bytes(PropsBin, Key) of
                Bytes when is_binary(Bytes), byte_size(Bytes) =:= 4 ->
                    <<N:32/unsigned-little>> = Bytes,
                    N;
                Bytes when is_binary(Bytes), byte_size(Bytes) =:= 8 ->
                    <<N:64/unsigned-little>> = Bytes,
                    N;
                _ ->
                    undefined
            end
    end.

-spec parse_ioreg_accelerators(binary()) -> [map()].
parse_ioreg_accelerators(Bin) when is_binary(Bin) ->
    parse_ioreg_accelerators(Bin, #{}).

-spec parse_ioreg_accelerators(binary(), map()) -> [map()].
parse_ioreg_accelerators(Bin, ParentMap) when is_binary(Bin), is_map(ParentMap) ->
    Blocks = split_ioreg_blocks(Bin, leaf_with_props),
    lists:filtermap(
        fun(#{entry_name := EntryName, class_name := ClassName0, reg_id := RegId, id := ServicePath, parent := ParentInfo, props := PropsBin}) ->
            MatchCat = extract_quoted_prop(PropsBin, <<"IOMatchCategory">>),
            IoClass = first_nonempty([extract_quoted_prop(PropsBin, <<"IOClass">>), ClassName0]),
            case MatchCat =:= <<"IOAccelerator">> orelse is_accelerator_class(IoClass) of
                false ->
                    false;
                true ->
                    ParentProps = lookup_parent_props(ParentInfo, ParentMap),
                    ParentPropName = maps:get(name, ParentProps, undefined),
                    ParentModel = maps:get(model, ParentProps, undefined),
                    ParentCompat = maps:get(compatible, ParentProps, undefined),
                    ParentClass = maps:get(class_name, ParentProps, undefined),
                    ParentPci = maps:get(pci, ParentProps, undefined),
                    ParentVram = maps:get(vram_bytes, ParentProps, undefined),
                    ParentPerf = maps:get(perf_states, ParentProps, undefined),
                    ParentTunnelled = maps:get(pci_tunnelled, ParentProps, undefined),
                    ParentExternal = maps:get(pci_external, ParentProps, undefined),
                    ParentBareName =
                        case ParentInfo of
                            {ParentSeg, _} ->
                                case strip_at_location(ParentSeg) of
                                    <<>> -> undefined;
                                    B -> B
                                end;
                            _ ->
                                undefined
                        end,

                    Drv = extract_quoted_prop(PropsBin, <<"CFBundleIdentifier">>),
                    DrvVer = extract_quoted_prop(PropsBin, <<"IOSourceVersion">>),
                    Model = first_nonempty([extract_data_string_prop(PropsBin, <<"model">>), ParentModel]),
                    MatchName = extract_quoted_prop(PropsBin, <<"IONameMatched">>),
                    MetalName = extract_quoted_prop(PropsBin, <<"MetalPluginName">>),
                    MetalClass = extract_quoted_prop(PropsBin, <<"MetalPluginClassName">>),
                    ProviderClass = extract_quoted_prop(PropsBin, <<"IOProviderClass">>),
                    CmdEnabled = extract_bool_prop(PropsBin, <<"CommandSubmissionEnabled">>),

                    CoreCount0 = extract_int_prop(PropsBin, <<"gpu-core-count">>),
                    CfgDict = extract_dict_prop(PropsBin, <<"GPUConfigurationVariable">>),
                    CfgCores = extract_dict_int(CfgDict, <<"num_cores">>),
                    CoreCount =
                        case CoreCount0 of
                            N when is_integer(N), N > 0 -> N;
                            _ -> CfgCores
                        end,
                    GpuGen = extract_dict_int(CfgDict, <<"gpu_gen">>),
                    GpuVar = extract_dict_str(CfgDict, <<"gpu_var">>),
                    NumMgpus = extract_dict_int(CfgDict, <<"num_mgpus">>),
                    NumGps = extract_dict_int(CfgDict, <<"num_gps">>),

                    OwnVid = extract_le_data_prop(PropsBin, <<"vendor-id">>, 2),
                    Bus = infer_macos_bus(IoClass, ProviderClass, ParentClass, ParentPci),
                    State =
                        case CmdEnabled of
                            false -> offline;
                            _ -> ready
                        end,

                    Details0 = maybe_put(#{}, <<"iokit.class">>, IoClass),
                    Details1 = maybe_put(Details0, <<"dt.compatible">>, ParentCompat),
                    Details2 = maybe_put(Details1, <<"iokit.name_matched">>, MatchName),
                    Details3 = maybe_put(Details2, <<"iokit.metal_plugin_name">>, MetalName),
                    Details4 = maybe_put(Details3, <<"iokit.metal_plugin_class_name">>, MetalClass),
                    Details5 = maybe_put(Details4, <<"iokit.gpu_gen">>, GpuGen),
                    Details6 = maybe_put(Details5, <<"iokit.gpu_var">>, GpuVar),
                    Details7 = maybe_put(Details6, <<"iokit.num_mgpus">>, NumMgpus),
                    Details8 = maybe_put(Details7, <<"iokit.num_gps">>, NumGps),
                    Details8b = maybe_put(Details8, <<"iokit.pci_tunnelled">>, ParentTunnelled),
                    Details8c = maybe_put(Details8b, <<"iokit.pci_external">>, ParentExternal),
                    Details8d = maybe_put(Details8c, <<"iokit.registry_id">>, opt_pos_int(RegId)),

                    {MinK, MaxK, Details9} =
                        case ParentPerf of
                            {Min, Max} -> {Min, Max, Details8d#{<<"pmgr.freq_source">> => <<"perf-states">>}};
                            undefined -> {undefined, undefined, Details8d}
                        end,

                    Name = first_nonempty([ParentPropName, ParentBareName, strip_at_location(EntryName), <<"gpu">>]),
                    Dev0 = #{
                        name => Name,
                        bus => Bus,
                        phase => 1,
                        priority => 10,
                        state => State,
                        details => Details9
                    },
                    Dev1 = maybe_put(Dev0, id, ServicePath),
                    Dev2 = maybe_put(Dev1, vendor, macos_vendor_from_id(OwnVid)),
                    Dev3 = maybe_put(Dev2, model, Model),
                    Dev4 = maybe_put(Dev3, driver, Drv),
                    Dev5 = maybe_put(Dev4, driver_version, DrvVer),
                    Dev6 = maybe_put(Dev5, compute_units, CoreCount),
                    Dev7 = maybe_put(Dev6, min_freq_khz, MinK),
                    Dev8 = maybe_put(Dev7, max_freq_khz, MaxK),
                    Dev9 = maybe_put(Dev8, pci, ParentPci),
                    Dev10 = maybe_put(Dev9, vram_bytes, ParentVram),
                    {true, Dev10}
            end
        end,
        Blocks
    ).

is_accelerator_class(<<"AGXAccelerator", _/binary>>) -> true;
is_accelerator_class(<<"AppleParavirtGPU">>) -> true;
is_accelerator_class(<<"AMDRadeon", _/binary>>) -> true;
is_accelerator_class(<<"Intel", _/binary>>) -> true;
is_accelerator_class(<<"nvAccelerator", _/binary>>) -> true;
is_accelerator_class(<<"IOAccelerator", _/binary>>) -> true;
is_accelerator_class(_) -> false.

infer_macos_bus(<<"AppleParavirtGPU">>, _Prov, _PClass, Pci) when is_map(Pci) -> pci;
infer_macos_bus(<<"AppleParavirtGPU">>, _Prov, _PClass, _) -> virtual;
infer_macos_bus(_Io, <<"IOPCIDevice">>, _PClass, _Pci) -> pci;
infer_macos_bus(_Io, _Prov, <<"IOPCIDevice">>, _Pci) -> pci;
infer_macos_bus(_Io, _Prov, _PClass, Pci) when is_map(Pci) -> pci;
infer_macos_bus(_Io, <<"AppleARMIODevice">>, _PClass, _Pci) -> soc;
infer_macos_bus(<<"AGXAccelerator", _/binary>>, _Prov, _PClass, _Pci) -> soc;
infer_macos_bus(_, _, _, _) -> unknown.

macos_vendor_from_id(16#106b) -> <<"Apple">>;
macos_vendor_from_id(16#1002) -> <<"AMD">>;
macos_vendor_from_id(16#8086) -> <<"Intel">>;
macos_vendor_from_id(16#10de) -> <<"NVIDIA">>;
macos_vendor_from_id(_) -> undefined.

lookup_parent_props({ParentSeg, ParentRegId}, ParentMap) ->
    case ParentRegId =/= undefined andalso maps:is_key({reg_id, ParentRegId}, ParentMap) of
        true ->
            maps:get({reg_id, ParentRegId}, ParentMap);
        false ->
            maps:get({seg, ParentSeg}, ParentMap, #{})
    end;
lookup_parent_props(_, _ParentMap) ->
    #{}.

%% Parse Apple Silicon sgx perf-states: one or more contiguous {u32 freq, u32 mv}
%% sub-tables separated by <= 1 idle markers. Frequencies must share consistent
%% Hz or kHz units, voltage levels (when not 0xffffffff) must be non-decreasing
%% within each sub-table, and each sub-table's ending frequency must be >= its
%% starting frequency (allowing interleaved nominal/boost pairs at adjacent
%% voltage steps while rejecting descending clock-period tables).
-spec parse_perf_states_bytes(binary()) -> {ok, pos_integer(), pos_integer()} | error.
parse_perf_states_bytes(Bytes)
  when is_binary(Bytes), byte_size(Bytes) >= 8, byte_size(Bytes) =< 8192, (byte_size(Bytes) rem 8) =:= 0 ->
    RawEntries = [{Val, Mv} || <<Val:32/unsigned-little, Mv:32/unsigned-little>> <= Bytes],
    parse_perf_runs(RawEntries, unset, 0, 0, 0, undefined, undefined, false);
parse_perf_states_bytes(_) ->
    error.

parse_perf_runs([], _Unit, _PrevMv, RunFirst, RunLast, MinK, MaxK, true)
  when (RunFirst =:= 0 orelse RunLast >= RunFirst), is_integer(MinK), is_integer(MaxK), MaxK >= MinK ->
    {ok, MinK, MaxK};
parse_perf_runs([], _Unit, _PrevMv, _RunFirst, _RunLast, _MinK, _MaxK, _Seen) ->
    error;
parse_perf_runs([{Raw, _Mv} | Rest], Unit, _PrevMv, RunFirst, RunLast, MinK, MaxK, Seen) when Raw =< 1 ->
    case RunFirst > 0 andalso RunLast < RunFirst of
        true -> error;
        false -> parse_perf_runs(Rest, Unit, 0, 0, 0, MinK, MaxK, Seen)
    end;
parse_perf_runs([{Raw, Mv} | Rest], Unit0, PrevMv, RunFirst0, _RunLast0, MinK0, MaxK0, _Seen) ->
    EntryUnit =
        if
            Raw >= 50000000 -> hz;
            Raw >= 50000 andalso Raw =< 20000000 -> khz;
            true -> invalid
        end,
    MvOk = Mv =:= 16#ffffffff orelse PrevMv =:= 0 orelse Mv >= PrevMv,
    NextMv =
        case Mv of
            16#ffffffff -> PrevMv;
            _ -> Mv
        end,
    RunFirst =
        case RunFirst0 of
            0 -> Raw;
            _ -> RunFirst0
        end,
    case {EntryUnit, Unit0, MvOk} of
        {invalid, _, _} ->
            error;
        {_, _, false} ->
            error;
        {U, unset, true} ->
            Khz = to_khz(Raw, U),
            parse_perf_runs(Rest, U, NextMv, RunFirst, Raw, min_opt(MinK0, Khz), max_opt(MaxK0, Khz), true);
        {U, U, true} ->
            Khz = to_khz(Raw, U),
            parse_perf_runs(Rest, U, NextMv, RunFirst, Raw, min_opt(MinK0, Khz), max_opt(MaxK0, Khz), true);
        _ ->
            error
    end.

to_khz(V, hz) -> V div 1000;
to_khz(V, khz) -> V.

min_opt(undefined, V) -> V;
min_opt(A, B) -> min(A, B).

max_opt(undefined, V) -> V;
max_opt(A, B) -> max(A, B).

%% ---------------- ioreg Tree & Property Scanning Helpers ----------------

split_ioreg_blocks(Bin, Mode) ->
    Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global]),
    collect_blocks(Lines, Mode, [], none, []).

collect_blocks([], _Mode, _Ancestors, Active, Acc) ->
    lists:reverse(flush_active(Active, Acc));
collect_blocks([Line | Rest], Mode, Ancestors, Active, Acc) ->
    case match_tree_entry_line(Line) of
        {ok, Pos, EntryName, ClassName, RegId} ->
            Acc2 = flush_active(Active, Acc),
            Anc1 = pop_ancestors(Ancestors, Pos),
            Anc2 = [{Pos, EntryName, RegId} | Anc1],
            NextActive = #{
                entry_name => EntryName,
                class_name => ClassName,
                reg_id => RegId,
                id => build_ioservice_path(Anc2),
                parent => extract_parent_info(Anc2),
                props_lines => [],
                seen_brace => false,
                mode => Mode
            },
            collect_blocks(Rest, Mode, Anc2, NextActive, Acc2);
        nomatch ->
            case Active of
                none ->
                    collect_blocks(Rest, Mode, Ancestors, none, Acc);
                #{props_lines := PL, seen_brace := SeenBrace} = Act ->
                    Trimmed = trim_leading_tree(Line),
                    case {SeenBrace, Trimmed} of
                        {false, <<"{", _/binary>>} ->
                            collect_blocks(Rest, Mode, Ancestors, Act#{seen_brace => true}, Acc);
                        {true, <<"}", _/binary>>} ->
                            Acc2 = flush_active(Act, Acc),
                            collect_blocks(Rest, Mode, Ancestors, none, Acc2);
                        {true, _} ->
                            collect_blocks(Rest, Mode, Ancestors, Act#{props_lines => [Line | PL]}, Acc);
                        {false, _} ->
                            collect_blocks(Rest, Mode, Ancestors, Act, Acc)
                    end
            end
    end.

flush_active(none, Acc) ->
    Acc;
flush_active(#{mode := leaf_with_props, seen_brace := false}, Acc) ->
    Acc;
flush_active(#{entry_name := Name, class_name := ClassName, reg_id := RegId, id := Id, parent := Parent, props_lines := PL}, Acc) ->
    PropsBin = iolist_to_binary(lists:join(<<"\n">>, lists:reverse(PL))),
    [#{entry_name => Name, class_name => ClassName, reg_id => RegId, id => Id, parent => Parent, props => PropsBin} | Acc].

match_tree_entry_line(Line) ->
    case binary:match(Line, <<"+-o ">>) of
        {Pos, 4} ->
            case is_tree_prefix(Line, Pos) of
                true ->
                    After = binary:part(Line, Pos + 4, byte_size(Line) - (Pos + 4)),
                    case binary:match(After, <<"  <class ">>) of
                        {NLen, 9} ->
                            EntryName = binary:part(After, 0, NLen),
                            ClassRest = binary:part(After, NLen + 9, byte_size(After) - (NLen + 9)),
                            ClassName = take_until_delim(ClassRest),
                            RegId = extract_header_reg_id(After),
                            {ok, Pos, EntryName, ClassName, RegId};
                        nomatch ->
                            nomatch
                    end;
                false ->
                    nomatch
            end;
        nomatch ->
            nomatch
    end.

is_tree_prefix(_Line, 0) ->
    true;
is_tree_prefix(Line, Pos) ->
    is_tree_prefix_bytes(binary:part(Line, 0, Pos)).

is_tree_prefix_bytes(<<>>) -> true;
is_tree_prefix_bytes(<<$ , Rest/binary>>) -> is_tree_prefix_bytes(Rest);
is_tree_prefix_bytes(<<$|, Rest/binary>>) -> is_tree_prefix_bytes(Rest);
is_tree_prefix_bytes(_) -> false.

take_until_delim(Bin) ->
    case binary:split(Bin, [<<",">>, <<">">>]) of
        [First | _] -> First;
        _ -> undefined
    end.

extract_header_reg_id(Bin) ->
    case binary:match(Bin, <<", id 0x">>) of
        {Pos, 7} ->
            Rest = binary:part(Bin, Pos + 7, byte_size(Bin) - (Pos + 7)),
            Hex = take_hex_prefix(Rest, []),
            case Hex of
                "" -> undefined;
                _ ->
                    try list_to_integer(Hex, 16) of
                        N -> N
                    catch
                        _:_ -> undefined
                    end
            end;
        nomatch ->
            undefined
    end.

take_hex_prefix(<<C:8, Rest/binary>>, Acc)
  when (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F) ->
    take_hex_prefix(Rest, [C | Acc]);
take_hex_prefix(_, Acc) ->
    lists:reverse(Acc).

pop_ancestors([{APos, _, _} | Rest], Pos) when APos >= Pos ->
    pop_ancestors(Rest, Pos);
pop_ancestors(Ancestors, _Pos) ->
    Ancestors.

build_ioservice_path(Ancestors) ->
    case lists:reverse(Ancestors) of
        [{0, <<"Root">>, _}, {_, _HostNode, _} | Rest] when Rest =/= [] ->
            Segs = [Seg || {_, Seg, _} <- Rest, byte_size(Seg) > 0],
            case Segs of
                [] -> undefined;
                _ -> iolist_to_binary([<<"IOService:/">>, lists:join(<<"/">>, Segs)])
            end;
        _ ->
            undefined
    end.

extract_parent_info([_Self, {_PPos, ParentSeg, ParentRegId} | _]) when ParentSeg =/= <<"Root">> ->
    {ParentSeg, ParentRegId};
extract_parent_info(_) ->
    undefined.

strip_at_location(Bin) when is_binary(Bin) ->
    case binary:split(Bin, <<"@">>) of
        [Bare | _] -> Bare;
        _ -> Bin
    end.

trim_leading_tree(<<C:8, Rest/binary>>) when C =:= $ ; C =:= $|; C =:= $\t ->
    trim_leading_tree(Rest);
trim_leading_tree(Bin) ->
    Bin.

extract_quoted_prop(Bin, Key) ->
    Pat = <<"\"", Key/binary, "\" = \"">>,
    case binary:match(Bin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - (Pos + Len)),
            case binary:match(Rest, <<"\"">>) of
                {End, 1} when End > 0 -> binary:part(Rest, 0, End);
                _ -> undefined
            end;
        nomatch ->
            undefined
    end.

extract_bool_prop(Bin, Key) ->
    Pat = <<"\"", Key/binary, "\" = ">>,
    case binary:match(Bin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - (Pos + Len)),
            case Rest of
                <<"Yes", _/binary>> -> true;
                <<"No", _/binary>> -> false;
                _ -> undefined
            end;
        nomatch ->
            undefined
    end.

extract_int_prop(Bin, Key) ->
    Pat = <<"\"", Key/binary, "\" = ">>,
    case binary:match(Bin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - (Pos + Len)),
            take_leading_int(Rest);
        nomatch ->
            undefined
    end.

extract_dict_prop(Bin, Key) ->
    Pat = <<"\"", Key/binary, "\" = {">>,
    case binary:match(Bin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - (Pos + Len)),
            case binary:match(Rest, <<"}">>) of
                {End, 1} -> binary:part(Rest, 0, End);
                nomatch -> <<>>
            end;
        nomatch ->
            <<>>
    end.

extract_dict_int(<<>>, _Key) ->
    undefined;
extract_dict_int(DictBin, Key) ->
    Pat = <<"\"", Key/binary, "\"=">>,
    case binary:match(DictBin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(DictBin, Pos + Len, byte_size(DictBin) - (Pos + Len)),
            take_leading_int(Rest);
        nomatch ->
            undefined
    end.

extract_dict_str(<<>>, _Key) ->
    undefined;
extract_dict_str(DictBin, Key) ->
    Pat = <<"\"", Key/binary, "\"=\"">>,
    case binary:match(DictBin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(DictBin, Pos + Len, byte_size(DictBin) - (Pos + Len)),
            case binary:match(Rest, <<"\"">>) of
                {End, 1} when End > 0 -> binary:part(Rest, 0, End);
                _ -> undefined
            end;
        nomatch ->
            undefined
    end.

extract_data_string_prop(Bin, Key) ->
    Pat = <<"\"", Key/binary, "\" = <\"">>,
    case binary:match(Bin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - (Pos + Len)),
            case binary:match(Rest, <<"\"">>) of
                {End, 1} when End > 0 -> binary:part(Rest, 0, End);
                _ -> undefined
            end;
        nomatch ->
            case extract_quoted_prop(Bin, Key) of
                undefined ->
                    case extract_raw_data_bytes(Bin, Key) of
                        undefined ->
                            undefined;
                        Bytes ->
                            case binary:split(Bytes, <<0>>) of
                                [First | _] when byte_size(First) > 0 -> First;
                                _ -> undefined
                            end
                    end;
                Str ->
                    Str
            end
    end.

-spec extract_le_data_prop(binary(), binary(), pos_integer()) -> non_neg_integer() | undefined.
extract_le_data_prop(Bin, Key, MaxBytes) ->
    case extract_raw_data_bytes(Bin, Key) of
        Bytes when is_binary(Bytes), byte_size(Bytes) >= 1 ->
            Take = min(byte_size(Bytes), MaxBytes),
            Slice = binary:part(Bytes, 0, Take),
            le_bytes_to_int(Slice, 0, 0);
        _ ->
            undefined
    end.

extract_raw_data_bytes(Bin, Key) ->
    Pat = <<"\"", Key/binary, "\" = <">>,
    case binary:match(Bin, Pat) of
        {Pos, Len} ->
            Rest = binary:part(Bin, Pos + Len, byte_size(Bin) - (Pos + Len)),
            case find_angle_close(Rest, false, 0) of
                {ok, End} when End > 0 ->
                    Inner = binary:part(Rest, 0, End),
                    parse_cfdata_inner(Inner);
                _ ->
                    undefined
            end;
        nomatch ->
            undefined
    end.

find_angle_close(Bin, _InQuote, Idx) when Idx >= byte_size(Bin) ->
    nomatch;
find_angle_close(Bin, false, Idx) ->
    case binary:at(Bin, Idx) of
        $> -> {ok, Idx};
        $" -> find_angle_close(Bin, true, Idx + 1);
        _ -> find_angle_close(Bin, false, Idx + 1)
    end;
find_angle_close(Bin, true, Idx) ->
    case binary:at(Bin, Idx) of
        $\\ when Idx + 1 < byte_size(Bin) -> find_angle_close(Bin, true, Idx + 2);
        $" -> find_angle_close(Bin, false, Idx + 1);
        _ -> find_angle_close(Bin, true, Idx + 1)
    end.

parse_cfdata_inner(Inner) ->
    Trimmed = trim_ws_bin(Inner),
    case byte_size(Trimmed) >= 2 andalso
         binary:at(Trimmed, 0) =:= $" andalso
         binary:at(Trimmed, byte_size(Trimmed) - 1) =:= $" of
        true ->
            Raw = binary:part(Trimmed, 1, byte_size(Trimmed) - 2),
            unescape_ioreg_data_str(Raw, <<>>);
        false ->
            decode_hex(Trimmed)
    end.

unescape_ioreg_data_str(<<>>, Acc) -> Acc;
unescape_ioreg_data_str(<<$\\, C:8, Rest/binary>>, Acc) ->
    unescape_ioreg_data_str(Rest, <<Acc/binary, C:8>>);
unescape_ioreg_data_str(<<C:8, Rest/binary>>, Acc) ->
    unescape_ioreg_data_str(Rest, <<Acc/binary, C:8>>).

trim_ws_bin(Bin) ->
    trim_trailing_ws(trim_leading_ws(Bin)).

trim_leading_ws(<<C:8, Rest/binary>>) when C =:= $ ; C =:= $\t ->
    trim_leading_ws(Rest);
trim_leading_ws(Bin) ->
    Bin.

trim_trailing_ws(Bin) ->
    trim_trailing_ws(Bin, byte_size(Bin)).

trim_trailing_ws(_Bin, 0) -> <<>>;
trim_trailing_ws(Bin, N) ->
    case binary:at(Bin, N - 1) of
        C when C =:= $ ; C =:= $\t -> trim_trailing_ws(Bin, N - 1);
        _ -> binary:part(Bin, 0, N)
    end.

le_bytes_to_int(<<>>, _Shift, Acc) -> Acc;
le_bytes_to_int(<<B:8, Rest/binary>>, Shift, Acc) ->
    le_bytes_to_int(Rest, Shift + 8, Acc bor (B bsl Shift)).

decode_hex(Bin) ->
    Cleaned = [C || <<C:8>> <= Bin, is_hex_char(C)],
    case length(Cleaned) rem 2 of
        0 when Cleaned =/= [] -> hex_pairs_to_bin(Cleaned, <<>>);
        _ -> undefined
    end.

hex_pairs_to_bin([], Acc) -> Acc;
hex_pairs_to_bin([H, L | Rest], Acc) ->
    B = (hex_val(H) bsl 4) bor hex_val(L),
    hex_pairs_to_bin(Rest, <<Acc/binary, B:8>>).

is_hex_char(C) ->
    (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F).

hex_val(C) when C >= $0, C =< $9 -> C - $0;
hex_val(C) when C >= $a, C =< $f -> 10 + (C - $a);
hex_val(C) when C >= $A, C =< $F -> 10 + (C - $A).

take_leading_int(Bin) ->
    Digits = take_digits(Bin, []),
    case Digits of
        [] -> undefined;
        _ ->
            try list_to_integer(lists:reverse(Digits)) of
                N when N >= 0 -> N;
                _ -> undefined
            catch
                _:_ -> undefined
            end
    end.

take_digits(<<C:8, Rest/binary>>, Acc) when C >= $0, C =< $9 ->
    take_digits(Rest, [C | Acc]);
take_digits(_, Acc) ->
    Acc.

first_nonempty([]) -> undefined;
first_nonempty([B | _]) when is_binary(B), byte_size(B) > 0 -> B;
first_nonempty([_ | Rest]) -> first_nonempty(Rest).

opt_pos_int(N) when is_integer(N), N > 0 -> N;
opt_pos_int(_) -> undefined.

maybe_put(Map, _K, undefined) -> Map;
maybe_put(Map, K, V) -> Map#{K => V}.
