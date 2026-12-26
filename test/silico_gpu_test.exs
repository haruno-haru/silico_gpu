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
    assert is_boolean(caps["gpu.has_removable"])
    assert caps["gpu.probe_complete"] == complete
    refute Map.has_key?(caps, "gpu.apis")
    refute Map.has_key?(caps, "gpu.features")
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
    assert {:ok, %Snapshot{vsn: 1} = base} = GPU.probe(nvml: false)

    has_linux_nvidia_pci? =
      base.host.os == :linux and
        Enum.any?(base.devices, fn d ->
          d.family == "nvidia" and d.driver == "nvidia" and d.bus == :pci and d.state == :ready
        end)

    if not has_linux_nvidia_pci? do
      assert {:ok, %Snapshot{probe: nvml_probe}} = GPU.probe(nvml: true)
      assert nvml_probe.complete == base.probe.complete
      assert nvml_probe.warnings == base.probe.warnings
    end

    assert {:error, {:unknown_options, [:force_refresh]}} = GPU.probe(force_refresh: true)
    assert {:error, {:invalid_method, :beam}} = GPU.probe(method: :beam)
    assert {:error, {:invalid_method, :bogus}} = GPU.probe(method: :bogus)
    assert {:error, {:invalid_nvml, "yes"}} = GPU.probe(nvml: "yes")
    assert {:error, {:invalid_nvml, "/tmp/libnvml.so"}} = GPU.probe(nvml: "/tmp/libnvml.so")
    assert {:error, {:invalid_vulkan, "yes"}} = GPU.probe(vulkan: "yes")

    assert {:error, {:invalid_vulkan, "/tmp/libvulkan.so"}} =
             GPU.probe(vulkan: "/tmp/libvulkan.so")

    assert {:error, {:invalid_metal, "yes"}} = GPU.probe(metal: "yes")
    assert {:error, {:invalid_metal, 1}} = GPU.probe(metal: 1)
    assert {:error, :nvml_requires_nif} = GPU.probe(method: :pure_erlang, nvml: true)
    assert {:error, :nvml_requires_nif} = GPU.devices(method: :pure_erlang, nvml: true)
    assert {:error, :nvml_requires_nif} = GPU.capabilities(method: :pure_erlang, nvml: true)
    assert {:error, :nvml_requires_nif} = GPU.format_devices(method: :pure_erlang, nvml: true)
    assert {:error, :vulkan_requires_nif} = GPU.probe(method: :pure_erlang, vulkan: true)
    assert {:error, :vulkan_requires_nif} = GPU.devices(method: :pure_erlang, vulkan: true)
    assert {:error, :vulkan_requires_nif} = GPU.capabilities(method: :pure_erlang, vulkan: true)
    assert {:error, :vulkan_requires_nif} = GPU.format_devices(method: :pure_erlang, vulkan: true)
    assert {:error, :metal_requires_nif} = GPU.probe(method: :pure_erlang, metal: true)
    assert {:error, :metal_requires_nif} = GPU.devices(method: :pure_erlang, metal: true)
    assert {:error, :metal_requires_nif} = GPU.capabilities(method: :pure_erlang, metal: true)
    assert {:error, :metal_requires_nif} = GPU.format_devices(method: :pure_erlang, metal: true)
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

        if d1.pci && d2.pci do
          assert is_integer(d1.pci.current_link_speed_mts) ==
                   is_integer(d2.pci.current_link_speed_mts)

          assert is_integer(d1.pci.current_link_width) == is_integer(d2.pci.current_link_width)
        end

        assert strip_live_fields(d1) == strip_live_fields(d2)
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

  test "formats PCIe upstream bottlenecks and maps NVML enrichment into typed structs" do
    raw = %{
      os: :linux,
      arch: :x86_64,
      kernel_release: "5.15.0-91-generic",
      complete: true,
      warnings: [],
      raw_devices: [
        %{
          id: "/sys/devices/pci0000:00/0000:00:02.4/0000:06:00.0",
          name: "nvidia0",
          vendor: "NVIDIA",
          family: "nvidia",
          model: "NVIDIA GeForce RTX 5090",
          bus: :pci,
          driver: "nvidia",
          driver_version: "610.57.04",
          phase: 1,
          priority: 10,
          state: :ready,
          device_path: "/dev/nvidia0",
          accessible: true,
          pci: %{
            slot: "0000:06:00.0",
            vendor_id: 0x10DE,
            device_id: 0x2B85,
            pci_class: 0x030000,
            current_link_speed_raw: "2.5 GT/s PCIe",
            current_link_width: 16,
            max_link_speed_raw: "32.0 GT/s PCIe",
            max_link_width: 16,
            upstream_ports: [%{max_link_speed_raw: "16.0 GT/s PCIe", max_link_width: 32}]
          },
          details: %{"linux.power_runtime_status" => "active"}
        }
      ]
    }

    base_erl = :silico_gpu.normalize_raw(raw, :nif)

    enriched_erl =
      :silico_gpu_nvml.enrich(base_erl, true, fn ["0000:06:00.0"] ->
        {:ok,
         %{
           cuda_driver_version: 13030,
           warnings: [],
           devices: %{
             "0000:06:00.0" => %{
               vram_total_bytes: 34_190_917_632,
               cc_major: 12,
               cc_minor: 0,
               arch_enum: 10,
               gpu_cores: 21_760,
               max_clock_sm_mhz: 3150,
               max_clock_mem_mhz: 14_001,
               pcie_device_max_gen: 5,
               pcie_system_max_gen: 4,
               pcie_system_max_width: 16,
               power_limit_default_mw: 600_000,
               power_limit_enforced_mw: 400_000
             }
           }
         }}
      end)

    snap = GPU.from_erlang(enriched_erl)
    assert [%Device{pci: %PCI{} = pci} = gpu] = snap.devices
    assert gpu.architecture == "sm_120"
    assert gpu.vram_bytes == 34_190_917_632
    assert gpu.compute_units == nil
    assert gpu.max_freq_khz == 3_150_000
    assert pci.max_link_speed_mts == 32000
    assert gpu.details["pci.upstream_max_link_speed_mts"] == 16000
    assert gpu.details["pci.upstream_max_link_width"] == 32
    assert gpu.details["nvml.architecture"] == "blackwell"
    assert gpu.details["nvml.cuda_driver_version"] == "13.3"
    assert gpu.details["nvml.gpu_cores"] == 21_760

    assert {:ok, caps} = GPU.capabilities(snap)
    assert caps["gpu.dedicated_vram_bytes"] == 34_190_917_632

    assert {:ok, summary} = GPU.format_devices(snap)
    assert summary =~ "pci=10de:2b85@2.5GT/s x16 (max 16.0GT/s, card 32.0GT/s)"

    asym_raw = %{
      os: :linux,
      arch: :x86_64,
      raw_devices: [
        %{
          id: "/sys/devices/pci0000:00/0000:00:01.0/0000:01:00.0/0000:02:01.0/0000:03:00.0",
          name: "nvidia0",
          vendor: "NVIDIA",
          family: "nvidia",
          bus: :pci,
          driver: "nvidia",
          state: :ready,
          pci: %{
            slot: "0000:03:00.0",
            vendor_id: 0x10DE,
            device_id: 0x2B85,
            current_link_speed_raw: "32.0 GT/s PCIe",
            current_link_width: 16,
            max_link_speed_raw: "32.0 GT/s PCIe",
            max_link_width: 16,
            upstream_ports: [
              %{max_link_speed_raw: "32.0 GT/s PCIe", max_link_width: 16},
              %{max_link_speed_raw: "32.0 GT/s PCIe", max_link_width: 8},
              %{max_link_speed_raw: "32.0 GT/s PCIe", max_link_width: 8}
            ]
          }
        }
      ]
    }

    asym_snap = :silico_gpu.normalize_raw(asym_raw, :nif) |> GPU.from_erlang()
    assert [%Device{} = asym_dev] = asym_snap.devices
    assert asym_dev.details["pci.upstream_max_link_width"] == 8
    assert asym_dev.details["pci.direct_partner_max_link_width"] == 16
    assert {:ok, asym_summary} = GPU.format_devices(asym_snap)
    assert asym_summary =~ "pci=10de:2b85@32.0GT/s x16 (path x8)"

    idle_cross_raw = %{
      os: :linux,
      arch: :x86_64,
      raw_devices: [
        %{
          id: "/sys/devices/pci0000:00/0000:00:01.0/0000:01:00.0/0000:02:01.0/0000:03:00.0",
          name: "nvidia0",
          vendor: "NVIDIA",
          family: "nvidia",
          bus: :pci,
          driver: "nvidia",
          state: :ready,
          pci: %{
            slot: "0000:03:00.0",
            vendor_id: 0x10DE,
            device_id: 0x2B85,
            current_link_speed_raw: "2.5 GT/s PCIe",
            current_link_width: 4,
            max_link_speed_raw: "32.0 GT/s PCIe",
            max_link_width: 16,
            upstream_ports: [
              %{max_link_speed_raw: "32.0 GT/s PCIe", max_link_width: 4},
              %{max_link_speed_raw: "8.0 GT/s PCIe", max_link_width: 8},
              %{max_link_speed_raw: "8.0 GT/s PCIe", max_link_width: 8}
            ]
          }
        }
      ]
    }

    idle_cross_snap = :silico_gpu.normalize_raw(idle_cross_raw, :nif) |> GPU.from_erlang()
    assert {:ok, idle_cross_summary} = GPU.format_devices(idle_cross_snap)

    assert idle_cross_summary =~
             "pci=10de:2b85@2.5GT/s x4 (max 32.0GT/s, path 8.0GT/s x8, card x16)"

    assert is_binary(Jason.encode!(idle_cross_snap))
  end

  test "maps NVIDIA Tegra SoC device-tree compatibles to architecture and model" do
    cases = [
      {"nvidia,gk20a", "sm_32", "NVIDIA Tegra Kepler GK20A", "kepler"},
      {"nvidia,gm20b", "sm_53", "NVIDIA Tegra Maxwell GM20B", "maxwell"},
      {"nvidia,tegra210-gm20b", "sm_53", "NVIDIA Tegra Maxwell GM20B", "maxwell"},
      {"nvidia,gp10b", "sm_62", "NVIDIA Tegra Pascal GP10B", "pascal"},
      {"nvidia,gv11b", "sm_72", "NVIDIA Tegra Volta GV11B", "volta"},
      {"nvidia,ga10b", "sm_87", "NVIDIA Tegra Ampere GA10B", "ampere"}
    ]

    for {compat, exp_arch, exp_model, exp_arch_name} <- cases do
      raw = %{
        os: :linux,
        arch: :aarch64,
        kernel_release: "5.10.0-tegra",
        complete: true,
        warnings: [],
        raw_devices: [
          %{
            id: "/sys/devices/platform/17000000.gpu",
            name: "nvhost-gpu",
            vendor: "NVIDIA",
            family: "nvidia",
            kind: :integrated,
            bus: :soc,
            memory_model: :unified,
            driver: "gk20a",
            state: :ready,
            device_path: "/dev/nvhost-gpu",
            accessible: true,
            details: %{
              "linux.subsystem" => "platform",
              "dt.compatible" => compat
            }
          }
        ]
      }

      nif_snap = :silico_gpu.normalize_raw(raw, :nif) |> GPU.from_erlang()
      pure_snap = :silico_gpu.normalize_raw(raw, :pure_erlang) |> GPU.from_erlang()

      assert nif_snap.devices == pure_snap.devices
      assert [%Device{} = gpu] = nif_snap.devices
      assert gpu.vendor == "NVIDIA"
      assert gpu.family == "nvidia"
      assert gpu.architecture == exp_arch
      assert gpu.model == exp_model
      assert gpu.kind == :integrated
      assert gpu.bus == :soc
      assert gpu.memory_model == :unified
      assert gpu.vram_bytes == nil
      assert gpu.details["dt.compatible"] == compat
      assert gpu.details["nvidia.architecture"] == exp_arch_name

      assert {:ok, summary} = GPU.format_devices(nif_snap)
      assert summary =~ "NVIDIA / nvidia (arch=#{exp_arch}, #{exp_model})"
    end
  end

  test "surfaces removable GPUs and opt-in Vulkan/Metal API capabilities into structs" do
    raw = %{
      os: :linux,
      arch: :x86_64,
      kernel_release: "6.12.0",
      complete: true,
      warnings: [],
      raw_devices: [
        %{
          id: "/sys/devices/pci0000:00/0000:00:01.0/0000:04:00.0",
          name: "renderD128",
          vendor: "AMD",
          family: "amdgpu",
          bus: :pci,
          driver: "amdgpu",
          state: :ready,
          device_path: "/dev/dri/renderD128",
          accessible: true,
          pci: %{
            slot: "0000:04:00.0",
            vendor_id: 0x1002,
            device_id: 0x744C,
            removable: true
          },
          details: %{"linux.power_runtime_status" => "active"}
        }
      ]
    }

    base_erl = :silico_gpu.normalize_raw(raw, :nif)

    vk_erl =
      :silico_gpu_vulkan.enrich(base_erl, true, fn ->
        {:ok,
         %{
           warnings: [],
           devices: [
             %{
               api_version: "1.3.296",
               vendor_id: 0x1002,
               device_id: 0x744C,
               device_type: "discrete",
               device_name: "AMD Radeon RX 7900 XTX (RADV NAVI31)",
               driver_name: "radv",
               driver_info: "Mesa 25.0.0",
               pci_domain: 0,
               pci_bus: 4,
               pci_device: 0,
               pci_function: 0,
               subgroup_size: 64,
               min_subgroup_size: 32,
               max_subgroup_size: 64,
               ray_query: true,
               ray_tracing_pipeline: true,
               acceleration_structure: true,
               bc_compression: true,
               astc: false,
               fp16: true,
               int64: true,
               bda: true,
               coop_matrix: true,
               mesh_shader: true,
               max_shared_memory_bytes: 65_536,
               max_push_constant_bytes: 128
             }
           ]
         }}
      end)

    snap = GPU.from_erlang(vk_erl)
    assert [%Device{} = gpu] = snap.devices
    assert gpu.removable == true
    assert gpu.details["pci.removable"] == true
    assert gpu.details["vulkan.api_version"] == "1.3.296"
    assert gpu.details["vulkan.ray_query"] == true
    assert gpu.details["vulkan.bc_compression"] == true
    assert gpu.details["vulkan.min_subgroup_size"] == 32
    assert gpu.details["vulkan.max_subgroup_size"] == 64

    assert {:ok, caps} = GPU.capabilities(snap)
    assert caps["gpu.has_removable"] == true
    assert caps["gpu.apis"] == ["vulkan"]
    assert caps["gpu.has_ray_query"] == true
    assert caps["gpu.has_bc_compression"] == true
    assert caps["gpu.min_subgroup_size"] == 32
    assert caps["gpu.max_subgroup_size"] == 64
    assert "ray_query" in caps["gpu.features"]

    assert {:ok, summary} = GPU.format_devices(snap)
    assert summary =~ "removable=true"

    if :os.type() == {:unix, :darwin} and GPU.nif_loaded?() do
      assert {:ok, %Snapshot{probe: %Probe{complete: true, warnings: []}} = mtl_snap} =
               GPU.probe(metal: true)

      assert {:ok, mtl_caps} = GPU.capabilities(mtl_snap)
      assert mtl_caps["gpu.apis"] == ["metal"]
      assert is_boolean(mtl_caps["gpu.has_ray_tracing"])
      assert is_boolean(mtl_caps["gpu.has_bc_compression"])
      assert is_list(mtl_caps["gpu.metal_families"])
    end
  end

  defp strip_live_fields(%Device{pci: %PCI{} = pci} = dev) do
    %{
      dev
      | cur_freq_khz: nil,
        pci: %{pci | current_link_speed_mts: nil, current_link_width: nil}
    }
  end

  defp strip_live_fields(%Device{} = dev) do
    %{dev | cur_freq_khz: nil}
  end
end
