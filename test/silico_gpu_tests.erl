-module(silico_gpu_tests).

-include_lib("eunit/include/eunit.hrl").

live_host_probe_and_parity_test() ->
    {ok, Snap} = silico_gpu:probe(),
    #{vsn := Vsn, probe := Probe, host := Host, devices := Devs} = Snap,
    ?assertEqual(1, Vsn),
    ?assert(lists:member(maps:get(method, Probe), [nif, pure_erlang])),
    ?assert(is_boolean(maps:get(complete, Probe))),
    ?assert(is_list(maps:get(warnings, Probe))),
    ?assert(is_atom(maps:get(os, Host))),
    ?assert(is_atom(maps:get(arch, Host))),
    ?assert(is_list(Devs)),

    {ok, Devs} = silico_gpu:devices(Snap),
    {ok, Caps} = silico_gpu:capabilities(Snap),
    ?assertEqual(length(Devs), maps:get(<<"gpu.count">>, Caps)),
    ?assert(is_integer(maps:get(<<"gpu.ready_count">>, Caps))),
    ?assert(is_integer(maps:get(<<"gpu.accessible_count">>, Caps))),
    ?assert(is_list(maps:get(<<"gpu.vendors">>, Caps))),
    ?assert(is_list(maps:get(<<"gpu.families">>, Caps))),
    ?assert(is_list(maps:get(<<"gpu.kinds">>, Caps))),
    ?assert(is_list(maps:get(<<"gpu.buses">>, Caps))),
    ?assert(is_list(maps:get(<<"gpu.roles">>, Caps))),
    ?assert(is_list(maps:get(<<"gpu.drivers">>, Caps))),
    ?assert(is_boolean(maps:get(<<"gpu.has_unified_memory">>, Caps))),
    ?assert(is_boolean(maps:get(<<"gpu.has_dedicated_vram">>, Caps))),
    ?assertEqual(maps:get(complete, Probe), maps:get(<<"gpu.probe_complete">>, Caps)),
    ?assert(lists:all(fun(<<"gpu.", _/binary>>) -> true; (_) -> false end, maps:keys(Caps))),

    {ok, Summary} = silico_gpu:format_devices(Snap),
    ?assert(is_binary(Summary)),
    ?assert(binary:match(Summary, <<"Silico.GPU">>) =/= nomatch),

    %% Verify strict full snapshot parity between nif and pure_erlang when NIF is loaded.
    case silico_gpu:nif_loaded() of
        true ->
            {ok, NifSnap} = silico_gpu:probe(#{method => nif}),
            {ok, PureSnap} = silico_gpu:probe(#{method => pure_erlang}),
            ?assertEqual(maps:get(vsn, NifSnap), maps:get(vsn, PureSnap)),
            ?assertEqual(maps:get(host, NifSnap), maps:get(host, PureSnap)),
            ?assertEqual(maps:get(complete, maps:get(probe, NifSnap)), maps:get(complete, maps:get(probe, PureSnap))),
            ?assertEqual(maps:get(warnings, maps:get(probe, NifSnap)), maps:get(warnings, maps:get(probe, PureSnap))),
            NifDevs = maps:get(devices, NifSnap),
            PureDevs = maps:get(devices, PureSnap),
            ?assertEqual(length(NifDevs), length(PureDevs)),
            lists:foreach(
                fun({D1, D2}) ->
                    %% cur_freq_khz and current_link_* reflect live DVFS/ASPM state and may
                    %% shift between consecutive probes; verify presence matches and every
                    %% other field is byte-for-byte identical.
                    ?assertEqual(maps:is_key(cur_freq_khz, D1), maps:is_key(cur_freq_khz, D2)),
                    assert_pci_live_key_presence(D1, D2),
                    ?assertEqual(strip_live_device_fields(D1), strip_live_device_fields(D2))
                end,
                lists:zip(NifDevs, PureDevs)
            ),
            {ok, NifCaps} = silico_gpu:capabilities(NifSnap),
            {ok, PureCaps} = silico_gpu:capabilities(PureSnap),
            ?assertEqual(NifCaps, PureCaps);
        false ->
            ok
    end,

    %% Default nvml => false matches default probe; live nvml => true on non-NVIDIA hosts
    %% emits no extra warnings and does not map libnvidia-ml on Linux.
    {ok, FalseSnap} = silico_gpu:probe(#{nvml => false}),
    ?assertEqual(1, maps:get(vsn, FalseSnap)),
    ?assertEqual(maps:get(host, Snap), maps:get(host, FalseSnap)),
    ?assertEqual(length(Devs), length(maps:get(devices, FalseSnap))),
    case has_linux_nvidia_pci_candidate(Snap) of
        true ->
            ok;
        false ->
            {ok, NvmlSnap} = silico_gpu:probe(#{nvml => true}),
            ?assertEqual(maps:get(complete, Probe), maps:get(complete, maps:get(probe, NvmlSnap))),
            ?assertEqual(maps:get(warnings, Probe), maps:get(warnings, maps:get(probe, NvmlSnap))),
            case maps:get(os, Host) of
                linux ->
                    case file:read_file("/proc/self/maps") of
                        {ok, MapsBin} ->
                            ?assertEqual(nomatch, binary:match(MapsBin, <<"libnvidia-ml">>));
                        _ ->
                            ok
                    end;
                _ ->
                    ok
            end
    end,

    case erlang:function_exported(json, encode, 1) of
        true ->
            Encoded = iolist_to_binary(json:encode(Snap)),
            ?assert(byte_size(Encoded) > 20),
            ?assertEqual(nomatch, binary:match(Encoded, <<"undefined">>));
        false ->
            ok
    end.

strict_option_validation_test() ->
    ?assertMatch({error, {unknown_options, [force_refresh]}}, silico_gpu:probe(#{force_refresh => true})),
    ?assertMatch({error, {unknown_options, [alpha, zeta]}}, silico_gpu:probe(#{zeta => 1, alpha => 2})),
    ?assertMatch({error, {unknown_options, [bogus]}}, silico_gpu:probe(#{bogus => 1, method => bad, nvml => bad})),
    ?assertMatch({error, {invalid_method, beam}}, silico_gpu:probe(#{method => beam})),
    ?assertMatch({error, {invalid_method, bogus}}, silico_gpu:probe(#{method => bogus})),
    ?assertMatch({error, {invalid_method, bad}}, silico_gpu:probe(#{method => bad, nvml => <<"bad">>})),
    ?assertMatch({error, {invalid_nvml, <<"yes">>}}, silico_gpu:probe(#{nvml => <<"yes">>})),
    ?assertMatch({error, {invalid_nvml, 1}}, silico_gpu:probe(#{nvml => 1})),
    ?assertMatch({error, {invalid_nvml, "/tmp/custom.so"}}, silico_gpu:probe(#{nvml => "/tmp/custom.so"})),
    ?assertMatch({error, {invalid_vulkan, <<"yes">>}}, silico_gpu:probe(#{vulkan => <<"yes">>})),
    ?assertMatch({error, {invalid_vulkan, "/tmp/libvulkan.so"}}, silico_gpu:probe(#{vulkan => "/tmp/libvulkan.so"})),
    ?assertMatch({error, {invalid_metal, <<"yes">>}}, silico_gpu:probe(#{metal => <<"yes">>})),
    ?assertMatch({error, {invalid_metal, 1}}, silico_gpu:probe(#{metal => 1})),
    ?assertEqual({error, nvml_requires_nif}, silico_gpu:probe(#{method => pure_erlang, nvml => true})),
    ?assertEqual({error, nvml_requires_nif}, silico_gpu:devices(#{method => pure_erlang, nvml => true})),
    ?assertEqual({error, nvml_requires_nif}, silico_gpu:capabilities(#{method => pure_erlang, nvml => true})),
    ?assertEqual({error, nvml_requires_nif}, silico_gpu:format_devices(#{method => pure_erlang, nvml => true})),
    ?assertEqual({error, vulkan_requires_nif}, silico_gpu:probe(#{method => pure_erlang, vulkan => true})),
    ?assertEqual({error, vulkan_requires_nif}, silico_gpu:devices(#{method => pure_erlang, vulkan => true})),
    ?assertEqual({error, vulkan_requires_nif}, silico_gpu:capabilities(#{method => pure_erlang, vulkan => true})),
    ?assertEqual({error, vulkan_requires_nif}, silico_gpu:format_devices(#{method => pure_erlang, vulkan => true})),
    ?assertEqual({error, metal_requires_nif}, silico_gpu:probe(#{method => pure_erlang, metal => true})),
    ?assertEqual({error, metal_requires_nif}, silico_gpu:devices(#{method => pure_erlang, metal => true})),
    ?assertEqual({error, metal_requires_nif}, silico_gpu:capabilities(#{method => pure_erlang, metal => true})),
    ?assertEqual({error, metal_requires_nif}, silico_gpu:format_devices(#{method => pure_erlang, metal => true})),
    case silico_gpu:nif_loaded() of
        false ->
            ?assertEqual({error, nif_not_loaded}, silico_gpu:probe(#{method => nif, nvml => true})),
            ?assertEqual({error, nif_not_loaded}, silico_gpu:probe(#{method => nif, vulkan => true})),
            ?assertEqual({error, nif_not_loaded}, silico_gpu:probe(#{method => nif, metal => true}));
        true ->
            ?assertEqual({ok, #{devices => #{}, warnings => []}}, silico_gpu_nif:nvml_query([])),
            ?assertError(badarg, silico_gpu_nif:nvml_query(not_a_list)),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<>>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<".">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"abc">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"::::">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"deadbeef">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"0000:06:00.8">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"0000:06:20.0">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"0000:06:ff.0">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"0000:06:00.0;bad">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([binary:copy(<<"0">>, 32)])),
            ?assertError(badarg, silico_gpu_nif:nvml_query([<<"0000:06:00.0">> | <<"improper">>])),
            ?assertError(badarg, silico_gpu_nif:nvml_query(lists:duplicate(65, <<"0000:06:00.0">>))),
            case os:type() of
                {unix, darwin} ->
                    ?assertEqual(
                        {ok, #{devices => #{}, warnings => [<<"nvml_unavailable:unsupported_os">>]}},
                        silico_gpu_nif:nvml_query([<<"0000:00:00.0">>])
                    ),
                    ?assertEqual(
                        {ok, #{devices => [], warnings => [<<"vulkan_unavailable:unsupported_os">>]}},
                        silico_gpu_nif:vulkan_query()
                    );
                {unix, linux} ->
                    ?assertEqual(
                        {ok, #{devices => [], warnings => [<<"metal_unavailable:unsupported_os">>]}},
                        silico_gpu_nif:metal_query()
                    );
                _ ->
                    ok
            end
    end.

multi_gpu_merge_dedup_and_roles_test() ->
    %% Mirrors live NVIDIA L4 (DRM + proc_nvidia + PCI Phase 2), AMD dGPU (DRM + KFD),
    %% AMD Ryzen APU (DRM + KFD cpu_cores_count > 0 -> unified, vram_bytes stripped),
    %% VFIO passthrough GPU, unbound Intel GPU, and legacy graphics-only vc4.
    Raw = #{
        os => linux,
        arch => x86_64,
        kernel_release => <<"6.12.0">>,
        complete => true,
        warnings => [],
        raw_devices => [
            %% NVIDIA L4 from DRM (priority 20)
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:03.0">>,
                name => <<"renderD128">>,
                bus => pci,
                phase => 1,
                priority => 20,
                driver => <<"nvidia">>,
                state => ready,
                device_path => <<"/dev/dri/renderD128">>,
                accessible => true,
                numa_node => 0,
                pci => #{
                    slot => <<"0000:00:03.0">>,
                    vendor_id => 16#10de,
                    device_id => 16#27b8,
                    subsystem_vendor_id => 16#10de,
                    subsystem_device_id => 16#16ee,
                    revision => 16#a1,
                    pci_class => 16#030200,
                    current_link_speed_raw => <<"Unknown">>,
                    current_link_width => 0,
                    max_link_width => 255
                },
                details => #{
                    <<"linux.subsystem">> => <<"drm">>,
                    <<"drm.render_node">> => <<"/dev/dri/renderD128">>,
                    <<"drm.card_node">> => <<"/dev/dri/card0">>,
                    <<"linux.power_runtime_status">> => <<"active">>
                }
            },
            %% Same NVIDIA L4 from /proc/driver/nvidia (priority 10 -> wins name & device_path)
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:03.0">>,
                name => <<"nvidia0">>,
                vendor => <<"NVIDIA">>,
                family => <<"nvidia">>,
                model => <<"NVIDIA L4">>,
                kind => discrete,
                bus => pci,
                memory_model => dedicated,
                driver => <<"nvidia">>,
                driver_version => <<"580.82.07">>,
                phase => 1,
                priority => 10,
                state => ready,
                device_path => <<"/dev/nvidia0">>,
                accessible => true,
                details => #{
                    <<"linux.subsystem">> => <<"proc_nvidia">>,
                    <<"nvidia.open_kernel_module">> => true,
                    <<"nvidia.vbios_version">> => <<"95.04.29.00.07">>,
                    <<"nvidia.firmware_version">> => <<"580.82.07">>
                }
            },
            %% Same NVIDIA L4 from Phase 2 PCI scan (must deduplicate!)
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:03.0">>,
                name => <<"0000:00:03.0">>,
                bus => pci,
                phase => 2,
                priority => 40,
                driver => <<"nvidia">>,
                state => ready,
                pci => #{vendor_id => 16#10de, device_id => 16#27b8, pci_class => 16#030200},
                details => #{<<"linux.subsystem">> => <<"pci">>}
            },
            %% AMD Instinct compute dGPU: DRM + KFD merge
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:04.0">>,
                name => <<"renderD129">>,
                bus => pci,
                phase => 1,
                priority => 20,
                driver => <<"amdgpu">>,
                state => ready,
                device_path => <<"/dev/dri/renderD129">>,
                accessible => true,
                vram_bytes => 25769803776,
                pci => #{
                    slot => <<"0000:00:04.0">>,
                    vendor_id => 16#1002,
                    device_id => 16#74a1,
                    pci_class => 16#038000,
                    current_link_speed_raw => <<"32.0 GT/s PCIe">>,
                    current_link_width => 16
                },
                details => #{<<"linux.subsystem">> => <<"drm">>, <<"drm.render_node">> => <<"/dev/dri/renderD129">>}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:04.0">>,
                name => <<"kfd1">>,
                vendor => <<"AMD">>,
                family => <<"amdgpu">>,
                architecture => <<"gfx942">>,
                compute_units => 304,
                max_freq_khz => 2100000,
                bus => pci,
                driver => <<"amdgpu">>,
                phase => 1,
                priority => 30,
                state => ready,
                details => #{<<"kfd.node">> => 1, <<"kfd.accessible">> => true, <<"kfd.wave_front_size">> => 64}
            },
            %% AMD Ryzen APU: DRM reports UMA carveout vram_bytes, KFD reports cpu_cores_count > 0 -> unified + vram_bytes stripped!
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:05.0">>,
                name => <<"renderD130">>,
                bus => pci,
                phase => 1,
                priority => 20,
                driver => <<"amdgpu">>,
                state => ready,
                device_path => <<"/dev/dri/renderD130">>,
                accessible => true,
                vram_bytes => 536870912,
                pci => #{slot => <<"0000:00:05.0">>, vendor_id => 16#1002, device_id => 16#15bf, pci_class => 16#030000},
                details => #{<<"linux.subsystem">> => <<"drm">>}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:05.0">>,
                name => <<"kfd2">>,
                vendor => <<"AMD">>,
                family => <<"amdgpu">>,
                architecture => <<"gfx1103">>,
                compute_units => 12,
                max_freq_khz => 2700000,
                bus => pci,
                driver => <<"amdgpu">>,
                phase => 1,
                priority => 30,
                state => ready,
                details => #{<<"kfd.node">> => 2, <<"kfd.cpu_cores_count">> => 16}
            },
            %% VFIO passthrough GPU (Phase 2)
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:06.0">>,
                name => <<"0000:00:06.0">>,
                bus => pci,
                phase => 2,
                priority => 40,
                driver => <<"vfio-pci">>,
                state => passthrough,
                iommu_groups => [12],
                pci => #{slot => <<"0000:00:06.0">>, vendor_id => 16#10de, device_id => 16#2684, pci_class => 16#030000},
                details => #{<<"linux.subsystem">> => <<"pci">>}
            },
            %% Unbound Intel integrated GPU (Phase 2, root-complex integrated 00:02.0)
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:02.0">>,
                name => <<"0000:00:02.0">>,
                bus => pci,
                phase => 2,
                priority => 40,
                state => unbound,
                pci => #{slot => <<"0000:00:02.0">>, vendor_id => 16#8086, device_id => 16#a780, pci_class => 16#030000},
                details => #{<<"linux.subsystem">> => <<"pci">>}
            }
        ]
    },

    Snap = silico_gpu:normalize_raw(Raw, nif),
    Devs = maps:get(devices, Snap),
    ?assertEqual(5, length(Devs)),

    [IntelUnbound, L4, Instinct, Apu, Vfio] = Devs,

    %% L4 merged cleanly: /dev/nvidia0 primary, DRM nodes in details, compute-only (0x030200), link widths sanitized
    ?assertEqual(<<"nvidia0">>, maps:get(name, L4)),
    ?assertEqual(<<"NVIDIA">>, maps:get(vendor, L4)),
    ?assertEqual(<<"nvidia">>, maps:get(family, L4)),
    ?assertEqual(<<"NVIDIA L4">>, maps:get(model, L4)),
    ?assertEqual(discrete, maps:get(kind, L4)),
    ?assertEqual(dedicated, maps:get(memory_model, L4)),
    ?assertEqual([compute], maps:get(roles, L4)),
    ?assertEqual(<<"/dev/nvidia0">>, maps:get(device_path, L4)),
    ?assertEqual(true, maps:get(accessible, L4)),
    ?assertNot(maps:is_key(vram_bytes, L4)),
    L4Pci = maps:get(pci, L4),
    ?assertNot(maps:is_key(current_link_speed_mts, L4Pci)),
    ?assertNot(maps:is_key(current_link_width, L4Pci)),
    ?assertNot(maps:is_key(max_link_width, L4Pci)),
    L4Det = maps:get(details, L4),
    ?assertEqual(<<"/dev/dri/renderD128">>, maps:get(<<"drm.render_node">>, L4Det)),
    ?assertEqual(true, maps:get(<<"nvidia.open_kernel_module">>, L4Det)),

    %% AMD Instinct merged cleanly with KFD
    ?assertEqual(<<"AMD">>, maps:get(vendor, Instinct)),
    ?assertEqual(<<"gfx942">>, maps:get(architecture, Instinct)),
    ?assertEqual(304, maps:get(compute_units, Instinct)),
    ?assertEqual([compute], maps:get(roles, Instinct)),
    ?assertEqual(discrete, maps:get(kind, Instinct)),
    ?assertEqual(dedicated, maps:get(memory_model, Instinct)),
    ?assertEqual(25769803776, maps:get(vram_bytes, Instinct)),
    ?assertEqual(32000, maps:get(current_link_speed_mts, maps:get(pci, Instinct))),
    ?assertEqual(16, maps:get(current_link_width, maps:get(pci, Instinct))),

    %% AMD Ryzen APU: classified integrated + unified, UMA carveout vram_bytes MUST be omitted
    ?assertEqual(integrated, maps:get(kind, Apu)),
    ?assertEqual(unified, maps:get(memory_model, Apu)),
    ?assertEqual([compute, graphics], maps:get(roles, Apu)),
    ?assertEqual(<<"gfx1103">>, maps:get(architecture, Apu)),
    ?assertEqual(12, maps:get(compute_units, Apu)),
    ?assertNot(maps:is_key(vram_bytes, Apu)),

    %% VFIO passthrough GPU
    ?assertEqual(passthrough, maps:get(state, Vfio)),
    ?assertEqual([compute, graphics], maps:get(roles, Vfio)),
    ?assertEqual([12], maps:get(iommu_groups, Vfio)),
    ?assertNot(maps:is_key(device_path, Vfio)),
    ?assertNot(maps:is_key(accessible, Vfio)),

    %% Unbound Intel GPU
    ?assertEqual(unbound, maps:get(state, IntelUnbound)),
    ?assertEqual(integrated, maps:get(kind, IntelUnbound)),
    ?assertEqual(unified, maps:get(memory_model, IntelUnbound)),

    %% Capabilities: dedicated_vram_bytes MUST be omitted because L4 & VFIO are dedicated with nil vram_bytes
    {ok, Caps} = silico_gpu:capabilities(Snap),
    ?assertEqual(5, maps:get(<<"gpu.count">>, Caps)),
    ?assertEqual(3, maps:get(<<"gpu.ready_count">>, Caps)),
    ?assertEqual(3, maps:get(<<"gpu.accessible_count">>, Caps)),
    ?assertEqual(true, maps:get(<<"gpu.has_unified_memory">>, Caps)),
    ?assertEqual(true, maps:get(<<"gpu.has_dedicated_vram">>, Caps)),
    ?assertNot(maps:is_key(<<"gpu.dedicated_vram_bytes">>, Caps)),
    ?assertEqual([<<"compute">>, <<"graphics">>], maps:get(<<"gpu.roles">>, Caps)),

    %% When ALL dedicated GPUs report vram_bytes, gpu.dedicated_vram_bytes IS emitted.
    SingleDedSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{id => <<"a">>, name => <<"renderD128">>, vendor => <<"AMD">>, family => <<"amdgpu">>,
              kind => discrete, bus => pci, memory_model => dedicated, vram_bytes => 17179869184, state => ready}
        ]
    }, nif),
    {ok, CapsDed} = silico_gpu:capabilities(SingleDedSnap),
    ?assertEqual(17179869184, maps:get(<<"gpu.dedicated_vram_bytes">>, CapsDed)).

linux_parsers_and_display_filter_test() ->
    %% NVIDIA /proc/driver/nvidia/version parser
    {VerOpen, IsOpen} = silico_gpu_linux_pure:parse_nvidia_version(
        <<"NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  580.82.07  Release Build\nGCC version: gcc\n">>
    ),
    ?assertEqual(<<"580.82.07">>, VerOpen),
    ?assertEqual(true, IsOpen),

    {VerProp, IsProp} = silico_gpu_linux_pure:parse_nvidia_version(
        <<"NVRM version: NVIDIA UNIX x86_64 Kernel Module  550.120  Fri Sep 13 2024\n">>
    ),
    ?assertEqual(<<"550.120">>, VerProp),
    ?assertEqual(false, IsProp),

    %% NVIDIA information parser MUST drop GPU UUID (PII)
    Info = silico_gpu_linux_pure:parse_nvidia_information(<<
        "Model: \t\t NVIDIA L4\n"
        "IRQ:   \t\t 11\n"
        "GPU UUID: \t GPU-00000000-1111-2222-3333-444444444444\n"
        "Video BIOS: \t 95.04.29.00.07\n"
        "Bus Type: \t PCI\n"
        "DMA Size: \t 47 bits\n"
        "Bus Location: \t 0000:00:03.0\n"
        "Device Minor: \t 0\n"
        "GPU Firmware: \t 580.82.07\n"
        "GPU Excluded:\t No\n"
    >>),
    ?assertEqual(<<"NVIDIA L4">>, maps:get(model, Info)),
    ?assertEqual(<<"95.04.29.00.07">>, maps:get(vbios, Info)),
    ?assertEqual(<<"0000:00:03.0">>, maps:get(slot, Info)),
    ?assertEqual(0, maps:get(device_minor, Info)),
    ?assertEqual(false, maps:get(excluded, Info)),
    ?assertNot(lists:any(fun(V) -> is_binary(V) andalso binary:match(V, <<"GPU-0000">>) =/= nomatch end, maps:values(Info))),

    %% Mali gpuinfo parser
    ?assertEqual({<<"Mali-G720-Immortalis">>, 10},
                 silico_gpu_linux_pure:parse_mali_gpuinfo(<<"Mali-G720-Immortalis 10 cores r0p0 0x0C080700">>)),

    %% AMD pp_dpm_sclk parser
    Dpm = silico_gpu_linux_pure:parse_amdgpu_pp_dpm_sclk(<<"0: 500Mhz \n1: 1200Mhz *\n2: 2400Mhz \n">>),
    ?assertEqual(#{min_freq_khz => 500000, max_freq_khz => 2400000, cur_freq_khz => 1200000}, Dpm),

    %% AMD KFD gfx_target_version formatting (including hex step 10..15)
    ?assertEqual(<<"gfx1103">>, silico_gpu_normalize:format_amd_gfx_version(110003)),
    ?assertEqual(<<"gfx942">>, silico_gpu_normalize:format_amd_gfx_version(90402)),
    ?assertEqual(<<"gfx103a">>, silico_gpu_normalize:format_amd_gfx_version(100310)),
    ?assertEqual(undefined, silico_gpu_normalize:format_amd_gfx_version(0)),

    %% Display-only / BMC / 2D DRM exclusions
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"simpledrm">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"bochs-drm">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"ast">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"linlondp">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"rockchip-drm">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"msm_dpu">>)),
    ?assertEqual(false, silico_gpu_linux_pure:is_excluded_drm_driver(<<"amdgpu">>)),
    ?assertEqual(false, silico_gpu_linux_pure:is_excluded_drm_driver(<<"panthor">>)),
    ?assertEqual(false, silico_gpu_linux_pure:is_excluded_drm_driver(<<"v3d">>)),

    %% Legacy graphics-only roles
    LegacySnap = silico_gpu:normalize_raw(#{
        os => linux, arch => arm,
        raw_devices => [
            #{id => <<"/sys/devices/platform/gpu1">>, name => <<"renderD128">>, bus => soc, driver => <<"lima">>, state => ready},
            #{id => <<"/sys/devices/platform/gpu2">>, name => <<"renderD129">>, bus => soc, driver => <<"vc4">>, state => ready}
        ]
    }, pure_erlang),
    [Lima, Vc4] = maps:get(devices, LegacySnap),
    ?assertEqual([graphics], maps:get(roles, Lima)),
    ?assertEqual([graphics], maps:get(roles, Vc4)).

darwin_pure_ioreg_parsers_test() ->
    %% 1. Multi-subtable sgx perf-states (2 repeated bins separated by 0 Hz sentinel)
    PsBytes = <<
        0:32/unsigned-little, 125:32/unsigned-little,
        338000000:32/unsigned-little, 600:32/unsigned-little,
        1620000000:32/unsigned-little, 1050:32/unsigned-little,
        0:32/unsigned-little, 125:32/unsigned-little,
        338000000:32/unsigned-little, 600:32/unsigned-little,
        1620000000:32/unsigned-little, 1050:32/unsigned-little
    >>,
    ?assertEqual({ok, 338000, 1620000}, silico_gpu_darwin_pure:parse_perf_states_bytes(PsBytes)),

    %% Dual-curve interleaved nominal/boost voltage steps with non-decreasing mV must be accepted
    DualCurvePs = <<
        0:32/unsigned-little, 125:32/unsigned-little,
        338000000:32/unsigned-little, 595:32/unsigned-little,
        1056000000:32/unsigned-little, 765:32/unsigned-little,
        1053000000:32/unsigned-little, 810:32/unsigned-little,
        1470000000:32/unsigned-little, 935:32/unsigned-little
    >>,
    ?assertEqual({ok, 338000, 1470000}, silico_gpu_darwin_pure:parse_perf_states_bytes(DualCurvePs)),

    %% Descending frequency table or decreasing voltage rail must be rejected
    BadPs = <<
        1620000000:32/unsigned-little, 600:32/unsigned-little,
        338000000:32/unsigned-little, 1050:32/unsigned-little
    >>,
    ?assertEqual(error, silico_gpu_darwin_pure:parse_perf_states_bytes(BadPs)),
    BadMv = <<
        338000000:32/unsigned-little, 1050:32/unsigned-little,
        1620000000:32/unsigned-little, 600:32/unsigned-little
    >>,
    ?assertEqual(error, silico_gpu_darwin_pure:parse_perf_states_bytes(BadMv)),

    %% 2. Apple Silicon AGX + parent sgx + AppleParavirtGPU parsing
    AccelBin = <<
        "+-o Root  <class IORegistryEntry, id 0x100000100, retain 33>\n"
        "  +-o HostPlatform  <class IOPlatformExpertDevice, id 0x100000200, registered, matched, active>\n"
        "    +-o AppleARMPE  <class AppleARMPE, id 0x100000210, registered, matched, active>\n"
        "      +-o sgx@0  <class AppleARMIODevice, id 0x100000300, registered, matched, active>\n"
        "        +-o AGXAcceleratorG15G  <class AGXAcceleratorG15G, id 0x100000301, registered, matched, active>\n"
        "            {\n"
        "              \"IOMatchCategory\" = \"IOAccelerator\"\n"
        "              \"IOClass\" = \"AGXAcceleratorG15G\"\n"
        "              \"IOProviderClass\" = \"AppleARMIODevice\"\n"
        "              \"CFBundleIdentifier\" = \"com.apple.AGXG15G\"\n"
        "              \"IOSourceVersion\" = \"320.1.0\"\n"
        "              \"model\" = \"Apple M3\"\n"
        "              \"vendor-id\" = <6b100000>\n"
        "              \"gpu-core-count\" = 10\n"
        "              \"IONameMatched\" = \"gpu,t8122\"\n"
        "              \"MetalPluginName\" = \"AGXMetalG15G\"\n"
        "              \"MetalPluginClassName\" = \"AGXG15GDevice\"\n"
        "              \"CommandSubmissionEnabled\" = Yes\n"
        "              \"GPUConfigurationVariable\" = {\"num_cores\"=10,\"gpu_gen\"=15,\"gpu_var\"=\"G\",\"num_mgpus\"=1,\"num_gps\"=4}\n"
        "            }\n"
        "      +-o pci0@0  <class IOPCIDevice, id 0x100000400, registered, matched, active>\n"
        "        +-o AppleParavirtGPU  <class AppleParavirtGPU, id 0x100000401, registered, matched, active>\n"
        "            {\n"
        "              \"IOMatchCategory\" = \"IOAccelerator\"\n"
        "              \"IOClass\" = \"AppleParavirtGPU\"\n"
        "              \"IOProviderClass\" = \"IOPCIDevice\"\n"
        "              \"CFBundleIdentifier\" = \"com.apple.AppleParavirtGPU\"\n"
        "              \"CommandSubmissionEnabled\" = Yes\n"
        "            }\n"
    >>,
    ParentBin = iolist_to_binary([
        "+-o sgx@0  <class AppleARMIODevice, id 0x100000300, registered, matched, active>\n",
        "    {\n",
        "      \"name\" = <\"sgx\">\n",
        "      \"compatible\" = <\"gpu,t8122\">\n",
        "      \"perf-states\" = <", to_hex(PsBytes), ">\n",
        "    }\n",
        "+-o pci0@0  <class IOPCIDevice, id 0x100000400, registered, matched, active>\n",
        "    {\n",
        "      \"vendor-id\" = <6b100000>\n",
        "      \"device-id\" = <eeee0000>\n",
        "      \"class-code\" = <00000300>\n",
        "    }\n"
    ]),
    ParentMap = silico_gpu_darwin_pure:parse_ioreg_gpu_parents(ParentBin),
    RawDevs = silico_gpu_darwin_pure:parse_ioreg_accelerators(AccelBin, ParentMap),
    Snap = silico_gpu:normalize_raw(#{os => macos, arch => aarch64, raw_devices => RawDevs}, pure_erlang),
    [Paravirt, Agx] = maps:get(devices, Snap),

    ?assertEqual(<<"IOService:/AppleARMPE/sgx@0/AGXAcceleratorG15G">>, maps:get(id, Agx)),
    ?assertEqual(<<"sgx">>, maps:get(name, Agx)),
    ?assertEqual(<<"Apple">>, maps:get(vendor, Agx)),
    ?assertEqual(<<"agx">>, maps:get(family, Agx)),
    ?assertEqual(<<"Apple M3">>, maps:get(model, Agx)),
    ?assertEqual(integrated, maps:get(kind, Agx)),
    ?assertEqual(soc, maps:get(bus, Agx)),
    ?assertEqual(unified, maps:get(memory_model, Agx)),
    ?assertEqual([compute, graphics], maps:get(roles, Agx)),
    ?assertEqual(10, maps:get(compute_units, Agx)),
    ?assertEqual(338000, maps:get(min_freq_khz, Agx)),
    ?assertEqual(1620000, maps:get(max_freq_khz, Agx)),
    ?assertEqual(<<"gpu,t8122">>, maps:get(<<"dt.compatible">>, maps:get(details, Agx))),

    ?assertEqual(<<"Apple">>, maps:get(vendor, Paravirt)),
    ?assertEqual(<<"paravirt-gpu">>, maps:get(family, Paravirt)),
    ?assertEqual(virtual, maps:get(kind, Paravirt)),
    ?assertEqual(unknown, maps:get(memory_model, Paravirt)),
    ?assertEqual(16#eeee, maps:get(device_id, maps:get(pci, Paravirt))).

nif_disable_precedence_test() ->
    ?assertEqual(false, silico_gpu_nif:resolve_nif_disabled(#{}, true)),
    ?assertEqual(true, silico_gpu_nif:resolve_nif_disabled(#{}, false)),
    ?assertEqual(true, silico_gpu_nif:resolve_nif_disabled(#{mix_target => "wasm32"}, true)),
    ?assertEqual(false, silico_gpu_nif:resolve_nif_disabled(#{no_nif => "0", mix_target => "wasm"}, false)),
    ?assertEqual(true, silico_gpu_nif:resolve_nif_disabled(#{no_nif => "1"}, true)),
    ?assertEqual(false, silico_gpu_nif:resolve_nif_disabled(#{no_nif => "0", pure_erlang => "1"}, false)),
    ?assertEqual(true, silico_gpu_nif:resolve_nif_disabled(#{pure_erlang => "yes"}, true)).

amdgpu_apu_detection_test() ->
    %% 1. Kernel release parser & filesystem detection (board_info, uma/carveout, smartshift/pcie_bw, hwmon vddnb)
    ?assertEqual(false, silico_gpu_linux_pure:kernel_release_at_least(<<"6.6.89-custom">>, 6, 7)),
    ?assertEqual(true, silico_gpu_linux_pure:kernel_release_at_least(<<"6.7.0">>, 6, 7)),
    ?assertEqual(true, silico_gpu_linux_pure:kernel_release_at_least(<<"7.0.0-30-generic">>, 6, 7)),
    ?assertEqual(false, silico_gpu_linux_pure:kernel_release_at_least(undefined, 6, 7)),

    TmpRoot = filename:join(tmp_base_dir(), "silico_gpu_amd_apu_" ++ integer_to_list(erlang:unique_integer([positive]))),
    DirExplicitApu = filename:join(TmpRoot, "explicit_apu"),
    DirExplicitDgpu = filename:join(TmpRoot, "explicit_dgpu"),
    DirBoardInfoDgpu = filename:join(TmpRoot, "board_info_dgpu"),
    DirUmaApu = filename:join(TmpRoot, "uma_apu"),
    DirSmartshiftDgpu = filename:join(TmpRoot, "smartshift_dgpu"),
    DirPcieBwDgpu = filename:join(TmpRoot, "pcie_bw_dgpu"),
    DirHwmonApu = filename:join(TmpRoot, "hwmon_apu"),
    DirHwmonWrongName = filename:join(TmpRoot, "hwmon_wrong_name"),
    DirEmpty = filename:join(TmpRoot, "empty"),
    ok = filelib:ensure_dir(filename:join([DirExplicitApu, "x"])),
    ok = filelib:ensure_dir(filename:join([DirExplicitDgpu, "hwmon", "hwmon0", "x"])),
    ok = filelib:ensure_dir(filename:join([DirBoardInfoDgpu, "x"])),
    ok = filelib:ensure_dir(filename:join([DirUmaApu, "uma", "x"])),
    ok = filelib:ensure_dir(filename:join([DirSmartshiftDgpu, "x"])),
    ok = filelib:ensure_dir(filename:join([DirPcieBwDgpu, "x"])),
    ok = filelib:ensure_dir(filename:join([DirHwmonApu, "hwmon", "hwmon6", "x"])),
    ok = filelib:ensure_dir(filename:join([DirHwmonWrongName, "hwmon", "hwmon2", "x"])),
    ok = filelib:ensure_dir(filename:join(DirEmpty, "x")),
    try
        ok = file:write_file(filename:join(DirExplicitApu, "apu"), <<"1\n">>),
        ok = file:write_file(filename:join(DirExplicitDgpu, "apu"), <<"0\n">>),
        ok = file:write_file(filename:join([DirExplicitDgpu, "hwmon", "hwmon0", "name"]), <<"amdgpu\n">>),
        ok = file:write_file(filename:join([DirExplicitDgpu, "hwmon", "hwmon0", "in1_label"]), <<"vddnb\n">>),
        ok = file:write_file(filename:join(DirBoardInfoDgpu, "board_info"), <<"type : cem\n">>),
        ok = file:write_file(filename:join([DirUmaApu, "uma", "carveout"]), <<"1\n">>),
        ok = file:write_file(filename:join(DirSmartshiftDgpu, "smartshift_apu_power"), <<"0%\n">>),
        ok = file:write_file(filename:join(DirPcieBwDgpu, "pcie_bw"), <<"0 0 256\n">>),
        ok = file:write_file(filename:join([DirHwmonApu, "hwmon", "hwmon6", "name"]), <<"amdgpu\n">>),
        ok = file:write_file(filename:join([DirHwmonApu, "hwmon", "hwmon6", "in1_label"]), <<"vddnb\n">>),
        ok = file:write_file(filename:join([DirHwmonWrongName, "hwmon", "hwmon2", "name"]), <<"other\n">>),
        ok = file:write_file(filename:join([DirHwmonWrongName, "hwmon", "hwmon2", "in1_label"]), <<"vddnb\n">>),

        ?assertEqual(true, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirExplicitApu, false)),
        ?assertEqual(false, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirExplicitDgpu, true)),
        %% board_info present proves dGPU even on kernel >= 6.7
        ?assertEqual(false, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirBoardInfoDgpu, true)),
        ?assertEqual(true, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirUmaApu, false)),
        %% smartshift_apu_power and pcie_bw prove dGPU (never on APUs)
        ?assertEqual(false, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirSmartshiftDgpu, true)),
        ?assertEqual(false, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirPcieBwDgpu, true)),
        ?assertEqual(true, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirHwmonApu, false)),
        ?assertEqual(undefined, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirHwmonWrongName, false)),
        %% Absence of board_info proves APU on kernel >= 6.7, undefined on <= 6.6
        ?assertEqual(undefined, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirEmpty, false)),
        ?assertEqual(true, silico_gpu_linux_pure:detect_amdgpu_is_apu(DirEmpty, true))
    after
        _ = file:del_dir_r(TmpRoot)
    end,

    %% 2. Split-CRAT AMD APU (kfd cpu_cores_count = 0, hwmon vddnb -> amdgpu.is_apu = true)
    RawSplitApu = #{
        os => linux,
        arch => x86_64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:08.1/0000:04:00.0">>,
                name => <<"renderD128">>,
                bus => pci,
                phase => 1,
                priority => 20,
                driver => <<"amdgpu">>,
                state => ready,
                device_path => <<"/dev/dri/renderD128">>,
                accessible => true,
                vram_bytes => 2147483648,
                pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#1002, device_id => 16#164e, pci_class => 16#030000},
                details => #{
                    <<"amdgpu.is_apu">> => true,
                    <<"amdgpu.vram_total_bytes">> => 2147483648,
                    <<"amdgpu.gtt_total_bytes">> => 48331718656
                }
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:08.1/0000:04:00.0">>,
                name => <<"kfd1">>,
                vendor => <<"AMD">>,
                family => <<"amdgpu">>,
                architecture => <<"gfx1036">>,
                compute_units => 2,
                max_freq_khz => 2200000,
                vram_bytes => 48331718656,
                bus => pci,
                driver => <<"amdgpu">>,
                phase => 1,
                priority => 30,
                state => ready,
                details => #{<<"kfd.node">> => 1, <<"kfd.local_mem_bytes">> => 48331718656}
            }
        ]
    },
    #{devices := [SplitApu]} = silico_gpu:normalize_raw(RawSplitApu, nif),
    ?assertEqual(integrated, maps:get(kind, SplitApu)),
    ?assertEqual(unified, maps:get(memory_model, SplitApu)),
    ?assertNot(maps:is_key(vram_bytes, SplitApu)),
    ?assertEqual(2147483648, maps:get(<<"amdgpu.vram_total_bytes">>, maps:get(details, SplitApu))),
    ?assertEqual(48331718656, maps:get(<<"amdgpu.gtt_total_bytes">>, maps:get(details, SplitApu))),
    ?assertEqual(48331718656, maps:get(<<"kfd.local_mem_bytes">>, maps:get(details, SplitApu))),

    %% 3. Split-CRAT AMD APU without hwmon (kfd.local_mem_bytes > amdgpu.vram_total_bytes fallback)
    RawNoHwmonApu = #{
        os => linux,
        arch => x86_64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:08.1/0000:04:00.0">>,
                name => <<"renderD128">>,
                bus => pci,
                phase => 1,
                priority => 20,
                driver => <<"amdgpu">>,
                state => ready,
                vram_bytes => 2147483648,
                pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#1002, device_id => 16#164e, pci_class => 16#030000},
                details => #{<<"amdgpu.vram_total_bytes">> => 2147483648}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:08.1/0000:04:00.0">>,
                name => <<"kfd1">>,
                vendor => <<"AMD">>,
                family => <<"amdgpu">>,
                bus => pci,
                driver => <<"amdgpu">>,
                phase => 1,
                priority => 30,
                state => ready,
                details => #{<<"kfd.node">> => 1, <<"kfd.local_mem_bytes">> => 48331718656}
            }
        ]
    },
    #{devices := [NoHwmonApu]} = silico_gpu:normalize_raw(RawNoHwmonApu, nif),
    ?assertEqual(integrated, maps:get(kind, NoHwmonApu)),
    ?assertEqual(unified, maps:get(memory_model, NoHwmonApu)),
    ?assertNot(maps:is_key(vram_bytes, NoHwmonApu)),

    %% 4. Explicit amdgpu.is_apu = false forces discrete + dedicated even with larger KFD mem
    RawExplicitDgpu = #{
        os => linux,
        arch => x86_64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:03:00.0">>,
                name => <<"renderD128">>,
                bus => pci,
                phase => 1,
                priority => 20,
                driver => <<"amdgpu">>,
                state => ready,
                vram_bytes => 25769803776,
                pci => #{slot => <<"0000:03:00.0">>, vendor_id => 16#1002, device_id => 16#744c, pci_class => 16#030000},
                details => #{
                    <<"amdgpu.is_apu">> => false,
                    <<"amdgpu.vram_total_bytes">> => 25769803776,
                    <<"kfd.local_mem_bytes">> => 51539607552
                }
            }
        ]
    },
    #{devices := [ExplicitDgpu]} = silico_gpu:normalize_raw(RawExplicitDgpu, nif),
    ?assertEqual(discrete, maps:get(kind, ExplicitDgpu)),
    ?assertEqual(dedicated, maps:get(memory_model, ExplicitDgpu)),
    ?assertEqual(25769803776, maps:get(vram_bytes, ExplicitDgpu)),

    %% 5. Partitioned AMD dGPU (kfd.local_mem_bytes < amdgpu.vram_total_bytes) remains discrete + dedicated
    RawPartDgpu = #{
        os => linux,
        arch => x86_64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:03:00.0">>,
                name => <<"renderD128">>,
                bus => pci,
                phase => 1,
                priority => 20,
                driver => <<"amdgpu">>,
                state => ready,
                vram_bytes => 206158430208,
                pci => #{slot => <<"0000:03:00.0">>, vendor_id => 16#1002, device_id => 16#74a1, pci_class => 16#038000},
                details => #{
                    <<"amdgpu.vram_total_bytes">> => 206158430208,
                    <<"kfd.local_mem_bytes">> => 25769803776
                }
            }
        ]
    },
    #{devices := [PartDgpu]} = silico_gpu:normalize_raw(RawPartDgpu, nif),
    ?assertEqual(discrete, maps:get(kind, PartDgpu)),
    ?assertEqual(dedicated, maps:get(memory_model, PartDgpu)),
    ?assertEqual(206158430208, maps:get(vram_bytes, PartDgpu)).

intel_nvidia_macos_and_phantom_drm_test() ->
    %% 1. Intel non-primary iGPU (0x038000 at 0000:00:02.0) MUST stay integrated + [compute, graphics]
    %%    Intel Arc dGPU (0x030000 behind PCIe bridge or intel.is_discrete=true) MUST be discrete + dedicated
    RawIntel = #{
        os => linux,
        arch => x86_64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:02.0">>,
                name => <<"renderD128">>,
                bus => pci,
                driver => <<"i915">>,
                state => ready,
                pci => #{slot => <<"0000:00:02.0">>, vendor_id => 16#8086, device_id => 16#a780, pci_class => 16#038000},
                details => #{}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:01.0/0000:01:00.0/0000:02:01.0/0000:03:00.0">>,
                name => <<"renderD129">>,
                bus => pci,
                driver => <<"xe">>,
                state => ready,
                pci => #{slot => <<"0000:03:00.0">>, vendor_id => 16#8086, device_id => 16#56a0, pci_class => 16#030000},
                details => #{<<"intel.is_discrete">> => true}
            }
        ]
    },
    #{devices := [IntelDgpu, IntelIgpu]} = silico_gpu:normalize_raw(RawIntel, nif),
    ?assertEqual(discrete, maps:get(kind, IntelDgpu)),
    ?assertEqual(dedicated, maps:get(memory_model, IntelDgpu)),
    ?assertEqual([compute, graphics], maps:get(roles, IntelDgpu)),
    ?assertNot(maps:is_key(vram_bytes, IntelDgpu)),
    ?assertEqual(integrated, maps:get(kind, IntelIgpu)),
    ?assertEqual(unified, maps:get(memory_model, IntelIgpu)),
    ?assertEqual([compute, graphics], maps:get(roles, IntelIgpu)),

    %% 2. NVIDIA PCI zero-FB iGPU (Thor 0x2b00), GH200 C2C (0x2342), Optimus 0x0302 laptop, nova-core & gk20a
    RawNvidia = #{
        os => linux,
        arch => aarch64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:01:00.0">>,
                name => <<"nvidia0">>,
                bus => pci,
                driver => <<"nvidia">>,
                state => ready,
                pci => #{slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b00, pci_class => 16#030000},
                details => #{<<"nvidia.has_devfreq">> => true}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:02:00.0">>,
                name => <<"nvidia1">>,
                bus => pci,
                driver => <<"nvidia">>,
                model => <<"NVIDIA GH200 480GB">>,
                state => ready,
                pci => #{slot => <<"0000:02:00.0">>, vendor_id => 16#10de, device_id => 16#2342, pci_class => 16#030200},
                details => #{<<"nvidia.numa">> => true}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:03:00.0">>,
                name => <<"nvidia2">>,
                bus => pci,
                driver => <<"nvidia">>,
                model => <<"NVIDIA GeForce RTX 4090 Laptop GPU">>,
                state => ready,
                pci => #{slot => <<"0000:03:00.0">>, vendor_id => 16#10de, device_id => 16#2757, pci_class => 16#030200},
                details => #{}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:04:00.0">>,
                name => <<"renderD128">>,
                bus => pci,
                driver => <<"nova-core">>,
                state => ready,
                pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#10de, device_id => 16#2684, pci_class => 16#030000},
                details => #{}
            }
        ]
    },
    #{devices := [Thor, Gh200, Optimus, Nova]} = silico_gpu:normalize_raw(RawNvidia, nif),
    ?assertEqual(integrated, maps:get(kind, Thor)),
    ?assertEqual(unified, maps:get(memory_model, Thor)),
    ?assertNot(maps:is_key(vram_bytes, Thor)),
    ?assertEqual(discrete, maps:get(kind, Gh200)),
    ?assertEqual([compute], maps:get(roles, Gh200)),
    ?assertEqual(true, maps:get(<<"nvidia.c2c_coherent">>, maps:get(details, Gh200))),
    ?assertEqual(true, maps:get(<<"nvidia.numa">>, maps:get(details, Gh200))),
    ?assertEqual([compute, graphics], maps:get(roles, Optimus)),
    ?assertEqual(<<"NVIDIA">>, maps:get(vendor, Nova)),
    ?assertEqual(<<"nvidia">>, maps:get(family, Nova)),

    %% 3. NVIDIA placeholder stripping (N/A and ??.??.??.??.??)
    InfoPlaceholders = silico_gpu_linux_pure:parse_nvidia_information(<<
        "Model: \t\t N/A\n"
        "Video BIOS: \t ??.??.??.??.??\n"
        "GPU Firmware: \t N/A\n"
        "Bus Location: \t 0000:01:00.0\n"
    >>),
    ?assertNot(maps:is_key(model, InfoPlaceholders)),
    ?assertNot(maps:is_key(vbios, InfoPlaceholders)),
    ?assertNot(maps:is_key(firmware, InfoPlaceholders)),

    %% 4. Linux DRM phantom device exclusions (vgem/vkms/faux/amdgpu_xcp/omapdrm/loongson/nv_platform/tegra_drm)
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_phys("/sys/devices/platform/vgem", "platform")),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_phys("/sys/devices/platform/vkms", "platform")),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_phys("/sys/devices/faux/vgem", "faux")),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_phys("/sys/devices/platform/amdgpu_xcp.1", "platform")),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_phys("/sys/devices/platform/amdgpu_xcp_2", "platform")),
    ?assertEqual(false, silico_gpu_linux_pure:is_excluded_drm_phys("/sys/devices/pci0000:00/0000:04:00.0", "pci")),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"omapdrm">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"loongson">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"nv_platform">>)),
    ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(<<"tegra_drm">>)),

    %% 5. macOS IOKit nvAccelerator, parent model fallback, and IOPCITunnelled eGPU
    MacParents = silico_gpu_darwin_pure:parse_ioreg_gpu_parents(<<
        "+-o GFX0@0  <class IOPCIDevice, id 0x100000300, registered, matched, active, busy 0 (0 ms), retain 10>\n"
        "  {\n"
        "    \"name\" = <\"display\">\n"
        "    \"model\" = <\"NVIDIA GeForce GT 750M\">\n"
        "    \"vendor-id\" = <de100000>\n"
        "    \"device-id\" = <e90f0000>\n"
        "    \"class-code\" = <00000300>\n"
        "    \"VRAM,totalsize\" = <0000008000000000>\n"
        "    \"IOPCITunnelled\" = Yes\n"
        "  }\n"
    >>),
    MacDevs = silico_gpu_darwin_pure:parse_ioreg_accelerators(<<
        "+-o Root  <class IORegistryEntry, id 0x100000100, retain 10>\n"
        "  +-o MacBookPro  <class IOPlatformExpertDevice, id 0x100000101, registered, matched, active, busy 0 (0 ms), retain 10>\n"
        "    +-o GFX0@0  <class IOPCIDevice, id 0x100000300, registered, matched, active, busy 0 (0 ms), retain 10>\n"
        "      +-o nvAccelerator  <class nvAccelerator, id 0x100000301, registered, matched, active, busy 0 (0 ms), retain 10>\n"
        "        {\n"
        "          \"IOClass\" = \"nvAccelerator\"\n"
        "          \"IOMatchCategory\" = \"IOAccelerator\"\n"
        "          \"IOProviderClass\" = \"IOPCIDevice\"\n"
        "        }\n"
    >>, MacParents),
    #{devices := [MacNv]} = silico_gpu:normalize_raw(#{os => macos, arch => x86_64, raw_devices => MacDevs}, pure_erlang),
    ?assertEqual(<<"NVIDIA">>, maps:get(vendor, MacNv)),
    ?assertEqual(<<"nvidia">>, maps:get(family, MacNv)),
    ?assertEqual(<<"NVIDIA GeForce GT 750M">>, maps:get(model, MacNv)),
    ?assertEqual(2147483648, maps:get(vram_bytes, MacNv)),
    ?assertEqual(true, maps:get(<<"iokit.pci_tunnelled">>, maps:get(details, MacNv))).

nested_symlink_realpath_test() ->
    TmpRoot = filename:join(tmp_base_dir(), "silico_gpu_symlink_" ++ integer_to_list(erlang:unique_integer([positive]))),
    PhysDev = filename:join([TmpRoot, "devices", "pci", "0000:01:00.0"]),
    ClassNode = filename:join([PhysDev, "drm", "renderD128"]),
    ClassDir = filename:join([TmpRoot, "class", "drm"]),
    ok = filelib:ensure_dir(filename:join(ClassNode, "x")),
    ok = filelib:ensure_dir(filename:join(ClassDir, "x")),
    try
        ok = file:make_symlink("../../devices/pci/0000:01:00.0/drm/renderD128",
                               filename:join(ClassDir, "renderD128")),
        ok = file:make_symlink("../../../0000:01:00.0",
                               filename:join(ClassNode, "device")),
        {ok, Expected} = silico_gpu_linux_pure:resolve_realpath(PhysDev),
        ?assertEqual({ok, Expected},
                     silico_gpu_linux_pure:resolve_realpath(filename:join([ClassDir, "renderD128", "device"]))),
        ?assertEqual(error, silico_gpu_linux_pure:resolve_sysfs_realpath(tmp_base_dir()))
    after
        _ = file:del_dir_r(TmpRoot)
    end.

nif_hot_reload_upgrade_test() ->
    case silico_gpu:nif_loaded() of
        false ->
            ok;
        true ->
            {silico_gpu_nif, BeamBin, Filename} = code:get_object_code(silico_gpu_nif),
            {module, silico_gpu_nif} = code:load_binary(silico_gpu_nif, Filename, BeamBin),
            try
                ?assertEqual(true, silico_gpu:nif_loaded()),
                {ok, #{probe := #{method := nif}}} = silico_gpu:probe(#{method => nif})
            after
                _ = code:purge(silico_gpu_nif)
            end
    end.

pci_mask_and_edge_input_test() ->
    TmpRoot = filename:join(tmp_base_dir(), "silico_gpu_pci_edge_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ValidDir = filename:join(TmpRoot, "0000:01:00.0"),
    InvalidDir = filename:join(TmpRoot, "0000:02:00.0"),
    ok = filelib:ensure_dir(filename:join(ValidDir, "x")),
    ok = filelib:ensure_dir(filename:join(InvalidDir, "x")),
    try
        ok = file:write_file(filename:join(ValidDir, "vendor"), <<"0x10de\n">>),
        ok = file:write_file(filename:join(ValidDir, "device"), <<"0x27b8\n">>),
        ok = file:write_file(filename:join(ValidDir, "subsystem_vendor"), <<"0x10de\n">>),
        ok = file:write_file(filename:join(ValidDir, "subsystem_device"), <<"0x16ee\n">>),
        ok = file:write_file(filename:join(ValidDir, "revision"), <<"0x1a2\n">>),
        ok = file:write_file(filename:join(ValidDir, "class"), <<"0x12030200\n">>),
        ok = file:write_file(filename:join(ValidDir, "current_link_width"), <<"16\n">>),
        ok = file:write_file(filename:join(ValidDir, "max_link_width"), <<"+16\n">>),
        ok = file:write_file(filename:join(ValidDir, "numa_node"), <<"0\n">>),

        {ValidPci, ValidNuma} = silico_gpu_linux_pure:read_pci_info(ValidDir),
        ?assertEqual(<<"0000:01:00.0">>, maps:get(slot, ValidPci)),
        ?assertEqual(16#10de, maps:get(vendor_id, ValidPci)),
        ?assertEqual(16#27b8, maps:get(device_id, ValidPci)),
        ?assertEqual(16#a2, maps:get(revision, ValidPci)),
        ?assertEqual(16#030200, maps:get(pci_class, ValidPci)),
        ?assertEqual(16, maps:get(current_link_width, ValidPci)),
        ?assertNot(maps:is_key(max_link_width, ValidPci)),
        ?assertEqual(0, ValidNuma),

        ok = file:write_file(filename:join(InvalidDir, "vendor"), <<"0x+10de\n">>),
        ok = file:write_file(filename:join(InvalidDir, "device"), <<"0x27b8xyz\n">>),
        ok = file:write_file(filename:join(InvalidDir, "subsystem_vendor"), <<"0x10000000000000000\n">>),
        ok = file:write_file(filename:join(InvalidDir, "revision"), <<"-1\n">>),
        ok = file:write_file(filename:join(InvalidDir, "class"), <<"0x\n">>),
        ok = file:write_file(filename:join(InvalidDir, "current_link_width"), <<"16x\n">>),
        ok = file:write_file(filename:join(InvalidDir, "numa_node"), <<"0abc\n">>),

        {InvalidPci, InvalidNuma} = silico_gpu_linux_pure:read_pci_info(InvalidDir),
        ?assertNot(maps:is_key(vendor_id, InvalidPci)),
        ?assertNot(maps:is_key(device_id, InvalidPci)),
        ?assertNot(maps:is_key(subsystem_vendor_id, InvalidPci)),
        ?assertNot(maps:is_key(revision, InvalidPci)),
        ?assertNot(maps:is_key(pci_class, InvalidPci)),
        ?assertNot(maps:is_key(current_link_width, InvalidPci)),
        ?assertEqual(undefined, InvalidNuma),

        BadMinorInfo = silico_gpu_linux_pure:parse_nvidia_information(<<
            "Device Minor: \t +0\n"
            "Bus Location: \t 0000:01:00.0\n"
        >>),
        ?assertNot(maps:is_key(device_minor, BadMinorInfo)),

        %% CRLF, vertical-tab/form-feed sign bypass, embedded NUL, and double-prefix edge inputs
        CrlfDir = filename:join(TmpRoot, "0000:03:00.0"),
        EdgeDir = filename:join(TmpRoot, "0000:04:00.0"),
        ok = filelib:ensure_dir(filename:join(CrlfDir, "x")),
        ok = filelib:ensure_dir(filename:join(EdgeDir, "x")),
        ok = file:write_file(filename:join(CrlfDir, "vendor"), <<"0x10de\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "device"), <<" 27b8\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "current_link_width"), <<"16\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "max_link_width"), <<"8", 0, "\r\n">>),
        ok = file:write_file(filename:join(CrlfDir, "numa_node"), <<"0\r\n">>),
        {CrlfPci, CrlfNuma} = silico_gpu_linux_pure:read_pci_info(CrlfDir),
        ?assertEqual(16#10de, maps:get(vendor_id, CrlfPci)),
        ?assertEqual(16#27b8, maps:get(device_id, CrlfPci)),
        ?assertEqual(16, maps:get(current_link_width, CrlfPci)),
        ?assertEqual(8, maps:get(max_link_width, CrlfPci)),
        ?assertEqual(0, CrlfNuma),

        ok = file:write_file(filename:join(EdgeDir, "vendor"), <<12, "10de\n">>),
        ok = file:write_file(filename:join(EdgeDir, "device"), <<"0x0x27b8\n">>),
        ok = file:write_file(filename:join(EdgeDir, "subsystem_vendor"), <<"1", 0, "X">>),
        ok = file:write_file(filename:join(EdgeDir, "current_link_width"), <<11, "-1">>),
        ok = file:write_file(filename:join(EdgeDir, "max_link_width"), <<12, "+16">>),
        ok = file:write_file(filename:join(EdgeDir, "revision"), <<(binary:copy(<<"0">>, 62))/binary, "1x">>),
        ok = file:write_file(filename:join(EdgeDir, "numa_node"), <<"+0\n">>),
        {EdgePci, EdgeNuma} = silico_gpu_linux_pure:read_pci_info(EdgeDir),
        ?assertNot(maps:is_key(vendor_id, EdgePci)),
        ?assertNot(maps:is_key(device_id, EdgePci)),
        ?assertNot(maps:is_key(subsystem_vendor_id, EdgePci)),
        ?assertNot(maps:is_key(current_link_width, EdgePci)),
        ?assertNot(maps:is_key(max_link_width, EdgePci)),
        ?assertNot(maps:is_key(revision, EdgePci)),
        ?assertEqual(undefined, EdgeNuma),

        %% Exact 127-byte numeric file cap parity (127 bytes accepted, 128 bytes rejected)
        CapOkDir = filename:join(TmpRoot, "0000:05:00.0"),
        CapOverDir = filename:join(TmpRoot, "0000:06:00.0"),
        ok = filelib:ensure_dir(filename:join(CapOkDir, "x")),
        ok = filelib:ensure_dir(filename:join(CapOverDir, "x")),
        ok = file:write_file(filename:join(CapOkDir, "vendor"), <<(binary:copy(<<" ">>, 121))/binary, "0x10de">>),
        ok = file:write_file(filename:join(CapOkDir, "device"), <<(binary:copy(<<"0">>, 123))/binary, "27b8">>),
        ok = file:write_file(filename:join(CapOkDir, "current_link_width"), <<(binary:copy(<<" ">>, 125))/binary, "16">>),
        ok = file:write_file(filename:join(CapOkDir, "max_link_width"), <<(binary:copy(<<"0">>, 125))/binary, "16">>),
        ok = file:write_file(filename:join(CapOkDir, "numa_node"), <<(binary:copy(<<" ">>, 126))/binary, "0">>),
        {CapOkPci, CapOkNuma} = silico_gpu_linux_pure:read_pci_info(CapOkDir),
        ?assertEqual(16#10de, maps:get(vendor_id, CapOkPci)),
        ?assertEqual(16#27b8, maps:get(device_id, CapOkPci)),
        ?assertEqual(16, maps:get(current_link_width, CapOkPci)),
        ?assertEqual(16, maps:get(max_link_width, CapOkPci)),
        ?assertEqual(0, CapOkNuma),

        ok = file:write_file(filename:join(CapOverDir, "vendor"), <<(binary:copy(<<" ">>, 122))/binary, "0x10de">>),
        ok = file:write_file(filename:join(CapOverDir, "device"), <<(binary:copy(<<"0">>, 124))/binary, "27b8">>),
        ok = file:write_file(filename:join(CapOverDir, "current_link_width"), <<(binary:copy(<<" ">>, 126))/binary, "16">>),
        ok = file:write_file(filename:join(CapOverDir, "max_link_width"), <<(binary:copy(<<"0">>, 126))/binary, "16">>),
        ok = file:write_file(filename:join(CapOverDir, "numa_node"), <<(binary:copy(<<" ">>, 127))/binary, "0">>),
        {CapOverPci, CapOverNuma} = silico_gpu_linux_pure:read_pci_info(CapOverDir),
        ?assertNot(maps:is_key(vendor_id, CapOverPci)),
        ?assertNot(maps:is_key(device_id, CapOverPci)),
        ?assertNot(maps:is_key(current_link_width, CapOverPci)),
        ?assertNot(maps:is_key(max_link_width, CapOverPci)),
        ?assertEqual(undefined, CapOverNuma)
    after
        _ = file:del_dir_r(TmpRoot)
    end.

numeric_bounds_and_kfd_parser_parity_test() ->
    %% Kernel release overflow and separator strictness
    ?assertEqual(true, silico_gpu_linux_pure:kernel_release_at_least(<<"6.7">>, 6, 7)),
    ?assertEqual(true, silico_gpu_linux_pure:kernel_release_at_least(<<"6.7-rc1">>, 6, 7)),
    ?assertEqual(false, silico_gpu_linux_pure:kernel_release_at_least(<<"4294967296.7">>, 6, 7)),
    ?assertEqual(false, silico_gpu_linux_pure:kernel_release_at_least(<<"6.4294967296">>, 6, 7)),
    ?assertEqual(false, silico_gpu_linux_pure:kernel_release_at_least(<<"6.7rc1">>, 6, 7)),
    ?assertEqual(false, silico_gpu_linux_pure:kernel_release_at_least(<<"6-7">>, 6, 7)),
    ?assertEqual(false, silico_gpu_linux_pure:kernel_release_at_least(<<"+6.7">>, 6, 7)),

    %% MHz -> kHz overflow boundary and sign rejection
    ?assertEqual(#{}, silico_gpu_linux_pure:parse_amdgpu_pp_dpm_sclk(<<"0: +1MHz *\n">>)),
    ?assertEqual(#{}, silico_gpu_linux_pure:parse_amdgpu_pp_dpm_sclk(<<"0: 18446744073709552MHz *\n">>)),
    MaxDpm = silico_gpu_linux_pure:parse_amdgpu_pp_dpm_sclk(<<"0: 18446744073709551MHz *\r\n">>),
    ?assertEqual(18446744073709551000, maps:get(min_freq_khz, MaxDpm)),
    ?assertEqual(18446744073709551000, maps:get(max_freq_khz, MaxDpm)),
    ?assertEqual(18446744073709551000, maps:get(cur_freq_khz, MaxDpm)),

    %% KFD properties strict unsigned 64-bit parsing, embedded NUL, bare CR, and value/line caps
    Val63 = <<(binary:copy(<<"0">>, 62))/binary, "1">>,
    Val64 = <<(binary:copy(<<"0">>, 63))/binary, "1">>,
    KfdProps = silico_gpu_linux_pure:parse_kfd_properties(<<
        "simd_count -4\n",
        "simd_per_cu 12abc\n",
        "max_engine_clk_fcompute 100x\n",
        "gfx_target_version +100306\n",
        "lds_size_in_kb 18446744073709551616\n",
        "size_in_bytes 9223372036854775808\r\n",
        "wave_front_size 32\r\n",
        "domain ", Val63/binary, "\n",
        "location_id ", Val64/binary, "\n",
        "drm_render_minor 1", 0, "x\n",
        "cpu_cores_count\r1\n"
    >>),
    ?assertNot(maps:is_key(<<"simd_count">>, KfdProps)),
    ?assertNot(maps:is_key(<<"simd_per_cu">>, KfdProps)),
    ?assertNot(maps:is_key(<<"max_engine_clk_fcompute">>, KfdProps)),
    ?assertNot(maps:is_key(<<"gfx_target_version">>, KfdProps)),
    ?assertNot(maps:is_key(<<"lds_size_in_kb">>, KfdProps)),
    ?assertEqual(9223372036854775808, maps:get(<<"size_in_bytes">>, KfdProps)),
    ?assertEqual(32, maps:get(<<"wave_front_size">>, KfdProps)),
    ?assertEqual(1, maps:get(<<"domain">>, KfdProps)),
    ?assertNot(maps:is_key(<<"location_id">>, KfdProps)),
    ?assertNot(maps:is_key(<<"drm_render_minor">>, KfdProps)),
    ?assertNot(maps:is_key(<<"cpu_cores_count">>, KfdProps)),
    ?assertEqual(#{}, silico_gpu_linux_pure:parse_kfd_properties(<<"simd_count 1", 0, "x\n">>)),
    ?assertEqual(#{}, silico_gpu_linux_pure:parse_kfd_properties(<<"simd_count\r1\n">>)),
    ?assertEqual(#{}, silico_gpu_linux_pure:parse_kfd_properties(<<"simd_count ", Val64/binary, "\n">>)),
    ?assertEqual(#{<<"simd_count">> => 1},
                 silico_gpu_linux_pure:parse_kfd_properties(<<"simd_count 1", (binary:copy(<<" ">>, 499))/binary, "\n">>)),
    ?assertEqual(#{},
                 silico_gpu_linux_pure:parse_kfd_properties(<<"simd_count 1", (binary:copy(<<" ">>, 500))/binary, "\n">>)),

    %% NVIDIA /proc information line framing (511-byte pass, 512-byte reject, embedded NUL reject)
    NvExcl511 = silico_gpu_linux_pure:parse_nvidia_information(<<
        "GPU Excluded: yes", (binary:copy(<<" ">>, 494))/binary, "\n",
        "Device Minor: 1", 0, "x\n"
    >>),
    ?assertEqual(true, maps:get(excluded, NvExcl511)),
    ?assertNot(maps:is_key(device_minor, NvExcl511)),
    NvExcl512 = silico_gpu_linux_pure:parse_nvidia_information(<<
        "GPU Excluded: yes", (binary:copy(<<" ">>, 495))/binary, "\n"
    >>),
    ?assertNot(maps:is_key(excluded, NvExcl512)),
    NvMinor511Nl = silico_gpu_linux_pure:parse_nvidia_information(<<
        "Device Minor: ", (binary:copy(<<"0">>, 496))/binary, "1\n"
    >>),
    NvMinor511Eof = silico_gpu_linux_pure:parse_nvidia_information(<<
        "Device Minor: ", (binary:copy(<<"0">>, 496))/binary, "1"
    >>),
    NvMinor512Nl = silico_gpu_linux_pure:parse_nvidia_information(<<
        "Device Minor: ", (binary:copy(<<"0">>, 497))/binary, "1\n"
    >>),
    ?assertEqual(1, maps:get(device_minor, NvMinor511Nl)),
    ?assertEqual(1, maps:get(device_minor, NvMinor511Eof)),
    ?assertNot(maps:is_key(device_minor, NvMinor512Nl)),

    %% Mali gpuinfo strict core-count parsing
    ?assertEqual({<<"Mali-G610">>, undefined},
                 silico_gpu_linux_pure:parse_mali_gpuinfo(<<"Mali-G610 +4 cores">>)),
    ?assertEqual({<<"Mali-G610">>, undefined},
                 silico_gpu_linux_pure:parse_mali_gpuinfo(<<"Mali-G610 18446744073709551616 cores">>)).

drm_driver_table_source_parity_test() ->
    CPath = filename:join(["c_src", "silico_gpu_nif.c"]),
    ErlPath = filename:join(["src", "silico_gpu_linux_pure.erl"]),
    case filelib:is_regular(CPath) andalso filelib:is_regular(ErlPath) of
        false ->
            ok;
        true ->
            {ok, CBin} = file:read_file(CPath),
            {ok, ErlBin} = file:read_file(ErlPath),
            CExcluded = extract_c_string_array(CBin, <<"static int is_excluded_drm_driver">>, <<"excluded[] = {">>),
            CKnown = extract_c_string_array(CBin, <<"static int is_known_gpu_drm_driver">>, <<"known[] = {">>),
            ErlExcluded = extract_erl_clause_bins(ErlBin, <<"is_excluded_drm_driver">>),
            ErlKnown = extract_erl_clause_bins(ErlBin, <<"is_known_gpu_drm_driver">>),
            ?assert(length(CExcluded) >= 40),
            ?assert(length(CKnown) >= 20),
            ?assertEqual(CExcluded, ErlExcluded),
            ?assertEqual(CKnown, ErlKnown),
            lists:foreach(
                fun(Drv) -> ?assertEqual(true, silico_gpu_linux_pure:is_excluded_drm_driver(Drv)) end,
                CExcluded
            ),
            lists:foreach(
                fun(Drv) -> ?assertEqual(true, silico_gpu_linux_pure:is_known_gpu_drm_driver(Drv)) end,
                CKnown
            )
    end.

extract_c_string_array(Bin, FnHeader, ArrayMarker) ->
    {FnPos, _} = binary:match(Bin, FnHeader),
    AfterFn = binary:part(Bin, FnPos, byte_size(Bin) - FnPos),
    {ArrPos, ArrLen} = binary:match(AfterFn, ArrayMarker),
    AfterArr = binary:part(AfterFn, ArrPos + ArrLen, byte_size(AfterFn) - (ArrPos + ArrLen)),
    {EndPos, _} = binary:match(AfterArr, <<"};">>),
    Body0 = binary:part(AfterArr, 0, EndPos),
    Body1 = re:replace(Body0, <<"/\\*.*?\\*/">>, <<>>, [global, dotall, {return, binary}]),
    Body = re:replace(Body1, <<"//[^\n]*">>, <<>>, [global, {return, binary}]),
    {match, Matches} = re:run(Body, <<"\"([^\"]+)\"">>, [global, {capture, [1], binary}]),
    lists:sort([M || [M] <- Matches]).

extract_erl_clause_bins(Bin, FnName) ->
    Pattern = <<"^", FnName/binary, "\\(<<\"([^\"]+)\">>\\) -> true;">>,
    {match, Matches} = re:run(Bin, Pattern, [global, multiline, {capture, [1], binary}]),
    lists:sort([M || [M] <- Matches]).

fetch_nif_helper_test() ->
    ScriptPath = filename:join(["scripts", "fetch_nif.erl"]),
    case filelib:is_regular(ScriptPath) of
        false ->
            ok;
        true ->
            {ok, SrcBin} = file:read_file(ScriptPath),
            [_Shebang | RestLines] = binary:split(SrcBin, <<"\n">>, [global]),
            CleanSrc = iolist_to_binary(lists:join(<<"\n">>, [Line || Line <- RestLines, not is_escript_pragma(Line)])),
            TmpDir = filename:join(tmp_base_dir(), "silico_gpu_fetch_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
            ok = filelib:ensure_dir(filename:join(TmpDir, "x")),
            TmpSrc = filename:join(TmpDir, "fetch_nif.erl"),
            ok = file:write_file(TmpSrc, CleanSrc),
            try
                {ok, fetch_nif, BeamBin} = compile:file(TmpSrc, [binary, return_errors]),
                {module, fetch_nif} = code:load_binary(fetch_nif, TmpSrc, BeamBin),
                ?assertEqual({ok, "aarch64-apple-darwin"}, fetch_nif:detect_target({{unix, darwin}, none}, "aarch64-apple-darwin25.0")),
                ?assertEqual({ok, "x86_64-linux-gnu"}, fetch_nif:detect_target({{unix, linux}, gnu}, "x86_64-pc-linux-gnu")),
                ?assertEqual({ok, "aarch64-linux-musl"}, fetch_nif:detect_target({{unix, linux}, musl}, "aarch64-alpine-linux-musl")),
                ?assertEqual(true, fetch_nif:nif_abi_compatible("2.16")),
                ?assertEqual(true, fetch_nif:nif_abi_compatible("2.17")),
                ?assertEqual(false, fetch_nif:nif_abi_compatible("2.15")),
                ?assertEqual(false, fetch_nif:is_cross_compiling(#{})),
                ?assertEqual(true, fetch_nif:is_cross_compiling(#{crosscompile => "aarch64-nerves-linux-gnu"})),
                ?assertEqual(true, fetch_nif:is_cross_compiling(#{mix_target => "rpi5"}))
            after
                _ = code:purge(fetch_nif),
                _ = code:delete(fetch_nif),
                _ = file:del_dir_r(TmpDir)
            end
    end.

is_escript_pragma(<<"%%!", _/binary>>) -> true;
is_escript_pragma(_) -> false.

pcie_d3cold_gate_and_upstream_bridge_test() ->
    TmpRoot = filename:join(tmp_base_dir(), "silico_gpu_pcie_up_" ++ integer_to_list(erlang:unique_integer([positive]))),
    try
        %% 1. D3cold runtime_status gate: non-"active", empty, NUL, truncated, and unreadable
        %%    states must fail closed and skip all 4 link files and upstream walk.
        SuspBridge = filename:join([TmpRoot, "susp", "pci0000:00", "0000:00:02.4"]),
        SuspGpu = filename:join(SuspBridge, "0000:06:00.0"),
        ok = filelib:ensure_dir(filename:join([SuspGpu, "power", "x"])),
        ok = file:write_file(filename:join(SuspBridge, "class"), <<"0x060400\n">>),
        ok = file:write_file(filename:join(SuspBridge, "max_link_speed"), <<"16.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(SuspBridge, "max_link_width"), <<"32\n">>),
        ok = file:write_file(filename:join(SuspGpu, "vendor"), <<"0x10de\n">>),
        ok = file:write_file(filename:join(SuspGpu, "device"), <<"0x2b85\n">>),
        ok = file:write_file(filename:join(SuspGpu, "class"), <<"0x030000\n">>),
        ok = file:write_file(filename:join(SuspGpu, "current_link_speed"), <<"16.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(SuspGpu, "current_link_width"), <<"16\n">>),
        ok = file:write_file(filename:join(SuspGpu, "max_link_speed"), <<"32.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(SuspGpu, "max_link_width"), <<"16\n">>),
        RtPath = filename:join([SuspGpu, "power", "runtime_status"]),
        lists:foreach(
            fun(BadRt) ->
                ok = file:write_file(RtPath, BadRt),
                {BlockedPci, _} = silico_gpu_linux_pure:read_pci_info(SuspGpu),
                ?assertEqual(16#10de, maps:get(vendor_id, BlockedPci)),
                ?assertEqual(16#2b85, maps:get(device_id, BlockedPci)),
                ?assertNot(maps:is_key(current_link_speed_raw, BlockedPci)),
                ?assertNot(maps:is_key(current_link_width, BlockedPci)),
                ?assertNot(maps:is_key(max_link_speed_raw, BlockedPci)),
                ?assertNot(maps:is_key(max_link_width, BlockedPci)),
                ?assertNot(maps:is_key(upstream_ports, BlockedPci))
            end,
            [
                <<"suspended\n">>,
                <<"suspending\n">>,
                <<"resuming\n">>,
                <<"error\n">>,
                <<"unsupported\n">>,
                <<"unexpected\n">>,
                <<"active\nextra\n">>,
                <<16#ff, 16#fe, "\n">>,
                <<>>,
                <<"   \t\n">>,
                <<"active", 0, "\n">>,
                binary:copy(<<"a">>, 70)
            ]
        ),
        %% Unknown, multiline, and non-UTF-8 runtime_status values map to UTF-8 "unreadable"
        %% so downstream JSON/UTF-8 encoders never fail on raw sysfs bytes.
        lists:foreach(
            fun(BadRtVal) ->
                ok = file:write_file(RtPath, BadRtVal),
                RtDet = silico_gpu_linux_pure:read_runtime_status_detail(SuspGpu),
                ?assertEqual(<<"unreadable">>, RtDet),
                ?assert(is_binary(unicode:characters_to_binary(RtDet))),
                RtSnap = silico_gpu:normalize_raw(#{
                    os => linux, arch => x86_64,
                    raw_devices => [#{
                        id => <<"/sys/devices/pci0000:00/0000:06:00.0">>, name => <<"nvidia0">>,
                        bus => pci, driver => <<"nvidia">>, state => ready,
                        details => #{<<"linux.power_runtime_status">> => RtDet}
                    }]
                }, pure_erlang),
                case code:ensure_loaded(json) of
                    {module, json} ->
                        Encoded = iolist_to_binary(json:encode(RtSnap)),
                        ?assertNotEqual(nomatch, binary:match(Encoded, <<"\"unreadable\"">>));
                    _ ->
                        ok
                end
            end,
            [<<"unexpected\n">>, <<"active\nextra\n">>, <<16#ff, 16#fe, "\n">>]
        ),
        %% Unreadable runtime_status (EACCES when non-root) also fails closed.
        ok = file:write_file(RtPath, <<"active\n">>),
        ok = file:change_mode(RtPath, 8#0000),
        try
            case prim_file:read_file(RtPath) of
                {error, eacces} ->
                    {EaccesPci, _} = silico_gpu_linux_pure:read_pci_info(SuspGpu),
                    ?assertNot(maps:is_key(current_link_speed_raw, EaccesPci)),
                    ?assertNot(maps:is_key(upstream_ports, EaccesPci));
                _ ->
                    ok
            end
        after
            _ = file:change_mode(RtPath, 8#0644)
        end,

        %% ENOTDIR (<gpu>/power is a regular file) must fail closed as "unreadable" (not absent).
        EnotdirBr = filename:join([TmpRoot, "enotdir", "pci0000:00", "0000:00:02.4"]),
        EnotdirGpu = filename:join(EnotdirBr, "0000:06:00.0"),
        ok = filelib:ensure_dir(filename:join(EnotdirGpu, "x")),
        ok = file:write_file(filename:join(EnotdirBr, "class"), <<"0x060400\n">>),
        ok = file:write_file(filename:join(EnotdirBr, "max_link_speed"), <<"16.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(EnotdirBr, "max_link_width"), <<"16\n">>),
        ok = file:write_file(filename:join(EnotdirGpu, "vendor"), <<"0x10de\n">>),
        ok = file:write_file(filename:join(EnotdirGpu, "power"), <<"not-a-dir\n">>),
        ok = file:write_file(filename:join(EnotdirGpu, "current_link_speed"), <<"16.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(EnotdirGpu, "current_link_width"), <<"16\n">>),
        ?assertEqual(<<"unreadable">>, silico_gpu_linux_pure:read_runtime_status_detail(EnotdirGpu)),
        {EnotdirPci, _} = silico_gpu_linux_pure:read_pci_info(EnotdirGpu),
        ?assertNot(maps:is_key(current_link_speed_raw, EnotdirPci)),
        ?assertNot(maps:is_key(upstream_ports, EnotdirPci)),

        %% Suspended or unreadable SoC/non-PCI devices must skip devfreq clock reads uniformly.
        SocGpu = filename:join([TmpRoot, "soc", "fb000000.gpu"]),
        ok = filelib:ensure_dir(filename:join([SocGpu, "devfreq", "gpu0", "x"])),
        ok = filelib:ensure_dir(filename:join([SocGpu, "power", "x"])),
        ok = file:write_file(filename:join([SocGpu, "devfreq", "gpu0", "available_frequencies"]), <<"300000000 1000000000\n">>),
        ok = file:write_file(filename:join([SocGpu, "devfreq", "gpu0", "min_freq"]), <<"300000000\n">>),
        ok = file:write_file(filename:join([SocGpu, "devfreq", "gpu0", "max_freq"]), <<"1000000000\n">>),
        ok = file:write_file(filename:join([SocGpu, "devfreq", "gpu0", "cur_freq"]), <<"600000000\n">>),
        ok = file:write_file(filename:join([SocGpu, "power", "runtime_status"]), <<"suspended\n">>),
        ?assertEqual(#{}, silico_gpu_linux_pure:read_devfreq(SocGpu)),
        ok = file:write_file(filename:join([SocGpu, "power", "runtime_status"]), <<>>),
        ?assertEqual(#{}, silico_gpu_linux_pure:read_devfreq(SocGpu)),
        ok = file:write_file(filename:join([SocGpu, "power", "runtime_status"]), <<"active\n">>),
        ?assertEqual(
            #{min_freq_khz => 300000, max_freq_khz => 1000000, cur_freq_khz => 600000},
            silico_gpu_linux_pure:read_devfreq(SocGpu)
        ),

        %% KGSL max_gpuclk fallback obeys the same runtime-PM gate as devfreq.
        KgslDir = filename:join([TmpRoot, "kgsl", "kgsl-3d0"]),
        ok = filelib:ensure_dir(filename:join(KgslDir, "x")),
        ok = file:write_file(filename:join(KgslDir, "max_gpuclk"), <<"950000000\n">>),
        ?assertEqual(#{}, silico_gpu_linux_pure:read_kgsl_max_gpuclk_fallback(KgslDir, #{}, false)),
        ?assertEqual(#{max_freq_khz => 950000}, silico_gpu_linux_pure:read_kgsl_max_gpuclk_fallback(KgslDir, #{}, true)),
        ?assertEqual(
            #{max_freq_khz => 1200000},
            silico_gpu_linux_pure:read_kgsl_max_gpuclk_fallback(KgslDir, #{max_freq_khz => 1200000}, true)
        ),

        %% NVIDIA device-node checks require real character devices (type = device); regular files,
        %% directories, and symlinks to non-devices never pass as accessible NVIDIA nodes.
        DevRoot = filename:join(TmpRoot, "fake_dev"),
        DevReg = filename:join(DevRoot, "nvidia_reg"),
        DevDir = filename:join(DevRoot, "nvidia_dir"),
        DevLinkReg = filename:join(DevRoot, "nvidia_link_reg"),
        DevBroken = filename:join(DevRoot, "nvidia_broken"),
        DevChr = filename:join(DevRoot, "nvidia0"),
        CtlChr = filename:join(DevRoot, "nvidiactl"),
        ok = filelib:ensure_dir(filename:join(DevDir, "x")),
        ok = file:write_file(DevReg, <<"fake\n">>),
        ok = file:change_mode(DevReg, 8#0666),
        ok = file:make_symlink(DevReg, DevLinkReg),
        ok = file:make_symlink("/nonexistent_silico_gpu_target", DevBroken),
        ok = file:make_symlink("/dev/null", DevChr),
        ok = file:make_symlink("/dev/null", CtlChr),
        lists:foreach(
            fun(BadPath) ->
                ExpWarn = list_to_binary("missing_device_node:" ++ BadPath),
                ?assertEqual({#{}, [ExpWarn]}, silico_gpu_linux_pure:check_nvidia_dev_node_paths(BadPath, CtlChr))
            end,
            [DevReg, DevDir, DevLinkReg, DevBroken]
        ),
        ?assertEqual(
            {#{device_path => list_to_binary(DevChr), accessible => true}, []},
            silico_gpu_linux_pure:check_nvidia_dev_node_paths(DevChr, CtlChr)
        ),
        ?assertEqual(
            {#{device_path => list_to_binary(DevChr), accessible => false}, [list_to_binary("missing_device_node:" ++ DevReg)]},
            silico_gpu_linux_pure:check_nvidia_dev_node_paths(DevChr, DevReg)
        ),
        ?assertEqual(
            {#{device_path => list_to_binary(DevChr), accessible => false}, [list_to_binary("missing_device_node:" ++ DevDir)]},
            silico_gpu_linux_pure:check_nvidia_dev_node_paths(DevChr, DevDir)
        ),

        %% Changing runtime_status to active unlocks both endpoint link attributes and upstream walk.
        ok = file:write_file(RtPath, <<"active\n">>),
        {ActPci, _} = silico_gpu_linux_pure:read_pci_info(SuspGpu),
        ?assertEqual(<<"16.0 GT/s PCIe">>, maps:get(current_link_speed_raw, ActPci)),
        ?assertEqual(16, maps:get(current_link_width, ActPci)),
        ?assertEqual(<<"32.0 GT/s PCIe">>, maps:get(max_link_speed_raw, ActPci)),
        ?assertEqual(16, maps:get(max_link_width, ActPci)),
        ?assertEqual([#{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 32}],
                     maps:get(upstream_ports, ActPci)),

        %% Endpoint link width validation matches bridge width validation (rejects non-PCIe widths like 3).
        ok = file:write_file(filename:join(SuspGpu, "current_link_width"), <<"3\n">>),
        {BadWidthPci, _} = silico_gpu_linux_pure:read_pci_info(SuspGpu),
        ?assertNot(maps:is_key(current_link_width, BadWidthPci)),
        ok = file:write_file(filename:join(SuspGpu, "current_link_width"), <<"16\n">>),

        %% Suspended or unreadable upstream bridge aborts walk without touching its link files.
        ok = filelib:ensure_dir(filename:join([SuspBridge, "power", "x"])),
        ok = file:write_file(filename:join([SuspBridge, "power", "runtime_status"]), <<"suspended\n">>),
        {BridgeSuspPci, _} = silico_gpu_linux_pure:read_pci_info(SuspGpu),
        ?assertNot(maps:is_key(upstream_ports, BridgeSuspPci)),
        ok = file:write_file(filename:join([SuspBridge, "power", "runtime_status"]), <<>>),
        {BridgeEmptyPci, _} = silico_gpu_linux_pure:read_pci_info(SuspGpu),
        ?assertNot(maps:is_key(upstream_ports, BridgeEmptyPci)),

        %% 2. Multi-hop PCIe switch (nearest-first ordering, limiting physical hop by effective bandwidth).
        SwRoot = filename:join([TmpRoot, "sw", "pci0000:00"]),
        SwHop3 = filename:join(SwRoot, "0000:00:01.0"),
        SwHop2 = filename:join(SwHop3, "0000:01:00.0"),
        SwHop1 = filename:join(SwHop2, "0000:02:01.0"),
        SwGpu = filename:join(SwHop1, "0000:03:00.0"),
        ok = filelib:ensure_dir(filename:join(SwGpu, "x")),
        lists:foreach(
            fun({Dir, Spd, Wid}) ->
                ok = file:write_file(filename:join(Dir, "class"), <<"0x060400\n">>),
                ok = file:write_file(filename:join(Dir, "max_link_speed"), Spd),
                ok = file:write_file(filename:join(Dir, "max_link_width"), Wid)
            end,
            [
                {SwHop3, <<"32.0 GT/s PCIe\n">>, <<"16\n">>},
                {SwHop2, <<"16.0 GT/s PCIe\n">>, <<"16\n">>},
                {SwHop1, <<"32.0 GT/s PCIe\n">>, <<"4\n">>}
            ]
        ),
        ok = file:write_file(filename:join(SwGpu, "vendor"), <<"0x10de\n">>),
        ok = file:write_file(filename:join(SwGpu, "device"), <<"0x2b85\n">>),
        ok = file:write_file(filename:join(SwGpu, "class"), <<"0x030000\n">>),
        ok = file:write_file(filename:join(SwGpu, "current_link_speed"), <<"16.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(SwGpu, "current_link_width"), <<"4\n">>),
        ok = file:write_file(filename:join(SwGpu, "max_link_speed"), <<"32.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(SwGpu, "max_link_width"), <<"16\n">>),
        ok = file:write_file(filename:join(SwGpu, "removable"), <<"fixed\n">>),
        {SwPci, _} = silico_gpu_linux_pure:read_pci_info(SwGpu),
        ?assertEqual([
            #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 4},
            #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
            #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16}
        ], maps:get(upstream_ports, SwPci)),

        %% Limiting hop is Hop 1 (32 GT/s x4, ~15.75 GB/s), not a synthetic 16 GT/s x4 combination.
        SwSnap = silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64,
            raw_devices => [#{id => list_to_binary(SwGpu), name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>, state => ready, pci => SwPci}]
        }, pure_erlang),
        #{devices := [SwDev]} = SwSnap,
        ?assertNot(maps:is_key(upstream_ports, maps:get(pci, SwDev))),
        ?assertEqual(32000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, SwDev))),
        ?assertEqual(4, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, SwDev))),

        %% Encoding efficiency selects the slower payload hop across valid 3-hop switch chains:
        %% Gen3 x8 (128/130) < Gen2 x16 (8/10), Gen6 x4 (242/256) < Gen5 x8 (128/130);
        %% equal payload ties keep the nearest link (hop 1) without emitting direct_partner keys.
        #{devices := [EffGen3Dev]} = silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64,
            raw_devices => [#{
                id => <<"/sys/devices/pci0000:00/0000:01:00.0">>, name => <<"nvidia0">>,
                bus => pci, driver => <<"nvidia">>, state => ready,
                pci => #{
                    slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                    current_link_speed_raw => <<"5.0 GT/s PCIe">>, current_link_width => 16,
                    upstream_ports => [
                        #{max_link_speed_raw => <<"5.0 GT/s PCIe">>, max_link_width => 16},
                        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 8},
                        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 8}
                    ]
                }
            }]
        }, nif),
        ?assertEqual(8000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, EffGen3Dev))),
        ?assertEqual(8, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, EffGen3Dev))),
        ?assertEqual(5000, maps:get(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, EffGen3Dev))),
        ?assertEqual(16, maps:get(<<"pci.direct_partner_max_link_width">>, maps:get(details, EffGen3Dev))),

        #{devices := [EffGen6Dev]} = silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64,
            raw_devices => [#{
                id => <<"/sys/devices/pci0000:00/0000:01:00.0">>, name => <<"nvidia0">>,
                bus => pci, driver => <<"nvidia">>, state => ready,
                pci => #{
                    slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                    current_link_speed_raw => <<"32.0 GT/s PCIe">>, current_link_width => 8,
                    upstream_ports => [
                        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
                        #{max_link_speed_raw => <<"64.0 GT/s PCIe">>, max_link_width => 4},
                        #{max_link_speed_raw => <<"64.0 GT/s PCIe">>, max_link_width => 4}
                    ]
                }
            }]
        }, nif),
        ?assertEqual(64000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, EffGen6Dev))),
        ?assertEqual(4, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, EffGen6Dev))),
        ?assertEqual(32000, maps:get(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, EffGen6Dev))),
        ?assertEqual(8, maps:get(<<"pci.direct_partner_max_link_width">>, maps:get(details, EffGen6Dev))),

        #{devices := [TieDev]} = silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64,
            raw_devices => [#{
                id => <<"/sys/devices/pci0000:00/0000:01:00.0">>, name => <<"nvidia0">>,
                bus => pci, driver => <<"nvidia">>, state => ready,
                pci => #{
                    slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                    current_link_speed_raw => <<"32.0 GT/s PCIe">>, current_link_width => 8,
                    upstream_ports => [
                        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
                        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
                        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16}
                    ]
                }
            }]
        }, nif),
        ?assertEqual(32000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, TieDev))),
        ?assertEqual(8, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, TieDev))),
        ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, TieDev))),
        ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_width">>, maps:get(details, TieDev))),

        %% Even hop counts (2 or 4 bridges, e.g. PCIe-to-PCI bridge chains with ambiguous link pairing)
        %% suppress upstream bottleneck keys cleanly.
        lists:foreach(
            fun({CurPci, EvenHops}) ->
                #{devices := [EvenDev]} = silico_gpu:normalize_raw(#{
                    os => linux, arch => x86_64,
                    raw_devices => [#{
                        id => <<"/sys/devices/pci0000:00/0000:01:00.0">>, name => <<"nvidia0">>,
                        bus => pci, driver => <<"nvidia">>, state => ready,
                        pci => CurPci#{upstream_ports => EvenHops}
                    }]
                }, nif),
                ?assertNot(maps:is_key(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, EvenDev))),
                ?assertNot(maps:is_key(<<"pci.upstream_max_link_width">>, maps:get(details, EvenDev))),
                ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, EvenDev))),
                ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_width">>, maps:get(details, EvenDev)))
            end,
            [
                {
                    #{slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b85},
                    [
                        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 1},
                        #{max_link_speed_raw => <<"2.5 GT/s PCIe">>, max_link_width => 4}
                    ]
                },
                {
                    #{slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                      current_link_speed_raw => <<"16.0 GT/s PCIe">>, current_link_width => 16},
                    [
                        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
                        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 8}
                    ]
                },
                {
                    #{slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                      current_link_speed_raw => <<"16.0 GT/s PCIe">>, current_link_width => 16},
                    [
                        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
                        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
                        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
                        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 8}
                    ]
                }
            ]
        ),

        %% Sub-1 MT/s and signed/malformed speed strings must be rejected cleanly.
        ?assertEqual(undefined, silico_gpu_normalize:parse_pci_link_speed_mts(<<"0.5 MT/s">>)),
        ?assertEqual(undefined, silico_gpu_normalize:parse_pci_link_speed_mts(<<"-0.5 GT/s">>)),
        ?assertEqual(undefined, silico_gpu_normalize:parse_pci_link_speed_mts(<<"+5 GT/s">>)),
        ?assertEqual(undefined, silico_gpu_normalize:parse_pci_link_speed_mts(<<"2.+5 GT/s">>)),
        ?assertEqual(undefined, silico_gpu_normalize:parse_pci_link_speed_mts(<<"2.-5 GT/s">>)),
        ?assertEqual(undefined, silico_gpu_normalize:parse_pci_link_speed_mts(<<".5 GT/s">>)),
        ?assertEqual(2500, silico_gpu_normalize:parse_pci_link_speed_mts(<<"2500 MT/s">>)),

        %% 32-bit PCI domain formatting preserves domains > 0xffff (e.g. VMD 0x10000).
        ?assertEqual("0000", silico_gpu_linux_pure:format_pci_domain_hex(0)),
        ?assertEqual("10000", silico_gpu_linux_pure:format_pci_domain_hex(16#10000)),
        ?assertEqual("ffffffff", silico_gpu_linux_pure:format_pci_domain_hex(16#ffffffff)),

        %% Caller-supplied pci.upstream_* and pci.direct_partner_* keys are stripped when upstream_ports is absent.
        #{devices := [StrippedUpDev]} = silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64,
            raw_devices => [#{
                id => <<"/sys/devices/pci0000:00/0000:01:00.0">>, name => <<"nvidia0">>,
                bus => pci, driver => <<"nvidia">>, state => ready,
                pci => #{slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2b85, current_link_width => 3},
                details => #{
                    <<"pci.upstream_max_link_speed_mts">> => 16000,
                    <<"pci.upstream_max_link_width">> => 16,
                    <<"pci.direct_partner_max_link_speed_mts">> => 32000,
                    <<"pci.direct_partner_max_link_width">> => 16
                }
            }]
        }, nif),
        ?assertNot(maps:is_key(current_link_width, maps:get(pci, StrippedUpDev))),
        ?assertNot(maps:is_key(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, StrippedUpDev))),
        ?assertNot(maps:is_key(<<"pci.upstream_max_link_width">>, maps:get(details, StrippedUpDev))),
        ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, StrippedUpDev))),
        ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_width">>, maps:get(details, StrippedUpDev))),

        %% 3. Tunneled Thunderbolt/USB4 GPU or removable upstream bridge skips upstream walk.
        ok = file:write_file(filename:join(SwGpu, "removable"), <<"removable\n">>),
        {TbPci, _} = silico_gpu_linux_pure:read_pci_info(SwGpu),
        ?assertNot(maps:is_key(upstream_ports, TbPci)),
        ok = file:write_file(filename:join(SwGpu, "removable"), <<"fixed\n">>),
        ok = file:write_file(filename:join(SwHop2, "removable"), <<"removable\n">>),
        {TbBridgePci, _} = silico_gpu_linux_pure:read_pci_info(SwGpu),
        ?assertNot(maps:is_key(upstream_ports, TbBridgePci)),
        ok = file:write_file(filename:join(SwHop2, "removable"), <<"fixed\n">>),

        %% 4. Flat root-bus device (0 bridge hops) omits upstream_ports.
        FlatGpu = filename:join([TmpRoot, "flat", "pci0000:00", "0000:00:03.0"]),
        ok = filelib:ensure_dir(filename:join(FlatGpu, "x")),
        ok = file:write_file(filename:join(FlatGpu, "vendor"), <<"0x10de\n">>),
        {FlatPci, _} = silico_gpu_linux_pure:read_pci_info(FlatGpu),
        ?assertNot(maps:is_key(upstream_ports, FlatPci)),

        %% 5. Non-bridge parent (0x060000) aborts walk and omits upstream_ports.
        BadBr = filename:join([TmpRoot, "nonbr", "pci0000:00", "0000:00:04.0"]),
        BadGpu = filename:join(BadBr, "0000:05:00.0"),
        ok = filelib:ensure_dir(filename:join(BadGpu, "x")),
        ok = file:write_file(filename:join(BadBr, "class"), <<"0x060000\n">>),
        ok = file:write_file(filename:join(BadBr, "max_link_speed"), <<"16.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(BadBr, "max_link_width"), <<"16\n">>),
        {NonBrPci, _} = silico_gpu_linux_pure:read_pci_info(BadGpu),
        ?assertNot(maps:is_key(upstream_ports, NonBrPci)),

        %% 6. 32-bit VMD domain root ("pci10000:e0") stops cleanly at host root.
        VmdBr = filename:join([TmpRoot, "vmd", "pci10000:e0", "10000:e0:01.0"]),
        VmdGpu = filename:join(VmdBr, "10000:e1:00.0"),
        ok = filelib:ensure_dir(filename:join(VmdGpu, "x")),
        ok = file:write_file(filename:join(VmdBr, "class"), <<"0x060400\n">>),
        ok = file:write_file(filename:join(VmdBr, "max_link_speed"), <<"32.0 GT/s PCIe\n">>),
        ok = file:write_file(filename:join(VmdBr, "max_link_width"), <<"16\n">>),
        {VmdPci, _} = silico_gpu_linux_pure:read_pci_info(VmdGpu),
        ?assertEqual([#{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16}],
                     maps:get(upstream_ports, VmdPci)),

        %% 7. Hop limit: 32 hops accepted, 33 hops rejected.
        {Dir32, Dir33} = build_bridge_chain(filename:join(TmpRoot, "chain"), 33),
        {Pci32, _} = silico_gpu_linux_pure:read_pci_info(Dir32),
        ?assertEqual(32, length(maps:get(upstream_ports, Pci32))),
        {Pci33, _} = silico_gpu_linux_pure:read_pci_info(Dir33),
        ?assertNot(maps:is_key(upstream_ports, Pci33)),

        %% 8. Reject an upstream bridge whose immediate hop max link is below the GPU's negotiated link.
        #{devices := [BogusDev]} = silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64,
            raw_devices => [#{
                id => <<"/sys/devices/pci0000:00/0000:00:02.0/0000:06:00.0">>,
                name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>, state => ready,
                pci => #{
                    slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                    current_link_speed_raw => <<"16.0 GT/s PCIe">>, current_link_width => 16,
                    max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16,
                    upstream_ports => [#{max_link_speed_raw => <<"2.5 GT/s PCIe">>, max_link_width => 1}]
                }
            }]
        }, nif),
        ?assertNot(maps:is_key(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, BogusDev))),
        ?assertNot(maps:is_key(<<"pci.upstream_max_link_width">>, maps:get(details, BogusDev))),

        %% Reject an upstream chain containing an unparsable speed or invalid link width, omitting both keys.
        #{devices := [BadHopDev]} = silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64,
            raw_devices => [#{
                id => <<"/sys/devices/pci0000:00/0000:00:02.0/0000:06:00.0">>,
                name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>, state => ready,
                pci => #{
                    slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                    current_link_speed_raw => <<"2.5 GT/s PCIe">>, current_link_width => 16,
                    max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16,
                    upstream_ports => [
                        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
                        #{max_link_speed_raw => <<"Unknown">>, max_link_width => 3},
                        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16}
                    ]
                }
            }]
        }, nif),
        ?assertNot(maps:is_key(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, BadHopDev))),
        ?assertNot(maps:is_key(<<"pci.upstream_max_link_width">>, maps:get(details, BadHopDev)))
    after
        _ = file:del_dir_r(TmpRoot)
    end.

rtx5090_regression_and_pci_formatting_test() ->
    %% 1. Real 610.57.04 /proc/driver/nvidia/gpus/.../power format on discrete GeForce RTX 5090:
    %%    "Tegra iGPU Rail-Gating: Disabled" MUST NOT classify as tegra_igpu.
    Power5090 = <<
        "Runtime D3 status:          Disabled by default\n"
        "Tegra iGPU Rail-Gating:     Disabled\n"
        "Video Memory:               Active\n"
    >>,
    ?assertEqual({<<"Disabled by default">>, false}, silico_gpu_linux_pure:parse_nvidia_power(Power5090)),
    ?assertEqual({<<"Enabled (fine-grained)">>, true},
                 silico_gpu_linux_pure:parse_nvidia_power(<<"Runtime D3 status: Enabled (fine-grained)\nTegra iGPU Rail-Gating: Enabled\n">>)),

    %% Display-only virtio_gpu (features bit 0 and bit 4 = 0) excluded alongside RTX 5090 (0x030000);
    %% virgl-capable virtio_gpu (bit 0 = 1) included as virtual GPU coexisting with discrete RTX 5090.
    TmpVirt = filename:join(tmp_base_dir(), "silico_gpu_virtio_" ++ integer_to_list(erlang:unique_integer([positive]))),
    Virt2d = filename:join(TmpVirt, "virtio0"),
    Virt3d = filename:join(TmpVirt, "virtio1"),
    ok = filelib:ensure_dir(filename:join(Virt2d, "x")),
    ok = filelib:ensure_dir(filename:join(Virt3d, "x")),
    try
        ok = file:write_file(filename:join(Virt2d, "features"), <<"0000000000000000\n">>),
        ok = file:write_file(filename:join(Virt3d, "features"), <<"1000000000000000\n">>),
        ?assertEqual(false, silico_gpu_linux_pure:should_include_drm(Virt2d, "virtio", <<"virtio_gpu">>, <<"virtio_gpu">>, "renderD128")),
        ?assertEqual(true, silico_gpu_linux_pure:should_include_drm(Virt3d, "virtio", <<"virtio_gpu">>, <<"virtio_gpu">>, "renderD128")),
        ?assertEqual(true, silico_gpu_linux_pure:should_include_drm("/sys/devices/pci0000:00/0000:00:02.4/0000:06:00.0", "pci", <<"nvidia">>, <<"nvidia">>, "renderD129"))
    after
        _ = file:del_dir_r(TmpVirt)
    end,

    CoexistSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:01.0/virtio0">>,
                name => <<"renderD128">>, bus => virtual, driver => <<"virtio_gpu">>, state => ready
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:02.4/0000:06:00.0">>,
                name => <<"nvidia0">>, vendor => <<"NVIDIA">>, family => <<"nvidia">>,
                model => <<"NVIDIA GeForce RTX 5090">>, bus => pci, driver => <<"nvidia">>,
                driver_version => <<"610.57.04">>, state => ready,
                pci => #{slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85, pci_class => 16#030000}
            }
        ]
    }, nif),
    #{devices := [CoexistVirt, Coexist5090]} = CoexistSnap,
    ?assertEqual(virtual, maps:get(kind, CoexistVirt)),
    ?assertEqual(<<"virtio-gpu">>, maps:get(family, CoexistVirt)),
    ?assertEqual(discrete, maps:get(kind, Coexist5090)),
    ?assertEqual([compute, graphics], maps:get(roles, Coexist5090)),

    %% 2. RTX 5090 (0x030000, numa_node=-1 omitted) on Gen4 QEMU bridge (16000/32): idle vs loaded.
    Make5090 = fun(CurSpeedRaw, CurWidth, MaxSpeedRaw, MaxWidth, Upstream) ->
        Pci0 = #{
            slot => <<"0000:06:00.0">>,
            vendor_id => 16#10de,
            device_id => 16#2b85,
            subsystem_vendor_id => 16#196e,
            subsystem_device_id => 16#1431,
            revision => 16#a1,
            pci_class => 16#030000,
            current_link_speed_raw => CurSpeedRaw,
            current_link_width => CurWidth,
            max_link_speed_raw => MaxSpeedRaw,
            max_link_width => MaxWidth
        },
        Pci = case Upstream of undefined -> Pci0; U -> Pci0#{upstream_ports => U} end,
        silico_gpu:normalize_raw(#{
            os => linux, arch => x86_64, kernel_release => <<"5.15.0-91-generic">>,
            raw_devices => [#{
                id => <<"/sys/devices/pci0000:00/0000:00:02.4/0000:06:00.0">>,
                name => <<"nvidia0">>,
                vendor => <<"NVIDIA">>,
                family => <<"nvidia">>,
                model => <<"NVIDIA GeForce RTX 5090">>,
                bus => pci,
                driver => <<"nvidia">>,
                driver_version => <<"610.57.04">>,
                state => ready,
                device_path => <<"/dev/nvidia0">>,
                accessible => true,
                numa_node => -1,
                pci => Pci,
                details => #{
                    <<"linux.power_runtime_status">> => <<"active">>,
                    <<"nvidia.open_kernel_module">> => true,
                    <<"nvidia.dma_size">> => <<"52 bits">>
                }
            }]
        }, nif)
    end,

    QemuGen4 = [#{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 32}],
    %% Idle Gen1 on Gen4 bridge -> (max 16.0GT/s, card 32.0GT/s)
    Idle5090Snap = Make5090(<<"2.5 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, QemuGen4),
    #{devices := [Idle5090]} = Idle5090Snap,
    ?assertEqual(discrete, maps:get(kind, Idle5090)),
    ?assertEqual(dedicated, maps:get(memory_model, Idle5090)),
    ?assertEqual([compute, graphics], maps:get(roles, Idle5090)),
    ?assertNot(maps:is_key(numa_node, Idle5090)),
    ?assertEqual(16000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, Idle5090))),
    ?assertEqual(32, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, Idle5090))),
    ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, Idle5090))),
    ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_width">>, maps:get(details, Idle5090))),
    {ok, Idle5090Txt} = silico_gpu:format_devices(Idle5090Snap),
    ?assertNotEqual(nomatch, binary:match(Idle5090Txt, <<"pci=10de:2b85@2.5GT/s x16 (max 16.0GT/s, card 32.0GT/s)">>)),

    %% Loaded Gen4 on Gen4 bridge -> (card 32.0GT/s)
    Loaded5090Snap = Make5090(<<"16.0 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, QemuGen4),
    {ok, Loaded5090Txt} = silico_gpu:format_devices(Loaded5090Snap),
    ?assertNotEqual(nomatch, binary:match(Loaded5090Txt, <<"pci=10de:2b85@16.0GT/s x16 (card 32.0GT/s)">>)),

    %% Full Gen5 x16 on Gen5 x16 bridge -> zero clutter (no parenthetical)
    FullGen5Snap = Make5090(<<"32.0 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16,
                            [#{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16}]),
    {ok, FullGen5Txt} = silico_gpu:format_devices(FullGen5Snap),
    ?assertNotEqual(nomatch, binary:match(FullGen5Txt, <<"pci=10de:2b85@32.0GT/s x16  state=ready">>)),

    %% Idle Gen1 x16 on Gen5 x16 slot -> (max 32.0GT/s)
    IdleGen5Snap = Make5090(<<"2.5 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16,
                            [#{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16}]),
    {ok, IdleGen5Txt} = silico_gpu:format_devices(IdleGen5Snap),
    ?assertNotEqual(nomatch, binary:match(IdleGen5Txt, <<"pci=10de:2b85@2.5GT/s x16 (max 32.0GT/s)">>)),

    %% Idle Gen1 x1 on Gen4 x16 slot -> (max 16.0GT/s x16)
    IdleX1Snap = Make5090(<<"2.5 GT/s PCIe">>, 1, <<"16.0 GT/s PCIe">>, 16, undefined),
    {ok, IdleX1Txt} = silico_gpu:format_devices(IdleX1Snap),
    ?assertNotEqual(nomatch, binary:match(IdleX1Txt, <<"pci=10de:2b85@2.5GT/s x1 (max 16.0GT/s x16)">>)),

    %% Loaded x16 card in electrically-x4 slot -> (card x16)
    SlotX4 = [#{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 4}],
    LoadedX4Snap = Make5090(<<"16.0 GT/s PCIe">>, 4, <<"16.0 GT/s PCIe">>, 16, SlotX4),
    {ok, LoadedX4Txt} = silico_gpu:format_devices(LoadedX4Snap),
    ?assertNotEqual(nomatch, binary:match(LoadedX4Txt, <<"pci=10de:2b85@16.0GT/s x4 (card x16)">>)),

    %% Idle x16 card in electrically-x4 slot -> (max 16.0GT/s, card x16) (never hides x4 slot!)
    IdleX4Snap = Make5090(<<"2.5 GT/s PCIe">>, 4, <<"16.0 GT/s PCIe">>, 16, SlotX4),
    {ok, IdleX4Txt} = silico_gpu:format_devices(IdleX4Snap),
    ?assertNotEqual(nomatch, binary:match(IdleX4Txt, <<"pci=10de:2b85@2.5GT/s x4 (max 16.0GT/s, card x16)">>)),

    %% Idle Gen5 x16 card in Gen4 x8 slot -> (max 16.0GT/s, card 32.0GT/s x16)
    SlotGen4X8 = [#{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 8}],
    IdleGen4X8Snap = Make5090(<<"2.5 GT/s PCIe">>, 8, <<"32.0 GT/s PCIe">>, 16, SlotGen4X8),
    {ok, IdleGen4X8Txt} = silico_gpu:format_devices(IdleGen4X8Snap),
    ?assertNotEqual(nomatch, binary:match(IdleGen4X8Txt, <<"pci=10de:2b85@2.5GT/s x8 (max 16.0GT/s, card 32.0GT/s x16)">>)),

    %% Asymmetric 3-hop switch (x16 downstream to GPU, x8 uplink to host): emits (path x8).
    AsymSwitchX8 = [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8}
    ],
    AsymLoadedSnap = Make5090(<<"32.0 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, AsymSwitchX8),
    {ok, AsymLoadedTxt} = silico_gpu:format_devices(AsymLoadedSnap),
    ?assertNotEqual(nomatch, binary:match(AsymLoadedTxt, <<"pci=10de:2b85@32.0GT/s x16 (path x8)">>)),

    %% Asymmetric speed 3-hop switch (Gen5 x16 down, Gen4 x16 up): emits (path 16.0GT/s).
    AsymSwitchGen4 = [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16}
    ],
    AsymGen4Snap = Make5090(<<"32.0 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, AsymSwitchGen4),
    {ok, AsymGen4Txt} = silico_gpu:format_devices(AsymGen4Snap),
    ?assertNotEqual(nomatch, binary:match(AsymGen4Txt, <<"pci=10de:2b85@32.0GT/s x16 (path 16.0GT/s)">>)),

    %% Idle Gen1 x16 on asymmetric Gen4 x8 uplink switch -> (max 32.0GT/s, path 16.0GT/s x8).
    AsymSwitchGen4X8 = [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 8}
    ],
    AsymIdleSnap = Make5090(<<"2.5 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, AsymSwitchGen4X8),
    {ok, AsymIdleTxt} = silico_gpu:format_devices(AsymIdleSnap),
    ?assertNotEqual(nomatch, binary:match(AsymIdleTxt, <<"pci=10de:2b85@2.5GT/s x16 (max 32.0GT/s, path 16.0GT/s x8)">>)),

    %% Crossing-switch 3-hop topologies: never synthesize false max from a higher-hop bottleneck,
    %% and print both speed and width on path whenever the other dimension differs from cur/max.
    Cross1 = Make5090(<<"32.0 GT/s PCIe">>, 4, <<"32.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 4},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 8}
    ]),
    {ok, Cross1Txt} = silico_gpu:format_devices(Cross1),
    ?assertNotEqual(nomatch, binary:match(Cross1Txt, <<"pci=10de:2b85@32.0GT/s x4 (path 8.0GT/s x8, card x16)">>)),

    %% Idle variant of Cross1 (cur 2.5 x4, card 32 x16, hops [32x4, 8x8, 8x8]):
    %% direct-link ceiling is 32 x4 (NOT x8!), path is 8.0 x8, card is x16.
    Cross1Idle = Make5090(<<"2.5 GT/s PCIe">>, 4, <<"32.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 4},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 8}
    ]),
    #{devices := [Cross1IdleDev]} = Cross1Idle,
    ?assertEqual(8000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, Cross1IdleDev))),
    ?assertEqual(8, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, Cross1IdleDev))),
    ?assertEqual(32000, maps:get(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, Cross1IdleDev))),
    ?assertEqual(4, maps:get(<<"pci.direct_partner_max_link_width">>, maps:get(details, Cross1IdleDev))),
    {ok, Cross1IdleTxt} = silico_gpu:format_devices(Cross1Idle),
    ?assertNotEqual(nomatch, binary:match(Cross1IdleTxt, <<"pci=10de:2b85@2.5GT/s x4 (max 32.0GT/s, path 8.0GT/s x8, card x16)">>)),

    %% Higher-hop limiting link >= cur in both dims must NEVER bleed into max:
    %% 1) cur 8x4, card 8x16, hops [32x4, 32x16, 8x8] -> uplink 8x8 exceeds direct ceiling 8x4 -> (card x16).
    NonPath1 = Make5090(<<"8.0 GT/s PCIe">>, 4, <<"8.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 4},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 8}
    ]),
    {ok, NonPath1Txt} = silico_gpu:format_devices(NonPath1),
    ?assertNotEqual(nomatch, binary:match(NonPath1Txt, <<"pci=10de:2b85@8.0GT/s x4 (card x16)">>)),

    %% 2) cur 2.5x8, card 16x16, hops [32x8, 32x16, 8x16] -> direct ceiling 16x8 matches uplink 8x16 BW -> (max 16.0GT/s, card x16).
    NonPath2 = Make5090(<<"2.5 GT/s PCIe">>, 8, <<"16.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 16}
    ]),
    {ok, NonPath2Txt} = silico_gpu:format_devices(NonPath2),
    ?assertNotEqual(nomatch, binary:match(NonPath2Txt, <<"pci=10de:2b85@2.5GT/s x8 (max 16.0GT/s, card x16)">>)),

    %% 3) cur 2.5x4, card 16x16, hops [2.5x16, 8x4, 8x4] -> direct ceiling 2.5x16 > uplink 8x4 BW -> (max x16, path 8.0GT/s x4, card 16.0GT/s).
    NonPath3 = Make5090(<<"2.5 GT/s PCIe">>, 4, <<"16.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"2.5 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 4},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 4}
    ]),
    {ok, NonPath3Txt} = silico_gpu:format_devices(NonPath3),
    ?assertNotEqual(nomatch, binary:match(NonPath3Txt, <<"pci=10de:2b85@2.5GT/s x4 (max x16, path 8.0GT/s x4, card 16.0GT/s)">>)),

    Cross2 = Make5090(<<"8.0 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 4},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 4}
    ]),
    {ok, Cross2Txt} = silico_gpu:format_devices(Cross2),
    ?assertNotEqual(nomatch, binary:match(Cross2Txt, <<"pci=10de:2b85@8.0GT/s x16 (path 16.0GT/s x4, card 32.0GT/s)">>)),

    Cross3 = Make5090(<<"32.0 GT/s PCIe">>, 8, <<"32.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"8.0 GT/s PCIe">>, max_link_width => 16}
    ]),
    {ok, Cross3Txt} = silico_gpu:format_devices(Cross3),
    ?assertNotEqual(nomatch, binary:match(Cross3Txt, <<"pci=10de:2b85@32.0GT/s x8 (path 8.0GT/s x16, card x16)">>)),

    Cross4 = Make5090(<<"16.0 GT/s PCIe">>, 16, <<"16.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 4},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 4}
    ]),
    {ok, Cross4Txt} = silico_gpu:format_devices(Cross4),
    ?assertNotEqual(nomatch, binary:match(Cross4Txt, <<"pci=10de:2b85@16.0GT/s x16 (path 32.0GT/s x4)">>)),

    Cross5 = Make5090(<<"32.0 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"64.0 GT/s PCIe">>, max_link_width => 4},
        #{max_link_speed_raw => <<"64.0 GT/s PCIe">>, max_link_width => 4}
    ]),
    {ok, Cross5Txt} = silico_gpu:format_devices(Cross5),
    ?assertNotEqual(nomatch, binary:match(Cross5Txt, <<"pci=10de:2b85@32.0GT/s x16 (path 64.0GT/s x4)">>)),

    %% 5-hop cascaded switch topology (DS1 32x16, US1/DS2 32x16+16x16=16x16, US2/Root 32x8+16x16=16x8).
    FiveHopSnap = Make5090(<<"2.5 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16}
    ]),
    #{devices := [FiveHopDev]} = FiveHopSnap,
    ?assertEqual(16000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, FiveHopDev))),
    ?assertEqual(8, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, FiveHopDev))),
    ?assertEqual(32000, maps:get(<<"pci.direct_partner_max_link_speed_mts">>, maps:get(details, FiveHopDev))),
    ?assertEqual(16, maps:get(<<"pci.direct_partner_max_link_width">>, maps:get(details, FiveHopDev))),
    {ok, FiveHopTxt} = silico_gpu:format_devices(FiveHopSnap),
    ?assertNotEqual(nomatch, binary:match(FiveHopTxt, <<"pci=10de:2b85@2.5GT/s x16 (max 32.0GT/s, path 16.0GT/s x8)">>)),

    %% Physical-link pairing across 3-hop switch topologies:
    %% 1) Overestimation prevention: DS 32x16, US 32x8, Root 16x16 -> uplink pairs to 16x8 (NOT 32x8).
    PairOverSnap = Make5090(<<"32.0 GT/s PCIe">>, 16, <<"32.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16}
    ]),
    #{devices := [PairOverDev]} = PairOverSnap,
    ?assertEqual(16000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, PairOverDev))),
    ?assertEqual(8, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, PairOverDev))),
    {ok, PairOverTxt} = silico_gpu:format_devices(PairOverSnap),
    ?assertNotEqual(nomatch, binary:match(PairOverTxt, <<"pci=10de:2b85@32.0GT/s x16 (path 16.0GT/s x8)">>)),

    %% 2) Overestimation prevention (same-speed DS/US + faster narrower root):
    %%    DS 16x16, US 16x16, Root 32x8 -> uplink pairs to 16x8 (NOT 16x16).
    PairUplinkSnap = Make5090(<<"16.0 GT/s PCIe">>, 16, <<"16.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"16.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8}
    ]),
    #{devices := [PairUplinkDev]} = PairUplinkSnap,
    ?assertEqual(16000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, PairUplinkDev))),
    ?assertEqual(8, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, PairUplinkDev))),
    {ok, PairUplinkTxt} = silico_gpu:format_devices(PairUplinkSnap),
    ?assertNotEqual(nomatch, binary:match(PairUplinkTxt, <<"pci=10de:2b85@16.0GT/s x16 (path x8)">>)),

    %% 3) Underestimation prevention: GPU 8x16, DS 32x16, US 32x8, Root 32x8 ->
    %%    upstream link is 32x8 (NOT 8x8) and prints full (path 32.0GT/s x8).
    PairUnderSnap = Make5090(<<"8.0 GT/s PCIe">>, 16, <<"8.0 GT/s PCIe">>, 16, [
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
        #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8}
    ]),
    #{devices := [PairUnderDev]} = PairUnderSnap,
    ?assertEqual(32000, maps:get(<<"pci.upstream_max_link_speed_mts">>, maps:get(details, PairUnderDev))),
    ?assertEqual(8, maps:get(<<"pci.upstream_max_link_width">>, maps:get(details, PairUnderDev))),
    {ok, PairUnderTxt} = silico_gpu:format_devices(PairUnderSnap),
    ?assertNotEqual(nomatch, binary:match(PairUnderTxt, <<"pci=10de:2b85@8.0GT/s x16 (path 32.0GT/s x8)">>)),

    %% Card max below current without upstream must NOT emit a false (path ...) clause.
    CardBelowCurSnap = Make5090(<<"16.0 GT/s PCIe">>, 16, <<"8.0 GT/s PCIe">>, 16, undefined),
    {ok, CardBelowCurTxt} = silico_gpu:format_devices(CardBelowCurSnap),
    ?assertNotEqual(nomatch, binary:match(CardBelowCurTxt, <<"pci=10de:2b85@16.0GT/s x16  state=ready">>)),

    %% Missing card max with narrower upstream still emits (path ...) cleanly.
    MissingCardMaxSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"/sys/devices/pci0000:00/0000:00:01.0/0000:01:00.0/0000:02:00.0">>,
            name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>, state => ready,
            pci => #{
                slot => <<"0000:02:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                current_link_speed_raw => <<"32.0 GT/s PCIe">>, current_link_width => 16,
                upstream_ports => [
                    #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16},
                    #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8},
                    #{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 8}
                ]
            }
        }]
    }, nif),
    {ok, MissingCardMaxTxt} = silico_gpu:format_devices(MissingCardMaxSnap),
    ?assertNotEqual(nomatch, binary:match(MissingCardMaxTxt, <<"pci=10de:2b85@32.0GT/s x16 (path x8)">>)),

    %% Missing card max with faster direct partner must NOT fabricate a (max ...) claim.
    MissingCardMaxIdleSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"/sys/devices/pci0000:00/0000:00:01.0/0000:02:00.0">>,
            name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>, state => ready,
            pci => #{
                slot => <<"0000:02:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                current_link_speed_raw => <<"8.0 GT/s PCIe">>, current_link_width => 16,
                upstream_ports => [#{max_link_speed_raw => <<"32.0 GT/s PCIe">>, max_link_width => 16}]
            }
        }]
    }, nif),
    {ok, MissingCardMaxIdleTxt} = silico_gpu:format_devices(MissingCardMaxIdleSnap),
    ?assertNotEqual(nomatch, binary:match(MissingCardMaxIdleTxt, <<"pci=10de:2b85@8.0GT/s x16  state=ready">>)),

    %% Exhaustive invariant checks across all 5,005 valid 1-hop and 5,040 valid 3-hop combinations
    %% (plus Gen6 242/256 encoding combinations): zero impossible max/path/card claims.
    verify_exhaustive_1hop_pci_formatting(),
    verify_exhaustive_3hop_pci_formatting([2500, 8000, 16000, 32000], [4, 8, 16]),
    verify_exhaustive_3hop_pci_formatting([2500, 8000, 32000, 64000], [4, 8, 16]).

