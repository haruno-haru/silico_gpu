import silico/gpu
import silico/gpu/types.{
  type Device, type Snapshot, Auto, MethodPureErlang, Pci, ProbeFailed,
  PureErlang, Ready,
}

pub fn main() {
  test_live_probe()
  test_pure_erlang_probe()
  test_probe_options()
  Nil
}

fn test_live_probe() {
  let assert Ok(snap) = gpu.probe()
  let assert True = snap.vsn == 1
  let assert Ok(devs) = gpu.devices()
  let assert True = list_len(devs) == list_len(snap.devices)

  let assert Ok(caps) = gpu.capabilities()
  let assert True = has_cap(caps, "gpu.count")
  let assert True = has_cap(caps, "gpu.families")
  let assert True = has_cap(caps, "gpu.roles")
  let assert True = has_cap(caps, "gpu.probe_complete")

  let assert Ok(summary) = gpu.format_devices()
  let assert True = summary != ""
  Nil
}

fn test_pure_erlang_probe() {
  let assert Ok(snap) = gpu.probe_with(PureErlang)
  let assert MethodPureErlang = snap.probe.method
  Nil
}

fn test_probe_options() {
  let opts =
    gpu.options()
    |> gpu.with_method(Auto)
    |> gpu.with_nvml(False)
    |> gpu.with_vulkan(False)
    |> gpu.with_metal(False)
  let assert Ok(snap) = gpu.probe_with_options(opts)
  let assert True = snap.vsn == 1
  let assert Ok(devs) = gpu.devices_with_options(opts)
  let assert True = list_len(devs) == list_len(snap.devices)
  let assert Ok(caps) = gpu.capabilities_with_options(opts)
  let assert True = has_cap(caps, "gpu.count")
  let assert True = has_cap(caps, "gpu.has_removable")
  let assert Ok(summary) = gpu.format_devices_with_options(opts)
  let assert True = summary != ""

  case has_linux_nvidia_pci_candidate(snap) {
    True -> Nil
    False -> {
      let nvml_opts =
        gpu.options() |> gpu.with_method(Auto) |> gpu.with_nvml(True)
      let assert Ok(nvml_snap) = gpu.probe_with_options(nvml_opts)
      let assert True = nvml_snap.vsn == 1
      let assert True = nvml_snap.probe.complete == snap.probe.complete
      let assert True = nvml_snap.probe.warnings == snap.probe.warnings
      Nil
    }
  }

  let bad_opts =
    gpu.options() |> gpu.with_method(PureErlang) |> gpu.with_nvml(True)
  let assert Error(ProbeFailed("nvml_requires_nif")) =
    gpu.probe_with_options(bad_opts)
  let assert Error(ProbeFailed("nvml_requires_nif")) =
    gpu.devices_with_options(bad_opts)
  let assert Error(ProbeFailed("nvml_requires_nif")) =
    gpu.capabilities_with_options(bad_opts)
  let assert Error(ProbeFailed("nvml_requires_nif")) =
    gpu.format_devices_with_options(bad_opts)

  let bad_vk_opts =
    gpu.options() |> gpu.with_method(PureErlang) |> gpu.with_vulkan(True)
  let assert Error(ProbeFailed("vulkan_requires_nif")) =
    gpu.probe_with_options(bad_vk_opts)
  let assert Error(ProbeFailed("vulkan_requires_nif")) =
    gpu.devices_with_options(bad_vk_opts)
  let assert Error(ProbeFailed("vulkan_requires_nif")) =
    gpu.capabilities_with_options(bad_vk_opts)
  let assert Error(ProbeFailed("vulkan_requires_nif")) =
    gpu.format_devices_with_options(bad_vk_opts)

  let bad_mtl_opts =
    gpu.options() |> gpu.with_method(PureErlang) |> gpu.with_metal(True)
  let assert Error(ProbeFailed("metal_requires_nif")) =
    gpu.probe_with_options(bad_mtl_opts)
  let assert Error(ProbeFailed("metal_requires_nif")) =
    gpu.devices_with_options(bad_mtl_opts)
  let assert Error(ProbeFailed("metal_requires_nif")) =
    gpu.capabilities_with_options(bad_mtl_opts)
  let assert Error(ProbeFailed("metal_requires_nif")) =
    gpu.format_devices_with_options(bad_mtl_opts)
  Nil
}

fn has_linux_nvidia_pci_candidate(snap: Snapshot) -> Bool {
  case snap.host.os == "linux" {
    False -> False
    True -> any_nvidia_pci_ready(snap.devices)
  }
}

fn any_nvidia_pci_ready(devices: List(Device)) -> Bool {
  case devices {
    [] -> False
    [d, ..rest] ->
      case
        d.family == Ok("nvidia")
        && d.driver == Ok("nvidia")
        && d.bus == Pci
        && d.state == Ready
      {
        True -> True
        False -> any_nvidia_pci_ready(rest)
      }
  }
}

fn list_len(items: List(a)) -> Int {
  case items {
    [] -> 0
    [_, ..rest] -> 1 + list_len(rest)
  }
}

fn has_cap(caps: List(#(String, a)), target: String) -> Bool {
  case caps {
    [] -> False
    [#(k, _), ..rest] ->
      case k == target {
        True -> True
        False -> has_cap(rest, target)
      }
  }
}
