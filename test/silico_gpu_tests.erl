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
                    %% cur_freq_khz is live DVFS state and may shift between consecutive probes;
                    %% verify presence matches and every other field is byte-for-byte identical.
                    ?assertEqual(maps:is_key(cur_freq_khz, D1), maps:is_key(cur_freq_khz, D2)),
                    ?assertEqual(maps:remove(cur_freq_khz, D1), maps:remove(cur_freq_khz, D2))
                end,
                lists:zip(NifDevs, PureDevs)
            ),
            {ok, NifCaps} = silico_gpu:capabilities(NifSnap),
            {ok, PureCaps} = silico_gpu:capabilities(PureSnap),
            ?assertEqual(NifCaps, PureCaps);
        false ->
            ok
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
    ?assertMatch({error, {invalid_method, beam}}, silico_gpu:probe(#{method => beam})),
    ?assertMatch({error, {invalid_method, bogus}}, silico_gpu:probe(#{method => bogus})).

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

to_hex(Bin) ->
    [io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Bin].

tmp_base_dir() ->
    case os:getenv("TMPDIR") of
        false -> "/tmp";
        "" -> "/tmp";
        D -> D
    end.
