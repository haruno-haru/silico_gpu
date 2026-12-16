# Changelog

All notable changes to this project will be documented in this file.

## [0.1.0] - 2026-12-16

### Added

- Unified zero-dependency Hex package (`mix`, `rebar3`, `gleam`) for live, read-only, non-intrusive GPU discovery across Erlang (`silico_gpu`), Elixir (`Silico.GPU`), and Gleam (`silico/gpu`).
- Optional C11 NIF (`IOKit` on macOS; read-only `sysfs`/`procfs` + `lstat`/`access` on Linux) with prebuilt SHA-256 verified NIF distribution (`scripts/fetch_nif.erl`), cross-compilation support, and zero-dependency pure-Erlang OS probes (`pure_erlang`) with identical normalized output.
- Multi-GPU discovery covering Apple Silicon and discrete macOS `IOAccelerator` devices (including self-describing `sgx` `perf-states` DVFS clocks without waking sleeping dGPUs), Linux DRM (`amdgpu`, `i915`, `xe`, `nouveau`, `nova`, `asahi`, `panthor`, `panfrost`, `lima`, `v3d`, `vc4`, `etnaviv`, `powervr`, `virtio-gpu`, `vmwgfx`, and generic render-capable platform GPUs), AMD KFD in-RAM topology (`gfx*`, CUs, HBM/VRAM), NVIDIA `/proc/driver/nvidia` + PCI/DRM deduplication (PII-free, container-safe), Arm `mali_kbase`, Qualcomm `adreno`/`kgsl`, NVIDIA Jetson `nvgpu`, and VFIO passthrough / unbound physical PCI GPUs.
- Display-only, BMC, and 2D framebuffer exclusion (`simpledrm`, `ast`, `mgag200`, `bochs-drm`, `linlondp`, `rockchip-drm`, `vc4` without render node, `msm_dpu` joined onto `adreno`).
- Orthogonal hardware schema (`kind`, `bus`, `roles`, `memory_model`, `vram_bytes`, `compute_units`, clocks, `pci`, `iommu_groups`, `details`) and composable `"gpu.*"` capability projection designed to merge cleanly with `silico_cpu` and `silico_npu`.
