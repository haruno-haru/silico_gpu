#!/bin/sh
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
CC="${CC:-cc}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/silico_gpu_c_tests.XXXXXX")"
export TMPDIR="$WORK_DIR"

cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

check_nvml_stats() {
    stats_file="$1"
    expected_inits="${2:-}"
    if [ ! -s "$stats_file" ]; then
        echo "[c-tests] Missing or empty fake NVML stats file: $stats_file" >&2
        exit 1
    fi
    awk -v exp_inits="$expected_inits" '
        {
            for (i = 1; i <= NF; i++) { split($i, kv, "="); m[kv[1]] = kv[2] + 0 }
            if (m["inits"] <= 0 || m["inits"] != m["shutdowns"] || m["active"] != 0 || m["nvlink_oob"] != 0) exit 1
            if (exp_inits != "" && m["inits"] != exp_inits + 0) exit 1
        }
        END { if (NR == 0) exit 1 }
    ' "$stats_file"
}

HAS_NVML=0
if printf '#if defined(__linux__) && !defined(__ANDROID__) && defined(__LP64__)\nOK\n#endif\n' \
    | $CC ${EXTRA_CFLAGS:-} -E - 2>/dev/null | grep -q '^OK$'; then
    HAS_NVML=1
fi

echo "[c-tests] Building C fixture harness in $WORK_DIR (HAS_NVML=$HAS_NVML)"
mkdir -p "$WORK_DIR/nvml_ok" "$WORK_DIR/nvml_broken" "$WORK_DIR/ebin" \
         "$WORK_DIR/lib/silico_gpu-0.1.0/ebin" "$WORK_DIR/lib/silico_gpu-0.1.0/priv" \
         "$WORK_DIR/lib/silico_gpu-0.2.0/ebin" "$WORK_DIR/lib/silico_gpu-0.2.0/priv"

if [ "$HAS_NVML" = "1" ]; then
    $CC ${EXTRA_CFLAGS:-} -std=gnu11 -O2 -Wall -Wextra -Werror -fPIC -shared \
        -o "$WORK_DIR/nvml_ok/libnvidia-ml.so.1" \
        "$REPO_ROOT/test/c_fixtures/fake_nvml.c"

    $CC ${EXTRA_CFLAGS:-} -std=gnu11 -O2 -Wall -Wextra -Werror -fPIC -shared -DFAKE_NVML_BROKEN_ABI \
        -o "$WORK_DIR/nvml_broken/libnvidia-ml.so.1" \
        "$REPO_ROOT/test/c_fixtures/fake_nvml.c"
fi

$CC ${EXTRA_CFLAGS:-} -std=gnu11 -O2 -Wall -Wextra -Werror \
    -I"$REPO_ROOT/test/c_fixtures/mock_erl_nif" \
    -o "$WORK_DIR/test_linux_nif_fixtures" \
    "$REPO_ROOT/test/c_fixtures/test_linux_nif_fixtures.c" \
    -ldl -pthread

if [ "$HAS_NVML" = "1" ]; then
    echo "[c-tests] Running C D3cold gate, bridge walk, SoC/KGSL, char-dev, and fake NVML tests"
    SILICO_TEST_NVML_MODE=normal \
    SILICO_FAKE_NVML_STATS_FILE="$WORK_DIR/nvml_stats.txt" \
    LD_LIBRARY_PATH="$WORK_DIR/nvml_ok" \
        "$WORK_DIR/test_linux_nif_fixtures"

    check_nvml_stats "$WORK_DIR/nvml_stats.txt"
    echo "[c-tests] C harness fake NVML stats: $(cat "$WORK_DIR/nvml_stats.txt")"

    echo "[c-tests] Running broken-ABI dlclose zero-leak test"
    SILICO_TEST_NVML_MODE=broken_abi \
    LD_LIBRARY_PATH="$WORK_DIR/nvml_broken" \
        "$WORK_DIR/test_linux_nif_fixtures"
else
    echo "[c-tests] Running C D3cold gate, bridge walk, SoC/KGSL, and char-dev tests (non-LP64)"
    "$WORK_DIR/test_linux_nif_fixtures"
    echo "[c-tests] SKIP: fake NVML C tests skipped on non-LP64 target"
fi

