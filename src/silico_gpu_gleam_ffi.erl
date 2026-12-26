-module(silico_gpu_gleam_ffi).

-export([
    nif_loaded/0,
    probe/1,
    probe_with_options/2,
    probe_with_options/4,
    capabilities/1,
    capabilities_with_options/2,
    capabilities_with_options/4,
    format_devices/1,
    format_devices_with_options/2,
    format_devices_with_options/4
]).

nif_loaded() ->
    silico_gpu:nif_loaded().

probe(MethodTag) ->
    probe_with_options(MethodTag, false, false, false).

probe_with_options(MethodTag, Nvml) ->
    probe_with_options(MethodTag, Nvml, false, false).

probe_with_options(MethodTag, Nvml, Vulkan, Metal) ->
    Opts = #{method => decode_method_opt(MethodTag), nvml => Nvml, vulkan => Vulkan, metal => Metal},
    case silico_gpu:probe(Opts) of
        {ok, ErlSnap} -> {ok, to_gleam_snapshot(ErlSnap)};
        {error, Reason} -> {error, to_gleam_error(Reason)}
    end.

capabilities(MethodTag) ->
    capabilities_with_options(MethodTag, false, false, false).

capabilities_with_options(MethodTag, Nvml) ->
    capabilities_with_options(MethodTag, Nvml, false, false).

capabilities_with_options(MethodTag, Nvml, Vulkan, Metal) ->
    Opts = #{method => decode_method_opt(MethodTag), nvml => Nvml, vulkan => Vulkan, metal => Metal},
    case silico_gpu:capabilities(Opts) of
        {ok, CapsMap} ->
            Pairs = lists:sort(maps:to_list(CapsMap)),
            {ok, [{K, to_cap_val(V)} || {K, V} <- Pairs]};
        {error, Reason} ->
            {error, to_gleam_error(Reason)}
    end.

format_devices(MethodTag) ->
    format_devices_with_options(MethodTag, false, false, false).

format_devices_with_options(MethodTag, Nvml) ->
    format_devices_with_options(MethodTag, Nvml, false, false).

format_devices_with_options(MethodTag, Nvml, Vulkan, Metal) ->
    Opts = #{method => decode_method_opt(MethodTag), nvml => Nvml, vulkan => Vulkan, metal => Metal},
    case silico_gpu:format_devices(Opts) of
        {ok, Bin} -> {ok, Bin};
        {error, Reason} -> {error, to_gleam_error(Reason)}
    end.

decode_method_opt(auto) -> auto;
decode_method_opt(nif) -> nif;
decode_method_opt(pure_erlang) -> pure_erlang.

to_gleam_error(nif_not_loaded) -> nif_not_loaded;
to_gleam_error(unsupported_os) -> unsupported_os;
to_gleam_error({invalid_method, M}) -> {invalid_method, iolist_to_binary(io_lib:format("~p", [M]))};
to_gleam_error(Other) -> {probe_failed, iolist_to_binary(io_lib:format("~p", [Other]))}.

opt(undefined) -> {error, nil};
opt(V) -> {ok, V}.

atom_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
atom_bin(B) when is_binary(B) -> B.

to_cap_val(V) when is_binary(V) -> {cap_string, V};
to_cap_val(V) when is_boolean(V) -> {cap_bool, V};
to_cap_val(V) when is_integer(V) -> {cap_int, V};
to_cap_val(L) when is_list(L) -> {cap_string_list, L};
to_cap_val(Other) -> {cap_string, iolist_to_binary(io_lib:format("~p", [Other]))}.

to_detail_val(V) when is_binary(V) -> {detail_string, V};
to_detail_val(V) when is_boolean(V) -> {detail_bool, V};
to_detail_val(V) when is_integer(V) -> {detail_int, V};
to_detail_val([H | _] = L) when is_binary(H) -> {detail_string_list, L};
to_detail_val([H | _] = L) when is_integer(H) -> {detail_int_list, L};
to_detail_val([]) -> {detail_string_list, []};
to_detail_val(Other) -> {detail_string, iolist_to_binary(io_lib:format("~p", [Other]))}.

