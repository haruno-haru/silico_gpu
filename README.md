# silico_gpu

Read-only, non-intrusive GPU discovery, memory model, compute/graphics roles,
PCIe geometry, device permissions, and capabilities introspection for Erlang,
Elixir, and Gleam.

Ships as a single zero-dependency Hex package (`mix`, `rebar3`, `gleam`) with an
optional C11 NIF and zero-dependency pure-Erlang OS probes for Linux and macOS.

```elixir
iex> {:ok, summary} = Silico.GPU.format_devices(); IO.puts(summary)
Silico.GPU (macos/aarch64, method=nif, devices=1)
  [0] sgx  Apple / agx (Apple A18 Pro)  kind=integrated  bus=soc  roles=compute,graphics  mem=unified  cu=5  freq=338-1470MHz  state=ready  driver=com.apple.AGXG17P 353.16
:ok
```

<details>
<summary>Show full snapshot output</summary>

```elixir
iex> Silico.GPU.probe()
{:ok,
 #Silico.GPU.Types.Snapshot<
   vsn: 1,
   probe: %Silico.GPU.Types.Probe{method: :nif, complete: true, warnings: []},
   host: %Silico.GPU.Types.Host{
     os: :macos,
     arch: :aarch64,
     kernel_release: "25.6.0"
   },
   devices: [
     %Silico.GPU.Types.Device{
       id: "IOService:/AppleARMPE/arm-io@10F00000/AppleH17PPlatformIO/sgx@70000000/AGXAcceleratorG17P",
       name: "sgx",
       vendor: "Apple",
       family: "agx",
       architecture: nil,
       model: "Apple A18 Pro",
       kind: :integrated,
       bus: :soc,
       roles: [:compute, :graphics],
       driver: "com.apple.AGXG17P",
       driver_version: "353.16",
       state: :ready,
       device_path: nil,
       accessible: nil,
       memory_model: :unified,
       vram_bytes: nil,
       compute_units: 5,
       min_freq_khz: 338_000,
       max_freq_khz: 1_470_000,
       cur_freq_khz: nil,
       numa_node: nil,
       pci: nil,
       iommu_groups: [],
       details: %{
         "dt.compatible" => "gpu,t8140",
         "iokit.class" => "AGXAcceleratorG17P",
         "iokit.gpu_gen" => 17,
         "iokit.gpu_var" => "P",
         "iokit.metal_plugin_class_name" => "AGXG17PDevice",
         "iokit.metal_plugin_name" => "AGXMetalG17P",
         "iokit.name_matched" => "gpu,t8140",
         "iokit.num_gps" => 2,
         "iokit.num_mgpus" => 1,
         "pmgr.freq_source" => "perf-states"
       }
     }
   ],
   ...
 >}
```

</details>

## Quick Start

### Elixir (`mix`)

```elixir
# mix.exs
def deps do
  [{:silico_gpu, "~> 0.1.3"}]
end
```

```elixir
{:ok, summary} = Silico.GPU.format_devices()            # probes live when no snapshot is passed
IO.puts(summary)

{:ok, snap} = Silico.GPU.probe()                        # always probes live (not cached internally)
{:ok, nvml_snap} = Silico.GPU.probe(nvml: true)         # opt-in read-only Linux NVML enrichment (requires NIF)
{:ok, vk_snap} = Silico.GPU.probe(vulkan: true)         # opt-in read-only Linux/Android Vulkan 1.1+ capabilities (requires NIF)
{:ok, mtl_snap} = Silico.GPU.probe(metal: true)         # opt-in read-only macOS Metal capabilities (requires NIF)
{:ok, devs} = Silico.GPU.devices(snap)                  # reuses snap; devices/0 or devices(opts) probes live
{:ok, caps} = Silico.GPU.capabilities(snap)             # merges cleanly with Silico.CPU and Silico.NPU
json = Jason.encode!(snap)                              # also supports Elixir 1.18+ JSON.encode!/1
```

### Erlang (`rebar3`)

```erlang
%% rebar.config
{deps, [{silico_gpu, "0.1.3"}]}.
```

