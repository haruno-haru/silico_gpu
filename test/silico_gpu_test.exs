defmodule Silico.GPUTest do
  use ExUnit.Case, async: true

  alias Silico.GPU
  alias Silico.GPU.Types.{Device, Host, PCI, Probe, Snapshot}

  test "probes live host GPU devices, capabilities, formatted output, and JSON" do
    assert {:ok, %Snapshot{vsn: 1} = snap} = GPU.probe()
    assert %Probe{method: method, complete: complete} = snap.probe
    assert method in [:nif, :pure_erlang]
    assert is_boolean(complete)
    assert %Host{} = snap.host
    assert is_list(snap.devices)

    assert {:ok, devs} = GPU.devices(snap)
    assert devs == snap.devices

    assert {:ok, caps} = GPU.capabilities(snap)
    assert caps["gpu.count"] == length(devs)
    assert is_integer(caps["gpu.ready_count"])
    assert is_integer(caps["gpu.accessible_count"])
    assert is_list(caps["gpu.vendors"])
    assert is_list(caps["gpu.families"])
    assert is_list(caps["gpu.kinds"])
    assert is_list(caps["gpu.buses"])
    assert is_list(caps["gpu.roles"])
    assert is_list(caps["gpu.drivers"])
    assert is_boolean(caps["gpu.has_unified_memory"])
    assert is_boolean(caps["gpu.has_dedicated_vram"])
    assert caps["gpu.probe_complete"] == complete
    assert Enum.all?(Map.keys(caps), &String.starts_with?(&1, "gpu."))

    assert {:ok, summary} = GPU.format_devices(snap)
    assert summary =~ "Silico.GPU"

    refute inspect(snap) =~ "raw_erlang"

    if Code.ensure_loaded?(Jason) do
      encoded = Jason.encode!(snap)
      refute encoded =~ "raw_erlang"
      decoded = Jason.decode!(encoded)
      assert decoded["vsn"] == 1
      assert is_list(decoded["devices"])
    end

    if Code.ensure_loaded?(JSON) do
      encoded = JSON.encode!(snap)
      refute encoded =~ "raw_erlang"
      decoded = JSON.decode!(encoded)
      assert decoded["vsn"] == 1
      assert is_list(decoded["devices"])
    end
  end

  test "supports :pure_erlang method and enforces strict live-probe options" do
    assert {:ok, %Snapshot{probe: %Probe{method: :pure_erlang}}} = GPU.probe(method: :pure_erlang)
    assert {:error, {:unknown_options, [:force_refresh]}} = GPU.probe(force_refresh: true)
    assert {:error, {:invalid_method, :beam}} = GPU.probe(method: :beam)
    assert {:error, {:invalid_method, :bogus}} = GPU.probe(method: :bogus)
  end

  test "matches full normalized snapshot between :nif and :pure_erlang" do
    if GPU.nif_loaded?() do
      assert {:ok, %Snapshot{probe: %Probe{method: :nif}} = nif_snap} = GPU.probe(method: :nif)

      assert {:ok, %Snapshot{probe: %Probe{method: :pure_erlang}} = pure_snap} =
               GPU.probe(method: :pure_erlang)

      assert nif_snap.vsn == pure_snap.vsn
      assert nif_snap.host == pure_snap.host
      assert nif_snap.probe.complete == pure_snap.probe.complete
      assert nif_snap.probe.warnings == pure_snap.probe.warnings
      assert length(nif_snap.devices) == length(pure_snap.devices)

      Enum.zip(nif_snap.devices, pure_snap.devices)
      |> Enum.each(fn {d1, d2} ->
        assert is_integer(d1.cur_freq_khz) == is_integer(d2.cur_freq_khz)
        assert %{d1 | cur_freq_khz: nil} == %{d2 | cur_freq_khz: nil}
      end)

      assert {:ok, nif_caps} = GPU.capabilities(nif_snap)
      assert {:ok, pure_caps} = GPU.capabilities(pure_snap)
      assert nif_caps == pure_caps
    else
      assert {:ok, %Snapshot{probe: %Probe{method: :pure_erlang}}} = GPU.probe()
      assert {:error, :nif_not_loaded} = GPU.probe(method: :nif)
    end
  end

  test "converts normalized Erlang GPU maps into typed Elixir structs" do
    raw = %{
      os: :linux,
      arch: :x86_64,
      kernel_release: "6.12.0",
      complete: true,
      warnings: [],
      raw_devices: [
        %{
          id: "/sys/devices/pci0000:00/0000:00:03.0",
          name: "nvidia0",
          vendor: "NVIDIA",
          family: "nvidia",
          model: "NVIDIA L4",
          kind: :discrete,
          bus: :pci,
          memory_model: :dedicated,
          driver: "nvidia",
          driver_version: "580.82.07",
          phase: 1,
          priority: 10,
          state: :ready,
          device_path: "/dev/nvidia0",
          accessible: true,
          pci: %{
            slot: "0000:00:03.0",
            vendor_id: 0x10DE,
            device_id: 0x27B8,
            pci_class: 0x030200,
            current_link_speed_raw: "16.0 GT/s PCIe",
            current_link_width: 16
          },
          details: %{"nvidia.open_kernel_module" => true}
        }
      ]
    }

    snap = :silico_gpu.normalize_raw(raw, :nif) |> GPU.from_erlang()

    assert [%Device{pci: %PCI{} = pci} = gpu] = snap.devices
    assert gpu.vendor == "NVIDIA"
    assert gpu.family == "nvidia"
    assert gpu.model == "NVIDIA L4"
    assert gpu.kind == :discrete
    assert gpu.memory_model == :dedicated
    assert gpu.roles == [:compute]
    assert gpu.vram_bytes == nil
    assert pci.current_link_speed_mts == 16000
    assert pci.current_link_width == 16
  end
end
