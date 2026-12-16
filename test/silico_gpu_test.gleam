import silico/gpu
import silico/gpu/types.{MethodPureErlang, PureErlang}

pub fn main() {
  test_live_probe()
  test_pure_erlang_probe()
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