```erlang
{ok, Summary} = silico_gpu:format_devices(),            %% probes live when no snapshot is passed
io:format("~ts~n", [Summary]),

{ok, Snap} = silico_gpu:probe(),                        %% always probes live (not cached internally)
{ok, NvmlSnap} = silico_gpu:probe(#{nvml => true}),     %% opt-in read-only Linux NVML enrichment (requires NIF)
{ok, VkSnap} = silico_gpu:probe(#{vulkan => true}),     %% opt-in read-only Linux/Android Vulkan 1.1+ capabilities (requires NIF)
{ok, MtlSnap} = silico_gpu:probe(#{metal => true}),     %% opt-in read-only macOS Metal capabilities (requires NIF)
{ok, Devs} = silico_gpu:devices(Snap),                  %% reuses Snap; devices/0 or devices(Opts) probes live
{ok, Caps} = silico_gpu:capabilities(Snap),
Json       = iolist_to_binary(json:encode(Snap)).       %% OTP 27+ stdlib json
```

### Gleam (`gleam`)

```toml
# gleam.toml
[dependencies]
silico_gpu = ">= 0.1.0 and < 1.0.0"
```

```gleam
import silico/gpu
import silico/gpu/types.{PureErlang}

pub fn inspect() {
  let assert Ok(summary) = gpu.format_devices()         // probes live
  let assert Ok(snap) = gpu.probe()                     // probes live (not cached internally)
  let devs = snap.devices                               // reuse snap directly; gpu.devices() probes live
  let assert Ok(caps) = gpu.capabilities()              // probes live
  let assert Ok(pure) = gpu.probe_with(PureErlang)
  let opts = gpu.options() |> gpu.with_nvml(True)
  let nvml_res = gpu.probe_with_options(opts)
  #(summary, snap, devs, caps, pure, nvml_res)
}
```

## What It Probes

- **Multi-GPU discovery (`devices`)**: enumerates zero, one, or multiple heterogeneous GPUs on a single host, merging DRM, KFD, `/proc/driver/nvidia`, and PCI metadata into one deterministic record per physical GPU sorted by canonical `id`.
- **Orthogonal classification (`vendor`, `family`, `kind`, `bus`, `roles`, `memory_model`)**:
  - `family`: normalized slug (`"agx"`, `"nvidia"`, `"amdgpu"`, `"intel-gpu"`, `"mali"`, `"adreno"`, `"videocore"`, `"powervr"`, `"vivante"`, `"virtio-gpu"`, `"vmwgfx"`, `"paravirt-gpu"`).
  - `kind`: `:integrated`, `:discrete`, `:virtual`, or `:unknown`.
  - `roles`: hardware-derived list of `:compute` and/or `:graphics` (for example headless `0x030200` / `0x038000` datacenter accelerators report `[:compute]`, combined GPUs report `[:compute, :graphics]`, and legacy GLES2-only drivers report `[:graphics]`).
  - `memory_model` and `vram_bytes`: distinguishes `:dedicated` VRAM from `:unified` SoC/APU memory; `vram_bytes` is populated only when the OS directly reports dedicated VRAM (never inferred from PCI BAR apertures and always `nil` for `:unified` GPUs).
