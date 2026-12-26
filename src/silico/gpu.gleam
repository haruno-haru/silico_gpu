//// Read-only, non-intrusive GPU discovery, memory model, compute/graphics roles,
//// PCIe geometry, permissions, and capabilities introspection for Gleam on the BEAM.
////
//// All probes run live without internal caching because eGPUs, VFIO bindings,
//// container device permissions, and DVFS frequencies can change at runtime.

import silico/gpu/types.{
  type CapabilityValue, type Device, type ProbeError, type ProbeMethod,
  type Snapshot, Auto,
}

/// Opaque builder for live probe options (`method`, `nvml`, `vulkan`, `metal`).
pub opaque type ProbeOptions {
  ProbeOptions(method: ProbeMethod, nvml: Bool, vulkan: Bool, metal: Bool)
}

/// Returns default live probe options (`method = Auto`, `nvml = False`, `vulkan = False`, `metal = False`).
pub fn options() -> ProbeOptions {
  ProbeOptions(method: Auto, nvml: False, vulkan: False, metal: False)
}

/// Sets the probe method on `ProbeOptions`.
pub fn with_method(opts: ProbeOptions, method: ProbeMethod) -> ProbeOptions {
  ProbeOptions(..opts, method: method)
}

/// Enables or disables opt-in read-only NVML enrichment on Linux (`False` by default).
pub fn with_nvml(opts: ProbeOptions, enabled: Bool) -> ProbeOptions {
  ProbeOptions(..opts, nvml: enabled)
}

/// Enables or disables opt-in read-only Vulkan 1.1+ enrichment on Linux/Android (`False` by default).
pub fn with_vulkan(opts: ProbeOptions, enabled: Bool) -> ProbeOptions {
  ProbeOptions(..opts, vulkan: enabled)
}

/// Enables or disables opt-in read-only Metal enrichment on macOS (`False` by default).
pub fn with_metal(opts: ProbeOptions, enabled: Bool) -> ProbeOptions {
  ProbeOptions(..opts, metal: enabled)
}

/// Returns `True` when the optional C11 NIF is loaded and enabled in the current BEAM node.
@external(erlang, "silico_gpu_gleam_ffi", "nif_loaded")
pub fn nif_loaded() -> Bool

/// Performs a live read-only probe of host GPU devices using `Auto`.
pub fn probe() -> Result(Snapshot, ProbeError) {
  probe_with(Auto)
}

/// Performs a live read-only probe using an explicit method (`Auto`, `Nif`, `PureErlang`).
@external(erlang, "silico_gpu_gleam_ffi", "probe")
pub fn probe_with(method: ProbeMethod) -> Result(Snapshot, ProbeError)

/// Performs a live read-only probe using explicit `ProbeOptions`.
pub fn probe_with_options(opts: ProbeOptions) -> Result(Snapshot, ProbeError) {
  probe_with_options_ffi(opts.method, opts.nvml, opts.vulkan, opts.metal)
}

@external(erlang, "silico_gpu_gleam_ffi", "probe_with_options")
fn probe_with_options_ffi(
  method: ProbeMethod,
  nvml: Bool,
  vulkan: Bool,
  metal: Bool,
) -> Result(Snapshot, ProbeError)

/// Returns the detected GPU devices using `Auto`.
pub fn devices() -> Result(List(Device), ProbeError) {
  devices_with(Auto)
}

/// Returns the detected GPU devices using an explicit method.
pub fn devices_with(method: ProbeMethod) -> Result(List(Device), ProbeError) {
  case probe_with(method) {
    Ok(snap) -> Ok(snap.devices)
    Error(err) -> Error(err)
  }
}

/// Returns the detected GPU devices using explicit `ProbeOptions`.
pub fn devices_with_options(
  opts: ProbeOptions,
) -> Result(List(Device), ProbeError) {
  case probe_with_options(opts) {
    Ok(snap) -> Ok(snap.devices)
    Error(err) -> Error(err)
  }
}

/// Returns the open namespaced `gpu.*` capability vector using `Auto`.
pub fn capabilities() -> Result(List(#(String, CapabilityValue)), ProbeError) {
  capabilities_with(Auto)
}

/// Returns the open namespaced `gpu.*` capability vector using an explicit method.
@external(erlang, "silico_gpu_gleam_ffi", "capabilities")
pub fn capabilities_with(
  method: ProbeMethod,
) -> Result(List(#(String, CapabilityValue)), ProbeError)

/// Returns the open namespaced `gpu.*` capability vector using explicit `ProbeOptions`.
pub fn capabilities_with_options(
  opts: ProbeOptions,
) -> Result(List(#(String, CapabilityValue)), ProbeError) {
  capabilities_with_options_ffi(opts.method, opts.nvml, opts.vulkan, opts.metal)
}

@external(erlang, "silico_gpu_gleam_ffi", "capabilities_with_options")
fn capabilities_with_options_ffi(
  method: ProbeMethod,
  nvml: Bool,
  vulkan: Bool,
  metal: Bool,
) -> Result(List(#(String, CapabilityValue)), ProbeError)

/// Formats detected GPU devices as a human-readable multi-line summary using `Auto`.
pub fn format_devices() -> Result(String, ProbeError) {
  format_devices_with(Auto)
}

/// Formats detected GPU devices using an explicit method.
@external(erlang, "silico_gpu_gleam_ffi", "format_devices")
pub fn format_devices_with(method: ProbeMethod) -> Result(String, ProbeError)

/// Formats detected GPU devices using explicit `ProbeOptions`.
pub fn format_devices_with_options(
  opts: ProbeOptions,
) -> Result(String, ProbeError) {
  format_devices_with_options_ffi(opts.method, opts.nvml, opts.vulkan, opts.metal)
}

@external(erlang, "silico_gpu_gleam_ffi", "format_devices_with_options")
fn format_devices_with_options_ffi(
  method: ProbeMethod,
  nvml: Bool,
  vulkan: Bool,
  metal: Bool,
) -> Result(String, ProbeError)