if [ "${SKIP_BEAM:-0}" = "1" ]; then
    echo "[c-tests] SKIP: BEAM integration checks skipped (SKIP_BEAM=1)"
    echo "[c-tests] All standalone Linux C fixture tests passed"
    exit 0
fi

if ! command -v erl >/dev/null 2>&1 || ! command -v erlc >/dev/null 2>&1; then
    echo "[c-tests] ERROR: erl/erlc not found (set SKIP_BEAM=1 to run standalone C harness only)" >&2
    exit 1
fi

echo "[c-tests] Compiling Erlang modules and NIF into $WORK_DIR"
erlc -o "$WORK_DIR/ebin" \
    "$REPO_ROOT/src/silico_gpu.erl" \
    "$REPO_ROOT/src/silico_gpu_nif.erl" \
    "$REPO_ROOT/src/silico_gpu_normalize.erl" \
    "$REPO_ROOT/src/silico_gpu_linux_pure.erl" \
    "$REPO_ROOT/src/silico_gpu_darwin_pure.erl" \
    "$REPO_ROOT/src/silico_gpu_nvml.erl" \
    "$REPO_ROOT/src/silico_gpu_vulkan.erl" \
    "$REPO_ROOT/src/silico_gpu_metal.erl"

make -C "$REPO_ROOT" -B PRIV_DIR="$WORK_DIR/priv" CFLAGS="${EXTRA_CFLAGS:-} -Werror" all