- **Hardware geometry, removable eGPUs, & runtime permissions**: OS-reported `compute_units`, clock ranges (`min_freq_khz`, `max_freq_khz`, `cur_freq_khz`), zero-wake `removable` / external GPU detection (Linux PCI `/sys/bus/pci/devices/<bdf>/removable` and upstream PCIe bridge walks without waking `D3cold`; macOS IOKit `IOPCIExternal` / `IOPCITunnelled`), `pci` attachment and link geometry (including limiting upstream PCIe link details `pci.upstream_max_link_speed_mts` and `pci.upstream_max_link_width` on Linux, pairing opposite ends of each physical upstream switch link across odd-hop chains and selecting by effective PCIe payload bandwidth across non-removable upstream bridges, plus `pci.direct_partner_max_link_speed_mts` and `pci.direct_partner_max_link_width` when a higher-hop switch link is the bottleneck), `numa_node`, `iommu_groups`, `driver` / `driver_version`, `state` (`:ready`, `:passthrough`, `:unbound`, `:offline`, `:unknown`), `device_path`, and read-only `accessible` checks.
- **Formatted link summaries (`format_devices`)**: prints negotiated PCIe link speed and width (`@<speed>GT/s x<width>`) with compact parenthetical hints only when dimensions differ: `(max ...)` when the effective direct-link ceiling exceeds the negotiated link (operating below its advertised ceiling), `(path ...)` when a higher-hop upstream switch link bottlenecks the negotiated link or direct-link ceiling (short form when the other dimension matches both negotiated and max, e.g. `@32.0GT/s x16 (path x8)`, or full form when dimensions differ, e.g. `@2.5GT/s x4 (max 32.0GT/s, path 8.0GT/s x8, card x16)`), and `(card ...)` when the card's native maximum exceeds the negotiated/effective direct link (e.g. `@2.5GT/s x16 (max 16.0GT/s, card 32.0GT/s)`).
- **Open `details` & composable `capabilities`**: source-prefixed raw OS attributes (`drm.*`, `amdgpu.*`, `kfd.*`, `nvidia.*`, `nvml.*`, `vulkan.*`, `metal.*`, `pci.*`, `xe.*`, `mali.*`, `iokit.*`, `pmgr.*`, `dt.*`, `acpi.*`, `linux.*`) with closed JSON-safe value types, plus `"gpu.*"` capabilities (`gpu.count`, `gpu.ready_count`, `gpu.accessible_count`, `gpu.vendors`, `gpu.families`, `gpu.kinds`, `gpu.buses`, `gpu.roles`, `gpu.drivers`, `gpu.has_unified_memory`, `gpu.has_dedicated_vram`, `gpu.has_removable`, optional `gpu.dedicated_vram_bytes`, `gpu.probe_complete`, plus opt-in `gpu.apis`, `gpu.features`, `gpu.has_ray_query`, `gpu.has_ray_tracing`, `gpu.has_bc_compression`, `gpu.has_fp16`, `gpu.has_int64`, `gpu.has_bda`, `gpu.has_coop_matrix`, `gpu.has_mesh_shader`, `gpu.min_subgroup_size`, `gpu.max_subgroup_size`, and `gpu.metal_families` when enriched) designed to merge cleanly with `silico_cpu` and `silico_npu`.

## Live Probing, Zero-Wake, and Opt-In API Enrichment

- **Always live (no internal caching)**: eGPUs, VFIO bindings, container device cgroups, permissions, and DVFS frequencies can change at runtime. `silico_gpu` never caches snapshots internally; store and pass a `Snapshot` into `devices/1`, `capabilities/1`, or `format_devices/1` to reuse it without re-probing.
- **Default zero-wake guarantee (`nvml: false, vulkan: false, metal: false`)**: never `open()`s `/dev/*` device nodes, never initializes OpenGL, Vulkan, CUDA, ROCm, or Metal contexts, never loads vendor or graphics API shared libraries (`libnvidia-ml.so.1` / `libvulkan.so.1` / `Metal.framework`), and gates Linux PCIe link reads, upstream bridge walks, and `devfreq`/KGSL clock reads (across both PCI and SoC probes) on `power/runtime_status` (allowing wake-capable reads only when `"active"` or genuinely absent via `ENOENT` on kernels without `CONFIG_PM`; only recognized Linux `pm_runtime_status` ASCII values are emitted verbatim, while `ENOTDIR`, read errors, empty/unknown/malformed/non-UTF-8/NUL/truncated values, and unresolved PCI sysfs fallbacks emit `linux.power_runtime_status = "unreadable"` and fail closed so runtime-suspended `D3cold` GPUs are not woken). Because Linux sysfs has no atomic check-and-read primitive, a brief TOCTOU window remains if a device transitions into runtime suspend immediately after `power/runtime_status` is sampled.
- **Opt-in read-only Linux/Android Vulkan (`vulkan: true`)**:
  - Disabled by default (`vulkan: false`) and boolean-only. Requires the C11 NIF (`method: :pure_erlang, vulkan: true` returns `{:error, :vulkan_requires_nif}`).
  - Base `sysfs`/`procfs` discovery remains the sole enumeration authority; `libvulkan.so.1` is lazily `dlopen`ed only when at least one active, non-suspended ready GPU exists (skipping runtime-suspended GPUs as `vulkan_skipped:<ident>:suspended` and inaccessible device nodes as `vulkan_skipped:<ident>:inaccessible`).
  - Creates a minimal zero-layer Vulkan 1.1+ instance, queries read-only physical device properties and features (zero `vkCreateDevice`, zero queues, zero allocations), ignores CPU software rasterizers, matches devices back via `VK_EXT_pci_bus_info` / `vendorID:deviceID` / family, records `vulkan.*` detail keys, and cleanly calls `vkDestroyInstance` and `dlclose` under non-blocking dirty I/O session admission (`vulkan_unavailable:busy` on contention).
