-module(silico_gpu_normalize).

-export([
    normalize/2,
    capabilities/1,
    format_devices/1,
    detect_host/0,
    detect_arch/1,
    parse_pci_link_speed_mts/1,
    format_amd_gfx_version/1
]).

-define(SNAPSHOT_VSN, 1).

-spec normalize(map(), nif | pure_erlang) -> map().
normalize(Raw, Method) when is_map(Raw) ->
    HostFallback = detect_host(),
    Os = maps:get(os, Raw, maps:get(os, HostFallback)),
    Arch = maps:get(arch, Raw, maps:get(arch, HostFallback)),
    KernelRelease = opt_nonempty_bin(maps:get(kernel_release, Raw, undefined)),
    Complete = maps:get(complete, Raw, true) =:= true,
    Warnings = lists:usort([W || W <- maps:get(warnings, Raw, []), is_binary(W), byte_size(W) > 0]),
    RawDevices = maps:get(raw_devices, Raw, []),
    Devices = normalize_devices(RawDevices),
    Host = strip_undefined(#{
        os => Os,
        arch => Arch,
        kernel_release => KernelRelease
    }),
    Probe = #{
        method => Method,
        complete => Complete,
        warnings => Warnings
    },
    #{
        vsn => ?SNAPSHOT_VSN,
        probe => Probe,
        host => Host,
        devices => Devices
    }.

%% ---------------- Two-Phase Deterministic Merge & Normalization ----------------

