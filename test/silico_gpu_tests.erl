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
            %% Unbound Intel integrated GPU (Phase 2)
            #{
                id => <<"/sys/devices/pci0000:00/0000:00:07.0">>,
                name => <<"0000:00:07.0">>,
                bus => pci,
                phase => 2,
                priority => 40,
                state => unbound,
                pci => #{slot => <<"0000:00:07.0">>, vendor_id => 16#8086, device_id => 16#a780, pci_class => 16#030000},
                details => #{<<"linux.subsystem">> => <<"pci">>}
            }
        ]
    },

    Snap = silico_gpu:normalize_raw(Raw, nif),
    Devs = maps:get(devices, Snap),
    ?assertEqual(5, length(Devs)),

    [L4, Instinct, Apu, Vfio, IntelUnbound] = Devs,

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