- **Opt-in read-only macOS Metal (`metal: true`)**:
  - Disabled by default (`metal: false`) and boolean-only. Requires the C11 NIF (`method: :pure_erlang, metal: true` returns `{:error, :metal_requires_nif}`).
  - Lazily `dlopen`s `Metal.framework` only when at least one ready macOS GPU exists, calls `MTLCopyAllDevices()` for read-only properties and `MTLGPUFamily` support (zero command queues), matches devices back by `registryID` / name, records `metal.*` detail keys, and cleanly releases the array and `dlclose`s under non-blocking dirty I/O session admission (`metal_unavailable:busy` on contention).
- **Opt-in read-only Linux NVML (`nvml: true`)**:
  - Disabled by default (`nvml: false`) and boolean-only (arbitrary library paths are rejected). Requires the C11 NIF (`method: :pure_erlang, nvml: true` returns `{:error, :nvml_requires_nif}`).
  - Base `sysfs`/`procfs` discovery remains the sole enumeration authority; `libnvidia-ml.so.1` is lazily `dlopen`ed only when at least one eligible Linux PCI GPU bound to the `nvidia` driver is present (`linux.power_runtime_status` is `"active"` or genuinely absent via `ENOENT` on kernels without `CONFIG_PM`, and confirmed accessible `/dev/nvidiaN` + `/dev/nvidiactl` character device nodes; DRM `/dev/dri/renderD*` access or plain files/directories do not admit NVML).
  - Because `libnvidia-ml.so.1` itself opens `/dev/nvidia*` and initializes NVML, enabling `nvml: true` may wake target/active NVIDIA GPUs and query driver state. Non-`"active"`/`"unreadable"` NVIDIA GPUs are skipped (`nvml_skipped:<slot>:suspended`) and GPUs without accessible `/dev/nvidiaN` + `/dev/nvidiactl` nodes are skipped (`nvml_skipped:<slot>:inaccessible`) without querying.
  - Uses non-blocking session admission on dirty I/O schedulers (shared across NIF hot upgrades): only one NVML session runs at a time, and contending callers return `"nvml_unavailable:busy"` immediately without blocking on the session mutex (while the single admitted caller executes synchronous driver calls). Large multi-GPU hosts (`> 64` eligible slots) are queried sequentially in batches of at most 64 slots; if a later chunk encounters `"nvml_unavailable:busy"` (or another `"nvml_unavailable:*"` error), earlier chunks' enrichment is retained, remaining chunks are skipped, `probe.complete` is set to `false`, and the warning is recorded.
  - Populates missing top-level `architecture` (`sm_XY`), dedicated `vram_bytes` (unlocking `gpu.dedicated_vram_bytes`; never set on unified GPUs), and `max_freq_khz`, keeps `compute_units` unset for NVIDIA, and records read-only non-PII `nvml.*` detail keys (`nvml.architecture`, `nvml.architecture_enum`, `nvml.compute_capability`, `nvml.cuda_driver_version`, `nvml.gpu_cores`, `nvml.max_clock_mem_mhz`, `nvml.pcie_device_max_gen`, `nvml.pcie_system_max_gen`, `nvml.pcie_system_max_width`, `nvml.power_limit_default_mw`, `nvml.power_limit_enforced_mw`, `nvml.mig_mode`, `nvml.ecc_mode`, `nvml.nvlink_max_links`, `nvml.nvlink_active_links`).
  - Any skipped GPU or NVML load/init/query/shutdown issue sets `probe.complete` to `false` and appends sanitized warnings (`nvml_unavailable:*`, `nvml_init_failed:*`, `nvml_shutdown_failed:*`, `nvml_device_failed:<slot>:<rc>`, `nvml_partial:<slot|cuda_driver>`, `nvml_skipped:<slot>:{suspended,inaccessible}`).
