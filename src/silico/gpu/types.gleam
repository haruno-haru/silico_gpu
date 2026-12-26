//// Structured types for `silico/gpu`.
////
//// Optional hardware metadata uses Gleam's built-in `Result(a, Nil)` so the
//// unified `silico_gpu` Hex package requires zero external runtime dependencies.

pub type ProbeMethod {
  Auto
  Nif
  PureErlang
}

pub type ActiveMethod {
  MethodNif
  MethodPureErlang
}

pub type DeviceKind {
  Integrated
  Discrete
  Virtual
  UnknownKind
}

pub type Bus {
  Soc
  Pci
  VirtualBus
  UnknownBus
}

pub type Role {
  Compute
  Graphics
}

pub type DeviceState {
  Ready
  Passthrough
  Unbound
  Offline
  UnknownState
}

pub type MemoryModel {
  Dedicated
  Unified
  UnknownMemoryModel
}

pub type ProbeError {
  NifNotLoaded
  UnsupportedOs
  InvalidMethod(String)
  ProbeFailed(String)
}

pub type DetailValue {
  DetailString(String)
  DetailInt(Int)
  DetailBool(Bool)
  DetailStringList(List(String))
  DetailIntList(List(Int))
}

pub type CapabilityValue {
  CapString(String)
  CapInt(Int)
  CapBool(Bool)
  CapStringList(List(String))
}

pub type Probe {
  Probe(method: ActiveMethod, complete: Bool, warnings: List(String))
}

pub type Host {
  Host(os: String, arch: String, kernel_release: Result(String, Nil))
}

pub type PciInfo {
  PciInfo(
    slot: Result(String, Nil),
    vendor_id: Result(Int, Nil),
    device_id: Result(Int, Nil),
    subsystem_vendor_id: Result(Int, Nil),
    subsystem_device_id: Result(Int, Nil),
    revision: Result(Int, Nil),
    pci_class: Result(Int, Nil),
    current_link_speed_mts: Result(Int, Nil),
    current_link_width: Result(Int, Nil),
    max_link_speed_mts: Result(Int, Nil),
    max_link_width: Result(Int, Nil),
  )
}

pub type Device {
  Device(
    id: Result(String, Nil),
    name: String,
    vendor: Result(String, Nil),
    family: Result(String, Nil),
    architecture: Result(String, Nil),
    model: Result(String, Nil),
    kind: DeviceKind,
    bus: Bus,
    roles: List(Role),
    driver: Result(String, Nil),
    driver_version: Result(String, Nil),
    state: DeviceState,
    device_path: Result(String, Nil),
    accessible: Result(Bool, Nil),
    removable: Result(Bool, Nil),
    memory_model: MemoryModel,
    vram_bytes: Result(Int, Nil),
    compute_units: Result(Int, Nil),
    min_freq_khz: Result(Int, Nil),
    max_freq_khz: Result(Int, Nil),
    cur_freq_khz: Result(Int, Nil),
    numa_node: Result(Int, Nil),
    iommu_groups: List(Int),
    pci: Result(PciInfo, Nil),
    details: List(#(String, DetailValue)),
  )
}

pub type Snapshot {
  Snapshot(vsn: Int, probe: Probe, host: Host, devices: List(Device))
}