nvml_enrichment_merge_and_policy_test() ->
    NeverCalled = fun(_Slots) -> error(should_not_dlopen) end,

    %% 1. Non-Linux host: zero NVML queries, zero warnings, complete untouched.
    MacSnap = silico_gpu:normalize_raw(#{
        os => macos, arch => aarch64,
        raw_devices => [#{id => <<"IOService:/sgx">>, name => <<"sgx">>, vendor => <<"Apple">>, family => <<"agx">>, bus => soc, state => ready}]
    }, nif),
    ?assertEqual(MacSnap, silico_gpu_nvml:enrich(MacSnap, true, NeverCalled)),

    %% 2. Linux host with 0 eligible NVIDIA candidates (amdgpu, nouveau, vfio, unbound, offline): zero queries, zero warnings.
    NoCandSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{id => <<"/sys/devices/pci0000:00/0000:01:00.0">>, name => <<"renderD128">>, bus => pci, driver => <<"amdgpu">>, state => ready,
              pci => #{slot => <<"0000:01:00.0">>, vendor_id => 16#1002, device_id => 16#744c}},
            #{id => <<"/sys/devices/pci0000:00/0000:02:00.0">>, name => <<"renderD129">>, bus => pci, driver => <<"nouveau">>, state => ready,
              pci => #{slot => <<"0000:02:00.0">>, vendor_id => 16#10de, device_id => 16#2b85}},
            #{id => <<"/sys/devices/pci0000:00/0000:03:00.0">>, name => <<"0000:03:00.0">>, bus => pci, driver => <<"vfio-pci">>, state => passthrough,
              pci => #{slot => <<"0000:03:00.0">>, vendor_id => 16#10de, device_id => 16#2b85}},
            #{id => <<"/sys/devices/pci0000:00/0000:04:00.0">>, name => <<"nvidia1">>, bus => pci, driver => <<"nvidia">>, state => offline,
              pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#10de, device_id => 16#2b85}},
            #{id => <<"/sys/devices/pci0000:00/0000:05:00.0">>, name => <<"0000:05:00.0">>, bus => pci, state => unbound,
              pci => #{slot => <<"0000:05:00.0">>, vendor_id => 16#10de, device_id => 16#2b85}}
        ]
    }, nif),
    ?assertEqual(NoCandSnap, silico_gpu_nvml:enrich(NoCandSnap, true, NeverCalled)),

    %% 3. Helper formatting checks.
    ?assertEqual(<<"13.3">>, silico_gpu_nvml:format_cuda_driver_version(13030)),
    ?assertEqual(<<"12.0">>, silico_gpu_nvml:format_cuda_driver_version(12000)),
    ?assertEqual(undefined, silico_gpu_nvml:format_cuda_driver_version(0)),
    ?assertEqual(<<"blackwell">>, silico_gpu_nvml:architecture_name(10)),
    ?assertEqual(<<"rubin">>, silico_gpu_nvml:architecture_name(13)),
    ?assertEqual(<<"hopper">>, silico_gpu_nvml:architecture_name(9)),
    ?assertEqual(<<"kepler">>, silico_gpu_nvml:architecture_name(2)),
    ?assertEqual(undefined, silico_gpu_nvml:architecture_name(99)),

    %% 4. Eligible RTX 5090 + NIF unavailable -> nvml_unavailable:nif_not_loaded, complete=false.
    Base5090Snap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"/sys/devices/pci0000:00/0000:00:02.4/0000:06:00.0">>,
            name => <<"nvidia0">>, vendor => <<"NVIDIA">>, family => <<"nvidia">>,
            model => <<"NVIDIA GeForce RTX 5090">>, bus => pci, driver => <<"nvidia">>,
            driver_version => <<"610.57.04">>, state => ready,
            device_path => <<"/dev/nvidia0">>, accessible => true,
            pci => #{slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85, pci_class => 16#030000},
            details => #{<<"linux.power_runtime_status">> => <<"active">>}
        }]
    }, pure_erlang),
    NoNifSnap = silico_gpu_nvml:enrich(Base5090Snap, false, NeverCalled),
    ?assertEqual(false, maps:get(complete, maps:get(probe, NoNifSnap))),
    ?assertEqual([<<"nvml_unavailable:nif_not_loaded">>], maps:get(warnings, maps:get(probe, NoNifSnap))),

    %% 5. Active + accessible RTX 5090 enrichment unlocks vram_bytes & gpu.dedicated_vram_bytes,
    %%    keeps compute_units undefined while storing nvml.gpu_cores.
    Fake5090Query = fun([<<"0000:06:00.0">>]) ->
        {ok, #{
            cuda_driver_version => 13030,
            warnings => [],
            devices => #{
                <<"0000:06:00.0">> => #{
                    vram_total_bytes => 34190917632,
                    cc_major => 12,
                    cc_minor => 0,
                    arch_enum => 10,
                    gpu_cores => 21760,
                    max_clock_sm_mhz => 3150,
                    max_clock_mem_mhz => 14001,
                    pcie_device_max_gen => 5,
                    pcie_system_max_gen => 4,
                    pcie_system_max_width => 16,
                    power_limit_default_mw => 600000,
                    power_limit_enforced_mw => 400000,
                    ecc_mode => 0
                }
            }
        }}
    end,
    Enriched5090Snap = silico_gpu_nvml:enrich(Base5090Snap, true, Fake5090Query),
    ?assertEqual(true, maps:get(complete, maps:get(probe, Enriched5090Snap))),
    ?assertEqual([], maps:get(warnings, maps:get(probe, Enriched5090Snap))),
    #{devices := [Dev5090]} = Enriched5090Snap,
    ?assertEqual(<<"sm_120">>, maps:get(architecture, Dev5090)),
    ?assertEqual(34190917632, maps:get(vram_bytes, Dev5090)),
    ?assertEqual(3150000, maps:get(max_freq_khz, Dev5090)),
    ?assertNot(maps:is_key(compute_units, Dev5090)),
    Det5090 = maps:get(details, Dev5090),
    ?assertEqual(<<"blackwell">>, maps:get(<<"nvml.architecture">>, Det5090)),
    ?assertEqual(10, maps:get(<<"nvml.architecture_enum">>, Det5090)),
    ?assertEqual(<<"12.0">>, maps:get(<<"nvml.compute_capability">>, Det5090)),
    ?assertEqual(<<"13.3">>, maps:get(<<"nvml.cuda_driver_version">>, Det5090)),
    ?assertEqual(21760, maps:get(<<"nvml.gpu_cores">>, Det5090)),
    ?assertEqual(14001, maps:get(<<"nvml.max_clock_mem_mhz">>, Det5090)),
    ?assertEqual(5, maps:get(<<"nvml.pcie_device_max_gen">>, Det5090)),
    ?assertEqual(4, maps:get(<<"nvml.pcie_system_max_gen">>, Det5090)),
    ?assertEqual(16, maps:get(<<"nvml.pcie_system_max_width">>, Det5090)),
    ?assertEqual(600000, maps:get(<<"nvml.power_limit_default_mw">>, Det5090)),
    ?assertEqual(400000, maps:get(<<"nvml.power_limit_enforced_mw">>, Det5090)),
    ?assertEqual(<<"disabled">>, maps:get(<<"nvml.ecc_mode">>, Det5090)),
    ?assertNot(maps:is_key(<<"nvml.mig_mode">>, Det5090)),
    ?assertNot(maps:is_key(<<"nvml.nvlink_max_links">>, Det5090)),
    {ok, Caps5090} = silico_gpu:capabilities(Enriched5090Snap),
    ?assertEqual(34190917632, maps:get(<<"gpu.dedicated_vram_bytes">>, Caps5090)),

    %% 6. Multi-GPU: suspended + inaccessible skipped without querying; active H100 SXM NVLink +
    %%    unknown arch_enum 99 + unified NVIDIA PCI iGPU (vram_bytes not set) + fill-undefined-only.
    MultiSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{id => <<"/sys/devices/pci0000:00/0000:01:00.0">>, name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>,
              state => ready, device_path => <<"/dev/nvidia0">>, accessible => true,
              pci => #{slot => <<"0000:01:00.0">>, vendor_id => 16#10de, device_id => 16#2330, pci_class => 16#030200},
              details => #{<<"linux.power_runtime_status">> => <<"active">>}},
            #{id => <<"/sys/devices/pci0000:00/0000:02:00.0">>, name => <<"nvidia1">>, bus => pci, driver => <<"nvidia">>,
              state => ready, device_path => <<"/dev/nvidia1">>, accessible => true,
              pci => #{slot => <<"0000:02:00.0">>, vendor_id => 16#10de, device_id => 16#2330, pci_class => 16#030200},
              details => #{<<"linux.power_runtime_status">> => <<"suspended">>}},
            #{id => <<"/sys/devices/pci0000:00/0000:03:00.0">>, name => <<"nvidia2">>, bus => pci, driver => <<"nvidia">>,
              state => ready, device_path => <<"/dev/nvidia2">>, accessible => false,
              pci => #{slot => <<"0000:03:00.0">>, vendor_id => 16#10de, device_id => 16#2330, pci_class => 16#030200},
              details => #{<<"linux.power_runtime_status">> => <<"active">>}},
            #{id => <<"/sys/devices/pci0000:00/0000:04:00.0">>, name => <<"nvidia3">>, bus => pci, driver => <<"nvidia">>,
              state => ready, device_path => <<"/dev/nvidia3">>, accessible => true,
              architecture => <<"sm_existing">>, max_freq_khz => 2000000,
              pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#10de, device_id => 16#2b00, pci_class => 16#030000},
              details => #{<<"nvidia.has_devfreq">> => true}}
        ]
    }, nif),
    MultiQuery = fun(Slots) ->
        ?assertEqual([<<"0000:01:00.0">>, <<"0000:04:00.0">>], Slots),
        {ok, #{
            cuda_driver_version => 12080,
            warnings => [<<"nvml_partial:0000:04:00.0">>],
            devices => #{
                <<"0000:01:00.0">> => #{
                    vram_total_bytes => 85899345920,
                    cc_major => 9, cc_minor => 0, arch_enum => 9,
                    gpu_cores => 16896, max_clock_sm_mhz => 1980, max_clock_mem_mhz => 2619,
                    mig_mode => 1, ecc_mode => 1,
                    nvlink_max_links => 18, nvlink_active_links => 18
                },
                <<"0000:04:00.0">> => #{
                    vram_total_bytes => 17179869184,
                    cc_major => 11, cc_minor => 0, arch_enum => 99,
                    max_clock_sm_mhz => 2500
                }
            }
        }}
    end,
    MultiEnriched = silico_gpu_nvml:enrich(MultiSnap, true, MultiQuery),
    ?assertEqual(false, maps:get(complete, maps:get(probe, MultiEnriched))),
    ?assertEqual([
        <<"nvml_partial:0000:04:00.0">>,
        <<"nvml_skipped:0000:02:00.0:suspended">>,
        <<"nvml_skipped:0000:03:00.0:inaccessible">>
    ], maps:get(warnings, maps:get(probe, MultiEnriched))),
    #{devices := [H100, SuspNv, InaccNv, UnifiedNv]} = MultiEnriched,
    ?assertEqual(<<"sm_90">>, maps:get(architecture, H100)),
    ?assertEqual(85899345920, maps:get(vram_bytes, H100)),
    ?assertEqual(1980000, maps:get(max_freq_khz, H100)),
    ?assertNot(maps:is_key(compute_units, H100)),
    H100Det = maps:get(details, H100),
    ?assertEqual(<<"hopper">>, maps:get(<<"nvml.architecture">>, H100Det)),
    ?assertEqual(<<"enabled">>, maps:get(<<"nvml.mig_mode">>, H100Det)),
    ?assertEqual(<<"enabled">>, maps:get(<<"nvml.ecc_mode">>, H100Det)),
    ?assertEqual(18, maps:get(<<"nvml.nvlink_max_links">>, H100Det)),
    ?assertEqual(18, maps:get(<<"nvml.nvlink_active_links">>, H100Det)),
    ?assertNot(maps:is_key(vram_bytes, SuspNv)),
    ?assertNot(maps:is_key(vram_bytes, InaccNv)),
    %% Unified NVIDIA iGPU: vram_bytes NOT set; existing architecture & max_freq_khz preserved; arch_enum 99 omits nvml.architecture.
    ?assertEqual(unified, maps:get(memory_model, UnifiedNv)),
    ?assertNot(maps:is_key(vram_bytes, UnifiedNv)),
    ?assertEqual(<<"sm_existing">>, maps:get(architecture, UnifiedNv)),
    ?assertEqual(2000000, maps:get(max_freq_khz, UnifiedNv)),
    UniDet = maps:get(details, UnifiedNv),
    ?assertEqual(99, maps:get(<<"nvml.architecture_enum">>, UniDet)),
    ?assertNot(maps:is_key(<<"nvml.architecture">>, UniDet)),

    %% 7. All-skipped candidates must NOT invoke QueryFn at all.
    OnlySkippedSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"/sys/devices/pci0000:00/0000:02:00.0">>, name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>,
            state => ready, device_path => <<"/dev/nvidia0">>, accessible => true,
            pci => #{slot => <<"0000:02:00.0">>, vendor_id => 16#10de, device_id => 16#2b85},
            details => #{<<"linux.power_runtime_status">> => <<"suspended">>}
        }]
    }, nif),
    SkippedRes = silico_gpu_nvml:enrich(OnlySkippedSnap, true, NeverCalled),
    ?assertEqual(false, maps:get(complete, maps:get(probe, SkippedRes))),
    ?assertEqual([<<"nvml_skipped:0000:02:00.0:suspended">>], maps:get(warnings, maps:get(probe, SkippedRes))),

    %% 8. Runtime PM merge safety: non-"active" status from a lower-priority source wins over "active".
    MergedSuspSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{id => <<"/sys/devices/pci0000:00/0000:06:00.0">>, name => <<"nvidia0">>,
              bus => pci, driver => <<"nvidia">>, phase => 1, priority => 10, state => ready,
              device_path => <<"/dev/nvidia0">>, accessible => true,
              pci => #{slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85},
              details => #{<<"linux.power_runtime_status">> => <<"active">>}},
            #{id => <<"/sys/devices/pci0000:00/0000:06:00.0">>, name => <<"renderD128">>,
              bus => pci, driver => <<"nvidia">>, phase => 1, priority => 20, state => ready,
              pci => #{slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85},
              details => #{<<"linux.power_runtime_status">> => <<"suspended">>}}
        ]
    }, nif),
    #{devices := [MergedSuspDev]} = MergedSuspSnap,
    ?assertEqual(<<"suspended">>, maps:get(<<"linux.power_runtime_status">>, maps:get(details, MergedSuspDev))),
    MergedSuspEnriched = silico_gpu_nvml:enrich(MergedSuspSnap, true, NeverCalled),
    ?assertEqual([<<"nvml_skipped:0000:06:00.0:suspended">>], maps:get(warnings, maps:get(probe, MergedSuspEnriched))),

    %% 9. Strict BDF grammar rejects malformed and out-of-range (> 0x1f) slot names before querying NVML.
    BadSlotSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{id => <<"/sys/devices/bad1">>, name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>,
              state => ready, device_path => <<"/dev/nvidia0">>, accessible => true,
              pci => #{slot => <<"deadbeef">>, vendor_id => 16#10de, device_id => 16#2b85}},
            #{id => <<"/sys/devices/bad2">>, name => <<"nvidia1">>, bus => pci, driver => <<"nvidia">>,
              state => ready, device_path => <<"/dev/nvidia1">>, accessible => true,
              pci => #{slot => <<"0000:06:00.8">>, vendor_id => 16#10de, device_id => 16#2b85}},
            #{id => <<"/sys/devices/bad3">>, name => <<"nvidia2">>, bus => pci, driver => <<"nvidia">>,
              state => ready, device_path => <<"/dev/nvidia2">>, accessible => true,
              pci => #{slot => <<"0000:06:20.0">>, vendor_id => 16#10de, device_id => 16#2b85}}
        ]
    }, nif),
    ?assertEqual(BadSlotSnap, silico_gpu_nvml:enrich(BadSlotSnap, true, NeverCalled)),

    %% 9b. Unresolved PCI sysfs procfs fallback ("unreadable" status) must never admit NVML.
    UnresolvedSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"nvidia:0000:06:00.0">>, name => <<"nvidia0">>, bus => pci, driver => <<"nvidia">>,
            state => ready, device_path => <<"/dev/nvidia0">>, accessible => true,
            pci => #{slot => <<"0000:06:00.0">>},
            details => #{
                <<"linux.subsystem">> => <<"proc_nvidia">>,
                <<"linux.power_runtime_status">> => <<"unreadable">>
            }
        }]
    }, nif),
    UnresolvedEnriched = silico_gpu_nvml:enrich(UnresolvedSnap, true, NeverCalled),
    ?assertEqual(false, maps:get(complete, maps:get(probe, UnresolvedEnriched))),
    ?assertEqual(
        [<<"nvml_skipped:0000:06:00.0:suspended">>],
        maps:get(warnings, maps:get(probe, UnresolvedEnriched))
    ),

    %% 9c. Merged DRM + procfs where /dev/nvidia0 is missing: /dev/dri/renderD* accessibility
    %%     must NEVER satisfy NVML admission.
    DrmOnlyNvidiaSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{id => <<"/sys/devices/pci0000:00/0000:06:00.0">>, name => <<"nvidia0">>,
              bus => pci, driver => <<"nvidia">>, phase => 1, priority => 10, state => ready,
              pci => #{slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85},
              details => #{<<"linux.subsystem">> => <<"proc_nvidia">>, <<"linux.power_runtime_status">> => <<"active">>}},
            #{id => <<"/sys/devices/pci0000:00/0000:06:00.0">>, name => <<"renderD128">>,
              bus => pci, driver => <<"nvidia">>, phase => 1, priority => 20, state => ready,
              device_path => <<"/dev/dri/renderD128">>, accessible => true,
              pci => #{slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85},
              details => #{<<"linux.subsystem">> => <<"drm">>, <<"linux.power_runtime_status">> => <<"active">>}}
        ]
    }, nif),
    #{devices := [DrmOnlyDev]} = DrmOnlyNvidiaSnap,
    ?assertEqual(<<"/dev/dri/renderD128">>, maps:get(device_path, DrmOnlyDev)),
    ?assertEqual(true, maps:get(accessible, DrmOnlyDev)),
    DrmOnlyEnriched = silico_gpu_nvml:enrich(DrmOnlyNvidiaSnap, true, NeverCalled),
    ?assertEqual(false, maps:get(complete, maps:get(probe, DrmOnlyEnriched))),
    ?assertEqual(
        [<<"nvml_skipped:0000:06:00.0:inaccessible">>],
        maps:get(warnings, maps:get(probe, DrmOnlyEnriched))
    ),

    %% 10. > 64 eligible slots chunk into <= 64 batches and merge deterministically.
    Devs70 = [
        begin
            Slot = iolist_to_binary(io_lib:format("0000:~2.16.0b:00.0", [Bus])),
            #{
                id => <<"/sys/devices/pci0000:00/", Slot/binary>>,
                name => iolist_to_binary(io_lib:format("nvidia~B", [Bus])),
                bus => pci, driver => <<"nvidia">>, state => ready,
                device_path => <<"/dev/nvidia0">>, accessible => true,
                pci => #{slot => Slot, vendor_id => 16#10de, device_id => 16#2330, pci_class => 16#030200},
                details => #{<<"linux.power_runtime_status">> => <<"active">>}
            }
        end
        || Bus <- lists:seq(1, 70)
    ],
    Snap70 = silico_gpu:normalize_raw(#{os => linux, arch => x86_64, raw_devices => Devs70}, nif),
    BatchSizesRef = make_ref(),
    put(BatchSizesRef, []),
    ChunkQuery = fun(Slots) ->
        ?assert(length(Slots) =< 64),
        put(BatchSizesRef, get(BatchSizesRef) ++ [length(Slots)]),
        {ok, #{
            cuda_driver_version => 13030,
            warnings => [],
            devices => maps:from_list([{S, #{vram_total_bytes => 85899345920, arch_enum => 13}} || S <- Slots])
        }}
    end,
    Enriched70 = silico_gpu_nvml:enrich(Snap70, true, ChunkQuery),
    ?assertEqual([64, 6], erase(BatchSizesRef)),
    ?assertEqual(true, maps:get(complete, maps:get(probe, Enriched70))),
    ?assertEqual([], maps:get(warnings, maps:get(probe, Enriched70))),
    ?assert(lists:all(
        fun(D) ->
            maps:get(vram_bytes, D) =:= 85899345920 andalso
                maps:get(<<"nvml.architecture">>, maps:get(details, D)) =:= <<"rubin">>
        end,
        maps:get(devices, Enriched70)
    )),

    %% 10b. Mid-chunk busy across 130 slots (3 chunks: 64, 64, 2): chunk 1 succeeds, chunk 2 returns
    %%      nvml_unavailable:busy -> chunk 3 is skipped (only 2 calls), first 64 retain enrichment,
    %%      remaining 66 stay un-enriched, complete=false.
    Devs130 = [
        begin
            Slot = iolist_to_binary(io_lib:format("0000:~2.16.0b:00.0", [Bus])),
            #{
                id => <<"/sys/devices/pci0000:00/", Slot/binary>>,
                name => iolist_to_binary(io_lib:format("nvidia~B", [Bus])),
                bus => pci, driver => <<"nvidia">>, state => ready,
                device_path => <<"/dev/nvidia0">>, accessible => true,
                pci => #{slot => Slot, vendor_id => 16#10de, device_id => 16#2330, pci_class => 16#030200},
                details => #{<<"linux.power_runtime_status">> => <<"active">>}
            }
        end
        || Bus <- lists:seq(1, 130)
    ],
    Snap130 = silico_gpu:normalize_raw(#{os => linux, arch => x86_64, raw_devices => Devs130}, nif),
    BusyCallRef = make_ref(),
    put(BusyCallRef, 0),
    MidBusyQuery = fun(Slots) ->
        N = get(BusyCallRef) + 1,
        put(BusyCallRef, N),
        case N of
            1 ->
                ?assertEqual(64, length(Slots)),
                {ok, #{
                    cuda_driver_version => 13030,
                    warnings => [],
                    devices => maps:from_list([{S, #{vram_total_bytes => 85899345920}} || S <- Slots])
                }};
            2 ->
                ?assertEqual(64, length(Slots)),
                {ok, #{devices => #{}, warnings => [<<"nvml_unavailable:busy">>]}}
        end
    end,
    MidBusyEnriched = silico_gpu_nvml:enrich(Snap130, true, MidBusyQuery),
    ?assertEqual(2, erase(BusyCallRef)),
    ?assertEqual(false, maps:get(complete, maps:get(probe, MidBusyEnriched))),
    ?assertEqual([<<"nvml_unavailable:busy">>], maps:get(warnings, maps:get(probe, MidBusyEnriched))),
    EnrichedCount = length([D || D <- maps:get(devices, MidBusyEnriched), maps:get(vram_bytes, D, undefined) =:= 85899345920]),
    UntouchedCount = length([D || D <- maps:get(devices, MidBusyEnriched), not maps:is_key(vram_bytes, D)]),
    ?assertEqual(64, EnrichedCount),
    ?assertEqual(66, UntouchedCount),

    %% 11. Duplicate PCI slot sibling isolation: skipped sibling never inherits active sibling's NVML fields.
    DupSlotSnap = #{
        vsn => 1,
        probe => #{method => nif, complete => true, warnings => []},
        host => #{os => linux, arch => x86_64},
        devices => [
            #{id => <<"/sys/dev/a">>, name => <<"nvidia0">>, family => <<"nvidia">>, driver => <<"nvidia">>,
              bus => pci, state => ready, memory_model => dedicated,
              device_path => <<"/dev/nvidia0">>, accessible => true,
              pci => #{slot => <<"0000:01:00.0">>},
              details => #{<<"linux.power_runtime_status">> => <<"active">>}},
            #{id => <<"/sys/dev/b">>, name => <<"nvidia1">>, family => <<"nvidia">>, driver => <<"nvidia">>,
              bus => pci, state => ready, memory_model => dedicated,
              device_path => <<"/dev/nvidia1">>, accessible => false,
              pci => #{slot => <<"0000:01:00.0">>},
              details => #{<<"linux.power_runtime_status">> => <<"active">>}}
        ]
    },
    DupEnriched = silico_gpu_nvml:enrich(DupSlotSnap, true, fun([<<"0000:01:00.0">>]) ->
        {ok, #{warnings => [], devices => #{<<"0000:01:00.0">> => #{vram_total_bytes => 34190917632}}}}
    end),
    #{devices := [DupActive, DupSkipped]} = DupEnriched,
    ?assertEqual(34190917632, maps:get(vram_bytes, DupActive)),
    ?assertNot(maps:is_key(vram_bytes, DupSkipped)),
    ?assertEqual([<<"nvml_skipped:0000:01:00.0:inaccessible">>], maps:get(warnings, maps:get(probe, DupEnriched))),

    %% 12. QueryFn error fallback, missing slot in DevMap, pre-existing vram_bytes preservation, and NVLink > 64.
    ErrSnap = silico_gpu_nvml:enrich(Base5090Snap, true, fun(_) -> {error, boom} end),
    ?assertEqual(false, maps:get(complete, maps:get(probe, ErrSnap))),
    ?assertEqual([<<"nvml_unavailable:query_failed">>], maps:get(warnings, maps:get(probe, ErrSnap))),

    MissingSlotSnap = silico_gpu_nvml:enrich(Base5090Snap, true, fun(_) -> {ok, #{devices => #{}, warnings => []}} end),
    ?assertEqual(Base5090Snap, MissingSlotSnap),

    PreVramSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"/sys/devices/pci0000:00/0000:06:00.0">>, name => <<"nvidia0">>,
            vendor => <<"NVIDIA">>, family => <<"nvidia">>, bus => pci, driver => <<"nvidia">>,
            state => ready, device_path => <<"/dev/nvidia0">>, accessible => true,
            vram_bytes => 123456789,
            pci => #{slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85},
            details => #{<<"linux.power_runtime_status">> => <<"active">>}
        }]
    }, nif),
    PreVramEnriched = silico_gpu_nvml:enrich(PreVramSnap, true, fun([<<"0000:06:00.0">>]) ->
        {ok, #{warnings => [], devices => #{<<"0000:06:00.0">> => #{vram_total_bytes => 999999999, nvlink_max_links => 72}}}}
    end),
    #{devices := [PreVramDev]} = PreVramEnriched,
    ?assertEqual(123456789, maps:get(vram_bytes, PreVramDev)),
    ?assertEqual(72, maps:get(<<"nvml.nvlink_max_links">>, maps:get(details, PreVramDev))),
    ?assertNot(maps:is_key(<<"nvml.nvlink_active_links">>, maps:get(details, PreVramDev))).

tegra_soc_dt_compatible_mapping_test() ->
    %% 1. Direct Tegra SoC device-tree compatible mapping (Kepler through Ampere + SoC-prefixed aliases).
    Cases = [
        {<<"nvidia,gk20a">>, <<"sm_32">>, <<"NVIDIA Tegra Kepler GK20A">>, <<"kepler">>},
        {<<"nvidia,tegra124-gk20a">>, <<"sm_32">>, <<"NVIDIA Tegra Kepler GK20A">>, <<"kepler">>},
        {<<"nvidia,tegra132-gk20a">>, <<"sm_32">>, <<"NVIDIA Tegra Kepler GK20A">>, <<"kepler">>},
        {<<"nvidia,gm20b">>, <<"sm_53">>, <<"NVIDIA Tegra Maxwell GM20B">>, <<"maxwell">>},
        {<<"nvidia,tegra210-gm20b">>, <<"sm_53">>, <<"NVIDIA Tegra Maxwell GM20B">>, <<"maxwell">>},
        {<<"nvidia,gp10b">>, <<"sm_62">>, <<"NVIDIA Tegra Pascal GP10B">>, <<"pascal">>},
        {<<"nvidia,tegra186-gp10b">>, <<"sm_62">>, <<"NVIDIA Tegra Pascal GP10B">>, <<"pascal">>},
        {<<"nvidia,gv11b">>, <<"sm_72">>, <<"NVIDIA Tegra Volta GV11B">>, <<"volta">>},
        {<<"nvidia,tegra194-gv11b">>, <<"sm_72">>, <<"NVIDIA Tegra Volta GV11B">>, <<"volta">>},
        {<<"nvidia,ga10b">>, <<"sm_87">>, <<"NVIDIA Tegra Ampere GA10B">>, <<"ampere">>},
        {<<"nvidia,tegra234-ga10b">>, <<"sm_87">>, <<"NVIDIA Tegra Ampere GA10B">>, <<"ampere">>}
    ],
    lists:foreach(
        fun({Compat, ExpArch, ExpModel, ExpArchName}) ->
            ?assertEqual({ExpArch, ExpModel, ExpArchName},
                         silico_gpu_normalize:classify_nvidia_dt_compatible(Compat)),
            Snap = silico_gpu:normalize_raw(#{
                os => linux,
                arch => aarch64,
                raw_devices => [#{
                    id => <<"/sys/devices/platform/17000000.gpu">>,
                    name => <<"nvhost-gpu">>,
                    bus => soc,
                    driver => <<"gk20a">>,
                    state => ready,
                    details => #{
                        <<"linux.subsystem">> => <<"platform">>,
                        <<"dt.compatible">> => Compat
                    }
                }]
            }, nif),
            #{devices := [Dev]} = Snap,
            ?assertEqual(<<"NVIDIA">>, maps:get(vendor, Dev)),
            ?assertEqual(<<"nvidia">>, maps:get(family, Dev)),
            ?assertEqual(ExpArch, maps:get(architecture, Dev)),
            ?assertEqual(ExpModel, maps:get(model, Dev)),
            ?assertEqual(integrated, maps:get(kind, Dev)),
            ?assertEqual(soc, maps:get(bus, Dev)),
            ?assertEqual(unified, maps:get(memory_model, Dev)),
            ?assertEqual([compute, graphics], maps:get(roles, Dev)),
            ?assertNot(maps:is_key(vram_bytes, Dev)),
            Det = maps:get(details, Dev),
            ?assertEqual(Compat, maps:get(<<"dt.compatible">>, Det)),
            ?assertEqual(ExpArchName, maps:get(<<"nvidia.architecture">>, Det)),
            {ok, Txt} = silico_gpu:format_devices(Snap),
            ExpIdent = iolist_to_binary(["NVIDIA / nvidia (arch=", ExpArch, ", ", ExpModel, ")"]),
            ?assertNotEqual(nomatch, binary:match(Txt, ExpIdent))
        end,
        Cases
    ),

    %% 2. Firmware-only classification (no explicit vendor/family/driver) still infers NVIDIA Tegra identity.
    #{devices := [FwOnlyDev]} = silico_gpu:normalize_raw(#{
        os => linux,
        arch => aarch64,
        raw_devices => [#{
            id => <<"/sys/devices/platform/17000000.gpu">>,
            name => <<"renderD128">>,
            bus => soc,
            state => ready,
            details => #{<<"dt.compatible">> => <<"nvidia,ga10b">>}
        }]
    }, pure_erlang),
    ?assertEqual(<<"NVIDIA">>, maps:get(vendor, FwOnlyDev)),
    ?assertEqual(<<"nvidia">>, maps:get(family, FwOnlyDev)),
    ?assertEqual(<<"sm_87">>, maps:get(architecture, FwOnlyDev)),
    ?assertEqual(<<"NVIDIA Tegra Ampere GA10B">>, maps:get(model, FwOnlyDev)),
    ?assertEqual(<<"ampere">>, maps:get(<<"nvidia.architecture">>, maps:get(details, FwOnlyDev))),

    %% 3. Explicit OS-reported architecture/model/nvidia.architecture always take precedence over DT defaults.
    #{devices := [OverrideDev]} = silico_gpu:normalize_raw(#{
        os => linux,
        arch => aarch64,
        raw_devices => [#{
            id => <<"/sys/devices/platform/17000000.gpu">>,
            name => <<"nvhost-gpu">>,
            vendor => <<"NVIDIA">>,
            family => <<"nvidia">>,
            architecture => <<"sm_custom">>,
            model => <<"Custom Tegra GPU">>,
            bus => soc,
            driver => <<"gk20a">>,
            state => ready,
            details => #{
                <<"dt.compatible">> => <<"nvidia,gv11b">>,
                <<"nvidia.architecture">> => <<"custom">>
            }
        }]
    }, nif),
    ?assertEqual(<<"sm_custom">>, maps:get(architecture, OverrideDev)),
    ?assertEqual(<<"Custom Tegra GPU">>, maps:get(model, OverrideDev)),
    ?assertEqual(<<"custom">>, maps:get(<<"nvidia.architecture">>, maps:get(details, OverrideDev))),

    %% 4. Unknown NVIDIA DT compatible sets vendor/family without guessing architecture or model;
    %%    non-NVIDIA DT compatibles remain untouched.
    #{devices := [NonNvidiaDev, UnknownNvDev]} = silico_gpu:normalize_raw(#{
        os => linux,
        arch => aarch64,
        raw_devices => [
            #{
                id => <<"/sys/devices/platform/17000000.nvunknown">>,
                name => <<"nvhost-gpu">>,
                bus => soc,
                state => ready,
                details => #{<<"dt.compatible">> => <<"nvidia,unknown99">>}
            },
            #{
                id => <<"/sys/devices/platform/16000000.mali">>,
                name => <<"renderD128">>,
                bus => soc,
                driver => <<"panthor">>,
                state => ready,
                details => #{<<"dt.compatible">> => <<"arm,mali-valhall-csf">>}
            }
        ]
    }, pure_erlang),
    ?assertEqual(<<"NVIDIA">>, maps:get(vendor, UnknownNvDev)),
    ?assertEqual(<<"nvidia">>, maps:get(family, UnknownNvDev)),
    ?assertNot(maps:is_key(architecture, UnknownNvDev)),
    ?assertNot(maps:is_key(model, UnknownNvDev)),
    ?assertNot(maps:is_key(<<"nvidia.architecture">>, maps:get(details, UnknownNvDev))),
    ?assertEqual(<<"Arm">>, maps:get(vendor, NonNvidiaDev)),
    ?assertNot(maps:is_key(architecture, NonNvidiaDev)),
    ?assertNot(maps:is_key(model, NonNvidiaDev)),
    ?assertNot(maps:is_key(<<"nvidia.architecture">>, maps:get(details, NonNvidiaDev))),

    %% 5. Pure-Erlang sysfs of_node/compatible reader handles NUL-delimited Tegra DT entries cleanly.
    TmpRoot = filename:join(tmp_base_dir(), "silico_gpu_tegra_dt_" ++ integer_to_list(erlang:unique_integer([positive]))),
    DirGv11b = filename:join(TmpRoot, "gv11b"),
    DirGm20b = filename:join(TmpRoot, "gm20b"),
    DirEmpty = filename:join(TmpRoot, "empty"),
    DirNulLead = filename:join(TmpRoot, "nul_lead"),
    DirMissing = filename:join(TmpRoot, "missing"),
    ok = filelib:ensure_dir(filename:join([DirGv11b, "of_node", "x"])),
    ok = filelib:ensure_dir(filename:join([DirGm20b, "of_node", "x"])),
    ok = filelib:ensure_dir(filename:join([DirEmpty, "of_node", "x"])),
    ok = filelib:ensure_dir(filename:join([DirNulLead, "of_node", "x"])),
    ok = filelib:ensure_dir(filename:join(DirMissing, "x")),
    try
        ok = file:write_file(filename:join([DirGv11b, "of_node", "compatible"]), <<"nvidia,gv11b", 0>>),
        ok = file:write_file(filename:join([DirGm20b, "of_node", "compatible"]), <<"nvidia,tegra210-gm20b", 0, "nvidia,gm20b", 0>>),
        ok = file:write_file(filename:join([DirEmpty, "of_node", "compatible"]), <<>>),
        ok = file:write_file(filename:join([DirNulLead, "of_node", "compatible"]), <<0, "nvidia,gv11b", 0>>),
        ?assertEqual(<<"nvidia,gv11b">>, silico_gpu_linux_pure:read_dt_compatible(DirGv11b)),
        ?assertEqual(<<"nvidia,tegra210-gm20b">>, silico_gpu_linux_pure:read_dt_compatible(DirGm20b)),
        ?assertEqual(undefined, silico_gpu_linux_pure:read_dt_compatible(DirEmpty)),
        ?assertEqual(undefined, silico_gpu_linux_pure:read_dt_compatible(DirNulLead)),
        ?assertEqual(undefined, silico_gpu_linux_pure:read_dt_compatible(DirMissing))
    after
        _ = file:del_dir_r(TmpRoot)
    end.

