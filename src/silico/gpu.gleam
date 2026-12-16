//// Read-only, non-intrusive GPU discovery, memory model, compute/graphics roles,
//// PCIe geometry, permissions, and capabilities introspection for Gleam on the BEAM.
////
//// All probes run live without internal caching because eGPUs, VFIO bindings,
//// container device permissions, and DVFS frequencies can change at runtime.

import silico/gpu/types.{
  type CapabilityValue, type Device, type ProbeError, type ProbeMethod,
  type Snapshot, Auto,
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

/// Returns the open namespaced `gpu.*` capability vector using `Auto`.
pub fn capabilities() -> Result(List(#(String, CapabilityValue)), ProbeError) {
  capabilities_with(Auto)
}

/// Returns the open namespaced `gpu.*` capability vector using an explicit method.
@external(erlang, "silico_gpu_gleam_ffi", "capabilities")
pub fn capabilities_with(
  method: ProbeMethod,
) -> Result(List(#(String, CapabilityValue)), ProbeError)

/// Formats detected GPU devices as a human-readable multi-line summary using `Auto`.
pub fn format_devices() -> Result(String, ProbeError) {
  format_devices_with(Auto)
}

/// Formats detected GPU devices using an explicit method.
@external(erlang, "silico_gpu_gleam_ffi", "format_devices")
pub fn format_devices_with(method: ProbeMethod) -> Result(String, ProbeError)