- **Privacy-preserving**: explicitly strips per-device hardware serials and NVIDIA `GPU UUID` strings (both in `/proc/driver/nvidia` and NVML queries).
- **Strict GPU boundary**: excludes display-only KMS controllers, BMC/2D framebuffers (`simpledrm`, `ast`, `mgag200`, `bochs-drm`, `linlondp`, `rockchip-drm`, `vc4` without render node), and software rasterizers (`llvmpipe`, `lavapipe`).

## Probe Methods and Disabling the NIF

| Method | Behavior |
| --- | --- |
| `auto` (default) | Uses C11 NIF if loaded, otherwise `pure_erlang`; returns `{:error, :unsupported_os}` on unsupported OS targets. |
| `nif` | Optional C11 NIF (`IOKit` on macOS; read-only `sysfs`/`procfs` + `stat`/`lstat`/`access` on Linux). |
| `pure_erlang` | No C code; reads Linux `sysfs`/`procfs` via `prim_file` or macOS `/usr/sbin/ioreg` in an isolated helper process. |

NIF opt-out precedence (highest to lowest):

1. `SILICO_GPU_NO_NIF` (`1`/`true`/`yes` disables; `0`/`false`/`no` enables, overriding config/target)
2. `SILICO_GPU_PURE_ERLANG` (same tri-state override)
3. `MIX_TARGET` or `REBAR_TARGET` containing `wasm`
4. App config: `config :silico_gpu, nif: false` (Elixir `config.exs` / `runtime.exs`) or `[{silico_gpu, [{nif, false}]}]` (Erlang `sys.config`)
5. Default: download a SHA-256 verified prebuilt NIF (for `mix` and `rebar3` on Linux glibc/musl and macOS `aarch64`/`x86_64`, no C compiler required), falling back to local C compilation and then `pure_erlang` if no C toolchain is available. Set `SILICO_GPU_BUILD_FROM_SOURCE=1` to skip prebuilt downloads, or `SILICO_GPU_REQUIRE_NIF=1` to fail the build if the NIF cannot be installed. `gleam build` does not invoke `Makefile` hooks, so pure-Gleam projects run on `pure_erlang` without native hooks by default.

## Platform Support

- **Live hardware tested**: macOS (`aarch64`), Linux (`aarch64`, `x86_64`).
- **Supported Linux discovery paths**: `/sys/class/drm` (`amdgpu`, `i915`, `xe`, `nouveau`, `nova`, `asahi`, `panthor`, `panfrost`, `lima`, `v3d`, `vc4`, `etnaviv`, `powervr`, `virtio-gpu`, `vmwgfx`, and generic render-capable platform GPUs), `/sys/class/kfd` (AMD KFD in-RAM topology), `/proc/driver/nvidia` (including container environments), Arm `mali_kbase` (`/dev/mali*`), Qualcomm `adreno`/`kgsl`, NVIDIA Jetson `gk20a` (`nvgpu`), and PCI GPU discovery (`vfio-pci` passthrough and unbound physical GPUs).
- **Supported macOS discovery paths**: pure `IOKit` `IOAccelerator` discovery (`AGXAccelerator*` with parent `sgx` DVFS clocks, `AMDRadeon*`, `Intel*`, `nvAccelerator`, and `AppleParavirtGPU`).

## License

Apache License 2.0 -- see [LICENSE](LICENSE).
