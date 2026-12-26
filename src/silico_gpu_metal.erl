-module(silico_gpu_metal).

-export([
    enrich/2,
    enrich/3
]).

%% Opt-in read-only Metal capability enrichment for macOS GPUs.
%% Base IOKit discovery remains the sole enumeration authority.
-spec enrich(map(), boolean()) -> map().
enrich(Snap, NifAvailable) ->
    enrich(Snap, NifAvailable, fun silico_gpu_nif:metal_query/0).

-spec enrich(map(), boolean(), fun(() -> {ok, map()} | {error, term()})) -> map().
enrich(#{host := #{os := macos}, devices := Devices} = Snap, NifAvailable, QueryFn)
  when is_boolean(NifAvailable), is_function(QueryFn, 0) ->
    Indexed = lists:zip(lists:seq(1, length(Devices)), Devices),
    Eligible = [{Idx, D} || {Idx, D} <- Indexed, maps:get(state, D, unknown) =:= ready],
    case Eligible of
        [] ->
            Snap;
        _ when not NifAvailable ->
            add_warnings(Snap, [<<"metal_unavailable:nif_not_loaded">>]);
        _ ->
            case QueryFn() of
                {ok, MtlRes} when is_map(MtlRes) ->
                    MtlWarns = [
                        W || W <- maps:get(warnings, MtlRes, []),
                             is_binary(W), byte_size(W) > 0
                    ],
                    MtlDevs =
                        case maps:get(devices, MtlRes, []) of
                            L when is_list(L) -> [M || M <- L, is_map(M)];
                            _ -> []
                        end,
                    MatchedMap = match_devices(Eligible, MtlDevs),
                    UpdatedDevices = [
                        case maps:find(Idx, MatchedMap) of
                            {ok, MtlInfo} -> merge_metal_info(Dev, MtlInfo);
                            error -> Dev
                        end
                        || {Idx, Dev} <- Indexed
                    ],
                    Snap1 = Snap#{devices => UpdatedDevices},
                    add_warnings(Snap1, MtlWarns);
                {error, nif_not_loaded} ->
                    add_warnings(Snap, [<<"metal_unavailable:nif_not_loaded">>]);
                {error, _} ->
                    add_warnings(Snap, [<<"metal_unavailable:query_failed">>])
            end
    end;
enrich(Snap, _NifAvailable, _QueryFn) ->
    Snap.

%% ---------------- Deterministic Device Matching ----------------

match_devices(Eligible, MtlDevs) ->
    IndexedMtl = lists:zip(lists:seq(1, length(MtlDevs)), MtlDevs),
    {M1, RemE1, RemM1} = match_pass(Eligible, IndexedMtl, fun match_by_registry_id/2, #{}),
    {M2, RemE2, RemM2} = match_pass(RemE1, RemM1, fun match_by_name/2, M1),
    case {RemE2, RemM2} of
        {[{Idx, _Dev}], [{_MIdx, MtlInfo}]} ->
            M2#{Idx => MtlInfo};
        _ ->
            M2
    end.

match_pass(Eligible, AvailMtl, Pred, Matched0) ->
    lists:foldl(
        fun({Idx, Dev}, {AccM, AccRemE, AccMtl}) ->
            case take_first_match(Dev, AccMtl, Pred, []) of
                {ok, MtlInfo, RestMtl} ->
                    {AccM#{Idx => MtlInfo}, AccRemE, RestMtl};
                none ->
                    {AccM, AccRemE ++ [{Idx, Dev}], AccMtl}
            end
        end,
        {Matched0, [], AvailMtl},
        Eligible
    ).

take_first_match(_Dev, [], _Pred, _Seen) ->
    none;
take_first_match(Dev, [{_MIdx, MtlInfo} = Entry | Rest], Pred, Seen) ->
    case Pred(Dev, MtlInfo) of
        true ->
            {ok, MtlInfo, lists:reverse(Seen) ++ Rest};
        false ->
            take_first_match(Dev, Rest, Pred, [Entry | Seen])
    end.

match_by_registry_id(#{details := #{<<"iokit.registry_id">> := RegId}}, #{registry_id := MtlRegId})
  when is_integer(RegId), RegId > 0, is_integer(MtlRegId), MtlRegId > 0 ->
    RegId =:= MtlRegId;
match_by_registry_id(_, _) ->
    false.

match_by_name(Dev, #{name := MtlName}) when is_binary(MtlName), byte_size(MtlName) > 0 ->
    LName = ascii_lower(MtlName),
    case opt_nonempty_bin(maps:get(model, Dev, undefined)) of
        undefined ->
            case opt_nonempty_bin(maps:get(name, Dev, undefined)) of
                undefined -> false;
                DName -> ascii_lower(DName) =:= LName
            end;
        Model ->
            LModel = ascii_lower(Model),
            LModel =:= LName orelse
                binary:match(LName, LModel) =/= nomatch orelse
                binary:match(LModel, LName) =/= nomatch
    end;
match_by_name(_, _) ->
    false.

%% ---------------- Details Merging ----------------

merge_metal_info(Dev0, Info) ->
    MtlName = opt_nonempty_bin(maps:get(name, Info, undefined)),
    IsRemovable = opt_bool(maps:get(is_removable, Info, undefined)),
    Dev1 = put_if_undefined(Dev0, model, MtlName),
    Dev2 = put_if_undefined(Dev1, removable, IsRemovable),

    Families =
        case maps:get(gpu_families, Info, undefined) of
            L when is_list(L) ->
                Clean = lists:usort([F || F <- L, is_binary(F), byte_size(F) > 0]),
                case Clean of
                    [] -> undefined;
                    _ -> Clean
                end;
            _ ->
                undefined
        end,

    D0 = maps:get(details, Dev2, #{}),
    D1 = maybe_put_detail(D0, <<"metal.name">>, MtlName),
    D2 = maybe_put_detail(D1, <<"metal.registry_id">>, opt_pos_int(maps:get(registry_id, Info, undefined))),
    D3 = maybe_put_detail(D2, <<"metal.has_unified_memory">>, opt_bool(maps:get(has_unified_memory, Info, undefined))),
    D4 = maybe_put_detail(D3, <<"metal.is_low_power">>, opt_bool(maps:get(is_low_power, Info, undefined))),
    D5 = maybe_put_detail(D4, <<"metal.is_removable">>, IsRemovable),
    D6 = maybe_put_detail(D5, <<"metal.supports_raytracing">>, opt_bool(maps:get(supports_raytracing, Info, undefined))),
    D7 = maybe_put_detail(D6, <<"metal.supports_bc">>, opt_bool(maps:get(supports_bc, Info, undefined))),
    D8 = maybe_put_detail(D7, <<"metal.supports_fp16">>, opt_bool(maps:get(supports_fp16, Info, undefined))),
    D9 = maybe_put_detail(D8, <<"metal.max_threadgroup_memory_bytes">>, opt_pos_int(maps:get(max_threadgroup_memory_bytes, Info, undefined))),
    D10 = maybe_put_detail(D9, <<"metal.recommended_max_working_set_bytes">>, opt_pos_int(maps:get(recommended_max_working_set_bytes, Info, undefined))),
    D11 = maybe_put_detail(D10, <<"metal.gpu_families">>, Families),
    Dev2#{details => D11}.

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