normalize_devices(RawDevices) ->
    Phase1Sorted = sort_raw_devices([D || D <- RawDevices, maps:get(phase, D, 1) =:= 1]),
    Phase2Sorted = sort_raw_devices([D || D <- RawDevices, maps:get(phase, D, 1) =/= 1]),

    {MergedP1Raw, ClaimedSet, ClaimedList} = lists:foldl(
        fun(RawDev, {AccMap, Set0, List0}) ->
            Key = raw_dedup_key(RawDev),
            AccMap2 =
                case maps:find(Key, AccMap) of
                    {ok, Existing} -> AccMap#{Key => merge_raw_devices(Existing, RawDev)};
                    error -> AccMap#{Key => RawDev}
                end,
            AllPaths = collect_claimed_paths(RawDev),
            {Set1, List1} = lists:foldl(
                fun(P, {S, L}) ->
                    case sets:is_element(P, S) of
                        true -> {S, L};
                        false -> {sets:add_element(P, S), [P | L]}
                    end
                end,
                {Set0, List0},
                AllPaths
            ),
            {AccMap2, Set1, List1}
        end,
        {#{}, sets:new(), []},
        Phase1Sorted
    ),

    MergedAllRaw = lists:foldl(
        fun(RawDev, AccMap) ->
            Id = opt_nonempty_bin(maps:get(id, RawDev, undefined)),
            case is_claimed(Id, ClaimedSet, ClaimedList) of
                true ->
                    %% If Phase 2 shares exact id with a Phase 1 record missing PCI metadata, enrich only.
                    Key = raw_dedup_key(RawDev),
                    case maps:find(Key, AccMap) of
                        {ok, Existing} -> AccMap#{Key => merge_raw_devices(Existing, RawDev)};
                        error -> AccMap
                    end;
                false ->
                    Key = raw_dedup_key(RawDev),
                    case maps:find(Key, AccMap) of
                        {ok, Existing} -> AccMap#{Key => merge_raw_devices(Existing, RawDev)};
                        error -> AccMap#{Key => RawDev}
                    end
            end
        end,
        MergedP1Raw,
        Phase2Sorted
    ),

    Devs = [normalize_device(R) || R <- maps:values(MergedAllRaw)],
    lists:sort(
        fun(A, B) ->
            {maps:get(id, A, <<>>), maps:get(name, A, <<>>)} =<
                {maps:get(id, B, <<>>), maps:get(name, B, <<>>)}
        end,
        Devs
    ).

sort_raw_devices(List) ->
    lists:sort(
        fun(A, B) ->
            {maps:get(priority, A, 50),
             maps:get(id, A, <<>>),
             maps:get(name, A, <<>>)} =<
            {maps:get(priority, B, 50),
             maps:get(id, B, <<>>),
             maps:get(name, B, <<>>)}
        end,
        List
    ).

raw_dedup_key(Dev) ->
    case opt_nonempty_bin(maps:get(id, Dev, undefined)) of
        undefined ->
            {name, opt_nonempty_bin(maps:get(name, Dev, undefined)), maps:get(bus, Dev, unknown)};
        Id ->
            {id, Id}
    end.

collect_claimed_paths(RawDev) ->
    Extra = [
        P || P <- maps:get(claimed_paths, RawDev, []),
             is_binary(P), byte_size(P) > 0
    ],
    case opt_nonempty_bin(maps:get(id, RawDev, undefined)) of
        undefined -> Extra;
        Id -> [Id | Extra]
    end.

is_claimed(undefined, _Set, _List) ->
    false;
is_claimed(Id, Set, List) when is_binary(Id) ->
    sets:is_element(Id, Set) orelse
        lists:any(
            fun(Claimed) ->
                CLen = byte_size(Claimed),
                byte_size(Id) > CLen andalso
                    binary:part(Id, 0, CLen) =:= Claimed andalso
                    binary:at(Id, CLen) =:= $/
            end,
            List
        ).

%% Merge two raw records for the same physical GPU; A has higher or equal priority than B.
merge_raw_devices(A, B) ->
    {DevPath, Accessible} = pick_device_path(A, B),
    Groups = lists:usort(maps:get(iommu_groups, A, []) ++ maps:get(iommu_groups, B, [])),
    Details = maps:merge(maps:get(details, B, #{}), maps:get(details, A, #{})),
    Roles = lists:usort(maps:get(roles, A, []) ++ maps:get(roles, B, [])),
    Pci = merge_opt_map(maps:get(pci, A, undefined), maps:get(pci, B, undefined)),
    Base = #{
        id => first_defined([opt_nonempty_bin(maps:get(id, A, undefined)), opt_nonempty_bin(maps:get(id, B, undefined))]),
        name => pick_name(A, B),
        vendor => first_defined([opt_nonempty_bin(maps:get(vendor, A, undefined)), opt_nonempty_bin(maps:get(vendor, B, undefined))]),
        family => first_defined([opt_nonempty_bin(maps:get(family, A, undefined)), opt_nonempty_bin(maps:get(family, B, undefined))]),
        architecture => first_defined([opt_nonempty_bin(maps:get(architecture, A, undefined)), opt_nonempty_bin(maps:get(architecture, B, undefined))]),
        model => first_defined([opt_nonempty_bin(maps:get(model, A, undefined)), opt_nonempty_bin(maps:get(model, B, undefined))]),
        kind => pick_known_atom(maps:get(kind, A, unknown), maps:get(kind, B, unknown)),
        bus => pick_known_atom(maps:get(bus, A, unknown), maps:get(bus, B, unknown)),
        roles => Roles,
        driver => first_defined([opt_nonempty_bin(maps:get(driver, A, undefined)), opt_nonempty_bin(maps:get(driver, B, undefined))]),
        driver_version => first_defined([opt_nonempty_bin(maps:get(driver_version, A, undefined)), opt_nonempty_bin(maps:get(driver_version, B, undefined))]),
        state => pick_known_atom(maps:get(state, A, unknown), maps:get(state, B, unknown)),
        device_path => DevPath,
        accessible => Accessible,
        memory_model => pick_known_atom(maps:get(memory_model, A, unknown), maps:get(memory_model, B, unknown)),
        vram_bytes => first_defined([opt_pos_int(maps:get(vram_bytes, A, undefined)), opt_pos_int(maps:get(vram_bytes, B, undefined))]),
        compute_units => first_defined([opt_pos_int(maps:get(compute_units, A, undefined)), opt_pos_int(maps:get(compute_units, B, undefined))]),
        min_freq_khz => first_defined([opt_pos_int(maps:get(min_freq_khz, A, undefined)), opt_pos_int(maps:get(min_freq_khz, B, undefined))]),
        max_freq_khz => first_defined([opt_pos_int(maps:get(max_freq_khz, A, undefined)), opt_pos_int(maps:get(max_freq_khz, B, undefined))]),
        cur_freq_khz => first_defined([opt_pos_int(maps:get(cur_freq_khz, A, undefined)), opt_pos_int(maps:get(cur_freq_khz, B, undefined))]),
        numa_node => first_defined([opt_non_neg_int(maps:get(numa_node, A, undefined)), opt_non_neg_int(maps:get(numa_node, B, undefined))]),
        iommu_groups => Groups,
        pci => Pci,
        details => Details
    },
    strip_undefined(Base).

merge_opt_map(A, B) when is_map(A), is_map(B) -> maps:merge(B, A);
merge_opt_map(A, _) when is_map(A) -> A;
merge_opt_map(_, B) when is_map(B) -> B;
merge_opt_map(_, _) -> undefined.

pick_name(A, B) ->
    NA = opt_nonempty_bin(maps:get(name, A, undefined)),
    NB = opt_nonempty_bin(maps:get(name, B, undefined)),
    case {NA, NB} of
        {undefined, N} -> N;
        {N, undefined} -> N;
        {N1, N2} ->
            case name_rank(N1) =< name_rank(N2) of
                true -> N1;
                false -> N2
            end
    end.

name_rank(<<"nvidia", _/binary>>) -> 1;
name_rank(<<"mali", _/binary>>) -> 1;
name_rank(<<"kgsl", _/binary>>) -> 1;
name_rank(<<"nvhost", _/binary>>) -> 1;
name_rank(<<"renderD", _/binary>>) -> 2;
name_rank(<<"card", _/binary>>) -> 3;
name_rank(<<"kfd", _/binary>>) -> 4;
name_rank(_) -> 2.

pick_device_path(A, B) ->
    PA = opt_nonempty_bin(maps:get(device_path, A, undefined)),
    PB = opt_nonempty_bin(maps:get(device_path, B, undefined)),
    case {PA, PB} of
        {undefined, undefined} -> {undefined, undefined};
        {P, undefined} -> {P, maps:get(accessible, A, undefined)};
        {undefined, P} -> {P, maps:get(accessible, B, undefined)};
        {P1, P2} ->
            case dev_path_rank(P1) =< dev_path_rank(P2) of
                true -> {P1, maps:get(accessible, A, undefined)};
                false -> {P2, maps:get(accessible, B, undefined)}
            end
    end.

dev_path_rank(<<"/dev/nvidia", _/binary>>) -> 1;
dev_path_rank(<<"/dev/mali", _/binary>>) -> 1;
dev_path_rank(<<"/dev/kgsl", _/binary>>) -> 1;
dev_path_rank(<<"/dev/nvhost", _/binary>>) -> 1;
dev_path_rank(<<"/dev/dri/renderD", _/binary>>) -> 2;
dev_path_rank(<<"/dev/dri/card", _/binary>>) -> 3;
dev_path_rank(_) -> 2.

pick_known_atom(unknown, B) -> B;
pick_known_atom(undefined, B) -> B;
pick_known_atom(A, _B) -> A.

normalize_device(Raw) ->
    Pci = normalize_pci(maps:get(pci, Raw, undefined)),
    Details = sanitize_details(maps:get(details, Raw, #{})),
    Driver = opt_nonempty_bin(maps:get(driver, Raw, undefined)),
    DriverVersion = opt_nonempty_bin(maps:get(driver_version, Raw, undefined)),
    Bus0 = normalize_bus(maps:get(bus, Raw, unknown)),
    Bus =
        case {Bus0, Pci} of
            {unknown, M} when is_map(M) -> pci;
            _ -> Bus0
        end,

    {InfVendor, InfFamily, InfKind, InfMem, InfRoles} =
        classify_gpu(Raw, Bus, Pci, Driver, Details),

    Vendor = first_defined([opt_nonempty_bin(maps:get(vendor, Raw, undefined)), InfVendor]),
    Family = first_defined([opt_nonempty_bin(maps:get(family, Raw, undefined)), InfFamily]),
    Architecture = opt_nonempty_bin(maps:get(architecture, Raw, undefined)),
    Model = opt_nonempty_bin(maps:get(model, Raw, undefined)),
    Kind = pick_known_atom(normalize_kind(maps:get(kind, Raw, unknown)), InfKind),
    MemoryModel = pick_known_atom(normalize_memory_model(maps:get(memory_model, Raw, unknown)), InfMem),
    Details1 = maybe_tag_nvidia_c2c(Family, Pci, Details),

    RawRoles = normalize_roles(maps:get(roles, Raw, [])),
    Roles =
        case RawRoles of
            [] -> InfRoles;
            _ -> RawRoles
        end,

    State0 = normalize_state(maps:get(state, Raw, unknown)),
    State = infer_state(State0, Driver, Pci),

    %% Invariant: accessible is present if and only if device_path is present.
    DevPath = opt_nonempty_bin(maps:get(device_path, Raw, undefined)),
    Accessible =
        case DevPath of
            undefined ->
                undefined;
            _ ->
                case maps:get(accessible, Raw, undefined) of
                    true -> true;
                    false -> false;
                    _ -> undefined
                end
        end,

    %% Invariant: vram_bytes is ONLY populated for dedicated memory GPUs.
    VramBytes =
        case MemoryModel of
            dedicated -> opt_pos_int(maps:get(vram_bytes, Raw, undefined));
            _ -> undefined
        end,

    IommuGroups = lists:usort([
        G || G <- maps:get(iommu_groups, Raw, []),
             is_integer(G), G >= 0
    ]),

    strip_undefined(#{
        id => opt_nonempty_bin(maps:get(id, Raw, undefined)),
        name => first_defined([opt_nonempty_bin(maps:get(name, Raw, undefined)), <<"unknown">>]),
        vendor => Vendor,
        family => Family,
        architecture => Architecture,
        model => Model,
        kind => Kind,
        bus => Bus,
        roles => Roles,
        driver => Driver,
        driver_version => DriverVersion,
        state => State,
        device_path => DevPath,
        accessible => Accessible,
        memory_model => MemoryModel,
        vram_bytes => VramBytes,
        compute_units => opt_pos_int(maps:get(compute_units, Raw, undefined)),
        min_freq_khz => opt_pos_int(maps:get(min_freq_khz, Raw, undefined)),
        max_freq_khz => opt_pos_int(maps:get(max_freq_khz, Raw, undefined)),
        cur_freq_khz => opt_pos_int(maps:get(cur_freq_khz, Raw, undefined)),
        numa_node => opt_non_neg_int(maps:get(numa_node, Raw, undefined)),
        iommu_groups => IommuGroups,
        pci => Pci,
        details => Details1
    }).

normalize_kind(integrated) -> integrated;
normalize_kind(discrete) -> discrete;
normalize_kind(virtual) -> virtual;
normalize_kind(_) -> unknown.

normalize_bus(soc) -> soc;
normalize_bus(pci) -> pci;
normalize_bus(virtual) -> virtual;
normalize_bus(_) -> unknown.

normalize_state(ready) -> ready;
normalize_state(passthrough) -> passthrough;
normalize_state(unbound) -> unbound;
normalize_state(offline) -> offline;
normalize_state(_) -> unknown.

normalize_memory_model(dedicated) -> dedicated;
normalize_memory_model(unified) -> unified;
normalize_memory_model(_) -> unknown.

normalize_roles(Roles) when is_list(Roles) ->
    lists:usort([R || R <- Roles, R =:= compute orelse R =:= graphics]);
normalize_roles(_) ->
    [].

infer_state(unknown, <<"vfio-pci">>, _Pci) -> passthrough;
infer_state(unknown, <<"pci-stub">>, _Pci) -> passthrough;
infer_state(unknown, undefined, M) when is_map(M) -> unbound;
infer_state(S, _Driver, _Pci) -> S.

%% ---------------- Hardware / Driver Classification ----------------

classify_gpu(Raw, Bus, Pci, Driver, Details) ->
    IoClass = maps:get(<<"iokit.class">>, Details, undefined),
    DtCompat = maps:get(<<"dt.compatible">>, Details, undefined),
    AcpiHid = maps:get(<<"acpi.hid">>, Details, undefined),
    AmdApuHint =
        case maps:get(<<"amdgpu.is_apu">>, Details, undefined) of
            true ->
                true;
            false ->
                false;
            _ ->
                KfdCpuCores = maps:get(<<"kfd.cpu_cores_count">>, Details, 0),
                DrmVram = maps:get(<<"amdgpu.vram_total_bytes">>, Details, 0),
                KfdLocalMem = maps:get(<<"kfd.local_mem_bytes">>, Details, 0),
                (is_integer(KfdCpuCores) andalso KfdCpuCores > 0) orelse
                    (is_integer(DrmVram) andalso DrmVram > 0 andalso
                     is_integer(KfdLocalMem) andalso KfdLocalMem > DrmVram)
        end,

    {Vendor, Family} = classify_vendor_family(IoClass, Pci, Driver, DtCompat, AcpiHid),
    Kind = classify_kind(IoClass, Bus, Pci, Driver, Family, AmdApuHint, Raw, Details),
    Mem = classify_memory_model(Kind, Family, Pci, Raw, Details),
    Roles = classify_roles(Pci, Driver, Family, Kind, opt_nonempty_bin(maps:get(model, Raw, undefined))),
    {Vendor, Family, Kind, Mem, Roles}.

classify_vendor_family(<<"AppleParavirtGPU">>, _Pci, _Drv, _Dt, _Acpi) ->
    {<<"Apple">>, <<"paravirt-gpu">>};
classify_vendor_family(<<"AGXAccelerator", _/binary>>, _Pci, _Drv, _Dt, _Acpi) ->
    {<<"Apple">>, <<"agx">>};
classify_vendor_family(<<"AMDRadeon", _/binary>>, _Pci, _Drv, _Dt, _Acpi) ->
    {<<"AMD">>, <<"amdgpu">>};
classify_vendor_family(<<"Intel", _/binary>>, _Pci, _Drv, _Dt, _Acpi) ->
    {<<"Intel">>, <<"intel-gpu">>};
classify_vendor_family(<<"nvAccelerator", _/binary>>, _Pci, _Drv, _Dt, _Acpi) ->
    {<<"NVIDIA">>, <<"nvidia">>};
classify_vendor_family(_IoClass, Pci, Driver, DtCompat, AcpiHid) ->
    case classify_by_driver(Driver) of
        {ok, VF} ->
            VF;
        error ->
            case classify_by_pci_vendor(Pci) of
                {ok, VF} ->
                    VF;
                error ->
                    classify_by_fw(DtCompat, AcpiHid)
            end
    end.

classify_by_driver(<<"nvidia">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"nouveau">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"nova">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"NovaCore">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"nova-core">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"nova_core">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"nova_drm">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"Nova.Nova">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"nova-drm.nova-drm">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"gk20a">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"nvgpu">>) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_driver(<<"amdgpu">>) -> {ok, {<<"AMD">>, <<"amdgpu">>}};
classify_by_driver(<<"radeon">>) -> {ok, {<<"AMD">>, <<"amdgpu">>}};
classify_by_driver(<<"i915">>) -> {ok, {<<"Intel">>, <<"intel-gpu">>}};
classify_by_driver(<<"xe">>) -> {ok, {<<"Intel">>, <<"intel-gpu">>}};
classify_by_driver(<<"asahi">>) -> {ok, {<<"Apple">>, <<"agx">>}};
classify_by_driver(<<"panthor">>) -> {ok, {<<"Arm">>, <<"mali">>}};
classify_by_driver(<<"panfrost">>) -> {ok, {<<"Arm">>, <<"mali">>}};
classify_by_driver(<<"lima">>) -> {ok, {<<"Arm">>, <<"mali">>}};
classify_by_driver(<<"mali_kbase">>) -> {ok, {<<"Arm">>, <<"mali">>}};
classify_by_driver(<<"mali">>) -> {ok, {<<"Arm">>, <<"mali">>}};
classify_by_driver(<<"adreno">>) -> {ok, {<<"Qualcomm">>, <<"adreno">>}};
classify_by_driver(<<"msm">>) -> {ok, {<<"Qualcomm">>, <<"adreno">>}};
classify_by_driver(<<"kgsl-3d">>) -> {ok, {<<"Qualcomm">>, <<"adreno">>}};
classify_by_driver(<<"kgsl">>) -> {ok, {<<"Qualcomm">>, <<"adreno">>}};
classify_by_driver(<<"v3d">>) -> {ok, {<<"Broadcom">>, <<"videocore">>}};
classify_by_driver(<<"vc4">>) -> {ok, {<<"Broadcom">>, <<"videocore">>}};
classify_by_driver(<<"vc4-drm">>) -> {ok, {<<"Broadcom">>, <<"videocore">>}};
classify_by_driver(<<"etnaviv">>) -> {ok, {<<"Vivante">>, <<"vivante">>}};
classify_by_driver(<<"powervr">>) -> {ok, {<<"Imagination">>, <<"powervr">>}};
classify_by_driver(<<"pvrsrvkm">>) -> {ok, {<<"Imagination">>, <<"powervr">>}};
classify_by_driver(<<"virtio_gpu">>) -> {ok, {<<"VirtIO">>, <<"virtio-gpu">>}};
classify_by_driver(<<"virtio-pci">>) -> {ok, {<<"VirtIO">>, <<"virtio-gpu">>}};
classify_by_driver(<<"vmwgfx">>) -> {ok, {<<"VMware">>, <<"vmwgfx">>}};
classify_by_driver(_) -> error.

classify_by_pci_vendor(#{vendor_id := 16#10de}) -> {ok, {<<"NVIDIA">>, <<"nvidia">>}};
classify_by_pci_vendor(#{vendor_id := 16#1002}) -> {ok, {<<"AMD">>, <<"amdgpu">>}};
classify_by_pci_vendor(#{vendor_id := 16#8086}) -> {ok, {<<"Intel">>, <<"intel-gpu">>}};
classify_by_pci_vendor(#{vendor_id := 16#106b, device_id := 16#eeee}) -> {ok, {<<"Apple">>, <<"paravirt-gpu">>}};
classify_by_pci_vendor(#{vendor_id := 16#106b}) -> {ok, {<<"Apple">>, <<"agx">>}};
classify_by_pci_vendor(#{vendor_id := 16#1af4}) -> {ok, {<<"VirtIO">>, <<"virtio-gpu">>}};
classify_by_pci_vendor(#{vendor_id := 16#15ad}) -> {ok, {<<"VMware">>, <<"vmwgfx">>}};
classify_by_pci_vendor(_) -> error.

classify_by_fw(DtCompat, AcpiHid) ->
    case DtCompat of
        <<"apple,", _/binary>> -> {<<"Apple">>, <<"agx">>};
        <<"arm,mali", _/binary>> -> {<<"Arm">>, <<"mali">>};
        <<"qcom,adreno", _/binary>> -> {<<"Qualcomm">>, <<"adreno">>};
        <<"brcm,", _/binary>> -> {<<"Broadcom">>, <<"videocore">>};
        <<"nvidia,", _/binary>> -> {<<"NVIDIA">>, <<"nvidia">>};
        <<"vivante,", _/binary>> -> {<<"Vivante">>, <<"vivante">>};
        <<"img,", _/binary>> -> {<<"Imagination">>, <<"powervr">>};
        _ ->
            case AcpiHid of
                <<"CIXH5000">> -> {<<"Arm">>, <<"mali">>};
                _ -> {undefined, undefined}
            end
    end.

classify_kind(<<"AppleParavirtGPU">>, _Bus, _Pci, _Drv, _Fam, _Apu, _Raw, _Details) ->
    virtual;
classify_kind(_Io, _Bus, _Pci, _Drv, <<"paravirt-gpu">>, _Apu, _Raw, _Details) ->
    virtual;
classify_kind(_Io, _Bus, _Pci, _Drv, <<"virtio-gpu">>, _Apu, _Raw, _Details) ->
    virtual;
classify_kind(_Io, _Bus, _Pci, _Drv, <<"vmwgfx">>, _Apu, _Raw, _Details) ->
    virtual;
classify_kind(_Io, virtual, _Pci, _Drv, _Fam, _Apu, _Raw, _Details) ->
    virtual;
classify_kind(_Io, soc, _Pci, _Drv, _Fam, _Apu, _Raw, _Details) ->
    integrated;
classify_kind(_Io, pci, Pci, _Drv, <<"nvidia">>, _Apu, _Raw, Details) ->
    IsZeroFbIgpu =
        is_nvidia_pci_igpu_id(Pci) orelse
            maps:get(<<"nvidia.tegra_igpu">>, Details, false) =:= true orelse
            maps:get(<<"nvidia.has_devfreq">>, Details, false) =:= true,
    case IsZeroFbIgpu of
        true -> integrated;
        false -> discrete
    end;
classify_kind(_Io, pci, _Pci, _Drv, <<"amdgpu">>, true, _Raw, _Details) ->
    integrated;
classify_kind(_Io, pci, _Pci, _Drv, <<"amdgpu">>, false, _Raw, _Details) ->
    discrete;
classify_kind(_Io, pci, Pci, _Drv, <<"intel-gpu">>, _Apu, Raw, Details) ->
    ExplicitDisc =
        maps:get(<<"intel.is_discrete">>, Details, false) =:= true orelse
            opt_pos_int(maps:get(vram_bytes, Raw, undefined)) =/= undefined,
    case ExplicitDisc of
        true ->
            discrete;
        false ->
            case is_linux_non_rc_intel_pci(maps:get(id, Raw, undefined), Pci) of
                true -> discrete;
                false -> integrated
            end
    end;
classify_kind(_Io, _Bus, _Pci, _Drv, <<"agx">>, _Apu, _Raw, _Details) ->
    integrated;
classify_kind(_Io, _Bus, _Pci, _Drv, _Fam, _Apu, _Raw, _Details) ->
    unknown.

is_nvidia_pci_igpu_id(#{device_id := Did})
  when Did =:= 16#2b00; Did =:= 16#3400; Did =:= 16#2e12 ->
    true;
is_nvidia_pci_igpu_id(_) ->
    false.

maybe_tag_nvidia_c2c(<<"nvidia">>, #{device_id := Did}, Details) when is_integer(Did) ->
    IsC2c =
        (Did >= 16#2340 andalso Did =< 16#237f) orelse
        (Did >= 16#2940 andalso Did =< 16#297f) orelse
        (Did >= 16#31c0 andalso Did =< 16#31ff) orelse
        Did =:= 16#31a1 orelse
        (Did >= 16#3040 andalso Did =< 16#307f) orelse
        (Did >= 16#30c0 andalso Did =< 16#30ff),
    case IsC2c of
        true -> Details#{<<"nvidia.c2c_coherent">> => true};
        false -> Details
    end;
maybe_tag_nvidia_c2c(_, _, Details) ->
    Details.

%% On bare-metal Linux, an Intel iGPU is always root-complex integrated at
%% /sys/devices/pci0000:00/0000:00:02.<fn> (no upstream PCIe bridge).
is_linux_non_rc_intel_pci(<<"/sys/devices/pci", _/binary>> = Id, _Pci) ->
    case binary:split(Id, <<"/">>, [global]) of
        [<<>>, <<"sys">>, <<"devices">>, <<"pci0000:00">>, <<"0000:00:02.", _/binary>>] ->
            false;
        _ ->
            true
    end;
is_linux_non_rc_intel_pci(_, #{slot := <<"0000:00:02.", _/binary>>}) ->
    false;
is_linux_non_rc_intel_pci(_, #{slot := Slot}) when is_binary(Slot), byte_size(Slot) > 0 ->
    true;
is_linux_non_rc_intel_pci(_, _) ->
    false.

classify_memory_model(integrated, _Family, _Pci, _Raw, _Details) ->
    unified;
classify_memory_model(discrete, _Family, _Pci, _Raw, _Details) ->
    dedicated;
classify_memory_model(virtual, _Family, _Pci, _Raw, _Details) ->
    unknown;
classify_memory_model(_, _Family, _Pci, Raw, _Details) ->
    case opt_pos_int(maps:get(vram_bytes, Raw, undefined)) of
        undefined -> unknown;
        _ -> dedicated
    end.

classify_roles(Pci, Driver, Family, Kind, Model) ->
    PciBaseSub =
        case Pci of
            #{pci_class := C} when is_integer(C) -> (C bsr 8) band 16#ffff;
            _ -> undefined
        end,
    case PciBaseSub of
        16#0302 ->
            %% 3D controller: datacenter compute cards are compute-only, while
            %% Optimus laptop GeForce GPUs also serve graphics via PRIME offload.
            case is_graphics_3d_controller_model(Model) of
                true -> [compute, graphics];
                false -> [compute]
            end;
        16#0380 ->
            %% Intel iGPUs report 0x0380 when not boot VGA; headless datacenter cards are compute-only.
            case {Family, Kind} of
                {<<"intel-gpu">>, integrated} -> [compute, graphics];
                _ -> [compute]
            end;
        _ ->
            case {Driver, Family} of
                {<<"lima">>, _} -> [graphics];
                {<<"vc4">>, _} -> [graphics];
                {<<"vc4-drm">>, _} -> [graphics];
                _ -> [compute, graphics]
            end
    end.

is_graphics_3d_controller_model(Model) when is_binary(Model) ->
    Lower = string:lowercase(binary_to_list(Model)),
    string:find(Lower, "geforce") =/= nomatch orelse
        string:find(Lower, "laptop") =/= nomatch orelse
        string:find(Lower, "mobile") =/= nomatch orelse
        string:find(Lower, "max-q") =/= nomatch;
is_graphics_3d_controller_model(_) ->
    false.

%% ---------------- PCI & AMD GFX Helpers ----------------

normalize_pci(M) when is_map(M) ->
    CurSpeed =
        case opt_pos_int(maps:get(current_link_speed_mts, M, undefined)) of
            undefined -> parse_pci_link_speed_mts(maps:get(current_link_speed_raw, M, undefined));
            V -> V
        end,
    MaxSpeed =
        case opt_pos_int(maps:get(max_link_speed_mts, M, undefined)) of
            undefined -> parse_pci_link_speed_mts(maps:get(max_link_speed_raw, M, undefined));
            V2 -> V2
        end,
    Norm = strip_undefined(#{
        slot => opt_nonempty_bin(maps:get(slot, M, undefined)),
        vendor_id => opt_non_neg_int(maps:get(vendor_id, M, undefined)),
        device_id => opt_non_neg_int(maps:get(device_id, M, undefined)),
        subsystem_vendor_id => opt_non_neg_int(maps:get(subsystem_vendor_id, M, undefined)),
        subsystem_device_id => opt_non_neg_int(maps:get(subsystem_device_id, M, undefined)),
        revision => opt_non_neg_int(maps:get(revision, M, undefined)),
        pci_class => opt_non_neg_int(maps:get(pci_class, M, undefined)),
        current_link_speed_mts => CurSpeed,
        current_link_width => opt_pci_link_width(maps:get(current_link_width, M, undefined)),
        max_link_speed_mts => MaxSpeed,
        max_link_width => opt_pci_link_width(maps:get(max_link_width, M, undefined))
    }),
    case map_size(Norm) of
        0 -> undefined;
        _ -> Norm
    end;
normalize_pci(_) ->
    undefined.

-spec parse_pci_link_speed_mts(term()) -> pos_integer() | undefined.
parse_pci_link_speed_mts(Bin) when is_binary(Bin) ->
    Str = string:trim(binary_to_list(Bin)),
    case string:tokens(Str, " \t") of
        [NumStr, Unit | _] ->
            LowerUnit = string:lowercase(Unit),
            case {parse_decimal_scaled(NumStr, 1000), LowerUnit} of
                {{ok, Mts}, "gt/s"} when Mts > 0 -> Mts;
                {{ok, Mts}, "mt/s"} when Mts > 0 -> Mts div 1000;
                _ -> undefined
            end;
        _ ->
            undefined
    end;
parse_pci_link_speed_mts(_) ->
    undefined.

%% Format AMD KFD gfx_target_version (maj*10000 + min*100 + step, step 10..15 -> hex a..f).
-spec format_amd_gfx_version(integer()) -> binary() | undefined.
format_amd_gfx_version(V) when is_integer(V), V >= 10000 ->
    Maj = V div 10000,
    Min = (V div 100) rem 100,
    Step = V rem 100,
    case Step =< 15 of
        true ->
            StepStr = string:lowercase(integer_to_list(Step, 16)),
            iolist_to_binary(io_lib:format("gfx~B~B~s", [Maj, Min, StepStr]));
        false ->
            undefined
    end;
format_amd_gfx_version(_) ->
    undefined.

parse_decimal_scaled(Str, Scale) ->
    case string:split(Str, ".") of
        [IntPart] ->
            try list_to_integer(IntPart) of
                I when I >= 0 -> {ok, I * Scale};
                _ -> error
            catch
                _:_ -> error
            end;
        [IntPart, FracPart] ->
            try {list_to_integer(IntPart), list_to_integer(FracPart)} of
                {I, F} when I >= 0, F >= 0, length(FracPart) >= 1, length(FracPart) =< 6 ->
                    Denom = pow10(length(FracPart)),
                    {ok, I * Scale + (F * Scale) div Denom};
                _ ->
                    error
            catch
                _:_ -> error
            end;
        _ ->
            error
    end.

pow10(0) -> 1;
pow10(N) -> 10 * pow10(N - 1).

%% ---------------- Details Sanitization (Closed Value Type) ----------------

sanitize_details(Map) when is_map(Map) ->
    maps:fold(
        fun(K, V, Acc) ->
            case is_binary(K) andalso byte_size(K) > 0 of
                true ->
                    case sanitize_detail_value(V) of
                        {ok, Clean} -> Acc#{K => Clean};
                        error -> Acc
                    end;
                false ->
                    Acc
            end
        end,
        #{},
        Map
    );
sanitize_details(_) ->
    #{}.

sanitize_detail_value(V) when is_binary(V), byte_size(V) > 0 -> {ok, V};
sanitize_detail_value(V) when is_integer(V) -> {ok, V};
sanitize_detail_value(V) when is_boolean(V) -> {ok, V};
sanitize_detail_value(List) when is_list(List), List =/= [] ->
    case lists:all(fun(E) -> is_binary(E) andalso byte_size(E) > 0 end, List) of
        true ->
            {ok, lists:sort(List)};
        false ->
            case lists:all(fun is_integer/1, List) of
                true -> {ok, lists:sort(List)};
                false -> error
            end
    end;
sanitize_detail_value(_) ->
    error.

%% ---------------- Open Namespaced Capabilities Projection ----------------

-spec capabilities(map()) -> map().
capabilities(#{probe := Probe, devices := Devices}) ->
    ReadyCount = length([D || D <- Devices, maps:get(state, D, unknown) =:= ready]),
    AccessibleCount = length([D || D <- Devices, maps:get(accessible, D, false) =:= true]),
    Vendors = unique_opt_bins(vendor, Devices),
    Families = unique_opt_bins(family, Devices),
    Kinds = lists:usort([atom_to_binary(maps:get(kind, D, unknown), utf8) || D <- Devices]),
    Buses = lists:usort([atom_to_binary(maps:get(bus, D, unknown), utf8) || D <- Devices]),
    Roles = lists:usort([
        atom_to_binary(R, utf8)
        || D <- Devices,
           R <- maps:get(roles, D, [])
    ]),
    Drivers = unique_opt_bins(driver, Devices),
    HasUnified = lists:any(fun(D) -> maps:get(memory_model, D, unknown) =:= unified end, Devices),
    DedicatedDevs = [D || D <- Devices, maps:get(memory_model, D, unknown) =:= dedicated],
    HasDedicated = DedicatedDevs =/= [],
    Base = #{
        <<"gpu.count">> => length(Devices),
        <<"gpu.ready_count">> => ReadyCount,
        <<"gpu.accessible_count">> => AccessibleCount,
        <<"gpu.vendors">> => Vendors,
        <<"gpu.families">> => Families,
        <<"gpu.kinds">> => Kinds,
        <<"gpu.buses">> => Buses,
        <<"gpu.roles">> => Roles,
        <<"gpu.drivers">> => Drivers,
        <<"gpu.has_unified_memory">> => HasUnified,
        <<"gpu.has_dedicated_vram">> => HasDedicated,
        <<"gpu.probe_complete">> => maps:get(complete, Probe, true) =:= true
    },
    case DedicatedDevs =/= [] andalso lists:all(fun(D) -> is_integer(maps:get(vram_bytes, D, undefined)) end, DedicatedDevs) of
        true ->
            TotalVram = lists:sum([maps:get(vram_bytes, D) || D <- DedicatedDevs]),
            Base#{<<"gpu.dedicated_vram_bytes">> => TotalVram};
        false ->
            Base
    end.

unique_opt_bins(Key, Devices) ->
    lists:usort(lists:filtermap(
        fun(D) ->
            case maps:get(Key, D, undefined) of
                B when is_binary(B), byte_size(B) > 0 -> {true, B};
                _ -> false
            end
        end,
        Devices
    )).

%% ---------------- Formatted Human Summary ----------------

-spec format_devices(map()) -> binary().
format_devices(#{probe := Probe, host := Host, devices := Devices}) ->
    Header = io_lib:format(
        "Silico.GPU (~s/~s, method=~s, devices=~B)~n",
        [
            maps:get(os, Host, unknown),
            maps:get(arch, Host, unknown),
            maps:get(method, Probe, pure_erlang),
            length(Devices)
        ]
    ),
    Body =
        case Devices of
            [] ->
                ["  (no GPU devices detected)\n"];
            _ ->
                [
                    format_device_line(Idx, Dev)
                    || {Idx, Dev} <- lists:zip(lists:seq(0, length(Devices) - 1), Devices)
                ]
        end,
    iolist_to_binary([Header | Body]).

format_device_line(Idx, Dev) ->
    Name = maps:get(name, Dev, <<"unknown">>),
    Ident = format_identity(Dev),
    Parts = lists:filter(
        fun(S) -> S =/= "" end,
        [
            "kind=" ++ atom_to_list(maps:get(kind, Dev, unknown)),
            "bus=" ++ atom_to_list(maps:get(bus, Dev, unknown)),
            format_opt_roles(maps:get(roles, Dev, [])),
            format_opt_mem(
                maps:get(memory_model, Dev, unknown),
                maps:get(vram_bytes, Dev, undefined)
            ),
            format_opt_cu(maps:get(compute_units, Dev, undefined)),
            format_opt_freq(
                maps:get(min_freq_khz, Dev, undefined),
                maps:get(max_freq_khz, Dev, undefined),
                maps:get(cur_freq_khz, Dev, undefined)
            ),
            format_opt_dev_path(
                maps:get(device_path, Dev, undefined),
                maps:get(accessible, Dev, undefined)
            ),
            format_opt_pci(maps:get(pci, Dev, undefined)),
            "state=" ++ atom_to_list(maps:get(state, Dev, unknown)),
            format_opt_driver(
                maps:get(driver, Dev, undefined),
                maps:get(driver_version, Dev, undefined)
            )
        ]
    ),
    io_lib:format("  [~B] ~s  ~s  ~s~n", [Idx, Name, Ident, string:join(Parts, "  ")]).

format_identity(Dev) ->
    Vendor = maps:get(vendor, Dev, undefined),
    Family = maps:get(family, Dev, undefined),
    Arch = maps:get(architecture, Dev, undefined),
    Model = maps:get(model, Dev, undefined),
    Base =
        case {Vendor, Family} of
            {undefined, undefined} -> "unknown";
            {V, undefined} -> binary_to_list(V);
            {undefined, F} -> binary_to_list(F);
            {V, F} -> binary_to_list(V) ++ " / " ++ binary_to_list(F)
        end,
    Extra = lists:filter(
        fun(S) -> S =/= "" end,
        [
            case Arch of undefined -> ""; A -> "arch=" ++ binary_to_list(A) end,
            case Model of undefined -> ""; M -> binary_to_list(M) end
        ]
    ),
    case Extra of
        [] -> Base;
        _ -> Base ++ " (" ++ string:join(Extra, ", ") ++ ")"
    end.

format_opt_roles([]) ->
    "";
format_opt_roles(Roles) ->
    "roles=" ++ string:join([atom_to_list(R) || R <- Roles], ",").

format_opt_mem(dedicated, Bytes) when is_integer(Bytes), Bytes > 0 ->
    Mib = Bytes div (1024 * 1024),
    case Mib >= 1024 andalso (Mib rem 1024) =:= 0 of
        true -> lists:flatten(io_lib:format("mem=dedicated (~BGiB)", [Mib div 1024]));
        false -> lists:flatten(io_lib:format("mem=dedicated (~BMiB)", [Mib]))
    end;
format_opt_mem(Mem, _) ->
    "mem=" ++ atom_to_list(Mem).

format_opt_cu(N) when is_integer(N), N > 0 ->
    "cu=" ++ integer_to_list(N);
format_opt_cu(_) ->
    "".

format_opt_freq(MinK, MaxK, CurK) ->
    case {MinK, MaxK, CurK} of
        {Min, Max, _} when is_integer(Min), is_integer(Max), Min > 0, Max >= Min ->
            lists:flatten(io_lib:format("freq=~B-~BMHz", [round(Min / 1000), round(Max / 1000)]));
        {_, Max, _} when is_integer(Max), Max > 0 ->
            lists:flatten(io_lib:format("max=~BMHz", [round(Max / 1000)]));
        {_, _, Cur} when is_integer(Cur), Cur > 0 ->
            lists:flatten(io_lib:format("cur=~BMHz", [round(Cur / 1000)]));
        _ ->
            ""
    end.

format_opt_dev_path(undefined, _) ->
    "";
format_opt_dev_path(Path, true) ->
    "dev=" ++ binary_to_list(Path) ++ " (rw)";
format_opt_dev_path(Path, false) ->
    "dev=" ++ binary_to_list(Path) ++ " (no-rw)";
format_opt_dev_path(Path, _) ->
    "dev=" ++ binary_to_list(Path).

format_opt_pci(#{vendor_id := V, device_id := D} = Pci) ->
    IdStr = lists:flatten(io_lib:format("~4.16.0b:~4.16.0b", [V, D])),
    Link =
        case {maps:get(current_link_speed_mts, Pci, undefined), maps:get(current_link_width, Pci, undefined)} of
            {S, W} when is_integer(S), is_integer(W) ->
                lists:flatten(io_lib:format("@~.1fGT/s x~B", [S / 1000.0, W]));
            _ ->
                ""
        end,
    "pci=" ++ IdStr ++ Link;
format_opt_pci(_) ->
    "".

format_opt_driver(undefined, _) ->
    "";
format_opt_driver(Drv, undefined) ->
    "driver=" ++ binary_to_list(Drv);
format_opt_driver(Drv, Ver) ->
    "driver=" ++ binary_to_list(Drv) ++ " " ++ binary_to_list(Ver).

%% ---------------- Host Detection & Generic Helpers ----------------

-spec detect_host() -> #{os := atom(), arch := atom()}.
detect_host() ->
    SysArch =
        try erlang:system_info(system_architecture) of
            S -> S
        catch
            _:_ -> "unknown"
        end,
    {Arch, IsWasm} = detect_arch(SysArch),
    Os = detect_os(IsWasm),
    #{os => Os, arch => Arch}.

-spec detect_arch(string()) -> {atom(), boolean()}.
detect_arch(SysArch) ->
    Lower = string:lowercase(SysArch),
    case {has_sub(Lower, "wasm64"), has_sub(Lower, "wasm32") orelse has_sub(Lower, "wasm")} of
        {true, _} -> {wasm64, true};
        {_, true} -> {wasm32, true};
        _ -> {match_native_arch(Lower), false}
    end.

has_sub(Str, Sub) ->
    string:find(Str, Sub) =/= nomatch.

match_native_arch(Lower) ->
    Rules = [
        {"aarch64", aarch64},
        {"arm64", aarch64},
        {"x86_64", x86_64},
        {"amd64", x86_64},
        {"riscv64", riscv64},
        {"riscv32", riscv32},
        {"arm", arm},
        {"i686", x86},
        {"i386", x86}
    ],
    find_arch_rule(Lower, Rules).

find_arch_rule(_Lower, []) -> unknown;
find_arch_rule(Lower, [{Sub, Arch} | Rest]) ->
    case has_sub(Lower, Sub) of
        true -> Arch;
        false -> find_arch_rule(Lower, Rest)
    end.

detect_os(true) -> wasm;
detect_os(false) ->
    case os:type() of
        {unix, darwin} -> macos;
        {unix, linux} -> linux;
        {unix, freebsd} -> freebsd;
        {win32, _} -> windows;
        _ -> unknown
    end.

opt_nonempty_bin(B) when is_binary(B), byte_size(B) > 0 -> B;
opt_nonempty_bin(_) -> undefined.

opt_pos_int(N) when is_integer(N), N > 0 -> N;
opt_pos_int(_) -> undefined.

opt_non_neg_int(N) when is_integer(N), N >= 0 -> N;
opt_non_neg_int(_) -> undefined.

opt_pci_link_width(W) when is_integer(W), W >= 1, W =< 32 -> W;
opt_pci_link_width(_) -> undefined.

first_defined([]) -> undefined;
first_defined([undefined | Rest]) -> first_defined(Rest);
first_defined([Val | _]) -> Val.

strip_undefined(Map) when is_map(Map) ->
    maps:fold(
        fun(_K, undefined, Acc) -> Acc;
           (K, V, Acc) when is_map(V) -> Acc#{K => strip_undefined(V)};
           (K, V, Acc) when is_list(V) -> Acc#{K => [strip_undefined_elem(E) || E <- V]};
           (K, V, Acc) -> Acc#{K => V}
        end,
        #{},
        Map
    ).

strip_undefined_elem(V) when is_map(V) -> strip_undefined(V);
strip_undefined_elem(V) -> V.
