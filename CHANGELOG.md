# Changelog

All notable changes to this project will be documented in this file.

## [0.1.4] - 2026-12-26

### Added
- Removable / external GPU (`removable`) detection across Linux PCIe/Thunderbolt sysfs and macOS IORegistry with consistent Erlang, Elixir, and Gleam types.
- Opt-in read-only Vulkan (`vulkan: true` / `SILICO_GPU_VULKAN=1`) and macOS Metal (`metal: true` / `SILICO_GPU_METAL=1`) enrichment probes via dynamic library loading with zero hard link dependencies and deterministic C/BEAM fixture coverage.

## [0.1.3] - 2026-12-24

### Added
- Opt-in read-only Linux NVML enrichment (`nvml: true` / `SILICO_GPU_NVML=1`) via dynamic `dlopen("libnvidia-ml.so.1")` with zero hard link dependency, deterministic fake-NVML C/BEAM fixture coverage, and safe cross-upgrade NIF handoff.
- Upstream PCIe root-port and switch bridge geometry probing (`bridge_max_link_*`, `bridge_cur_link_*`, `effective_link_*`) to surface PCIe link bottlenecks.
- NVIDIA Jetson SoC DeviceTree compatible mapping (`gk20a` / `sm_32`, `gm20b` / `sm_53`, `gp10b` / `sm_62`, `gv11b` / `sm_72`, `ga10b` / `sm_87`) into normalized `architecture`, `model`, and `details["nvidia.architecture"]` with full C NIF and `pure_erlang` parity.

### Fixed
- Gate Linux PCIe link speed and width sysfs reads on runtime-PM active status to prevent waking suspended discrete GPUs, and harden `read_dt_compatible` error handling in `c_src/silico_gpu_nif.c`.

## [0.1.2] - 2026-12-21

### Fixed
- Initialize `name_buf[64]` before inspecting DRM card directories in `c_src/silico_gpu_nif.c`, eliminating uninitialized stack reads, and add `on_load`/`on_upgrade` NIF callbacks so hot code upgrades succeed cleanly.
- Replace `sscanf` numeric parsing with bounded, overflow-checked integer and hex parsers, align 64-bit PCI and sysfs numeric file caps and byte-level trimming between the C NIF and `pure_erlang` backend, and discard partial AMD KFD and NVIDIA `/proc/driver/nvidia` records on stream read errors.
- Add source-parity tests across DRM driver tables, numeric bounds, and live NIF hot-upgrade checks.

## [0.1.1] - 2026-12-16

### Fixed
- AMD APU vs discrete GPU classification: replace inverted `smartshift_apu_power` check with zero-wake kernel-verified ladder (`board_info` stat, `uma/carveout`, `hwmon/in1_label == "vddnb"`, Linux `>= 6.7` absence of `board_info`, and KFD unified-memory fallback) while preserving raw `amdgpu.vram_total_bytes` / `kfd.local_mem_bytes` in `details` and excluding phantom `amdgpu_xcp*` nodes.
- Intel `i915` / `xe` sysfs accuracy and zero-wake safety: read `i915` `gt/gtN/rps_*` and backport `lmem_total_bytes` from `/sys/class/drm/<card>/`, pick render GT for `xe` and gate both `rp0_freq` and `act_freq` on `!is_suspended`, drop PVC-only `tile0/memory/freq0`, and replace the `0x0380` class rule with `hwmon` + PCI root-complex bus-0 classification (`0x0380` integrated Intel GPUs now report `[:compute, :graphics]`).
- NVIDIA / Nova / Jetson support: fix Jetson platform driver path to `/sys/bus/platform/drivers/gk20a`, promote `auxiliary` bus `nova-drm` devices to parent PCI, recognize PCI zero-FB integrated GPUs (Thor / GB10), GH200/GB200/GR100 C2C coherence, `numa_status`, and Optimus `0x0302` graphics+compute roles, strip `"N/A"` / `"??."` placeholders, and exclude Orin `nv_platform`.
- macOS IOKit fixes: match legacy `nvAccelerator` instead of `NVDA*`, read parent `IOPCIDevice` `"model"` fallback and `"IOPCITunnelled"`, and stop skipping discrete AMD VRAM on `"built-in"` (skip only Intel `0x8086`).
- Linux DRM virtual/display exclusions: filter `faux` subsystem and `vgem`/`vkms`/`tegra_drm`/`omapdrm`/`loongson`, fix driver-name typos (`sti`, `mali-dp`, `atmel-hlcdc-display-controller`, `fsl-dcu`, `stm32-display`, `hibmc-drm`), and inspect zero-wake `virtio_gpu` `features` bitstring for 3D capability.

## [0.1.0] - 2026-12-16

### Added

- Unified zero-dependency Hex package (`mix`, `rebar3`, `gleam`) for live, read-only, non-intrusive GPU discovery across Erlang (`silico_gpu`), Elixir (`Silico.GPU`), and Gleam (`silico/gpu`).
- Optional C11 NIF (`IOKit` on macOS; read-only `sysfs`/`procfs` + `lstat`/`access` on Linux) with prebuilt SHA-256 verified NIF distribution (`scripts/fetch_nif.erl`), cross-compilation support, and zero-dependency pure-Erlang OS probes (`pure_erlang`) with identical normalized output.
- Multi-GPU discovery covering Apple Silicon and discrete macOS `IOAccelerator` devices (including self-describing `sgx` `perf-states` DVFS clocks without waking sleeping dGPUs), Linux DRM (`amdgpu`, `i915`, `xe`, `nouveau`, `nova`, `asahi`, `panthor`, `panfrost`, `lima`, `v3d`, `vc4`, `etnaviv`, `powervr`, `virtio-gpu`, `vmwgfx`, and generic render-capable platform GPUs), AMD KFD in-RAM topology (`gfx*`, CUs, HBM/VRAM), NVIDIA `/proc/driver/nvidia` + PCI/DRM deduplication (PII-free, container-safe), Arm `mali_kbase`, Qualcomm `adreno`/`kgsl`, NVIDIA Jetson `nvgpu`, and VFIO passthrough / unbound physical PCI GPUs.
- Display-only, BMC, and 2D framebuffer exclusion (`simpledrm`, `ast`, `mgag200`, `bochs-drm`, `linlondp`, `rockchip-drm`, `vc4` without render node, `msm_dpu` joined onto `adreno`).
- Orthogonal hardware schema (`kind`, `bus`, `roles`, `memory_model`, `vram_bytes`, `compute_units`, clocks, `pci`, `iommu_groups`, `details`) and composable `"gpu.*"` capability projection designed to merge cleanly with `silico_cpu` and `silico_npu`.