to_gleam_snapshot(#{vsn := Vsn, probe := Probe, host := Host, devices := Devs}) ->
    {snapshot,
        Vsn,
        to_probe(Probe),
        to_host(Host),
        [to_device(D) || D <- Devs]}.

to_probe(P) ->
    M =
        case maps:get(method, P, pure_erlang) of
            nif -> method_nif;
            _ -> method_pure_erlang
        end,
    {probe, M, maps:get(complete, P, true), maps:get(warnings, P, [])}.

to_host(H) ->
    {host,
        atom_bin(maps:get(os, H, unknown)),
        atom_bin(maps:get(arch, H, unknown)),
        opt(maps:get(kernel_release, H, undefined))}.

to_device(D) ->
    Kind =
        case maps:get(kind, D, unknown) of
            integrated -> integrated;
            discrete -> discrete;
            virtual -> virtual;
            _ -> unknown_kind
        end,
    Bus =
        case maps:get(bus, D, unknown) of
            soc -> soc;
            pci -> pci;
            virtual -> virtual_bus;
            _ -> unknown_bus
        end,
    Roles = [R || R <- maps:get(roles, D, []), R =:= compute orelse R =:= graphics],
    State =
        case maps:get(state, D, unknown) of
            ready -> ready;
            passthrough -> passthrough;
            unbound -> unbound;
            offline -> offline;
            _ -> unknown_state
        end,
    MemModel =
        case maps:get(memory_model, D, unknown) of
            dedicated -> dedicated;
            unified -> unified;
            _ -> unknown_memory_model
        end,
    DetailsPairs = [
        {K, to_detail_val(V)}
        || {K, V} <- lists:sort(maps:to_list(maps:get(details, D, #{})))
    ],
    {device,
        opt(maps:get(id, D, undefined)),
        maps:get(name, D, <<"unknown">>),
        opt(maps:get(vendor, D, undefined)),
        opt(maps:get(family, D, undefined)),
        opt(maps:get(architecture, D, undefined)),
        opt(maps:get(model, D, undefined)),
        Kind,
        Bus,
        Roles,
        opt(maps:get(driver, D, undefined)),
        opt(maps:get(driver_version, D, undefined)),
        State,
        opt(maps:get(device_path, D, undefined)),
        opt(maps:get(accessible, D, undefined)),
        opt(maps:get(removable, D, undefined)),
        MemModel,
        opt(maps:get(vram_bytes, D, undefined)),
        opt(maps:get(compute_units, D, undefined)),
        opt(maps:get(min_freq_khz, D, undefined)),
        opt(maps:get(max_freq_khz, D, undefined)),
        opt(maps:get(cur_freq_khz, D, undefined)),
        opt(maps:get(numa_node, D, undefined)),
        maps:get(iommu_groups, D, []),
        to_opt_pci(maps:get(pci, D, undefined)),
        DetailsPairs}.

to_opt_pci(undefined) ->
    {error, nil};
to_opt_pci(P) when is_map(P) ->
    {ok, {pci_info,
        opt(maps:get(slot, P, undefined)),
        opt(maps:get(vendor_id, P, undefined)),
        opt(maps:get(device_id, P, undefined)),
        opt(maps:get(subsystem_vendor_id, P, undefined)),
        opt(maps:get(subsystem_device_id, P, undefined)),
        opt(maps:get(revision, P, undefined)),
        opt(maps:get(pci_class, P, undefined)),
        opt(maps:get(current_link_speed_mts, P, undefined)),
        opt(maps:get(current_link_width, P, undefined)),
        opt(maps:get(max_link_speed_mts, P, undefined)),
        opt(maps:get(max_link_width, P, undefined))}}.