zero_wake_removable_detection_test() ->
    %% 1. Linux PCI zero-wake removable detection across direct endpoint, 1-hop & 3-hop
    %%    Thunderbolt/USB4 bridges, including while D3cold runtime-suspended.
    TmpRoot = filename:join(tmp_base_dir(), "silico_gpu_rem_" ++ integer_to_list(erlang:unique_integer([positive]))),
    Br1 = filename:join([TmpRoot, "egpu", "pci0000:00", "0000:00:01.0"]),
    Gpu1 = filename:join(Br1, "0000:04:00.0"),
    H3 = filename:join([TmpRoot, "chain", "pci0000:00", "0000:00:02.0"]),
    H2 = filename:join(H3, "0000:01:00.0"),
    H1 = filename:join(H2, "0000:02:01.0"),
    Gpu2 = filename:join(H1, "0000:03:00.0"),
    ok = filelib:ensure_dir(filename:join([Gpu1, "power", "x"])),
    ok = filelib:ensure_dir(filename:join([Gpu2, "power", "x"])),
    try
        ok = file:write_file(filename:join(Br1, "class"), <<"0x060400\n">>),
        ok = file:write_file(filename:join(Br1, "removable"), <<"fixed\n">>),
        ok = file:write_file(filename:join(Gpu1, "vendor"), <<"0x10de\n">>),
        ok = file:write_file(filename:join(Gpu1, "device"), <<"0x2b85\n">>),
        ok = file:write_file(filename:join(Gpu1, "removable"), <<"removable\n">>),
        ok = file:write_file(filename:join([Gpu1, "power", "runtime_status"]), <<"suspended\n">>),
        ok = file:write_file(filename:join(Gpu1, "current_link_speed"), <<"16.0 GT/s PCIe\n">>),

        {SuspRemPci, _} = silico_gpu_linux_pure:read_pci_info(Gpu1),
        ?assertEqual(true, maps:get(removable, SuspRemPci)),
        ?assertNot(maps:is_key(current_link_speed_raw, SuspRemPci)),

        %% Fixed endpoint behind removable upstream bridge while suspended -> still removable=true!
        ok = file:write_file(filename:join(Br1, "removable"), <<"removable\n">>),
        ok = file:write_file(filename:join(Gpu1, "removable"), <<"fixed\n">>),
        ?assertEqual(true, silico_gpu_linux_pure:detect_pci_removable(Gpu1)),

        %% Multi-hop bridge with removable ancestor at hop 2 -> removable=true
        ok = file:write_file(filename:join(H3, "removable"), <<"fixed\n">>),
        ok = file:write_file(filename:join(H2, "removable"), <<"removable\n">>),
        ok = file:write_file(filename:join(H1, "removable"), <<"fixed\n">>),
        ok = file:write_file(filename:join(Gpu2, "removable"), <<"fixed\n">>),
        ?assertEqual(true, silico_gpu_linux_pure:detect_pci_removable(Gpu2)),

        %% All fixed -> removable=false
        ok = file:write_file(filename:join(H2, "removable"), <<"fixed\n">>),
        ?assertEqual(false, silico_gpu_linux_pure:detect_pci_removable(Gpu2)),

        %% Unknown removable -> undefined (omitted)
        ok = file:write_file(filename:join(Gpu2, "removable"), <<"unknown\n">>),
        ?assertEqual(undefined, silico_gpu_linux_pure:detect_pci_removable(Gpu2))
    after
        _ = file:del_dir_r(TmpRoot)
    end,

    %% 2. Normalization, capabilities, and formatting for Linux PCI removable & macOS IOPCIExternal.
    Snap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:01.0/0000:04:00.0">>,
                name => <<"renderD128">>, bus => pci, driver => <<"amdgpu">>, state => ready,
                pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#1002, device_id => 16#744c, removable => true},
                details => #{}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:02.0/0000:05:00.0">>,
                name => <<"renderD129">>, bus => pci, driver => <<"amdgpu">>, state => ready,
                pci => #{slot => <<"0000:05:00.0">>, vendor_id => 16#1002, device_id => 16#744c, removable => false},
                details => #{}
            }
        ]
    }, nif),
    #{devices := [Egpu, FixedGpu]} = Snap,
    ?assertEqual(true, maps:get(removable, Egpu)),
    ?assertEqual(true, maps:get(<<"pci.removable">>, maps:get(details, Egpu))),
    ?assertNot(maps:is_key(removable, maps:get(pci, Egpu))),
    ?assertEqual(false, maps:get(removable, FixedGpu)),
    ?assertEqual(false, maps:get(<<"pci.removable">>, maps:get(details, FixedGpu))),
    {ok, Caps} = silico_gpu:capabilities(Snap),
    ?assertEqual(true, maps:get(<<"gpu.has_removable">>, Caps)),
    {ok, Txt} = silico_gpu:format_devices(Snap),
    ?assertNotEqual(nomatch, binary:match(Txt, <<"removable=true">>)),

    %% 3. macOS IOPCIExternal=Yes and IOPCIExternal=No parsing parity.
    MacParents = silico_gpu_darwin_pure:parse_ioreg_gpu_parents(<<
        "+-o GFX0@0  <class IOPCIDevice, id 0x100000500, registered, matched, active>\n"
        "  {\n"
        "    \"vendor-id\" = <02100000>\n"
        "    \"device-id\" = <4c740000>\n"
        "    \"IOPCIExternal\" = Yes\n"
        "  }\n"
        "+-o GFX1@0  <class IOPCIDevice, id 0x100000600, registered, matched, active>\n"
        "  {\n"
        "    \"vendor-id\" = <02100000>\n"
        "    \"device-id\" = <4c740000>\n"
        "    \"IOPCIExternal\" = No\n"
        "  }\n"
    >>),
    MacRaw = silico_gpu_darwin_pure:parse_ioreg_accelerators(<<
        "+-o Root  <class IORegistryEntry, id 0x100000100>\n"
        "  +-o Host  <class IOPlatformExpertDevice, id 0x100000101>\n"
        "    +-o GFX0@0  <class IOPCIDevice, id 0x100000500>\n"
        "      +-o AMDRadeonX6000  <class AMDRadeonX6000, id 0x100000501>\n"
        "        {\n"
        "          \"IOClass\" = \"AMDRadeonX6000\"\n"
        "          \"IOMatchCategory\" = \"IOAccelerator\"\n"
        "          \"IOProviderClass\" = \"IOPCIDevice\"\n"
        "        }\n"
        "    +-o GFX1@0  <class IOPCIDevice, id 0x100000600>\n"
        "      +-o AMDRadeonX6000  <class AMDRadeonX6000, id 0x100000601>\n"
        "        {\n"
        "          \"IOClass\" = \"AMDRadeonX6000\"\n"
        "          \"IOMatchCategory\" = \"IOAccelerator\"\n"
        "          \"IOProviderClass\" = \"IOPCIDevice\"\n"
        "        }\n"
    >>, MacParents),
    #{devices := [MacExt, MacInt]} = silico_gpu:normalize_raw(#{os => macos, arch => x86_64, raw_devices => MacRaw}, pure_erlang),
    ?assertEqual(true, maps:get(removable, MacExt)),
    ?assertEqual(true, maps:get(<<"iokit.pci_external">>, maps:get(details, MacExt))),
    ?assertEqual(16#100000501, maps:get(<<"iokit.registry_id">>, maps:get(details, MacExt))),
    ?assertEqual(false, maps:get(removable, MacInt)),
    ?assertEqual(false, maps:get(<<"iokit.pci_external">>, maps:get(details, MacInt))).

vulkan_enrichment_and_capabilities_test() ->
    NeverCalled = fun() -> error(should_not_query_vulkan) end,

    %% 1. Non-Linux OS and non-ready devices are clean no-ops without calling QueryFn.
    MacSnap = silico_gpu:normalize_raw(#{
        os => macos, arch => aarch64,
        raw_devices => [#{id => <<"IOService:/sgx">>, name => <<"sgx">>, bus => soc, state => ready}]
    }, nif),
    ?assertEqual(MacSnap, silico_gpu_vulkan:enrich(MacSnap, true, NeverCalled)),

    UnboundSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{id => <<"/sys/devices/pci/0000:01:00.0">>, name => <<"0000:01:00.0">>, bus => pci, state => unbound}]
    }, nif),
    ?assertEqual(UnboundSnap, silico_gpu_vulkan:enrich(UnboundSnap, true, NeverCalled)),

    %% 2. All-suspended ready GPUs must NEVER invoke QueryFn (zero-wake!).
    SuspOnlySnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"/sys/devices/pci0000:00/0000:04:00.0">>, name => <<"renderD128">>,
            bus => pci, driver => <<"amdgpu">>, state => ready,
            device_path => <<"/dev/dri/renderD128">>, accessible => true,
            pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#1002, device_id => 16#164e},
            details => #{<<"linux.power_runtime_status">> => <<"suspended">>}
        }]
    }, nif),
    SuspRes = silico_gpu_vulkan:enrich(SuspOnlySnap, true, NeverCalled),
    ?assertEqual(false, maps:get(complete, maps:get(probe, SuspRes))),
    ?assertEqual([<<"vulkan_skipped:0000:04:00.0:suspended">>], maps:get(warnings, maps:get(probe, SuspRes))),

    %% 3. NifAvailable = false records vulkan_unavailable:nif_not_loaded.
    NoNifRes = silico_gpu_vulkan:enrich(SuspOnlySnap, false, NeverCalled),
    ?assertEqual(false, maps:get(complete, maps:get(probe, NoNifRes))),
    ?assertEqual([<<"vulkan_unavailable:nif_not_loaded">>], maps:get(warnings, maps:get(probe, NoNifRes))),

    %% 4. Multi-GPU matching (PCI BDF + SoC vendor/family), llvmpipe CPU exclusion, and capabilities projection.
    MultiSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => aarch64,
        raw_devices => [
            #{
                id => <<"/sys/devices/pci0000:00/0000:04:00.0">>, name => <<"renderD128">>,
                bus => pci, driver => <<"amdgpu">>, state => ready,
                device_path => <<"/dev/dri/renderD128">>, accessible => true,
                pci => #{slot => <<"0000:04:00.0">>, vendor_id => 16#1002, device_id => 16#7480},
                details => #{<<"linux.power_runtime_status">> => <<"active">>}
            },
            #{
                id => <<"/sys/devices/platform/15000000.gpu">>, name => <<"mali0">>,
                vendor => <<"Arm">>, family => <<"mali">>, bus => soc, driver => <<"mali_kbase">>,
                state => ready, device_path => <<"/dev/mali0">>, accessible => true,
                details => #{}
            },
            #{
                id => <<"/sys/devices/platform/16000000.v3d">>, name => <<"renderD129">>,
                vendor => <<"Broadcom">>, family => <<"videocore">>, bus => soc, driver => <<"v3d">>,
                state => ready, device_path => <<"/dev/dri/renderD129">>, accessible => true,
                details => #{}
            },
            #{
                id => <<"/sys/devices/pci0000:00/0000:09:00.0">>, name => <<"renderD130">>,
                bus => pci, driver => <<"amdgpu">>, state => ready,
                device_path => <<"/dev/dri/renderD130">>, accessible => false,
                pci => #{slot => <<"0000:09:00.0">>, vendor_id => 16#1002, device_id => 16#744c},
                details => #{<<"linux.power_runtime_status">> => <<"active">>}
            }
        ]
    }, nif),

    %% Default un-enriched capabilities must NOT contain API-specific keys.
    {ok, BaseCaps} = silico_gpu:capabilities(MultiSnap),
    ?assertNot(maps:is_key(<<"gpu.apis">>, BaseCaps)),
    ?assertNot(maps:is_key(<<"gpu.features">>, BaseCaps)),
    ?assertNot(maps:is_key(<<"gpu.has_ray_query">>, BaseCaps)),

    MockVkQuery = fun() ->
        {ok, #{
            warnings => [],
            devices => [
                #{
                    api_version => <<"1.3.274">>, vendor_id => 16#1002, device_id => 16#7480,
                    device_type => <<"integrated">>, device_name => <<"AMD Radeon Graphics (RADV)">>,
                    driver_name => <<"radv">>, driver_info => <<"Mesa 24.2.0">>,
                    pci_domain => 0, pci_bus => 4, pci_device => 0, pci_function => 0,
                    subgroup_size => 64, min_subgroup_size => 32, max_subgroup_size => 64,
                    ray_query => true, ray_tracing_pipeline => true, acceleration_structure => true,
                    bc_compression => true, astc => false, fp16 => true, int64 => true, bda => true,
                    coop_matrix => false, mesh_shader => true,
                    max_shared_memory_bytes => 65536, max_push_constant_bytes => 128
                },
                #{
                    api_version => <<"1.3.274">>, vendor_id => 16#13b5, device_id => 16#a8670000,
                    device_type => <<"integrated">>, device_name => <<"Mali-G710">>,
                    driver_name => <<"Mali-G710">>, driver_info => <<"v1.0">>,
                    subgroup_size => 16, min_subgroup_size => 16, max_subgroup_size => 16,
                    ray_query => true, ray_tracing_pipeline => true, acceleration_structure => true,
                    bc_compression => true, astc => true, fp16 => true, int64 => true, bda => true,
                    coop_matrix => true, mesh_shader => false,
                    max_shared_memory_bytes => 32768, max_push_constant_bytes => 256
                },
                #{
                    api_version => <<"1.3.274">>, vendor_id => 16#14e4, device_id => 16#27120000,
                    device_type => <<"integrated">>, device_name => <<"V3D 7.1">>,
                    driver_name => <<"V3DV Mesa">>, driver_info => <<"Mesa 24.2.0">>,
                    subgroup_size => 16, min_subgroup_size => 16, max_subgroup_size => 16,
                    ray_query => false, ray_tracing_pipeline => false, acceleration_structure => false,
                    bc_compression => false, astc => true, fp16 => true, int64 => false, bda => true,
                    coop_matrix => false, mesh_shader => false,
                    max_shared_memory_bytes => 32768, max_push_constant_bytes => 256
                },
                #{
                    api_version => <<"1.4.354">>, vendor_id => 16#10005, device_id => 0,
                    device_type => <<"cpu">>, device_name => <<"llvmpipe">>,
                    driver_name => <<"llvmpipe">>, ray_query => true, bc_compression => true
                }
            ]
        }}
    end,
    VkSnap = silico_gpu_vulkan:enrich(MultiSnap, true, MockVkQuery),
    ?assertEqual(false, maps:get(complete, maps:get(probe, VkSnap))),
    ?assertEqual([<<"vulkan_skipped:0000:09:00.0:inaccessible">>], maps:get(warnings, maps:get(probe, VkSnap))),
    #{devices := [AmdDev, InaccDev, MaliDev, V3dDev]} = VkSnap,

    AmdDet = maps:get(details, AmdDev),
    ?assertEqual(<<"1.3.274">>, maps:get(<<"vulkan.api_version">>, AmdDet)),
    ?assertEqual(<<"radv">>, maps:get(<<"vulkan.driver_name">>, AmdDet)),
    ?assertEqual(32, maps:get(<<"vulkan.min_subgroup_size">>, AmdDet)),
    ?assertEqual(64, maps:get(<<"vulkan.max_subgroup_size">>, AmdDet)),
    ?assertEqual(true, maps:get(<<"vulkan.ray_query">>, AmdDet)),
    ?assertEqual(true, maps:get(<<"vulkan.bc_compression">>, AmdDet)),
    ?assertEqual(true, maps:get(<<"vulkan.mesh_shader">>, AmdDet)),

    ?assertNot(maps:is_key(<<"vulkan.api_version">>, maps:get(details, InaccDev))),

    MaliDet = maps:get(details, MaliDev),
    ?assertEqual(16, maps:get(<<"vulkan.subgroup_size">>, MaliDet)),
    ?assertEqual(true, maps:get(<<"vulkan.ray_query">>, MaliDet)),
    ?assertEqual(true, maps:get(<<"vulkan.coop_matrix">>, MaliDet)),
    ?assertEqual(32768, maps:get(<<"vulkan.max_shared_memory_bytes">>, MaliDet)),

    V3dDet = maps:get(details, V3dDev),
    ?assertEqual(false, maps:get(<<"vulkan.ray_query">>, V3dDet)),
    ?assertEqual(false, maps:get(<<"vulkan.bc_compression">>, V3dDet)),
    ?assertEqual(false, maps:get(<<"vulkan.int64">>, V3dDet)),
    ?assertEqual(true, maps:get(<<"vulkan.astc">>, V3dDet)),

    {ok, VkCaps} = silico_gpu:capabilities(VkSnap),
    ?assertEqual([<<"vulkan">>], maps:get(<<"gpu.apis">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_ray_query">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_ray_tracing">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_bc_compression">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_fp16">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_int64">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_bda">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_coop_matrix">>, VkCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_mesh_shader">>, VkCaps)),
    ?assertEqual(16, maps:get(<<"gpu.min_subgroup_size">>, VkCaps)),
    ?assertEqual(64, maps:get(<<"gpu.max_subgroup_size">>, VkCaps)),
    ?assert(lists:member(<<"ray_query">>, maps:get(<<"gpu.features">>, VkCaps))),
    ?assert(lists:member(<<"coop_matrix">>, maps:get(<<"gpu.features">>, VkCaps))),

    %% 5. Query error & busy warning handling.
    ErrRes = silico_gpu_vulkan:enrich(MultiSnap, true, fun() -> {error, boom} end),
    ?assert(lists:member(<<"vulkan_unavailable:query_failed">>, maps:get(warnings, maps:get(probe, ErrRes)))).