echo "[c-tests] Verifying C NIF vs pure_erlang parity on deterministic sysfs fixtures"
SILICO_TEST_WORK_DIR="$WORK_DIR" \
erl -noshell -pa "$WORK_DIR/ebin" -eval '
    WorkDir = os:getenv("SILICO_TEST_WORK_DIR"),
    Bin = filename:join(WorkDir, "test_linux_nif_fixtures"),
    FixRoot = filename:join(WorkDir, "sysfs_parity"),
    Write = fun(Dir, Rel, Data) ->
        Full = filename:join(Dir, Rel),
        ok = filelib:ensure_dir(Full),
        ok = file:write_file(Full, Data)
    end,
    RunCmd = fun(Args) ->
        Port = open_port({spawn_executable, Bin}, [{args, Args}, binary, exit_status, stderr_to_stdout]),
        Collect = fun Loop(Acc) ->
            receive
                {Port, {data, Chunk}} -> Loop([Chunk | Acc]);
                {Port, {exit_status, 0}} -> iolist_to_binary(lists:reverse(Acc));
                {Port, {exit_status, Code}} ->
                    io:format(standard_error, "Helper failed (~p): ~s~n", [Code, iolist_to_binary(lists:reverse(Acc))]),
                    halt(1)
            end
        end,
        Collect([])
    end,

    %% Fixture 1: Suspended GPU with active bridge (must skip 4 link files + walk)
    F1Br = filename:join([FixRoot, "f1", "pci0000:00", "0000:00:02.4"]),
    F1Gpu = filename:join(F1Br, "0000:06:00.0"),
    Write(F1Br, "class", <<"0x060400\n">>),
    Write(F1Br, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F1Br, "max_link_width", <<"32\n">>),
    Write(F1Gpu, "vendor", <<"0x10de\n">>),
    Write(F1Gpu, "device", <<"0x2b85\n">>),
    Write(F1Gpu, "class", <<"0x030000\n">>),
    Write(F1Gpu, "power/runtime_status", <<"suspended\n">>),
    Write(F1Gpu, "current_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F1Gpu, "current_link_width", <<"16\n">>),
    Write(F1Gpu, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F1Gpu, "max_link_width", <<"16\n">>),

    %% Fixture 2: Malformed/empty runtime_status (fail-closed, rt=unreadable)
    F2Br = filename:join([FixRoot, "f2", "pci0000:00", "0000:00:02.4"]),
    F2Gpu = filename:join(F2Br, "0000:06:00.0"),
    Write(F2Br, "class", <<"0x060400\n">>),
    Write(F2Br, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F2Br, "max_link_width", <<"16\n">>),
    Write(F2Gpu, "vendor", <<"0x10de\n">>),
    Write(F2Gpu, "device", <<"0x2b85\n">>),
    Write(F2Gpu, "power/runtime_status", <<>>),
    Write(F2Gpu, "current_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F2Gpu, "current_link_width", <<"16\n">>),

    %% Fixture 3: Multi-hop switch (32x4 -> 16x16 -> 32x16)
    F3H3 = filename:join([FixRoot, "f3", "pci0000:00", "0000:00:01.0"]),
    F3H2 = filename:join(F3H3, "0000:01:00.0"),
    F3H1 = filename:join(F3H2, "0000:02:01.0"),
    F3Gpu = filename:join(F3H1, "0000:03:00.0"),
    Write(F3H3, "class", <<"0x060400\n">>),
    Write(F3H3, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F3H3, "max_link_width", <<"16\n">>),
    Write(F3H2, "class", <<"0x060400\n">>),
    Write(F3H2, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F3H2, "max_link_width", <<"16\n">>),
    Write(F3H1, "class", <<"0x060400\n">>),
    Write(F3H1, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F3H1, "max_link_width", <<"4\n">>),
    Write(F3Gpu, "vendor", <<"0x10de\n">>),
    Write(F3Gpu, "device", <<"0x2b85\n">>),
    Write(F3Gpu, "class", <<"0x030000\n">>),
    Write(F3Gpu, "power/runtime_status", <<"active\n">>),
    Write(F3Gpu, "current_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F3Gpu, "current_link_width", <<"4\n">>),
    Write(F3Gpu, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F3Gpu, "max_link_width", <<"16\n">>),

    %% Fixture 4: Removable Thunderbolt/USB4 GPU (skips upstream walk)
    F4Br = filename:join([FixRoot, "f4", "pci0000:00", "0000:00:01.0"]),
    F4Gpu = filename:join(F4Br, "0000:04:00.0"),
    Write(F4Br, "class", <<"0x060400\n">>),
    Write(F4Br, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F4Br, "max_link_width", <<"4\n">>),
    Write(F4Gpu, "vendor", <<"0x10de\n">>),
    Write(F4Gpu, "device", <<"0x2b85\n">>),
    Write(F4Gpu, "removable", <<"removable\n">>),
    Write(F4Gpu, "current_link_speed", <<"8.0 GT/s PCIe\n">>),
    Write(F4Gpu, "current_link_width", <<"4\n">>),

    %% Fixture 5: RTX 5090 on Gen4 bridge with invalid width 3 check
    F5Br = filename:join([FixRoot, "f5", "pci0000:00", "0000:00:02.4"]),
    F5Gpu = filename:join(F5Br, "0000:06:00.0"),
    Write(F5Br, "class", <<"0x060400\n">>),
    Write(F5Br, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F5Br, "max_link_width", <<"32\n">>),
    Write(F5Gpu, "vendor", <<"0x10de\n">>),
    Write(F5Gpu, "device", <<"0x2b85\n">>),
    Write(F5Gpu, "power/runtime_status", <<"active\n">>),
    Write(F5Gpu, "current_link_speed", <<"2.5 GT/s PCIe\n">>),
    Write(F5Gpu, "current_link_width", <<"3\n">>),
    Write(F5Gpu, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F5Gpu, "max_link_width", <<"16\n">>),

    %% Fixture 6: 32-bit VMD domain root
    F6Br = filename:join([FixRoot, "f6", "pci10000:e0", "10000:e0:01.0"]),
    F6Gpu = filename:join(F6Br, "10000:e1:00.0"),
    Write(F6Br, "class", <<"0x060400\n">>),
    Write(F6Br, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F6Br, "max_link_width", <<"16\n">>),
    Write(F6Gpu, "vendor", <<"0x10de\n">>),
    Write(F6Gpu, "device", <<"0x2b85\n">>),
    Write(F6Gpu, "current_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F6Gpu, "current_link_width", <<"16\n">>),

    %% Fixture 7: ENOTDIR (<gpu>/power is a regular file -> rt=unreadable, fail-closed)
    F7Br = filename:join([FixRoot, "f7", "pci0000:00", "0000:00:02.4"]),
    F7Gpu = filename:join(F7Br, "0000:06:00.0"),
    Write(F7Br, "class", <<"0x060400\n">>),
    Write(F7Br, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F7Br, "max_link_width", <<"16\n">>),
    Write(F7Gpu, "vendor", <<"0x10de\n">>),
    Write(F7Gpu, "device", <<"0x2b85\n">>),
    Write(F7Gpu, "power", <<"not-a-dir\n">>),
    Write(F7Gpu, "current_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F7Gpu, "current_link_width", <<"16\n">>),

    %% Fixture 8: Removable upstream bridge with fixed endpoint (skips upstream walk)
    F8Br = filename:join([FixRoot, "f8", "pci0000:00", "0000:00:01.0"]),
    F8Gpu = filename:join(F8Br, "0000:04:00.0"),
    Write(F8Br, "class", <<"0x060400\n">>),
    Write(F8Br, "removable", <<"removable\n">>),
    Write(F8Br, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F8Br, "max_link_width", <<"4\n">>),
    Write(F8Gpu, "vendor", <<"0x10de\n">>),
    Write(F8Gpu, "device", <<"0x2b85\n">>),
    Write(F8Gpu, "removable", <<"fixed\n">>),
    Write(F8Gpu, "current_link_speed", <<"8.0 GT/s PCIe\n">>),
    Write(F8Gpu, "current_link_width", <<"4\n">>),

    %% Fixture 9: Invalid UTF-8 runtime_status -> rt=unreadable, fail-closed
    F9Br = filename:join([FixRoot, "f9", "pci0000:00", "0000:00:02.4"]),
    F9Gpu = filename:join(F9Br, "0000:06:00.0"),
    Write(F9Br, "class", <<"0x060400\n">>),
    Write(F9Br, "max_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F9Br, "max_link_width", <<"16\n">>),
    Write(F9Gpu, "vendor", <<"0x10de\n">>),
    Write(F9Gpu, "device", <<"0x2b85\n">>),
    Write(F9Gpu, "power/runtime_status", <<16#ff, 16#fe, "\n">>),
    Write(F9Gpu, "current_link_speed", <<"16.0 GT/s PCIe\n">>),
    Write(F9Gpu, "current_link_width", <<"16\n">>),

    %% Fixture 10: Removable hop-2 bridge in 3-hop switch chain (skips upstream walk)
    F10H3 = filename:join([FixRoot, "f10", "pci0000:00", "0000:00:01.0"]),
    F10H2 = filename:join(F10H3, "0000:01:00.0"),
    F10H1 = filename:join(F10H2, "0000:02:01.0"),
    F10Gpu = filename:join(F10H1, "0000:03:00.0"),
    Write(F10H3, "class", <<"0x060400\n">>),
    Write(F10H3, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F10H3, "max_link_width", <<"16\n">>),
    Write(F10H2, "class", <<"0x060400\n">>),
    Write(F10H2, "removable", <<"removable\n">>),
    Write(F10H2, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F10H2, "max_link_width", <<"16\n">>),
    Write(F10H1, "class", <<"0x060400\n">>),
    Write(F10H1, "removable", <<"fixed\n">>),
    Write(F10H1, "max_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F10H1, "max_link_width", <<"16\n">>),
    Write(F10Gpu, "vendor", <<"0x10de\n">>),
    Write(F10Gpu, "device", <<"0x2b85\n">>),
    Write(F10Gpu, "removable", <<"fixed\n">>),
    Write(F10Gpu, "current_link_speed", <<"32.0 GT/s PCIe\n">>),
    Write(F10Gpu, "current_link_width", <<"16\n">>),

    DumpPurePci = fun(Dir) ->
        RtLine =
            case silico_gpu_linux_pure:read_runtime_status_detail(Dir) of
                undefined -> [];
                RtBin -> [io_lib:format("rt=~s~n", [RtBin])]
            end,
        {Pci, _} = silico_gpu_linux_pure:read_pci_info(Dir),
        StrLines = [
            io_lib:format("~s=~s~n", [K, maps:get(K, Pci)])
            || K <- [slot, current_link_speed_raw, max_link_speed_raw],
               maps:is_key(K, Pci)
        ],
        IntLines = [
            io_lib:format("~s=~B~n", [K, maps:get(K, Pci)])
            || K <- [vendor_id, device_id, subsystem_vendor_id, subsystem_device_id,
                     revision, pci_class, current_link_width, max_link_width],
               maps:is_key(K, Pci)
        ],
        RemLine =
            case maps:find(removable, Pci) of
                {ok, RBool} -> [io_lib:format("removable=~s~n", [RBool])];
                error -> []
            end,
        UpLines =
            case maps:find(upstream_ports, Pci) of
                error -> [];
                {ok, Hops} ->
                    [
                        io_lib:format("up[~B]=~s|~s~n", [
                            Idx,
                            maps:get(max_link_speed_raw, H, <<>>),
                            case maps:find(max_link_width, H) of
                                {ok, W} -> integer_to_list(W);
                                error -> ""
                            end
                        ])
                        || {Idx, H} <- lists:zip(lists:seq(0, length(Hops) - 1), Hops)
                    ]
            end,
        iolist_to_binary([RtLine, StrLines, IntLines, RemLine, UpLines])
    end,

    PciFixtures = [F1Gpu, F2Gpu, F3Gpu, F4Gpu, F5Gpu, F6Gpu, F7Gpu, F8Gpu, F9Gpu, F10Gpu],
    lists:foreach(
        fun(Dir) ->
            COut = RunCmd(["--dump-pci", Dir]),
            POut = DumpPurePci(Dir),
            case COut =:= POut of
                true -> ok;
                false ->
                    io:format(standard_error, "PCI parity mismatch on ~s~nC:~n~s~nPure:~n~s~n", [Dir, COut, POut]),
                    halt(1)
            end
        end,
        PciFixtures
    ),

    %% SoC devfreq parity fixtures: suspended, ENOTDIR, multiline, active, absent
    SocSusp = filename:join([FixRoot, "soc_susp", "fb000000.gpu"]),
    SocEnotdir = filename:join([FixRoot, "soc_enotdir", "fb000000.gpu"]),
    SocMulti = filename:join([FixRoot, "soc_multi", "fb000000.gpu"]),
    SocAct = filename:join([FixRoot, "soc_act", "fb000000.gpu"]),
    SocAbs = filename:join([FixRoot, "soc_abs", "fb000000.gpu"]),
    lists:foreach(
        fun(D) ->
            Write(D, "devfreq/gpu0/available_frequencies", <<"300000000 600000000 1000000000\n">>),
            Write(D, "devfreq/gpu0/min_freq", <<"300000000\n">>),
            Write(D, "devfreq/gpu0/max_freq", <<"1000000000\n">>),
            Write(D, "devfreq/gpu0/cur_freq", <<"600000000\n">>)
        end,
        [SocSusp, SocEnotdir, SocMulti, SocAct, SocAbs]
    ),
    Write(SocSusp, "power/runtime_status", <<"suspended\n">>),
    Write(SocEnotdir, "power", <<"not-a-dir\n">>),
    Write(SocMulti, "power/runtime_status", <<"active\nextra\n">>),
    Write(SocAct, "power/runtime_status", <<"active\n">>),

    DumpPureDevfreq = fun(Dir) ->
        RtLine =
            case silico_gpu_linux_pure:read_runtime_status_detail(Dir) of
                undefined -> [];
                RtBin -> [io_lib:format("rt=~s~n", [RtBin])]
            end,
        Df = silico_gpu_linux_pure:read_devfreq(Dir),
        FreqLines = [
            io_lib:format("~s=~B~n", [K, maps:get(K, Df)])
            || K <- [min_freq_khz, max_freq_khz, cur_freq_khz],
               maps:is_key(K, Df)
        ],
        iolist_to_binary([RtLine, FreqLines])
    end,

    lists:foreach(
        fun(Dir) ->
            COut = RunCmd(["--dump-devfreq", Dir]),
            POut = DumpPureDevfreq(Dir),
            case COut =:= POut of
                true -> ok;
                false ->
                    io:format(standard_error, "Devfreq parity mismatch on ~s~nC:~n~s~nPure:~n~s~n", [Dir, COut, POut]),
                    halt(1)
            end
        end,
        [SocSusp, SocEnotdir, SocMulti, SocAct, SocAbs]
    ),
    <<"rt=suspended\n">> = RunCmd(["--dump-devfreq", SocSusp]),
    <<"rt=unreadable\n">> = RunCmd(["--dump-devfreq", SocEnotdir]),
    <<"rt=unreadable\n">> = RunCmd(["--dump-devfreq", SocMulti]),

    %% Tegra SoC device-tree compatible + normalization parity fixtures
    TegraSpecs = [
        {"gk20a", <<"nvidia,gk20a", 0>>, <<"sm_32">>, <<"NVIDIA Tegra Kepler GK20A">>, <<"kepler">>},
        {"gm20b", <<"nvidia,gm20b", 0>>, <<"sm_53">>, <<"NVIDIA Tegra Maxwell GM20B">>, <<"maxwell">>},
        {"tegra210_gm20b", <<"nvidia,tegra210-gm20b", 0, "nvidia,gm20b", 0>>, <<"sm_53">>, <<"NVIDIA Tegra Maxwell GM20B">>, <<"maxwell">>},
        {"gp10b", <<"nvidia,gp10b", 0>>, <<"sm_62">>, <<"NVIDIA Tegra Pascal GP10B">>, <<"pascal">>},
        {"gv11b", <<"nvidia,gv11b", 0>>, <<"sm_72">>, <<"NVIDIA Tegra Volta GV11B">>, <<"volta">>},
        {"ga10b", <<"nvidia,ga10b", 0>>, <<"sm_87">>, <<"NVIDIA Tegra Ampere GA10B">>, <<"ampere">>}
    ],
    DumpPureDt = fun(Dir) ->
        case silico_gpu_linux_pure:read_dt_compatible(Dir) of
            undefined -> <<>>;
            BinVal -> iolist_to_binary(["dt.compatible=", BinVal, "\n"])
        end
    end,
    lists:foreach(
        fun({Tag, RawBytes, ExpArch, ExpModel, ExpArchName}) ->
            Dir = filename:join([FixRoot, "tegra_dt", Tag]),
            Write(Dir, "of_node/compatible", RawBytes),
            COut = RunCmd(["--dump-dt", Dir]),
            POut = DumpPureDt(Dir),
            case COut =:= POut of
                true -> ok;
                false ->
                    io:format(standard_error, "DT parity mismatch on ~s~nC:~n~s~nPure:~n~s~n", [Dir, COut, POut]),
                    halt(1)
            end,
            <<"dt.compatible=", CompatWithNl/binary>> = COut,
            Compat = binary:part(CompatWithNl, 0, byte_size(CompatWithNl) - 1),
            MakeRaw = fun(CVal) ->
                #{
                    os => linux, arch => aarch64,
                    raw_devices => [#{
                        id => list_to_binary("/sys/devices/platform/17000000." ++ Tag),
                        name => <<"nvhost-gpu">>, bus => soc, driver => <<"gk20a">>, state => ready,
                        details => #{<<"linux.subsystem">> => <<"platform">>, <<"dt.compatible">> => CVal}
                    }]
                }
            end,
            #{devices := [CNorm]} = silico_gpu:normalize_raw(MakeRaw(Compat), nif),
            #{devices := [PNorm]} = silico_gpu:normalize_raw(MakeRaw(silico_gpu_linux_pure:read_dt_compatible(Dir)), pure_erlang),
            CNorm = PNorm,
            ExpArch = maps:get(architecture, CNorm),
            ExpModel = maps:get(model, CNorm),
            ExpArchName = maps:get(<<"nvidia.architecture">>, maps:get(details, CNorm))
        end,
        TegraSpecs
    ),
    DtEmpty = filename:join([FixRoot, "tegra_dt", "empty"]),
    DtNulLead = filename:join([FixRoot, "tegra_dt", "nul_lead"]),
    DtMissing = filename:join([FixRoot, "tegra_dt", "missing"]),
    Write(DtEmpty, "of_node/compatible", <<>>),
    Write(DtNulLead, "of_node/compatible", <<0, "nvidia,gv11b", 0>>),
    ok = filelib:ensure_dir(filename:join(DtMissing, "x")),
    lists:foreach(
        fun(Dir) ->
            <<>> = RunCmd(["--dump-dt", Dir]),
            <<>> = DumpPureDt(Dir)
        end,
        [DtEmpty, DtNulLead, DtMissing]
    ),
    io:format("[c-tests] C NIF vs pure_erlang sysfs fixture parity passed (10 PCI + 5 devfreq + 9 DT)~n"),
    halt(0).
'

if [ "$HAS_NVML" != "1" ]; then
    echo "[c-tests] SKIP: BEAM fake NVML tests skipped on non-LP64 target"
    echo "[c-tests] All Linux C fixture tests passed"
    exit 0
fi

echo "[c-tests] Running BEAM integration against fake libnvidia-ml.so.1"
SILICO_FAKE_NVML_STATS_FILE="$WORK_DIR/beam_nvml_stats.txt" \
LD_LIBRARY_PATH="$WORK_DIR/nvml_ok" \
erl -noshell -pa "$WORK_DIR/ebin" -eval '
    true = silico_gpu:nif_loaded(),
    {ok, Maps0} = file:read_file("/proc/self/maps"),
    nomatch = binary:match(Maps0, <<"libnvidia-ml">>),

    %% 1. Full enrichment across RTX 5090, H100 SXM, v1 fallback, v2 NO_PERMISSION non-fallback,
    %%    NVLink > 64, Rubin, unknown.
    {ok, Res1} = silico_gpu_nif:nvml_query([
        <<"0000:06:00.0">>, <<"0000:01:00.0">>, <<"0000:02:00.0">>,
        <<"0000:03:00.0">>, <<"0000:04:00.0">>, <<"0000:05:00.0">>, <<"0000:ff:00.0">>
    ]),
    #{cuda_driver_version := 13030, devices := D1, warnings := W1} = Res1,
    34190917632 = maps:get(vram_total_bytes, maps:get(<<"0000:06:00.0">>, D1)),
    18 = maps:get(nvlink_active_links, maps:get(<<"0000:01:00.0">>, D1)),
    25769803776 = maps:get(vram_total_bytes, maps:get(<<"0000:02:00.0">>, D1)),
    false = maps:is_key(vram_total_bytes, maps:get(<<"0000:03:00.0">>, D1)),
    72 = maps:get(nvlink_max_links, maps:get(<<"0000:04:00.0">>, D1)),
    false = maps:is_key(nvlink_active_links, maps:get(<<"0000:04:00.0">>, D1)),
    13 = maps:get(arch_enum, maps:get(<<"0000:05:00.0">>, D1)),
    true = lists:member(<<"nvml_partial:0000:03:00.0">>, W1),
    true = lists:member(<<"nvml_device_failed:0000:ff:00.0:not_found">>, W1),

    %% 2. > 64 slot chunking through silico_gpu_nvml:enrich/2 -> real NIF -> fake_nvml.
    RawDevs70 = [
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
        || Bus <- lists:seq(16#07, 16#4c)
    ],
    70 = length(RawDevs70),
    Base70 = silico_gpu:normalize_raw(#{os => linux, arch => x86_64, raw_devices => RawDevs70}, nif),
    Enriched70 = silico_gpu_nvml:enrich(Base70, true),
    true = maps:get(complete, maps:get(probe, Enriched70)),
    [] = maps:get(warnings, maps:get(probe, Enriched70)),
    true = lists:all(fun(D) -> maps:get(vram_bytes, D) =:= 85899345920 end, maps:get(devices, Enriched70)),

    io:format("[c-tests] BEAM fake NVML integration passed~n"),
    halt(0).
'
check_nvml_stats "$WORK_DIR/beam_nvml_stats.txt" 3
echo "[c-tests] BEAM fake NVML stats: $(cat "$WORK_DIR/beam_nvml_stats.txt")"

echo "[c-tests] Running BEAM 2-image cross-upgrade priv_data handoff & barrier contention test"
V1_DIR="$WORK_DIR/lib/silico_gpu-0.1.0"
V2_DIR="$WORK_DIR/lib/silico_gpu-0.2.0"
make -C "$REPO_ROOT" -B PRIV_DIR="$V1_DIR/priv" CFLAGS="-Werror" all
make -C "$REPO_ROOT" -B PRIV_DIR="$V2_DIR/priv" DEBUG=1 CFLAGS="-Werror" all
cp "$WORK_DIR/ebin/"*.beam "$V1_DIR/ebin/"
cp "$WORK_DIR/ebin/"*.beam "$V2_DIR/ebin/"

SILICO_TEST_WORK_DIR="$WORK_DIR" \
SILICO_FAKE_NVML_ENTERED_FILE="$WORK_DIR/beam_entered" \
SILICO_FAKE_NVML_RELEASE_FILE="$WORK_DIR/beam_release" \
SILICO_FAKE_NVML_STATS_FILE="$WORK_DIR/beam_upgrade_stats.txt" \
LD_LIBRARY_PATH="$WORK_DIR/nvml_ok" \
erl -noshell -pa "$V1_DIR/ebin" -eval '
    WorkDir = os:getenv("SILICO_TEST_WORK_DIR"),
    Entered = filename:join(WorkDir, "beam_entered"),
    Release = filename:join(WorkDir, "beam_release"),
    V2Ebin = filename:join([WorkDir, "lib", "silico_gpu-0.2.0", "ebin"]),
    WaitFile = fun Wait(Path, 0) ->
            io:format(standard_error, "Timed out waiting for ~s~n", [Path]),
            halt(1);
        Wait(Path, N) ->
            case filelib:is_file(Path) of
                true -> ok;
                false -> timer:sleep(1), Wait(Path, N - 1)
            end
    end,

    true = silico_gpu:nif_loaded(),
    Self = self(),
    spawn(fun() ->
        Self ! {holder, silico_gpu_nif:nvml_query([<<"0000:06:00.0">>])}
    end),
    ok = WaitFile(Entered, 10000),

    %% While v1 holds shared session_mutex, hot-upgrade to distinct native image v2!
    true = code:replace_path(silico_gpu, V2Ebin),
    {module, silico_gpu_nif} = code:load_file(silico_gpu_nif),

    {ok, MapsBoth} = file:read_file("/proc/self/maps"),
    true = binary:match(MapsBoth, <<"silico_gpu-0.1.0/priv/silico_gpu_nif.so">>) =/= nomatch,
    true = binary:match(MapsBoth, <<"silico_gpu-0.2.0/priv/silico_gpu_nif.so">>) =/= nomatch,

    %% Contending call through v2 MUST return busy immediately before Release exists.
    {ok, #{devices := BusyDevs, warnings := BusyWarns}} = silico_gpu_nif:nvml_query([<<"0000:06:00.0">>]),
    0 = map_size(BusyDevs),
    [<<"nvml_unavailable:busy">>] = BusyWarns,

    %% Release holder in v1, verify it completes, then purge v1 and verify v2 continues working.
    ok = file:write_file(Release, <<"go\n">>),
    receive
        {holder, {ok, #{devices := HolderDevs, warnings := []}}} ->
            34190917632 = maps:get(vram_total_bytes, maps:get(<<"0000:06:00.0">>, HolderDevs))
    after 10000 ->
        io:format(standard_error, "Timed out waiting for v1 holder~n", []),
        halt(1)
    end,
    _ = code:purge(silico_gpu_nif),

    %% Subsequent query through v2 succeeds using handed-off shared state.
    {ok, #{devices := AfterPurge, warnings := []}} = silico_gpu_nif:nvml_query([<<"0000:06:00.0">>]),
    34190917632 = maps:get(vram_total_bytes, maps:get(<<"0000:06:00.0">>, AfterPurge)),
    io:format("[c-tests] BEAM 2-image cross-upgrade handoff & barrier contention passed~n"),
    halt(0).
'
check_nvml_stats "$WORK_DIR/beam_upgrade_stats.txt" 2
echo "[c-tests] BEAM cross-upgrade stats: $(cat "$WORK_DIR/beam_upgrade_stats.txt")"

echo "[c-tests] Running BEAM broken-ABI zero-leak check"
LD_LIBRARY_PATH="$WORK_DIR/nvml_broken" \
erl -noshell -pa "$WORK_DIR/ebin" -eval '
    true = silico_gpu:nif_loaded(),
    lists:foreach(
        fun(_) ->
            {ok, #{devices := D, warnings := [<<"nvml_unavailable:abi_mismatch">>]}} =
                silico_gpu_nif:nvml_query([<<"0000:06:00.0">>]),
            0 = map_size(D)
        end,
        lists:seq(1, 20)
    ),
    {ok, Maps} = file:read_file("/proc/self/maps"),
    IsMusl =
        binary:match(Maps, <<"ld-musl">>) =/= nomatch orelse
        string:find(erlang:system_info(system_architecture), "musl") =/= nomatch,
    %% On glibc, dlclose() unmaps the invalid shared object cleanly.
    case IsMusl of
        false ->
            nomatch = binary:match(Maps, <<"libnvidia-ml">>);
        true ->
            ok
    end,
    io:format("[c-tests] BEAM broken-ABI zero-leak check passed (musl=~p)~n", [IsMusl]),
    halt(0).
'

echo "[c-tests] All Linux C fixture tests passed"
