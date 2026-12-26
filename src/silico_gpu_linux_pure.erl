-module(silico_gpu_linux_pure).

-include_lib("kernel/include/file.hrl").

-export([
    probe_raw/0,
    resolve_realpath/1,
    resolve_sysfs_realpath/1,
    read_pci_info/1,
    detect_pci_removable/1,
    read_devfreq/1,
    read_dt_compatible/1,
    read_kgsl_max_gpuclk_fallback/3,
    check_nvidia_dev_node_paths/2,
    read_runtime_status_detail/1,
    format_pci_domain_hex/1,
    parse_nvidia_version/1,
    parse_nvidia_information/1,
    parse_nvidia_power/1,
    parse_mali_gpuinfo/1,
    parse_amdgpu_pp_dpm_sclk/1,
    parse_kfd_properties/1,
    detect_amdgpu_is_apu/1,
    detect_amdgpu_is_apu/2,
    kernel_release_at_least/3,
    is_excluded_drm_driver/1,
    is_excluded_drm_phys/2,
    is_known_gpu_drm_driver/1,
    should_include_drm/5
]).

-define(MAX_U32, 16#ffffffff).
-define(MAX_U64, 16#ffffffffffffffff).
-define(MAX_MHZ_FOR_KHZ, (?MAX_U64 div 1000)).
-define(MAX_SHORT_SYSFS_BYTES, 63).
-define(MAX_NUMERIC_FILE_BYTES, 127).
-define(MAX_PROC_LINE_BYTES, 511).
-define(MAX_KFD_KEY_BYTES, 63).
-define(MAX_KFD_VAL_BYTES, 63).

-spec probe_raw() -> {ok, map()} | {error, term()}.
probe_raw() ->
    case os:type() of
        {unix, linux} ->
            case filelib:is_dir("/sys") of
                false ->
                    {error, sysfs_unavailable};
                true ->
                    Host = silico_gpu_normalize:detect_host(),
                    KernelRel = read_trimmed("/proc/sys/kernel/osrelease"),
                    KernelGe67 = kernel_release_at_least(KernelRel, 6, 7),
                    {Devs1, MsmRender, W1, C1} = probe_drm(KernelGe67),
                    {Devs2, W2, C2} = probe_kfd(),
                    {Devs3, W3, C3} = probe_mali_kbase(),
                    {Devs4, W4, C4} = probe_adreno_and_kgsl(MsmRender),
                    {Devs5, W5, C5} = probe_nvgpu(),
                    {Devs6, W6, C6} = probe_nvidia_proc(),
                    {Devs7, W7, C7} = probe_pci_gpus(),
                    Complete = C1 andalso C2 andalso C3 andalso C4 andalso C5 andalso C6 andalso C7,
                    Base = #{
                        os => maps:get(os, Host),
                        arch => maps:get(arch, Host),
                        complete => Complete,
                        warnings => W1 ++ W2 ++ W3 ++ W4 ++ W5 ++ W6 ++ W7,
                        raw_devices => Devs1 ++ Devs2 ++ Devs3 ++ Devs4 ++ Devs5 ++ Devs6 ++ Devs7
                    },
                    {ok, maybe_put(Base, kernel_release, KernelRel)}
            end;
        _ ->
            {error, unsupported_os}
    end.

-spec kernel_release_at_least(binary() | undefined, non_neg_integer(), non_neg_integer()) -> boolean().
kernel_release_at_least(Bin, ReqMaj, ReqMin) when is_binary(Bin) ->
    case parse_kernel_major_minor(binary_to_list(Bin)) of
        {ok, Maj, Min} ->
            Maj > ReqMaj orelse (Maj =:= ReqMaj andalso Min >= ReqMin);
        error ->
            false
    end;
kernel_release_at_least(_, _, _) ->
    false.

parse_kernel_major_minor(Str) ->
    {MajStr, Rest0} = lists:splitwith(fun(C) -> C >= $0 andalso C =< $9 end, Str),
    case {MajStr, Rest0} of
        {[_ | _], [$. | AfterDot]} ->
            {MinStr, Tail} = lists:splitwith(fun(C) -> C >= $0 andalso C =< $9 end, AfterDot),
            ValidTail =
                case Tail of
                    [] -> true;
                    [C | _] when C =:= $.; C =:= $-; C =:= $_; C =:= $\s; C =:= $+ -> true;
                    _ -> false
                end,
            case {MinStr, ValidTail} of
                {[_ | _], true} ->
                    case {parse_u32_dec_str(MajStr), parse_u32_dec_str(MinStr)} of
                        {Maj, Min} when is_integer(Maj), is_integer(Min) -> {ok, Maj, Min};
                        _ -> error
                    end;
                _ ->
                    error
            end;
        _ ->
            error
    end.

%% ---------------- Probe 1: /sys/class/drm ----------------

probe_drm(KernelGe67) ->
    case prim_file:list_dir("/sys/class/drm") of
        {ok, Entries} ->
            {Grouped, W0} = group_drm_entries(lists:sort(Entries), #{}, []),
            {Devs, MsmRender, W1} = maps:fold(
                fun(PhysDir, Info, {DAcc, MsmAcc, WAcc}) ->
                    handle_drm_group(PhysDir, Info, KernelGe67, DAcc, MsmAcc, WAcc)
                end,
                {[], undefined, W0},
                Grouped
            ),
            {Devs, MsmRender, W1, true};
        {error, enoent} ->
            {[], undefined, [], true};
        {error, enotdir} ->
            {[], undefined, [], true};
        {error, _} ->
            {[], undefined, [<<"sysfs_dir_unreadable:drm">>], false}
    end.

group_drm_entries([], Acc, Warnings) ->
    {Acc, Warnings};
group_drm_entries([Entry | Rest], Acc, Warnings) ->
    case classify_drm_node_name(Entry) of
        ignore ->
            group_drm_entries(Rest, Acc, Warnings);
        {Kind, Entry} ->
            CDir = "/sys/class/drm/" ++ Entry,
            case resolve_class_phys_dir(CDir) of
                error ->
                    group_drm_entries(Rest, Acc, [<<"vanished_sysfs_device:drm">> | Warnings]);
                {ok, PhysDir0} ->
                    PhysDir = maybe_promote_aux_to_pci(PhysDir0),
                    Prev = maps:get(PhysDir, Acc, #{card => undefined, render => undefined}),
                    Updated =
                        case {Kind, maps:get(Kind, Prev)} of
                            {K, undefined} -> Prev#{K => Entry};
                            {K, Old} when Entry < Old -> Prev#{K => Entry};
                            _ -> Prev
                        end,
                    group_drm_entries(Rest, Acc#{PhysDir => Updated}, Warnings)
            end
    end.

maybe_promote_aux_to_pci(PhysDir) ->
    case read_link_basename(PhysDir ++ "/subsystem") of
        "auxiliary" ->
            Parent = filename:dirname(PhysDir),
            case Parent =/= PhysDir andalso read_link_basename(Parent ++ "/subsystem") =:= "pci" of
                true -> Parent;
                false -> PhysDir
            end;
        _ ->
            PhysDir
    end.

classify_drm_node_name(Name) ->
    case string:find(Name, "-") =/= nomatch of
        true ->
            ignore;
        false ->
            case Name of
                "renderD" ++ Digits when Digits =/= "" ->
                    case all_digits(Digits) of
                        true -> {render, Name};
                        false -> ignore
                    end;
                "card" ++ Digits when Digits =/= "" ->
                    case all_digits(Digits) of
                        true -> {card, Name};
                        false -> ignore
                    end;
                _ ->
                    ignore
            end
    end.

handle_drm_group(PhysDir, #{card := CardName, render := RenderName}, KernelGe67, DAcc, MsmAcc, WAcc) ->
    {Drv, DrvVer} = read_driver_and_version(PhysDir),
    ModName = read_module_name(PhysDir),
    DtCompat = read_dt_compatible(PhysDir),
    SubName = read_link_basename(PhysDir ++ "/subsystem"),
    IsMsmDisplay = is_msm_display_controller(Drv, ModName, DtCompat),
    case IsMsmDisplay of
        true ->
            NewMsm = pick_msm_render(MsmAcc, RenderName, CardName),
            {DAcc, NewMsm, WAcc};
        false ->
            case should_include_drm(PhysDir, SubName, Drv, ModName, RenderName) of
                false ->
                    {DAcc, MsmAcc, WAcc};
                true ->
                    RtStatus = read_runtime_status(PhysDir),
                    RtSafe = runtime_status_allows_wake(RtStatus),
                    IsSuspended = not RtSafe,
                    {Bus, PciMap, Numa} = maybe_pci_attrs(PhysDir, RtSafe),
                    PrimaryName =
                        case RenderName of
                            undefined -> CardName;
                            R -> R
                        end,
                    PrimaryNode = "/dev/dri/" ++ PrimaryName,
                    {DevAccess, WNew} = check_dev_node(PrimaryNode),

                    Details0 = #{<<"linux.subsystem">> => <<"drm">>},
                    Details1 = maybe_put_bin(Details0, <<"drm.render_node">>, opt_dri_path(RenderName)),
                    Details2 = maybe_put_bin(Details1, <<"drm.card_node">>, opt_dri_path(CardName)),
                    Details3 = maybe_put_bin(Details2, <<"linux.power_runtime_status">>, runtime_status_detail(RtStatus)),
                    Details4 = maybe_put_bin(Details3, <<"dt.compatible">>, DtCompat),
                    Details5 = maybe_put_bin(Details4, <<"acpi.hid">>, read_trimmed(PhysDir ++ "/firmware_node/hid")),
                    Details6 = maybe_put_bin(Details5, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),

                    {ExtraFields, ExtraDetails} = enrich_drm_driver(PhysDir, CardName, Drv, ModName, Bus, IsSuspended, KernelGe67),
                    DetailsF = maps:merge(Details6, ExtraDetails),
                    Dev0 = maps:merge(#{
                        id => list_to_binary(PhysDir),
                        name => list_to_binary(PrimaryName),
                        bus => drm_bus(Bus, Drv, ModName, PciMap),
                        phase => 1,
                        priority => 20,
                        state => ready,
                        iommu_groups => read_iommu_groups(PhysDir),
                        details => DetailsF
                    }, ExtraFields),
                    Dev1 = maps:merge(Dev0, DevAccess),
                    Dev2 = maybe_put(Dev1, driver, first_defined([Drv, ModName])),
                    Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                    Dev4 = maybe_put(Dev3, pci, PciMap),
                    Dev5 = maybe_put(Dev4, numa_node, Numa),
                    {[Dev5 | DAcc], MsmAcc, WNew ++ WAcc}
            end
    end.

pick_msm_render(Existing, RenderName, CardName) ->
    Chosen =
        case RenderName of
            undefined -> CardName;
            R -> R
        end,
    case {Existing, Chosen} of
        {E, undefined} ->
            E;
        {undefined, C} ->
            C;
        {E, C} ->
            ER = lists:prefix("renderD", E),
            CR = lists:prefix("renderD", C),
            if
                CR andalso not ER -> C;
                ER =:= CR andalso C < E -> C;
                true -> E
            end
    end.

is_msm_display_controller(<<"msm_dpu">>, _, _) -> true;
is_msm_display_controller(<<"msm_mdp">>, _, _) -> true;
is_msm_display_controller(_, <<"msm">>, DtCompat) when is_binary(DtCompat) ->
    binary:match(DtCompat, [<<"dpu">>, <<"mdp">>, <<"mdss">>]) =/= nomatch;
is_msm_display_controller(_, _, _) -> false.

should_include_drm(PhysDir, SubName, Drv, Mod, RenderName) ->
    case is_excluded_drm_phys(PhysDir, SubName) orelse
         is_excluded_drm_driver(Drv) orelse
         is_excluded_drm_driver(Mod) of
        true ->
            false;
        false ->
            case {Drv, Mod} of
                {<<"drm">>, <<"tegra_drm">>} -> false;
                {<<"drm">>, <<"tegra-drm">>} -> false;
                {<<"vc4">>, _} -> RenderName =/= undefined;
                {<<"vc4-drm">>, _} -> RenderName =/= undefined;
                {_, <<"vc4">>} -> RenderName =/= undefined;
                {<<"virtio_gpu">>, _} -> RenderName =/= undefined andalso is_virtio_gpu_3d_capable(PhysDir);
                {_, <<"virtio_gpu">>} -> RenderName =/= undefined andalso is_virtio_gpu_3d_capable(PhysDir);
                _ ->
                    RenderName =/= undefined orelse
                        is_known_gpu_drm_driver(Drv) orelse
                        is_known_gpu_drm_driver(Mod)
            end
    end.

-spec is_excluded_drm_phys(string(), string() | undefined) -> boolean().
is_excluded_drm_phys(_PhysDir, "faux") ->
    true;
is_excluded_drm_phys(PhysDir, _SubName) ->
    Base = filename:basename(PhysDir),
    Base =:= "vgem" orelse Base =:= "vkms" orelse lists:prefix("amdgpu_xcp", Base).

is_virtio_gpu_3d_capable(PhysDir) ->
    case read_trimmed(PhysDir ++ "/features") of
        undefined ->
            true;
        Bin ->
            S = binary_to_list(Bin),
            HasVirgl = length(S) >= 1 andalso lists:nth(1, S) =:= $1,
            HasCtxInit = length(S) >= 5 andalso lists:nth(5, S) =:= $1,
            HasVirgl orelse HasCtxInit
    end.

-spec is_excluded_drm_driver(binary() | undefined) -> boolean().
is_excluded_drm_driver(<<"simple-framebuffer">>) -> true;
is_excluded_drm_driver(<<"simpledrm">>) -> true;
is_excluded_drm_driver(<<"ofdrm">>) -> true;
is_excluded_drm_driver(<<"ast">>) -> true;
is_excluded_drm_driver(<<"mgag200">>) -> true;
is_excluded_drm_driver(<<"bochs-drm">>) -> true;
is_excluded_drm_driver(<<"bochs">>) -> true;
is_excluded_drm_driver(<<"cirrus">>) -> true;
is_excluded_drm_driver(<<"qxl">>) -> true;
is_excluded_drm_driver(<<"hyperv_drm">>) -> true;
is_excluded_drm_driver(<<"vboxvideo">>) -> true;
is_excluded_drm_driver(<<"vkms">>) -> true;
is_excluded_drm_driver(<<"vgem">>) -> true;
is_excluded_drm_driver(<<"udl">>) -> true;
is_excluded_drm_driver(<<"evdi">>) -> true;
is_excluded_drm_driver(<<"linlondp">>) -> true;
is_excluded_drm_driver(<<"komeda">>) -> true;
is_excluded_drm_driver(<<"rockchip-drm">>) -> true;
is_excluded_drm_driver(<<"sun4i-drm">>) -> true;
is_excluded_drm_driver(<<"imx-drm">>) -> true;
is_excluded_drm_driver(<<"meson-drm">>) -> true;
is_excluded_drm_driver(<<"mediatek-drm">>) -> true;
is_excluded_drm_driver(<<"exynos-drm">>) -> true;
is_excluded_drm_driver(<<"tidss">>) -> true;
is_excluded_drm_driver(<<"rcar-du">>) -> true;
is_excluded_drm_driver(<<"armada-drm">>) -> true;
is_excluded_drm_driver(<<"sti">>) -> true;
is_excluded_drm_driver(<<"hdlcd">>) -> true;
is_excluded_drm_driver(<<"mali-dp">>) -> true;
is_excluded_drm_driver(<<"pl111_drm">>) -> true;
is_excluded_drm_driver(<<"atmel-hlcdc-display-controller">>) -> true;
is_excluded_drm_driver(<<"fsl-dcu">>) -> true;
is_excluded_drm_driver(<<"stm32-display">>) -> true;
is_excluded_drm_driver(<<"ingenic-drm">>) -> true;
is_excluded_drm_driver(<<"mcde">>) -> true;
is_excluded_drm_driver(<<"kirin-drm">>) -> true;
is_excluded_drm_driver(<<"hibmc-drm">>) -> true;
is_excluded_drm_driver(<<"msm_dpu">>) -> true;
is_excluded_drm_driver(<<"omapdrm">>) -> true;
is_excluded_drm_driver(<<"loongson">>) -> true;
is_excluded_drm_driver(<<"nv_platform">>) -> true;
is_excluded_drm_driver(<<"tegra_drm">>) -> true;
is_excluded_drm_driver(_) -> false.

-spec is_known_gpu_drm_driver(binary() | undefined) -> boolean().
is_known_gpu_drm_driver(<<"nvidia">>) -> true;
is_known_gpu_drm_driver(<<"amdgpu">>) -> true;
is_known_gpu_drm_driver(<<"radeon">>) -> true;
is_known_gpu_drm_driver(<<"i915">>) -> true;
is_known_gpu_drm_driver(<<"xe">>) -> true;
is_known_gpu_drm_driver(<<"nouveau">>) -> true;
is_known_gpu_drm_driver(<<"nova">>) -> true;
is_known_gpu_drm_driver(<<"NovaCore">>) -> true;
is_known_gpu_drm_driver(<<"nova-core">>) -> true;
is_known_gpu_drm_driver(<<"nova_core">>) -> true;
is_known_gpu_drm_driver(<<"nova_drm">>) -> true;
is_known_gpu_drm_driver(<<"Nova.Nova">>) -> true;
is_known_gpu_drm_driver(<<"nova-drm.nova-drm">>) -> true;
is_known_gpu_drm_driver(<<"asahi">>) -> true;
is_known_gpu_drm_driver(<<"panthor">>) -> true;
is_known_gpu_drm_driver(<<"panfrost">>) -> true;
is_known_gpu_drm_driver(<<"lima">>) -> true;
is_known_gpu_drm_driver(<<"v3d">>) -> true;
is_known_gpu_drm_driver(<<"etnaviv">>) -> true;
is_known_gpu_drm_driver(<<"powervr">>) -> true;
is_known_gpu_drm_driver(<<"pvrsrvkm">>) -> true;
is_known_gpu_drm_driver(<<"vmwgfx">>) -> true;
is_known_gpu_drm_driver(_) -> false.

drm_bus(pci, _Drv, _Mod, Pci) when is_map(Pci) -> pci;
drm_bus(_, <<"virtio_gpu">>, _, undefined) -> virtual;
drm_bus(_, _, <<"virtio_gpu">>, undefined) -> virtual;
drm_bus(Bus, _, _, _) -> Bus.

enrich_drm_driver(PhysDir, _CardName, <<"amdgpu">>, _Mod, _Bus, IsSuspended, KernelGe67) ->
    enrich_amdgpu(PhysDir, IsSuspended, KernelGe67);
enrich_drm_driver(PhysDir, CardName, <<"i915">>, _Mod, _Bus, IsSuspended, _KernelGe67) ->
    enrich_i915(PhysDir, CardName, IsSuspended);
enrich_drm_driver(PhysDir, _CardName, <<"xe">>, _Mod, _Bus, IsSuspended, _KernelGe67) ->
    enrich_xe(PhysDir, IsSuspended);
enrich_drm_driver(PhysDir, _CardName, Drv, _Mod, pci, IsSuspended, _KernelGe67)
  when Drv =:= <<"nvidia">>; Drv =:= <<"nouveau">>; Drv =:= <<"NovaCore">>; Drv =:= <<"nova-core">> ->
    Df = read_devfreq(PhysDir, not IsSuspended),
    Det =
        case has_nonempty_devfreq_dir(PhysDir) of
            true -> #{<<"nvidia.has_devfreq">> => true};
            false -> #{}
        end,
    {Df, Det};
enrich_drm_driver(PhysDir, _CardName, _Drv, _Mod, _Bus, IsSuspended, _KernelGe67) ->
    {read_devfreq(PhysDir, not IsSuspended), #{}}.

enrich_amdgpu(PhysDir, IsSuspended, KernelGe67) ->
    Vram = read_pos_dec_int(PhysDir ++ "/mem_info_vram_total"),
    Gtt = read_pos_dec_int(PhysDir ++ "/mem_info_gtt_total"),
    Vbios = read_trimmed(PhysDir ++ "/vbios_version"),
    ProdName = read_trimmed(PhysDir ++ "/product_name"),
    IsApu = detect_amdgpu_is_apu(PhysDir, KernelGe67),
    GcVer = read_amdgpu_gc_version(PhysDir),
    ClkFields =
        case IsSuspended of
            true ->
                #{};
            false ->
                case prim_file:read_file(PhysDir ++ "/pp_dpm_sclk") of
                    {ok, Bin} -> parse_amdgpu_pp_dpm_sclk(Bin);
                    _ -> #{}
                end
        end,
    F0 = maybe_put(ClkFields, vram_bytes, Vram),
    F1 = maybe_put(F0, model, ProdName),
    D0 = maybe_put(#{}, <<"amdgpu.vram_total_bytes">>, Vram),
    D1 = maybe_put(D0, <<"amdgpu.gtt_total_bytes">>, Gtt),
    D2 = maybe_put_bin(D1, <<"amdgpu.vbios_version">>, Vbios),
    D3 = maybe_put_bin(D2, <<"amdgpu.gc_version">>, GcVer),
    D4 = maybe_put(D3, <<"amdgpu.is_apu">>, IsApu),
    {F1, D4}.

-spec detect_amdgpu_is_apu(string()) -> boolean() | undefined.
detect_amdgpu_is_apu(PhysDir) ->
    detect_amdgpu_is_apu(PhysDir, false).

-spec detect_amdgpu_is_apu(string(), boolean()) -> boolean() | undefined.
detect_amdgpu_is_apu(PhysDir, KernelGe67) ->
    case read_trimmed(PhysDir ++ "/apu") of
        <<"1">> ->
            true;
        <<"0">> ->
            false;
        _ ->
            case path_exists_stat(PhysDir ++ "/board_info") of
                true ->
                    false;
                false ->
                    case path_exists_stat(PhysDir ++ "/uma/carveout") of
                        true ->
                            true;
                        false ->
                            case path_exists_stat(PhysDir ++ "/smartshift_apu_power") orelse
                                 path_exists_stat(PhysDir ++ "/pcie_bw") of
                                true ->
                                    false;
                                false ->
                                    case has_amdgpu_vddnb_hwmon(PhysDir) of
                                        true ->
                                            true;
                                        false ->
                                            case KernelGe67 of
                                                true -> true;
                                                false -> undefined
                                            end
                                    end
                            end
                    end
            end
    end.

has_amdgpu_vddnb_hwmon(PhysDir) ->
    HwmonDir = PhysDir ++ "/hwmon",
    Entries = [E || E <- lists:sort(list_dir_entries(HwmonDir)), lists:prefix("hwmon", E)],
    lists:any(
        fun(E) ->
            EDir = HwmonDir ++ "/" ++ E,
            read_trimmed(EDir ++ "/name") =:= <<"amdgpu">> andalso
                read_trimmed(EDir ++ "/in1_label") =:= <<"vddnb">>
        end,
        Entries
    ).

has_hwmon_named(PhysDir, ExpectedName) ->
    HwmonDir = PhysDir ++ "/hwmon",
    Entries = [E || E <- lists:sort(list_dir_entries(HwmonDir)), lists:prefix("hwmon", E)],
    lists:any(
        fun(E) ->
            read_trimmed(HwmonDir ++ "/" ++ E ++ "/name") =:= ExpectedName
        end,
        Entries
    ).

path_exists_stat(Path) ->
    case file:read_file_info(Path, [raw]) of
        {ok, _} -> true;
        _ -> false
    end.

has_nonempty_devfreq_dir(PhysDir) ->
    [E || E <- list_dir_entries(PhysDir ++ "/devfreq"), hd(E) =/= $.] =/= [].

read_amdgpu_gc_version(PhysDir) ->
    GcDir = PhysDir ++ "/ip_discovery/die/0/GC/0",
    case {read_dec_int(GcDir ++ "/major"), read_dec_int(GcDir ++ "/minor"), read_dec_int(GcDir ++ "/revision")} of
        {Maj, Min, Rev} when is_integer(Maj), is_integer(Min), is_integer(Rev), Maj >= 0, Min >= 0, Rev >= 0 ->
            iolist_to_binary(io_lib:format("~B.~B.~B", [Maj, Min, Rev]));
        _ ->
            undefined
    end.

-spec parse_amdgpu_pp_dpm_sclk(binary()) -> map().
parse_amdgpu_pp_dpm_sclk(Bin) when is_binary(Bin) ->
    Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global, trim_all]),
    {Vals, Cur} = lists:foldl(
        fun(Line, {VAcc, CAcc}) ->
            case parse_dpm_line(binary_to_list(Line)) of
                {ok, Mhz, true} -> {[Mhz | VAcc], Mhz};
                {ok, Mhz, false} -> {[Mhz | VAcc], CAcc};
                error -> {VAcc, CAcc}
            end
        end,
        {[], undefined},
        Lines
    ),
    M0 =
        case Vals of
            [] -> #{};
            _ -> #{min_freq_khz => lists:min(Vals) * 1000, max_freq_khz => lists:max(Vals) * 1000}
        end,
    case Cur of
        undefined -> M0;
        C -> M0#{cur_freq_khz => C * 1000}
    end.

parse_dpm_line(Line) ->
    IsCur = string:find(Line, "*") =/= nomatch,
    case string:split(Line, ":") of
        [_Idx, Rest] ->
            Toks = string:tokens(Rest, " \t*"),
            find_mhz_token(Toks, IsCur);
        _ ->
            error
    end.

find_mhz_token([], _IsCur) ->
    error;
find_mhz_token([Tok | Rest], IsCur) ->
    Lower = string:lowercase(Tok),
    case ends_with(Lower, "mhz") of
        true ->
            NumStr = lists:sublist(Lower, length(Lower) - 3),
            case parse_pos_mhz_str(NumStr) of
                Mhz when is_integer(Mhz) -> {ok, Mhz, IsCur};
                undefined -> find_mhz_token(Rest, IsCur)
            end;
        false ->
            find_mhz_token(Rest, IsCur)
    end.

parse_pos_mhz_str(Str) ->
    case parse_u64_dec_str(Str) of
        Mhz when is_integer(Mhz), Mhz > 0, Mhz =< ?MAX_MHZ_FOR_KHZ -> Mhz;
        _ -> undefined
    end.

find_i915_gt_dir(CardDir) ->
    GtRoot = CardDir ++ "/gt",
    Gt0 = GtRoot ++ "/gt0",
    case filelib:is_dir(Gt0) of
        true ->
            Gt0;
        false ->
            Cands = lists:sort([
                E || E <- list_dir_entries(GtRoot),
                     lists:prefix("gt", E),
                     all_digits(lists:nthtail(2, E))
            ]),
            case Cands of
                [First | _] -> GtRoot ++ "/" ++ First;
                [] -> undefined
            end
    end.

enrich_i915(PhysDir, CardName, IsSuspended) ->
    IsDisc0 = has_hwmon_named(PhysDir, <<"i915">>),
    {Lmem, MinMhz, MaxMhz, CurMhz} =
        case CardName of
            undefined ->
                {undefined, undefined, undefined, undefined};
            CN ->
                CardDir = "/sys/class/drm/" ++ CN,
                Lm = read_pos_dec_int(CardDir ++ "/lmem_total_bytes"),
                case find_i915_gt_dir(CardDir) of
                    undefined ->
                        {Lm, undefined, undefined, undefined};
                    GtDir ->
                        Min = read_pos_dec_int(GtDir ++ "/rps_RPn_freq_mhz"),
                        Max = read_pos_dec_int(GtDir ++ "/rps_RP0_freq_mhz"),
                        Cur =
                            case IsSuspended of
                                true -> undefined;
                                false -> read_pos_dec_int(GtDir ++ "/rps_act_freq_mhz")
                            end,
                        {Lm, Min, Max, Cur}
                end
        end,
    F0 = maybe_put(#{}, vram_bytes, Lmem),
    F1 = maybe_put(F0, min_freq_khz, scale_opt(MinMhz, 1000)),
    F2 = maybe_put(F1, max_freq_khz, scale_opt(MaxMhz, 1000)),
    F3 = maybe_put(F2, cur_freq_khz, scale_opt(CurMhz, 1000)),
    D0 =
        case IsDisc0 orelse Lmem =/= undefined of
            true -> #{<<"intel.is_discrete">> => true};
            false -> #{}
        end,
    {F3, D0}.

find_xe_render_gt_dir(PhysDir) ->
    TileDir = PhysDir ++ "/tile0",
    GtNames = lists:sort([
        E || E <- list_dir_entries(TileDir),
             lists:prefix("gt", E),
             all_digits(lists:nthtail(2, E))
    ]),
    RenderGts = [
        E || E <- GtNames,
             path_exists_stat(TileDir ++ "/" ++ E ++ "/engines/rcs") orelse
                 path_exists_stat(TileDir ++ "/" ++ E ++ "/engines/ccs")
    ],
    case RenderGts of
        [R | _] -> TileDir ++ "/" ++ R;
        [] ->
            case GtNames of
                [First | _] -> TileDir ++ "/" ++ First;
                [] -> undefined
            end
    end.

enrich_xe(PhysDir, IsSuspended) ->
    IsDisc =
        has_hwmon_named(PhysDir, <<"xe">>) orelse
            path_exists_stat(PhysDir ++ "/survivability_mode") orelse
            path_exists_stat(PhysDir ++ "/vram_d3cold_threshold"),
    {MinMhz, MaxMhz, CurMhz} =
        case find_xe_render_gt_dir(PhysDir) of
            undefined ->
                {undefined, undefined, undefined};
            GtDir ->
                FreqDir = GtDir ++ "/freq0",
                Min = read_pos_dec_int(FreqDir ++ "/rpn_freq"),
                Max =
                    case IsSuspended of
                        true -> undefined;
                        false -> read_pos_dec_int(FreqDir ++ "/rp0_freq")
                    end,
                Cur =
                    case IsSuspended of
                        true -> undefined;
                        false -> read_pos_dec_int(FreqDir ++ "/act_freq")
                    end,
                {Min, Max, Cur}
        end,
    F0 = maybe_put(#{}, min_freq_khz, scale_opt(MinMhz, 1000)),
    F1 = maybe_put(F0, max_freq_khz, scale_opt(MaxMhz, 1000)),
    F2 = maybe_put(F1, cur_freq_khz, scale_opt(CurMhz, 1000)),
    D0 = case IsDisc of true -> #{<<"intel.is_discrete">> => true}; false -> #{} end,
    {F2, D0}.

%% ---------------- Probe 2: AMD KFD In-RAM Topology (Zero Wake) ----------------

probe_kfd() ->
    NodesDir = "/sys/class/kfd/kfd/topology/nodes",
    KfdAcc =
        case file:read_link_info("/dev/kfd", [raw]) of
            {ok, _} -> is_dev_rw("/dev/kfd");
            _ -> undefined
        end,
    list_dir_fold(NodesDir, <<"kfd">>, fun(Entry, {DAcc, WAcc}) ->
        case all_digits(Entry) of
            false ->
                {DAcc, WAcc};
            true ->
                NDir = NodesDir ++ "/" ++ Entry,
                case prim_file:read_file(NDir ++ "/properties") of
                    {ok, PropsBin} ->
                        Props = parse_kv_space(PropsBin),
                        Simd = maps:get(<<"simd_count">>, Props, 0),
                        GfxVer = maps:get(<<"gfx_target_version">>, Props, 0),
                        case Simd > 0 orelse GfxVer > 0 of
                            false ->
                                {DAcc, WAcc};
                            true ->
                                SimdPerCu = maps:get(<<"simd_per_cu">>, Props, 0),
                                Cu =
                                    case Simd > 0 andalso SimdPerCu > 0 andalso (Simd rem SimdPerCu) =:= 0 of
                                        true -> Simd div SimdPerCu;
                                        false -> undefined
                                    end,
                                Arch = silico_gpu_normalize:format_amd_gfx_version(GfxVer),
                                MaxClk = maps:get(<<"max_engine_clk_fcompute">>, Props, 0),
                                CpuCores = maps:get(<<"cpu_cores_count">>, Props, 0),
                                WaveSize = maps:get(<<"wave_front_size">>, Props, 0),
                                LdsKb = maps:get(<<"lds_size_in_kb">>, Props, 0),
                                RenderMinor = maps:get(<<"drm_render_minor">>, Props, 0),
                                Domain = maps:get(<<"domain">>, Props, 0),
                                LocId = maps:get(<<"location_id">>, Props, 0),
                                PhysId = resolve_kfd_phys_id(RenderMinor, Domain, LocId, Entry),
                                FbVram = sum_kfd_fb_vram(NDir ++ "/mem_banks"),
                                VramOpt =
                                    case CpuCores =:= 0 andalso is_integer(FbVram) andalso FbVram > 0 of
                                        true -> FbVram;
                                        false -> undefined
                                    end,
                                Details0 = maybe_put(#{}, <<"kfd.node">>, parse_u64_dec_str(Entry)),
                                Details1 = maybe_put(Details0, <<"kfd.accessible">>, KfdAcc),
                                Details2 = maybe_put(Details1, <<"kfd.simd_count">>, opt_pos(Simd)),
                                Details3 = maybe_put(Details2, <<"kfd.wave_front_size">>, opt_pos(WaveSize)),
                                Details4 = maybe_put(Details3, <<"kfd.lds_size_kb">>, opt_pos(LdsKb)),
                                Details5 = maybe_put(Details4, <<"kfd.local_mem_bytes">>, opt_pos(FbVram)),
                                Details6 =
                                    case CpuCores > 0 of
                                        true -> Details5#{<<"kfd.cpu_cores_count">> => CpuCores};
                                        false -> Details5
                                    end,
                                Dev0 = #{
                                    id => PhysId,
                                    name => list_to_binary("kfd" ++ Entry),
                                    vendor => <<"AMD">>,
                                    family => <<"amdgpu">>,
                                    bus => pci,
                                    driver => <<"amdgpu">>,
                                    phase => 1,
                                    priority => 30,
                                    state => ready,
                                    details => Details6
                                },
                                Dev1 = maybe_put(Dev0, architecture, Arch),
                                Dev2 = maybe_put(Dev1, compute_units, Cu),
                                Dev3 = maybe_put(Dev2, max_freq_khz, scale_opt(opt_pos(MaxClk), 1000)),
                                Dev4 = maybe_put(Dev3, vram_bytes, VramOpt),
                                {[Dev4 | DAcc], WAcc}
                        end;
                    _ ->
                        {DAcc, WAcc}
                end
        end
    end).

resolve_kfd_phys_id(RenderMinor, Domain, LocId, NodeEntry) ->
    FromRender =
        case RenderMinor > 0 of
            true ->
                RDir = "/sys/class/drm/renderD" ++ integer_to_list(RenderMinor) ++ "/device",
                case resolve_sysfs_realpath(RDir) of
                    {ok, Phys} -> list_to_binary(Phys);
                    error -> undefined
                end;
            false ->
                undefined
        end,
    case FromRender of
        B when is_binary(B) ->
            B;
        undefined ->
            case LocId > 0 andalso Domain >= 0 andalso Domain =< ?MAX_U32 of
                true ->
                    Bus = (LocId bsr 8) band 16#ff,
                    Dev = (LocId bsr 3) band 16#1f,
                    Fn = LocId band 16#7,
                    Slot = lists:flatten(io_lib:format(
                        "~s:~2.16.0b:~2.16.0b.~1.16.0b",
                        [format_pci_domain_hex(Domain), Bus, Dev, Fn]
                    )),
                    case resolve_sysfs_realpath("/sys/bus/pci/devices/" ++ Slot) of
                        {ok, PciPhys} -> list_to_binary(PciPhys);
                        error -> list_to_binary("kfd:" ++ NodeEntry)
                    end;
                false ->
                    list_to_binary("kfd:" ++ NodeEntry)
            end
    end.

-spec format_pci_domain_hex(non_neg_integer()) -> string().
format_pci_domain_hex(Dom) when is_integer(Dom), Dom >= 0, Dom =< ?MAX_U32 ->
    Hex = string:lowercase(integer_to_list(Dom, 16)),
    case length(Hex) of
        Len when Len < 4 -> lists:duplicate(4 - Len, $0) ++ Hex;
        _ -> Hex
    end.

sum_kfd_fb_vram(MemBanksDir) ->
    Entries = [E || E <- list_dir_entries(MemBanksDir), all_digits(E)],
    lists:foldl(
        fun(E, Acc) ->
            case prim_file:read_file(MemBanksDir ++ "/" ++ E ++ "/properties") of
                {ok, Bin} ->
                    Props = parse_kv_space(Bin),
                    HeapType = maps:get(<<"heap_type">>, Props, -1),
                    Size = maps:get(<<"size_in_bytes">>, Props, 0),
                    case (HeapType =:= 1 orelse HeapType =:= 2) andalso Size > 0 of
                        true -> min(Acc + Size, ?MAX_U64);
                        false -> Acc
                    end;
                _ ->
                    Acc
            end
        end,
        0,
        Entries
    ).

-spec parse_kfd_properties(binary()) -> map().
parse_kfd_properties(Bin) when is_binary(Bin) ->
    parse_kv_space(Bin).

parse_kv_space(Bin) ->
    Lines = split_bounded_lines(Bin, ?MAX_PROC_LINE_BYTES),
    lists:foldl(
        fun(Line, Acc) ->
            case string:tokens(binary_to_list(Line), " \t") of
                [K, VStr | _] when length(K) =< ?MAX_KFD_KEY_BYTES, length(VStr) =< ?MAX_KFD_VAL_BYTES ->
                    case parse_u64_dec_str(VStr) of
                        N when is_integer(N) -> Acc#{list_to_binary(K) => N};
                        undefined -> Acc
                    end;
                _ ->
                    Acc
            end
        end,
        #{},
        Lines
    ).

%% ---------------- Probe 3: Arm mali_kbase, Qualcomm adreno/kgsl, NVIDIA nvgpu ----------------

probe_mali_kbase() ->
    list_dir_fold("/sys/class/misc", <<"misc_mali">>, fun(Entry, {DAcc, WAcc}) ->
        case is_mali_misc_name(Entry) of
            false ->
                {DAcc, WAcc};
            true ->
                CDir = "/sys/class/misc/" ++ Entry,
                case resolve_class_phys_dir(CDir) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        {DevAccess, WNew} = check_dev_node("/dev/" ++ Entry),
                        RtSt = read_runtime_status(PhysDir),
                        DfMap = read_devfreq(PhysDir, runtime_status_allows_wake(RtSt)),
                        GpuInfoBin = read_trimmed(PhysDir ++ "/gpuinfo"),
                        {ModelOpt, CoresOpt} =
                            case GpuInfoBin of
                                undefined -> {undefined, undefined};
                                B -> parse_mali_gpuinfo(B)
                            end,
                        Details0 = maybe_put_bin(#{<<"linux.subsystem">> => <<"misc">>}, <<"linux.power_runtime_status">>, runtime_status_detail(RtSt)),
                        Details1 = maybe_put_bin(Details0, <<"mali.gpuinfo">>, GpuInfoBin),
                        Details2 = maybe_put_bin(Details1, <<"acpi.hid">>, read_trimmed(PhysDir ++ "/firmware_node/hid")),
                        Details3 = maybe_put_bin(Details2, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        Details4 = maybe_put_bin(Details3, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
                        Dev0 = maps:merge(DfMap, #{
                            id => list_to_binary(PhysDir),
                            name => list_to_binary(Entry),
                            vendor => <<"Arm">>,
                            family => <<"mali">>,
                            kind => integrated,
                            bus => soc,
                            memory_model => unified,
                            phase => 1,
                            priority => 20,
                            state => ready,
                            iommu_groups => read_iommu_groups(PhysDir),
                            details => Details4
                        }),
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, model, ModelOpt),
                        Dev3 = maybe_put(Dev2, compute_units, CoresOpt),
                        Dev4 = maybe_put(Dev3, driver, Drv),
                        Dev5 = maybe_put(Dev4, driver_version, DrvVer),
                        Dev6 = maybe_put(Dev5, numa_node, read_numa_node(PhysDir)),
                        {[Dev6 | DAcc], WNew ++ WAcc}
                end
        end
    end).

is_mali_misc_name("mali" ++ Rest) when Rest =/= "" -> all_digits(Rest);
is_mali_misc_name(_) -> false.

-spec parse_mali_gpuinfo(binary()) -> {binary() | undefined, pos_integer() | undefined}.
parse_mali_gpuinfo(Bin) when is_binary(Bin) ->
    Toks = string:tokens(binary_to_list(Bin), " \t\r\n"),
    Model =
        case Toks of
            [First | _] when First =/= "" -> list_to_binary(First);
            _ -> undefined
        end,
    Cores = find_mali_cores(Toks),
    {Model, Cores}.

find_mali_cores([NumStr, "cores" | _]) -> parse_pos_u64_dec_str(NumStr);
find_mali_cores([NumStr, "core" | _]) -> parse_pos_u64_dec_str(NumStr);
find_mali_cores([_ | Rest]) -> find_mali_cores(Rest);
find_mali_cores([]) -> undefined.

probe_adreno_and_kgsl(MsmRenderName) ->
    {D1, W1, C1} = probe_platform_adreno(MsmRenderName),
    {D2, W2, C2} = probe_kgsl(),
    {D1 ++ D2, W1 ++ W2, C1 andalso C2}.

probe_platform_adreno(MsmRenderName) ->
    Dir = "/sys/bus/platform/drivers/adreno",
    list_dir_fold(Dir, <<"adreno">>, fun(Entry, {DAcc, WAcc}) ->
        EntryPath = Dir ++ "/" ++ Entry,
        case Entry =:= "module" orelse not is_sysfs_device_symlink(EntryPath) of
            true ->
                {DAcc, WAcc};
            false ->
                case resolve_sysfs_realpath(EntryPath) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        RtSt = read_runtime_status(PhysDir),
                        DfMap = read_devfreq(PhysDir, runtime_status_allows_wake(RtSt)),
                        {DevAccess, WNew, DrmDet} =
                            case MsmRenderName of
                                undefined ->
                                    {#{}, [], #{}};
                                RN ->
                                    NodePath = "/dev/dri/" ++ RN,
                                    {DA, WN} = check_dev_node(NodePath),
                                    Key = case lists:prefix("renderD", RN) of true -> <<"drm.render_node">>; false -> <<"drm.card_node">> end,
                                    {DA, WN, #{Key => list_to_binary(NodePath)}}
                            end,
                        Details0 = maybe_put_bin(
                            maps:merge(#{<<"linux.subsystem">> => <<"platform">>}, DrmDet),
                            <<"linux.power_runtime_status">>,
                            runtime_status_detail(RtSt)
                        ),
                        Details1 = maybe_put_bin(Details0, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        Details2 = maybe_put_bin(Details1, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
                        Dev0 = maps:merge(DfMap, #{
                            id => list_to_binary(PhysDir),
                            name => list_to_binary(case MsmRenderName of undefined -> Entry; R -> R end),
                            vendor => <<"Qualcomm">>,
                            family => <<"adreno">>,
                            kind => integrated,
                            bus => soc,
                            memory_model => unified,
                            phase => 1,
                            priority => 20,
                            state => ready,
                            iommu_groups => read_iommu_groups(PhysDir),
                            details => Details2
                        }),
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, driver, Drv),
                        Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                        Dev4 = maybe_put(Dev3, numa_node, read_numa_node(PhysDir)),
                        {[Dev4 | DAcc], WNew ++ WAcc}
                end
        end
    end).

probe_kgsl() ->
    list_dir_fold("/sys/class/kgsl", <<"kgsl">>, fun(Entry, {DAcc, WAcc}) ->
        case lists:prefix("kgsl-3d", Entry) of
            false ->
                {DAcc, WAcc};
            true ->
                CDir = "/sys/class/kgsl/" ++ Entry,
                case resolve_class_phys_dir(CDir) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        {DevAccess, WNew} = check_dev_node("/dev/" ++ Entry),
                        RtSt = read_runtime_status(PhysDir),
                        RtSafe = runtime_status_allows_wake(RtSt),
                        Df0 = read_devfreq(PhysDir, RtSafe),
                        Df1 = read_kgsl_max_gpuclk_fallback(CDir, Df0, RtSafe),
                        ModelOpt = read_trimmed(CDir ++ "/gpu_model"),
                        Details0 = maybe_put_bin(#{<<"linux.subsystem">> => <<"kgsl">>}, <<"linux.power_runtime_status">>, runtime_status_detail(RtSt)),
                        Details1 = maybe_put_bin(Details0, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        Dev0 = maps:merge(Df1, #{
                            id => list_to_binary(PhysDir),
                            name => list_to_binary(Entry),
                            vendor => <<"Qualcomm">>,
                            family => <<"adreno">>,
                            kind => integrated,
                            bus => soc,
                            memory_model => unified,
                            phase => 1,
                            priority => 20,
                            state => ready,
                            iommu_groups => read_iommu_groups(PhysDir),
                            details => Details1
                        }),
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, model, ModelOpt),
                        Dev3 = maybe_put(Dev2, driver, first_defined([Drv, <<"kgsl">>])),
                        Dev4 = maybe_put(Dev3, driver_version, DrvVer),
                        Dev5 = maybe_put(Dev4, numa_node, read_numa_node(PhysDir)),
                        {[Dev5 | DAcc], WNew ++ WAcc}
                end
        end
    end).

-spec read_kgsl_max_gpuclk_fallback(string(), map(), boolean()) -> map().
read_kgsl_max_gpuclk_fallback(CDir, Df0, true) ->
    case maps:is_key(max_freq_khz, Df0) of
        true ->
            Df0;
        false ->
            case read_pos_dec_int(CDir ++ "/max_gpuclk") of
                Hz when is_integer(Hz), Hz >= 1000000 -> Df0#{max_freq_khz => Hz div 1000};
                _ -> Df0
            end
    end;
read_kgsl_max_gpuclk_fallback(_CDir, Df0, false) ->
    Df0.

probe_nvgpu() ->
    %% L4T Jetson platform driver is registered as gk20a (module nvgpu).
    Dir = "/sys/bus/platform/drivers/gk20a",
    list_dir_fold(Dir, <<"gk20a">>, fun(Entry, {DAcc, WAcc}) ->
        EntryPath = Dir ++ "/" ++ Entry,
        case Entry =:= "module" orelse not is_sysfs_device_symlink(EntryPath) of
            true ->
                {DAcc, WAcc};
            false ->
                case resolve_sysfs_realpath(EntryPath) of
                    error ->
                        {DAcc, WAcc};
                    {ok, PhysDir} ->
                        {Drv, DrvVer} = read_driver_and_version(PhysDir),
                        RtSt = read_runtime_status(PhysDir),
                        DfMap = read_devfreq(PhysDir, runtime_status_allows_wake(RtSt)),
                        {DevAccess, WNew} = check_nvgpu_dev_node(),
                        Details0 = maybe_put_bin(#{<<"linux.subsystem">> => <<"platform">>}, <<"linux.power_runtime_status">>, runtime_status_detail(RtSt)),
                        Details1 = maybe_put_bin(Details0, <<"dt.compatible">>, read_dt_compatible(PhysDir)),
                        Details2 = maybe_put_bin(Details1, <<"linux.modalias">>, read_trimmed(PhysDir ++ "/modalias")),
                        Dev0 = maps:merge(DfMap, #{
                            id => list_to_binary(PhysDir),
                            name => <<"nvhost-gpu">>,
                            vendor => <<"NVIDIA">>,
                            family => <<"nvidia">>,
                            kind => integrated,
                            bus => soc,
                            memory_model => unified,
                            phase => 1,
                            priority => 20,
                            state => ready,
                            iommu_groups => read_iommu_groups(PhysDir),
                            details => Details2
                        }),
                        Dev1 = maps:merge(Dev0, DevAccess),
                        Dev2 = maybe_put(Dev1, driver, first_defined([Drv, <<"gk20a">>])),
                        Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                        Dev4 = maybe_put(Dev3, numa_node, read_numa_node(PhysDir)),
                        {[Dev4 | DAcc], WNew ++ WAcc}
                end
        end
    end).

check_nvgpu_dev_node() ->
    case file:read_link_info("/dev/nvhost-gpu", [raw]) of
        {ok, _} ->
            check_dev_node("/dev/nvhost-gpu");
        {error, _} ->
            case file:read_link_info("/dev/nvgpu/igpu0/ctrl", [raw]) of
                {ok, _} -> check_dev_node("/dev/nvgpu/igpu0/ctrl");
                {error, _} -> check_dev_node("/dev/nvhost-gpu")
            end
    end.

%% ---------------- Probe 4: NVIDIA /proc/driver/nvidia ----------------

probe_nvidia_proc() ->
    {DrvVer, OpenMod} =
        case prim_file:read_file("/proc/driver/nvidia/version") of
            {ok, VBin} -> parse_nvidia_version(VBin);
            _ -> {undefined, undefined}
        end,
    UvmAcc =
        case read_char_dev_info("/dev/nvidia-uvm") of
            {ok, Rw} -> Rw;
            error -> undefined
        end,
    GpusDir = "/proc/driver/nvidia/gpus",
    list_dir_fold(GpusDir, <<"nvidia_proc">>, fun(SlotEntry, {DAcc, WAcc}) ->
        GDir = GpusDir ++ "/" ++ SlotEntry,
        case prim_file:read_file(GDir ++ "/information") of
            {ok, InfoBin} ->
                Info = parse_nvidia_information(InfoBin),
                SlotBin = maps:get(slot, Info, list_to_binary(SlotEntry)),
                SlotStr = binary_to_list(SlotBin),
                {PhysId, PciMap, Numa, Groups, DfMap, HasDevfreq, RtDetail} =
                    case resolve_sysfs_realpath("/sys/bus/pci/devices/" ++ SlotStr) of
                        {ok, PhysDir} ->
                            RtSt = read_runtime_status(PhysDir),
                            RtSafe = runtime_status_allows_wake(RtSt),
                            {PM, Nm} = read_pci_info(PhysDir, RtSafe),
                            Df = read_devfreq(PhysDir, RtSafe),
                            {list_to_binary(PhysDir), PM, Nm, read_iommu_groups(PhysDir),
                             Df, has_nonempty_devfreq_dir(PhysDir), runtime_status_detail(RtSt)};
                        error ->
                            {<<"nvidia:", SlotBin/binary>>, #{slot => SlotBin}, undefined, [], #{}, false, <<"unreadable">>}
                    end,
                Minor = maps:get(device_minor, Info, undefined),
                NameBin =
                    case Minor of
                        M when is_integer(M), M >= 0 -> list_to_binary("nvidia" ++ integer_to_list(M));
                        _ -> SlotBin
                    end,
                {DevAccess, WNew} = check_nvidia_dev_node(Minor),
                {RtD3, TegraIgpu} =
                    case prim_file:read_file(GDir ++ "/power") of
                        {ok, PBin} -> parse_nvidia_power(PBin);
                        _ -> {undefined, false}
                    end,
                HasNumaStatus = path_exists_stat(GDir ++ "/numa_status"),
                MigActive = count_nvidia_mig_instances(Minor),
                State =
                    case maps:get(excluded, Info, false) of
                        true -> offline;
                        false -> ready
                    end,
                Details0 = maybe_put_bin(#{<<"linux.subsystem">> => <<"proc_nvidia">>}, <<"linux.power_runtime_status">>, RtDetail),
                Details1 = maybe_put(Details0, <<"nvidia.open_kernel_module">>, OpenMod),
                Details2 = maybe_put_bin(Details1, <<"nvidia.vbios_version">>, maps:get(vbios, Info, undefined)),
                Details3 = maybe_put_bin(Details2, <<"nvidia.bus_type">>, maps:get(bus_type, Info, undefined)),
                Details4 = maybe_put_bin(Details3, <<"nvidia.dma_size">>, maps:get(dma_size, Info, undefined)),
                Details5 = maybe_put_bin(Details4, <<"nvidia.firmware_version">>, maps:get(firmware, Info, undefined)),
                Details6 = maybe_put_bin(Details5, <<"nvidia.runtime_d3_status">>, RtD3),
                Details7 = maybe_put(Details6, <<"nvidia.uvm_accessible">>, UvmAcc),
                Details8 = case HasNumaStatus of true -> Details7#{<<"nvidia.numa">> => true}; false -> Details7 end,
                Details9 = case TegraIgpu of true -> Details8#{<<"nvidia.tegra_igpu">> => true}; false -> Details8 end,
                Details10 = case HasDevfreq of true -> Details9#{<<"nvidia.has_devfreq">> => true}; false -> Details9 end,
                Details11 =
                    case MigActive > 0 of
                        true -> Details10#{<<"nvidia.mig_active_instances">> => MigActive};
                        false -> Details10
                    end,
                Dev0 = maps:merge(DfMap, #{
                    id => PhysId,
                    name => NameBin,
                    vendor => <<"NVIDIA">>,
                    family => <<"nvidia">>,
                    bus => pci,
                    driver => <<"nvidia">>,
                    phase => 1,
                    priority => 10,
                    state => State,
                    iommu_groups => Groups,
                    pci => PciMap,
                    details => Details11
                }),
                Dev1 = maps:merge(Dev0, DevAccess),
                Dev2 = maybe_put(Dev1, model, maps:get(model, Info, undefined)),
                Dev3 = maybe_put(Dev2, driver_version, DrvVer),
                Dev4 = maybe_put(Dev3, numa_node, Numa),
                {[Dev4 | DAcc], WNew ++ WAcc};
            _ ->
                {DAcc, WAcc}
        end
    end).

check_nvidia_dev_node(Minor) when is_integer(Minor), Minor >= 0 ->
    DevPath = "/dev/nvidia" ++ integer_to_list(Minor),
    check_nvidia_dev_node_paths(DevPath, "/dev/nvidiactl");
check_nvidia_dev_node(_) ->
    {#{}, []}.

-spec check_nvidia_dev_node_paths(string(), string()) -> {map(), [binary()]}.
check_nvidia_dev_node_paths(DevPath, CtlPath) ->
    case read_char_dev_info(DevPath) of
        {ok, DevRw} ->
            {CtlRw, CtlWarn} =
                case read_char_dev_info(CtlPath) of
                    {ok, Rw} -> {Rw, []};
                    error -> {false, [list_to_binary("missing_device_node:" ++ CtlPath)]}
                end,
            {#{device_path => list_to_binary(DevPath), accessible => DevRw andalso CtlRw}, CtlWarn};
        error ->
            {#{}, [list_to_binary("missing_device_node:" ++ DevPath)]}
    end.

read_char_dev_info(Path) ->
    case file:read_file_info(Path, [raw]) of
        {ok, #file_info{type = device, access = Access}} ->
            {ok, Access =:= read_write};
        _ ->
            error
    end.

count_nvidia_mig_instances(Minor) when is_integer(Minor), Minor >= 0 ->
    MigDir = "/proc/driver/nvidia/capabilities/gpu" ++ integer_to_list(Minor) ++ "/mig",
    length([E || E <- list_dir_entries(MigDir), lists:prefix("gi", E)]);
count_nvidia_mig_instances(_) ->
    0.

-spec parse_nvidia_version(binary()) -> {binary() | undefined, boolean()}.
parse_nvidia_version(Bin) when is_binary(Bin) ->
    OpenMod = binary:match(Bin, <<"Open Kernel Module">>) =/= nomatch,
    Line1 =
        case binary:split(Bin, [<<"\r\n">>, <<"\n">>]) of
            [First | _] -> binary_to_list(First);
            _ -> ""
        end,
    Toks = string:tokens(Line1, " \t"),
    Ver = find_dotted_version(Toks),
    {Ver, OpenMod}.

find_dotted_version([]) ->
    undefined;
find_dotted_version([Tok | Rest]) ->
    case is_dotted_version(Tok) of
        true -> list_to_binary(Tok);
        false -> find_dotted_version(Rest)
    end.

is_dotted_version([C | _] = Tok) when C >= $0, C =< $9 ->
    Last = lists:last(Tok),
    Last >= $0 andalso Last =< $9 andalso
        lists:member($., Tok) andalso
        lists:all(fun(Ch) -> (Ch >= $0 andalso Ch =< $9) orelse Ch =:= $. end, Tok);
is_dotted_version(_) ->
    false.

%% Parses /proc/driver/nvidia/gpus/<slot>/information; explicitly drops GPU UUID (PII).
-spec parse_nvidia_information(binary()) -> map().
parse_nvidia_information(Bin) when is_binary(Bin) ->
    Lines = split_bounded_lines(Bin, ?MAX_PROC_LINE_BYTES),
    lists:foldl(
        fun(Line, Acc) ->
            case binary:split(Line, <<":">>) of
                [RawK, RawV] ->
                    K = binary_to_list(trim_ascii_ws_bytes(RawK)),
                    V = binary_to_list(trim_ascii_ws_bytes(RawV)),
                    apply_nvidia_info_field(K, V, Acc);
                _ ->
                    Acc
            end
        end,
        #{},
        Lines
    ).

is_nvidia_placeholder(V) ->
    Lower = ascii_lowercase(V),
    Lower =:= "" orelse Lower =:= "n/a" orelse lists:prefix("??.", V).

apply_nvidia_info_field("GPU UUID", _V, Acc) ->
    Acc;
apply_nvidia_info_field(_K, "", Acc) ->
    Acc;
apply_nvidia_info_field("Model", V, Acc) ->
    case is_nvidia_placeholder(V) of
        true -> Acc;
        false -> Acc#{model => list_to_binary(V)}
    end;
apply_nvidia_info_field("Video BIOS", V, Acc) ->
    case is_nvidia_placeholder(V) of
        true -> Acc;
        false -> Acc#{vbios => list_to_binary(V)}
    end;
apply_nvidia_info_field("Bus Type", V, Acc) ->
    Acc#{bus_type => list_to_binary(V)};
apply_nvidia_info_field("DMA Size", V, Acc) ->
    Acc#{dma_size => list_to_binary(V)};
apply_nvidia_info_field("Bus Location", V, Acc) ->
    Acc#{slot => list_to_binary(V)};
apply_nvidia_info_field("GPU Firmware", V, Acc) ->
    case is_nvidia_placeholder(V) of
        true -> Acc;
        false -> Acc#{firmware => list_to_binary(V)}
    end;
apply_nvidia_info_field("Device Minor", V, Acc) ->
    case parse_u64_dec_str(V) of
        N when is_integer(N) -> Acc#{device_minor => N};
        undefined -> Acc
    end;
apply_nvidia_info_field("GPU Excluded", V, Acc) ->
    Acc#{excluded => ascii_lowercase(V) =:= "yes"};
apply_nvidia_info_field(_, _, Acc) ->
    Acc.

parse_nvidia_power(Bin) ->
    Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global, trim_all]),
    RtD3 = find_nvidia_power_key(Lines, <<"Runtime D3 status">>),
    TegraIgpu =
        case find_nvidia_power_key(Lines, <<"Tegra iGPU Rail-Gating">>) of
            Val when is_binary(Val) -> string:lowercase(binary_to_list(Val)) =:= "enabled";
            _ -> false
        end,
    {RtD3, TegraIgpu}.

find_nvidia_power_key([], _Key) ->
    undefined;
find_nvidia_power_key([Line | Rest], Key) ->
    case binary:split(Line, <<":">>) of
        [RawK, RawV] ->
            case list_to_binary(string:trim(binary_to_list(RawK))) of
                Key ->
                    case string:trim(binary_to_list(RawV)) of
                        "" -> undefined;
                        V -> list_to_binary(V)
                    end;
                _ ->
                    find_nvidia_power_key(Rest, Key)
            end;
        _ ->
            find_nvidia_power_key(Rest, Key)
    end.

%% ---------------- Probe 5: PCI GPU Fallback (VFIO, Unbound, Headless) ----------------

probe_pci_gpus() ->
    list_dir_fold("/sys/bus/pci/devices", <<"pci">>, fun(Slot, {DAcc, WAcc}) ->
        PDir = "/sys/bus/pci/devices/" ++ Slot,
        case {read_hex_u16(PDir ++ "/vendor"), read_hex_u32(PDir ++ "/class")} of
            {Vid, PClass} when is_integer(Vid), is_integer(PClass) ->
                BaseSub = (PClass bsr 8) band 16#ffff,
                IsGpuClass = BaseSub =:= 16#0300 orelse BaseSub =:= 16#0302 orelse BaseSub =:= 16#0380,
                case IsGpuClass andalso is_known_physical_gpu_pci_vendor(Vid) of
                    false ->
                        {DAcc, WAcc};
                    true ->
                        case resolve_sysfs_realpath(PDir) of
                            error ->
                                {DAcc, WAcc};
                            {ok, PhysDir} ->
                                RtSt = read_runtime_status(PhysDir),
                                RtSafe = runtime_status_allows_wake(RtSt),
                                {PciMap, Numa} = read_pci_info(PhysDir, RtSafe),
                                {Drv, DrvVer} = read_driver_and_version(PhysDir),
                                State =
                                    case Drv of
                                        <<"vfio-pci">> -> passthrough;
                                        <<"pci-stub">> -> passthrough;
                                        undefined -> unbound;
                                        _ -> ready
                                    end,
                                Details0 = #{<<"linux.subsystem">> => <<"pci">>},
                                Details1 = maybe_put_bin(Details0, <<"linux.power_runtime_status">>, runtime_status_detail(RtSt)),
                                Dev0 = #{
                                    id => list_to_binary(PhysDir),
                                    name => list_to_binary(Slot),
                                    bus => pci,
                                    phase => 2,
                                    priority => 40,
                                    state => State,
                                    pci => PciMap,
                                    iommu_groups => read_iommu_groups(PhysDir),
                                    details => Details1
                                },
                                Dev1 = maybe_put(Dev0, driver, Drv),
                                Dev2 = maybe_put(Dev1, driver_version, DrvVer),
                                Dev3 = maybe_put(Dev2, numa_node, Numa),
                                {[Dev3 | DAcc], WAcc}
                        end
                end;
            _ ->
                {DAcc, WAcc}
        end
    end).

is_known_physical_gpu_pci_vendor(16#10de) -> true;
is_known_physical_gpu_pci_vendor(16#1002) -> true;
is_known_physical_gpu_pci_vendor(16#8086) -> true;
is_known_physical_gpu_pci_vendor(_) -> false.

%% ---------------- Shared Sysfs / Path / Parsing Helpers ----------------

is_dev_rw(Path) ->
    case file:read_file_info(Path, [raw]) of
        {ok, #file_info{access = read_write}} -> true;
        _ -> false
    end.

check_dev_node(Path) ->
    case file:read_link_info(Path, [raw]) of
        {ok, _} ->
            {#{device_path => list_to_binary(Path), accessible => is_dev_rw(Path)}, []};
        {error, _} ->
            {#{}, [list_to_binary("missing_device_node:" ++ Path)]}
    end.

resolve_class_phys_dir(ClassDir) ->
    case resolve_sysfs_realpath(ClassDir ++ "/device") of
        {ok, _} = Ok -> Ok;
        error -> resolve_sysfs_realpath(ClassDir)
    end.

-spec resolve_sysfs_realpath(string()) -> {ok, string()} | error.
resolve_sysfs_realpath(Path) ->
    case resolve_realpath(Path) of
        {ok, "/sys/" ++ _ = Resolved} -> {ok, Resolved};
        _ -> error
    end.

is_sysfs_device_symlink(Path) ->
    case file:read_link_info(Path, [raw]) of
        {ok, #file_info{type = symlink}} -> true;
        _ -> false
    end.

-spec resolve_realpath(string()) -> {ok, string()} | error.
resolve_realpath(Path) ->
    Parts = [P || P <- filename:split(Path), P =/= "/", P =/= "."],
    resolve_components("/", Parts, 32).

resolve_components(Acc, [], _Depth) ->
    case file:read_link_info(Acc, [raw]) of
        {ok, _} -> {ok, Acc};
        _ -> error
    end;
resolve_components(_Acc, _Rest, 0) ->
    error;
resolve_components(Acc, [".." | Rest], Depth) ->
    resolve_components(filename:dirname(Acc), Rest, Depth);
resolve_components(Acc, [Part | Rest], Depth) ->
    Candidate = filename:join(Acc, Part),
    case file:read_link_info(Candidate, [raw]) of
        {error, _} ->
            error;
        {ok, #file_info{type = symlink}} ->
            case file:read_link(Candidate) of
                {ok, Target} ->
                    TargetParts = [P || P <- filename:split(Target), P =/= "/", P =/= "."],
                    case Target of
                        [$/ | _] -> resolve_components("/", TargetParts ++ Rest, Depth - 1);
                        _ -> resolve_components(Acc, TargetParts ++ Rest, Depth - 1)
                    end;
                _ ->
                    error
            end;
        {ok, _} ->
            resolve_components(Candidate, Rest, Depth)
    end.

maybe_pci_attrs(PhysDir, LinkReadsSafe) ->
    case read_link_basename(PhysDir ++ "/subsystem") of
        "pci" ->
            {PciMap, Numa} = read_pci_info(PhysDir, LinkReadsSafe),
            {pci, PciMap, Numa};
        "platform" ->
            {soc, undefined, read_numa_node(PhysDir)};
        _ ->
            {unknown, undefined, read_numa_node(PhysDir)}
    end.

-spec read_pci_info(string()) -> {map(), non_neg_integer() | undefined}.
read_pci_info(PciDir) ->
    LinkReadsSafe = runtime_status_allows_wake(read_runtime_status(PciDir)),
    read_pci_info(PciDir, LinkReadsSafe).

read_pci_info(PciDir, LinkReadsSafe) ->
    Slot =
        case read_uevent_field(PciDir, <<"PCI_SLOT_NAME=">>) of
            undefined -> list_to_binary(filename:basename(PciDir));
            S -> S
        end,
    Pci0 = #{slot => Slot},
    Pci1 = maybe_put(Pci0, vendor_id, read_hex_u16(PciDir ++ "/vendor")),
    Pci2 = maybe_put(Pci1, device_id, read_hex_u16(PciDir ++ "/device")),
    Pci3 = maybe_put(Pci2, subsystem_vendor_id, read_hex_u16(PciDir ++ "/subsystem_vendor")),
    Pci4 = maybe_put(Pci3, subsystem_device_id, read_hex_u16(PciDir ++ "/subsystem_device")),
    Pci5 = maybe_put(Pci4, revision, mask_opt_int(read_hex_u32(PciDir ++ "/revision"), 16#ff)),
    Pci6 = maybe_put(Pci5, pci_class, mask_opt_int(read_hex_u32(PciDir ++ "/class"), 16#ffffff)),
    Pci6b = maybe_put(Pci6, removable, detect_pci_removable(PciDir)),
    PciFinal =
        case LinkReadsSafe of
            false ->
                Pci6b;
            true ->
                Pci7 = maybe_put(Pci6b, current_link_speed_raw, read_trimmed_capped(PciDir ++ "/current_link_speed", ?MAX_NUMERIC_FILE_BYTES)),
                Pci8 = maybe_put(Pci7, current_link_width, read_pci_link_width(PciDir ++ "/current_link_width")),
                Pci9 = maybe_put(Pci8, max_link_speed_raw, read_trimmed_capped(PciDir ++ "/max_link_speed", ?MAX_NUMERIC_FILE_BYTES)),
                Pci10 = maybe_put(Pci9, max_link_width, read_pci_link_width(PciDir ++ "/max_link_width")),
                maybe_put(Pci10, upstream_ports, walk_pci_upstream_ports(PciDir))
        end,
    {PciFinal, read_numa_node(PciDir)}.

is_valid_pci_link_width(1) -> true;
is_valid_pci_link_width(2) -> true;
is_valid_pci_link_width(4) -> true;
is_valid_pci_link_width(8) -> true;
is_valid_pci_link_width(12) -> true;
is_valid_pci_link_width(16) -> true;
is_valid_pci_link_width(32) -> true;
is_valid_pci_link_width(_) -> false.

is_pci_host_bus_root_name("pci" ++ Rest) ->
    case string:split(Rest, ":") of
        [Dom, Bus] when length(Dom) >= 4, length(Dom) =< 8, length(Bus) =:= 2 ->
            all_hex_digits(Dom) andalso all_hex_digits(Bus);
        _ ->
            false
    end;
is_pci_host_bus_root_name(_) ->
    false.

is_pci_bdf_name(Name) when is_list(Name) ->
    case string:split(Name, ":") of
        [Dom, Rest] when length(Dom) >= 4, length(Dom) =< 8 ->
            case Rest of
                [B0, B1, $:, D0, D1, $., Fn]
                  when (D0 =:= $0 orelse D0 =:= $1), Fn >= $0, Fn =< $7 ->
                    all_hex_digits(Dom) andalso all_hex_digits([B0, B1, D1]);
                _ ->
                    false
            end;
        _ ->
            false
    end;
is_pci_bdf_name(_) ->
    false.

-spec read_runtime_status_detail(string()) -> binary() | undefined.
read_runtime_status_detail(Dir) ->
    runtime_status_detail(read_runtime_status(Dir)).

read_runtime_status(Dir) ->
    case prim_file:read_file(Dir ++ "/power/runtime_status") of
        {error, enoent} ->
            absent;
        {error, _} ->
            unreadable;
        {ok, Bin} when byte_size(Bin) > ?MAX_SHORT_SYSFS_BYTES ->
            unreadable;
        {ok, Bin} ->
            case binary:match(Bin, <<0>>) of
                nomatch ->
                    case trim_ascii_line_ws(Bin) of
                        <<"active">> -> {active, <<"active">>};
                        <<"suspended">> -> {non_active, <<"suspended">>};
                        <<"suspending">> -> {non_active, <<"suspending">>};
                        <<"resuming">> -> {non_active, <<"resuming">>};
                        <<"error">> -> {non_active, <<"error">>};
                        <<"unsupported">> -> {non_active, <<"unsupported">>};
                        _ -> unreadable
                    end;
                _ ->
                    unreadable
            end
    end.

runtime_status_allows_wake(absent) -> true;
runtime_status_allows_wake({active, _}) -> true;
runtime_status_allows_wake(_) -> false.

runtime_status_detail(absent) -> undefined;
runtime_status_detail({active, Val}) -> Val;
runtime_status_detail({non_active, Val}) -> Val;
runtime_status_detail(unreadable) -> <<"unreadable">>.

read_pci_removable_state(Dir) ->
    case read_trimmed_capped(Dir ++ "/removable", ?MAX_SHORT_SYSFS_BYTES) of
        <<"removable">> -> true;
        <<"fixed">> -> false;
        _ -> undefined
    end.

is_pci_removable(Dir) ->
    read_pci_removable_state(Dir) =:= true.

%% Zero-wake removable/external PCI detection: reads only sysfs `removable`
%% on the endpoint and upstream PCI BDF bridges up to the host bus root without
%% touching PCI config space, link attributes, or waking D3cold devices.
-spec detect_pci_removable(string()) -> boolean() | undefined.
detect_pci_removable(PciDir) ->
    case read_pci_removable_state(PciDir) of
        true ->
            true;
        SelfState ->
            case walk_pci_removable_ancestors(strip_trailing_slashes(PciDir), 0) of
                true -> true;
                false -> SelfState
            end
    end.

walk_pci_removable_ancestors(_Cur, 32) ->
    false;
walk_pci_removable_ancestors(Cur, Hops) ->
    Parent = filename:dirname(Cur),
    case Parent =:= Cur orelse Parent =:= "/" orelse Parent =:= "." orelse Parent =:= "" of
        true ->
            false;
        false ->
            Base = filename:basename(Parent),
            case is_pci_host_bus_root_name(Base) orelse not is_pci_bdf_name(Base) of
                true ->
                    false;
                false ->
                    case is_pci_removable(Parent) of
                        true -> true;
                        false -> walk_pci_removable_ancestors(Parent, Hops + 1)
                    end
            end
    end.

strip_trailing_slashes("/") ->
    "/";
strip_trailing_slashes(Path) ->
    case lists:reverse(Path) of
        [$/ | Rest] when Rest =/= [] ->
            strip_trailing_slashes(lists:reverse(Rest));
        _ ->
            Path
    end.

walk_pci_upstream_ports(PciDir) ->
    case is_pci_removable(PciDir) of
        true ->
            undefined;
        false ->
            walk_pci_upstream_loop(strip_trailing_slashes(PciDir), 0, [])
    end.

walk_pci_upstream_loop(Cur, Hops, Acc) ->
    Parent = filename:dirname(Cur),
    case Parent =:= Cur orelse Parent =:= "/" orelse Parent =:= "." orelse Parent =:= "" of
        true ->
            undefined;
        false ->
            Base = filename:basename(Parent),
            case is_pci_host_bus_root_name(Base) of
                true ->
                    case Hops > 0 of
                        true -> lists:reverse(Acc);
                        false -> undefined
                    end;
                false ->
                    case Hops < 32 andalso is_pci_bdf_name(Base) of
                        false ->
                            undefined;
                        true ->
                            case is_pci_removable(Parent) of
                                true ->
                                    undefined;
                                false ->
                                    case read_hex_u32(Parent ++ "/class") of
                                        Cls when is_integer(Cls), (((Cls band 16#ffffff) bsr 8) =:= 16#0604) ->
                                            case runtime_status_allows_wake(read_runtime_status(Parent)) of
                                                false ->
                                                    undefined;
                                                true ->
                                                    Hop0 = maybe_put(#{}, max_link_speed_raw, read_trimmed_capped(Parent ++ "/max_link_speed", ?MAX_NUMERIC_FILE_BYTES)),
                                                    Hop1 = maybe_put(Hop0, max_link_width, read_pci_link_width(Parent ++ "/max_link_width")),
                                                    walk_pci_upstream_loop(Parent, Hops + 1, [Hop1 | Acc])
                                            end;
                                        _ ->
                                            undefined
                                    end
                            end
                    end
            end
    end.

read_pci_link_width(Path) ->
    case read_u64_dec(Path) of
        N when is_integer(N) ->
            case is_valid_pci_link_width(N) of
                true -> N;
                false -> undefined
            end;
        _ ->
            undefined
    end.

read_numa_node(Dir) ->
    case read_dec_int(Dir ++ "/numa_node") of
        N when is_integer(N), N >= 0 -> N;
        _ -> undefined
    end.

read_driver_and_version(PhysDir) ->
    case read_link_basename(PhysDir ++ "/driver") of
        undefined ->
            {undefined, undefined};
        Drv ->
            Ver = read_trimmed(PhysDir ++ "/driver/module/version"),
            {list_to_binary(Drv), Ver}
    end.

read_module_name(PhysDir) ->
    case read_link_basename(PhysDir ++ "/driver/module") of
        undefined -> undefined;
        Mod -> list_to_binary(Mod)
    end.

read_iommu_groups(PhysDir) ->
    case read_link_basename(PhysDir ++ "/iommu_group") of
        undefined ->
            [];
        Base ->
            case parse_u64_dec_str(Base) of
                N when is_integer(N) -> [N];
                undefined -> []
            end
    end.

-spec read_devfreq(string()) -> map().
read_devfreq(PhysDir) ->
    read_devfreq(PhysDir, runtime_status_allows_wake(read_runtime_status(PhysDir))).

read_devfreq(_PhysDir, false) ->
    #{};
read_devfreq(PhysDir, true) ->
    DfRoot = PhysDir ++ "/devfreq",
    case lists:sort([E || E <- list_dir_entries(DfRoot), hd(E) =/= $.]) of
        [] ->
            #{};
        [First | _] ->
            DfDir = DfRoot ++ "/" ++ First,
            M0 =
                case read_trimmed(DfDir ++ "/available_frequencies") of
                    undefined ->
                        #{};
                    Bin ->
                        Vals = lists:filtermap(
                            fun(Tok) ->
                                case parse_pos_u64_dec_str(Tok) of
                                    Hz when is_integer(Hz), Hz >= 1000000, Hz =< 100000000000 -> {true, Hz};
                                    _ -> false
                                end
                            end,
                            string:tokens(binary_to_list(Bin), " \t\n\r")
                        ),
                        case Vals of
                            [] -> #{};
                            _ -> #{min_freq_khz => lists:min(Vals) div 1000, max_freq_khz => lists:max(Vals) div 1000}
                        end
                end,
            M1 =
                case maps:is_key(min_freq_khz, M0) of
                    true -> M0;
                    false -> maybe_put_hz_khz(M0, min_freq_khz, read_pos_dec_int(DfDir ++ "/min_freq"))
                end,
            M2 =
                case maps:is_key(max_freq_khz, M1) of
                    true -> M1;
                    false -> maybe_put_hz_khz(M1, max_freq_khz, read_pos_dec_int(DfDir ++ "/max_freq"))
                end,
            maybe_put_hz_khz(M2, cur_freq_khz, read_pos_dec_int(DfDir ++ "/cur_freq"))
    end.

maybe_put_hz_khz(Map, Key, Hz) when is_integer(Hz), Hz >= 1000000, Hz =< 100000000000 ->
    Map#{Key => Hz div 1000};
maybe_put_hz_khz(Map, _Key, _) ->
    Map.

read_dt_compatible(PhysDir) ->
    case prim_file:read_file(PhysDir ++ "/of_node/compatible") of
        {ok, Bin} when byte_size(Bin) > 0 ->
            case binary:split(Bin, <<0>>) of
                [First | _] when byte_size(First) > 0 -> First;
                _ -> undefined
            end;
        _ ->
            undefined
    end.

read_uevent_field(Dir, Prefix) ->
    case prim_file:read_file(Dir ++ "/uevent") of
        {ok, Bin} ->
            PLen = byte_size(Prefix),
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global, trim_all]),
            find_prefixed_line(Lines, Prefix, PLen);
        _ ->
            undefined
    end.

find_prefixed_line([], _Prefix, _PLen) ->
    undefined;
find_prefixed_line([Line | Rest], Prefix, PLen) ->
    case byte_size(Line) > PLen andalso binary:part(Line, 0, PLen) =:= Prefix of
        true -> binary:part(Line, PLen, byte_size(Line) - PLen);
        false -> find_prefixed_line(Rest, Prefix, PLen)
    end.

read_link_basename(Path) ->
    case file:read_link(Path) of
        {ok, Target} when Target =/= "" -> filename:basename(Target);
        _ -> undefined
    end.

list_dir_entries(Dir) ->
    case prim_file:list_dir(Dir) of
        {ok, Entries} -> [E || E <- Entries, E =/= ".", E =/= ".."];
        _ -> []
    end.

list_dir_fold(Dir, Label, Fun) ->
    case prim_file:list_dir(Dir) of
        {ok, Entries} ->
            Filtered = lists:sort([E || E <- Entries, E =/= ".", E =/= ".."]),
            {Devs, Warnings} = lists:foldl(Fun, {[], []}, Filtered),
            {Devs, Warnings, true};
        {error, enoent} ->
            {[], [], true};
        {error, enotdir} ->
            {[], [], true};
        {error, _Reason} ->
            {[], [<<"sysfs_dir_unreadable:", Label/binary>>], false}
    end.

read_trimmed(Path) ->
    case prim_file:read_file(Path) of
        {ok, Bin} -> trim_and_reject_nul(Bin);
        _ -> undefined
    end.

read_trimmed_capped(Path, MaxBytes) ->
    case prim_file:read_file(Path) of
        {ok, Bin} when byte_size(Bin) =< MaxBytes -> trim_and_reject_nul(Bin);
        _ -> undefined
    end.

trim_and_reject_nul(Bin) ->
    case trim_ascii_bytes(Bin) of
        <<>> ->
            undefined;
        Trimmed ->
            case binary:match(Trimmed, <<0>>) of
                nomatch -> Trimmed;
                _ -> undefined
            end
    end.

split_bounded_lines(Bin, MaxBytes) when is_binary(Bin), is_integer(MaxBytes), MaxBytes >= 0 ->
    filter_bounded_lines(binary:split(Bin, <<"\n">>, [global]), MaxBytes, []).

filter_bounded_lines([], _MaxBytes, Acc) ->
    lists:reverse(Acc);
filter_bounded_lines([Last], MaxBytes, Acc) ->
    case Last of
        <<>> ->
            lists:reverse(Acc);
        _ when byte_size(Last) > MaxBytes ->
            lists:reverse(Acc);
        _ ->
            case binary:match(Last, <<0>>) of
                nomatch -> lists:reverse([Last | Acc]);
                _ -> lists:reverse(Acc)
            end
    end;
filter_bounded_lines([Raw | Rest], MaxBytes, Acc) ->
    Acc1 =
        case byte_size(Raw) =< MaxBytes andalso binary:match(Raw, <<0>>) =:= nomatch of
            false ->
                Acc;
            true ->
                case strip_trailing_cr(Raw) of
                    <<>> -> Acc;
                    Line -> [Line | Acc]
                end
        end,
    filter_bounded_lines(Rest, MaxBytes, Acc1).

strip_trailing_cr(<<>>) ->
    <<>>;
strip_trailing_cr(Bin) ->
    Len = byte_size(Bin),
    case binary:at(Bin, Len - 1) of
        $\r -> binary:part(Bin, 0, Len - 1);
        _ -> Bin
    end.

trim_ascii_bytes(Bin) ->
    B1 = trim_ascii_leading(Bin),
    trim_ascii_trailing(B1, byte_size(B1)).

trim_ascii_leading(<<C, Rest/binary>>)
  when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n; C =:= 0 ->
    trim_ascii_leading(Rest);
trim_ascii_leading(Bin) ->
    Bin.

trim_ascii_trailing(_Bin, 0) ->
    <<>>;
trim_ascii_trailing(Bin, Len) ->
    C = binary:at(Bin, Len - 1),
    case C =:= $\s orelse C =:= $\t orelse C =:= $\r orelse C =:= $\n orelse C =:= 0 of
        true -> trim_ascii_trailing(Bin, Len - 1);
        false -> binary:part(Bin, 0, Len)
    end.

trim_ascii_line_ws(Bin) ->
    B1 = trim_ascii_line_ws_leading(Bin),
    trim_ascii_line_ws_trailing(B1, byte_size(B1)).

trim_ascii_line_ws_leading(<<C, Rest/binary>>)
  when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n ->
    trim_ascii_line_ws_leading(Rest);
trim_ascii_line_ws_leading(Bin) ->
    Bin.

trim_ascii_line_ws_trailing(_Bin, 0) ->
    <<>>;
trim_ascii_line_ws_trailing(Bin, Len) ->
    C = binary:at(Bin, Len - 1),
    case C =:= $\s orelse C =:= $\t orelse C =:= $\r orelse C =:= $\n of
        true -> trim_ascii_line_ws_trailing(Bin, Len - 1);
        false -> binary:part(Bin, 0, Len)
    end.

trim_ascii_ws_bytes(Bin) ->
    B1 = trim_ascii_ws_leading(Bin),
    trim_ascii_ws_trailing(B1, byte_size(B1)).

trim_ascii_ws_leading(<<C, Rest/binary>>)
  when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\v; C =:= $\f; C =:= $\r ->
    trim_ascii_ws_leading(Rest);
trim_ascii_ws_leading(Bin) ->
    Bin.

trim_ascii_ws_trailing(_Bin, 0) ->
    <<>>;
trim_ascii_ws_trailing(Bin, Len) ->
    C = binary:at(Bin, Len - 1),
    case C =:= $\s orelse C =:= $\t orelse C =:= $\n orelse C =:= $\v orelse C =:= $\f orelse C =:= $\r of
        true -> trim_ascii_ws_trailing(Bin, Len - 1);
        false -> binary:part(Bin, 0, Len)
    end.

ascii_lowercase(Str) ->
    [if C >= $A andalso C =< $Z -> C + 32; true -> C end || C <- Str].

mask_opt_int(N, Mask) when is_integer(N) -> N band Mask;
mask_opt_int(_, _Mask) -> undefined.

read_hex_u16(Path) ->
    case read_hex_u32(Path) of
        N when is_integer(N) -> N band 16#ffff;
        _ -> undefined
    end.

read_hex_u32(Path) ->
    case read_trimmed_capped(Path, ?MAX_NUMERIC_FILE_BYTES) of
        undefined ->
            undefined;
        Bin ->
            S0 = binary_to_list(Bin),
            S =
                case S0 of
                    [$0, C | Rest] when C =:= $x; C =:= $X -> Rest;
                    _ -> S0
                end,
            case all_hex_digits(S) of
                true ->
                    try list_to_integer(S, 16) of
                        N when N >= 0, N =< ?MAX_U64 -> N;
                        _ -> undefined
                    catch
                        _:_ -> undefined
                    end;
                false ->
                    undefined
            end
    end.

read_u64_dec(Path) ->
    case read_trimmed_capped(Path, ?MAX_NUMERIC_FILE_BYTES) of
        undefined -> undefined;
        Bin -> parse_u64_dec_str(binary_to_list(Bin))
    end.

read_dec_int(Path) ->
    case read_trimmed_capped(Path, ?MAX_NUMERIC_FILE_BYTES) of
        undefined -> undefined;
        Bin -> parse_i64_str(binary_to_list(Bin))
    end.

read_pos_dec_int(Path) ->
    case read_u64_dec(Path) of
        N when is_integer(N), N > 0 -> N;
        _ -> undefined
    end.

parse_u64_dec_str(Str) ->
    case all_digits(Str) of
        true ->
            try list_to_integer(Str) of
                N when N >= 0, N =< ?MAX_U64 -> N;
                _ -> undefined
            catch
                _:_ -> undefined
            end;
        false ->
            undefined
    end.

parse_pos_u64_dec_str(Str) ->
    case parse_u64_dec_str(Str) of
        N when is_integer(N), N > 0 -> N;
        _ -> undefined
    end.

parse_u32_dec_str(Str) ->
    case parse_u64_dec_str(Str) of
        N when is_integer(N), N =< ?MAX_U32 -> N;
        _ -> undefined
    end.

parse_i64_str("-" ++ Rest = Str) ->
    case all_digits(Rest) of
        true -> parse_i64_bounds(Str);
        false -> undefined
    end;
parse_i64_str(Str) ->
    case all_digits(Str) of
        true -> parse_i64_bounds(Str);
        false -> undefined
    end.

parse_i64_bounds(Str) ->
    try list_to_integer(Str) of
        N when N >= -16#8000000000000000, N =< 16#7fffffffffffffff -> N;
        _ -> undefined
    catch
        _:_ -> undefined
    end.

opt_dri_path(undefined) -> undefined;
opt_dri_path(Name) -> list_to_binary("/dev/dri/" ++ Name).

opt_pos(N) when is_integer(N), N > 0 -> N;
opt_pos(_) -> undefined.

scale_opt(N, Factor) when is_integer(N), N > 0, is_integer(Factor), Factor > 0, N =< (?MAX_U64 div Factor) ->
    N * Factor;
scale_opt(_, _) ->
    undefined.

all_digits([_ | _] = S) ->
    lists:all(fun(C) -> C >= $0 andalso C =< $9 end, S);
all_digits(_) ->
    false.

all_hex_digits([_ | _] = S) ->
    lists:all(
        fun(C) ->
            (C >= $0 andalso C =< $9) orelse
                (C >= $a andalso C =< $f) orelse
                (C >= $A andalso C =< $F)
        end,
        S
    );
all_hex_digits(_) ->
    false.

ends_with(Str, Suffix) ->
    SLen = length(Str),
    SuLen = length(Suffix),
    SLen >= SuLen andalso lists:nthtail(SLen - SuLen, Str) =:= Suffix.

first_defined([]) -> undefined;
first_defined([undefined | Rest]) -> first_defined(Rest);
first_defined([V | _]) -> V.

maybe_put(Map, _K, undefined) -> Map;
maybe_put(Map, K, V) -> Map#{K => V}.

maybe_put_bin(Map, _K, undefined) -> Map;
maybe_put_bin(Map, _K, <<>>) -> Map;
maybe_put_bin(Map, K, V) when is_binary(V) -> Map#{K => V}.