metal_enrichment_and_capabilities_test() ->
    NeverCalled = fun() -> error(should_not_query_metal) end,

    %% 1. Non-macOS OS and non-ready devices are clean no-ops.
    LinuxSnap = silico_gpu:normalize_raw(#{
        os => linux, arch => x86_64,
        raw_devices => [#{id => <<"/sys/devices/pci/0000:01:00.0">>, name => <<"renderD128">>, bus => pci, state => ready}]
    }, nif),
    ?assertEqual(LinuxSnap, silico_gpu_metal:enrich(LinuxSnap, true, NeverCalled)),

    %% 2. Multi-GPU macOS registry_id matching & capabilities projection.
    MacSnap = silico_gpu:normalize_raw(#{
        os => macos, arch => aarch64,
        raw_devices => [
            #{
                id => <<"IOService:/AppleARMPE/sgx@0/AGXAcceleratorG14G">>, name => <<"sgx">>,
                vendor => <<"Apple">>, family => <<"agx">>, model => <<"Apple M2">>,
                bus => soc, state => ready,
                details => #{<<"iokit.class">> => <<"AGXAcceleratorG14G">>, <<"iokit.registry_id">> => 16#100000401}
            },
            #{
                id => <<"IOService:/PCI0/GFX0/AMDRadeonX6000">>, name => <<"GFX0">>,
                vendor => <<"AMD">>, family => <<"amdgpu">>, bus => pci, state => ready,
                details => #{<<"iokit.class">> => <<"AMDRadeonX6000">>, <<"iokit.registry_id">> => 16#100000888}
            }
        ]
    }, nif),

    NoNifRes = silico_gpu_metal:enrich(MacSnap, false, NeverCalled),
    ?assertEqual(false, maps:get(complete, maps:get(probe, NoNifRes))),
    ?assertEqual([<<"metal_unavailable:nif_not_loaded">>], maps:get(warnings, maps:get(probe, NoNifRes))),

    MockMtlQuery = fun() ->
        {ok, #{
            warnings => [],
            devices => [
                #{
                    name => <<"AMD Radeon Pro W6800X">>,
                    registry_id => 16#100000888,
                    has_unified_memory => false,
                    is_low_power => false,
                    is_removable => true,
                    supports_raytracing => false,
                    supports_bc => true,
                    supports_fp16 => true,
                    max_threadgroup_memory_bytes => 65536,
                    recommended_max_working_set_bytes => 34359738368,
                    gpu_families => [<<"mac2">>, <<"common3">>, <<"metal3">>]
                },
                #{
                    name => <<"Apple M2">>,
                    registry_id => 16#100000401,
                    has_unified_memory => true,
                    is_low_power => false,
                    is_removable => false,
                    supports_raytracing => true,
                    supports_bc => true,
                    supports_fp16 => true,
                    max_threadgroup_memory_bytes => 32768,
                    recommended_max_working_set_bytes => 51539607552,
                    gpu_families => [<<"apple1">>, <<"apple9">>, <<"common3">>, <<"mac2">>, <<"metal3">>, <<"metal4">>]
                }
            ]
        }}
    end,
    MtlSnap = silico_gpu_metal:enrich(MacSnap, true, MockMtlQuery),
    ?assertEqual(true, maps:get(complete, maps:get(probe, MtlSnap))),
    ?assertEqual([], maps:get(warnings, maps:get(probe, MtlSnap))),
    #{devices := [AgxDev, EgpuDev]} = MtlSnap,

    ?assertEqual(false, maps:get(removable, AgxDev)),
    AgxDet = maps:get(details, AgxDev),
    ?assertEqual(<<"Apple M2">>, maps:get(<<"metal.name">>, AgxDet)),
    ?assertEqual(16#100000401, maps:get(<<"metal.registry_id">>, AgxDet)),
    ?assertEqual(true, maps:get(<<"metal.has_unified_memory">>, AgxDet)),
    ?assertEqual(true, maps:get(<<"metal.supports_raytracing">>, AgxDet)),
    ?assertEqual(true, maps:get(<<"metal.supports_bc">>, AgxDet)),
    ?assertEqual(true, maps:get(<<"metal.supports_fp16">>, AgxDet)),
    ?assertEqual(32768, maps:get(<<"metal.max_threadgroup_memory_bytes">>, AgxDet)),
    ?assert(lists:member(<<"metal4">>, maps:get(<<"metal.gpu_families">>, AgxDet))),

    ?assertEqual(true, maps:get(removable, EgpuDev)),
    ?assertEqual(<<"AMD Radeon Pro W6800X">>, maps:get(model, EgpuDev)),
    ?assertEqual(true, maps:get(<<"metal.is_removable">>, maps:get(details, EgpuDev))),

    {ok, MtlCaps} = silico_gpu:capabilities(MtlSnap),
    ?assertEqual([<<"metal">>], maps:get(<<"gpu.apis">>, MtlCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_removable">>, MtlCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_ray_tracing">>, MtlCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_bc_compression">>, MtlCaps)),
    ?assertEqual(true, maps:get(<<"gpu.has_fp16">>, MtlCaps)),
    ?assert(lists:member(<<"metal3">>, maps:get(<<"gpu.metal_families">>, MtlCaps))),
    ?assert(lists:member(<<"metal4">>, maps:get(<<"gpu.metal_families">>, MtlCaps))),

    %% 3. Live macOS Metal probe verification when running on macOS with NIF loaded.
    case {os:type(), silico_gpu:nif_loaded()} of
        {{unix, darwin}, true} ->
            {ok, LiveMtlSnap} = silico_gpu:probe(#{metal => true}),
            ?assertEqual(true, maps:get(complete, maps:get(probe, LiveMtlSnap))),
            ?assertEqual([], maps:get(warnings, maps:get(probe, LiveMtlSnap))),
            case maps:get(devices, LiveMtlSnap) of
                [LiveDev | _] ->
                    LDet = maps:get(details, LiveDev),
                    ?assert(is_binary(maps:get(<<"metal.name">>, LDet))),
                    ?assert(is_boolean(maps:get(<<"metal.has_unified_memory">>, LDet))),
                    ?assert(is_boolean(maps:get(<<"metal.supports_raytracing">>, LDet))),
                    ?assert(is_boolean(maps:get(<<"metal.supports_bc">>, LDet))),
                    ?assert(is_list(maps:get(<<"metal.gpu_families">>, LDet))),
                    {ok, LiveCaps} = silico_gpu:capabilities(LiveMtlSnap),
                    ?assertEqual([<<"metal">>], maps:get(<<"gpu.apis">>, LiveCaps));
                [] ->
                    ok
            end;
        _ ->
            ok
    end.

build_bridge_chain(Root, Count) ->
    HostBus = filename:join(Root, "pci0000:00"),
    {_, Dir32, Dir33} = lists:foldl(
        fun(Idx, {Parent, Acc32, Acc33}) ->
            Bdf = lists:flatten(io_lib:format("0000:~2.16.0b:00.0", [Idx])),
            BrDir = filename:join(Parent, Bdf),
            ok = filelib:ensure_dir(filename:join(BrDir, "x")),
            ok = file:write_file(filename:join(BrDir, "class"), <<"0x060400\n">>),
            ok = file:write_file(filename:join(BrDir, "max_link_speed"), <<"16.0 GT/s PCIe\n">>),
            ok = file:write_file(filename:join(BrDir, "max_link_width"), <<"16\n">>),
            NewAcc32 =
                case Idx of
                    32 ->
                        Gpu32 = filename:join(BrDir, "0000:fe:00.0"),
                        ok = filelib:ensure_dir(filename:join(Gpu32, "x")),
                        Gpu32;
                    _ ->
                        Acc32
                end,
            NewAcc33 =
                case Idx of
                    33 ->
                        Gpu33 = filename:join(BrDir, "0000:ff:00.0"),
                        ok = filelib:ensure_dir(filename:join(Gpu33, "x")),
                        Gpu33;
                    _ ->
                        Acc33
                end,
            {BrDir, NewAcc32, NewAcc33}
        end,
        {HostBus, undefined, undefined},
        lists:seq(1, Count)
    ),
    {Dir32, Dir33}.

has_linux_nvidia_pci_candidate(#{host := #{os := linux}, devices := Devs}) ->
    lists:any(
        fun(D) ->
            maps:get(family, D, undefined) =:= <<"nvidia">> andalso
                maps:get(driver, D, undefined) =:= <<"nvidia">> andalso
                maps:get(bus, D, unknown) =:= pci andalso
                maps:get(state, D, unknown) =:= ready
        end,
        Devs
    );
has_linux_nvidia_pci_candidate(_) ->
    false.

assert_pci_live_key_presence(#{pci := Pci1}, #{pci := Pci2}) when is_map(Pci1), is_map(Pci2) ->
    ?assertEqual(maps:is_key(current_link_speed_mts, Pci1), maps:is_key(current_link_speed_mts, Pci2)),
    ?assertEqual(maps:is_key(current_link_width, Pci1), maps:is_key(current_link_width, Pci2));
assert_pci_live_key_presence(D1, D2) ->
    ?assertEqual(maps:is_key(pci, D1), maps:is_key(pci, D2)).

strip_live_device_fields(Dev) ->
    D1 = maps:remove(cur_freq_khz, Dev),
    case maps:find(pci, D1) of
        {ok, Pci} when is_map(Pci) ->
            D1#{pci => maps:without([current_link_speed_mts, current_link_width], Pci)};
        _ ->
            D1
    end.

to_hex(Bin) ->
    [io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Bin].

tmp_base_dir() ->
    case os:getenv("TMPDIR") of
        false -> "/tmp";
        "" -> "/tmp";
        D -> D
    end.

verify_exhaustive_1hop_pci_formatting() ->
    Speeds = [2500, 5000, 8000, 16000, 32000, 64000],
    Widths = [1, 2, 4, 8, 16],
    Count = lists:foldl(
        fun(CurS, Acc1) ->
            lists:foldl(
                fun(DevS, Acc2) ->
                    lists:foldl(
                        fun(H1S, Acc3) ->
                            lists:foldl(
                                fun(CurW, Acc4) ->
                                    lists:foldl(
                                        fun(DevW, Acc5) ->
                                            lists:foldl(
                                                fun(H1W, Acc6) ->
                                                    check_pci_format_invariants(
                                                        CurS, CurW, DevS, DevW, H1S, H1W, undefined, undefined
                                                    ),
                                                    Acc6 + 1
                                                end,
                                                Acc5,
                                                [W || W <- Widths, W >= CurW]
                                            )
                                        end,
                                        Acc4,
                                        [W || W <- Widths, W >= CurW]
                                    )
                                end,
                                Acc3,
                                Widths
                            )
                        end,
                        Acc2,
                        [S || S <- Speeds, S >= CurS]
                    )
                end,
                Acc1,
                [S || S <- Speeds, S >= CurS]
            )
        end,
        0,
        Speeds
    ),
    ?assertEqual(5005, Count).

verify_exhaustive_3hop_pci_formatting(Speeds, Widths) ->
    Count = lists:foldl(
        fun(CurS, Acc1) ->
            lists:foldl(
                fun(DevS, Acc2) ->
                    lists:foldl(
                        fun(H1S, Acc3) ->
                            lists:foldl(
                                fun(UpS, Acc4) ->
                                    lists:foldl(
                                        fun(CurW, Acc5) ->
                                            lists:foldl(
                                                fun(DevW, Acc6) ->
                                                    lists:foldl(
                                                        fun(H1W, Acc7) ->
                                                            lists:foldl(
                                                                fun(UpW, Acc8) ->
                                                                    check_pci_format_invariants(
                                                                        CurS, CurW, DevS, DevW, H1S, H1W, UpS, UpW
                                                                    ),
                                                                    Acc8 + 1
                                                                end,
                                                                Acc7,
                                                                Widths
                                                            )
                                                        end,
                                                        Acc6,
                                                        [W || W <- Widths, W >= CurW]
                                                    )
                                                end,
                                                Acc5,
                                                [W || W <- Widths, W >= CurW]
                                            )
                                        end,
                                        Acc4,
                                        Widths
                                    )
                                end,
                                Acc3,
                                Speeds
                            )
                        end,
                        Acc2,
                        [S || S <- Speeds, S >= CurS]
                    )
                end,
                Acc1,
                [S || S <- Speeds, S >= CurS]
            )
        end,
        0,
        Speeds
    ),
    ?assertEqual(5040, Count).

check_pci_format_invariants(CurS, CurW, DevS, DevW, H1S, H1W, UpS, UpW) ->
    UpstreamPorts =
        case UpS of
            undefined ->
                [#{max_link_speed_mts => H1S, max_link_width => H1W}];
            _ ->
                [
                    #{max_link_speed_mts => H1S, max_link_width => H1W},
                    #{max_link_speed_mts => UpS, max_link_width => UpW},
                    #{max_link_speed_mts => UpS, max_link_width => UpW}
                ]
        end,
    Snap = silico_gpu_normalize:normalize(#{
        os => linux, arch => x86_64,
        raw_devices => [#{
            id => <<"/sys/devices/pci0000:00/0000:06:00.0">>, name => <<"nvidia0">>,
            bus => pci, driver => <<"nvidia">>, state => ready,
            pci => #{
                slot => <<"0000:06:00.0">>, vendor_id => 16#10de, device_id => 16#2b85,
                current_link_speed_mts => CurS, current_link_width => CurW,
                max_link_speed_mts => DevS, max_link_width => DevW,
                upstream_ports => UpstreamPorts
            }
        }]
    }, nif),
    #{devices := [Dev]} = Snap,
    Details = maps:get(details, Dev),
    EffS = min(DevS, H1S),
    EffW = min(DevW, H1W),
    HigherLimiting = UpS =/= undefined andalso test_bw_less({UpS, UpW}, {H1S, H1W}),
    case HigherLimiting of
        true ->
            ?assertEqual(UpS, maps:get(<<"pci.upstream_max_link_speed_mts">>, Details)),
            ?assertEqual(UpW, maps:get(<<"pci.upstream_max_link_width">>, Details)),
            ?assertEqual(H1S, maps:get(<<"pci.direct_partner_max_link_speed_mts">>, Details)),
            ?assertEqual(H1W, maps:get(<<"pci.direct_partner_max_link_width">>, Details));
        false ->
            ?assertEqual(H1S, maps:get(<<"pci.upstream_max_link_speed_mts">>, Details)),
            ?assertEqual(H1W, maps:get(<<"pci.upstream_max_link_width">>, Details)),
            ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_speed_mts">>, Details)),
            ?assertNot(maps:is_key(<<"pci.direct_partner_max_link_width">>, Details))
    end,
    Txt = silico_gpu_normalize:format_devices(Snap),
    Clauses = parse_pci_paren_clauses(Txt),
    ExpMaxS = case EffS > CurS of true -> EffS; false -> undefined end,
    ExpMaxW = case EffW > CurW of true -> EffW; false -> undefined end,
    ?assertEqual({ExpMaxS, ExpMaxW}, maps:get(max, Clauses, {undefined, undefined})),
    ExpCardS = case DevS > EffS of true -> DevS; false -> undefined end,
    ExpCardW = case DevW > EffW of true -> DevW; false -> undefined end,
    ?assertEqual({ExpCardS, ExpCardW}, maps:get(card, Clauses, {undefined, undefined})),
    ExpShowPath =
        HigherLimiting andalso
        ((UpS < CurS orelse UpW < CurW) orelse test_bw_less({UpS, UpW}, {EffS, EffW})),
    case ExpShowPath of
        false ->
            ?assertNot(maps:is_key(path, Clauses));
        true ->
            {PathS, PathW} = maps:get(path, Clauses),
            case PathS of
                undefined ->
                    ?assertEqual(CurS, UpS),
                    ?assertEqual(undefined, ExpMaxS);
                _ ->
                    ?assertEqual(UpS, PathS)
            end,
            case PathW of
                undefined ->
                    ?assertEqual(CurW, UpW),
                    ?assertEqual(undefined, ExpMaxW);
                _ ->
                    ?assertEqual(UpW, PathW)
            end
    end.

test_bw_less({SA, WA}, {SB, WB}) ->
    {NA, DA} = test_pcie_eff(SA),
    {NB, DB} = test_pcie_eff(SB),
    SA * WA * NA * DB < SB * WB * NB * DA.

test_pcie_eff(S) when S =< 5000 -> {8, 10};
test_pcie_eff(S) when S =< 32000 -> {128, 130};
test_pcie_eff(_) -> {242, 256}.

parse_pci_paren_clauses(Txt) ->
    Str = binary_to_list(Txt),
    case string:find(Str, "pci=10de:2b85@") of
        nomatch ->
            error({missing_pci_str, Txt});
        Rest ->
            [PciSeg | _] = string:split(Rest, "  "),
            case string:split(PciSeg, " (") of
                [_] ->
                    #{};
                [_, ParenWithClose] ->
                    Paren = string:trim(ParenWithClose, trailing, ")"),
                    Parts = [string:trim(P) || P <- string:split(Paren, ",", all)],
                    lists:foldl(
                        fun(Part, Acc) ->
                            [Tag | Tokens] = string:tokens(Part, " "),
                            Key = list_to_existing_atom(Tag),
                            Acc#{Key => parse_clause_dims(Tokens, undefined, undefined)}
                        end,
                        #{},
                        Parts
                    )
            end
    end.

parse_clause_dims([], S, W) ->
    {S, W};
parse_clause_dims([[$x | WStr] | Rest], S, undefined) ->
    parse_clause_dims(Rest, S, list_to_integer(WStr));
parse_clause_dims([STok | Rest], undefined, W) ->
    Mts = silico_gpu_normalize:parse_pci_link_speed_mts(list_to_binary(string:replace(STok, "GT/s", " GT/s"))),
    true = is_integer(Mts),
    parse_clause_dims(Rest, Mts, W).
