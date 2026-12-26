defmodule Silico.GPU do
  @moduledoc """
  Read-only, non-intrusive GPU discovery, memory model, compute/graphics roles,
  PCIe geometry, permissions, and capabilities introspection for the BEAM.

  `silico_gpu` ships as a single Hex package usable directly from Erlang
  (`:silico_gpu`), Elixir (`Silico.GPU`), and Gleam (`silico/gpu`) with zero
  runtime dependencies.

  ## Live Probing

  - `silico_gpu` never persists or caches snapshots internally because eGPUs,
    VFIO bindings, container device cgroups, permissions, and DVFS frequencies
    can change dynamically at runtime.
  - `probe/0,1`, as well as `devices/0`, `capabilities/0`, `format_devices/0`,
    and calling those `/1` helpers with an options keyword list instead of a
    `%Snapshot{}`, always perform a fresh live probe.
  - If you want to persist or reuse a snapshot without re-probing, store the
    returned `%Snapshot{}` yourself and pass it into `devices/1`,
    `capabilities/1`, or `format_devices/1`.

  ## Read-Only & Zero-Wake Guarantee

  - By default (`nvml: false, vulkan: false, metal: false`), `silico_gpu` never
    `open()`s GPU `/dev/*` nodes, never loads vendor or graphics API shared
    libraries (`libnvidia-ml.so.1` / `libvulkan.so.1` / `Metal.framework`),
    never initializes OpenGL, Vulkan, CUDA, ROCm, or Metal contexts, and gates
    Linux PCIe link, upstream bridge, and `devfreq`/KGSL clock sysfs reads (across
    both PCI and SoC probes) on `power/runtime_status` (allowing wake-capable
    reads only when `"active"` or genuinely absent via `ENOENT` on kernels without
    `CONFIG_PM`, and recording `"unreadable"` while failing closed on `ENOTDIR`,
    read errors, empty/unknown/malformed/non-UTF-8/NUL/truncated values, or
    unresolved PCI sysfs fallbacks so runtime-suspended `D3cold` GPUs are not
    woken). Zero-wake `removable` / external GPU detection reads only sysfs
    `removable` attributes (Linux PCI endpoints and upstream bridges) or IOKit
    `IOPCIExternal` / `IOPCITunnelled` properties (macOS). Note that Linux
    sysfs has no atomic check-and-read primitive, so a small TOCTOU window remains
    if a device suspends immediately after `power/runtime_status` is sampled.
  - When `:nvml` is explicitly enabled (`nvml: true`), `silico_gpu` lazily loads
    `libnvidia-ml.so.1` via the C11 NIF only when at least one eligible Linux
    NVIDIA PCI GPU is discovered (runtime PM status `"active"` or genuinely absent
    via `ENOENT` on kernels without `CONFIG_PM`, and confirmed accessible
    `/dev/nvidiaN` + `/dev/nvidiactl` character device nodes; DRM
    `/dev/dri/renderD*` access or non-device files alone do not admit NVML). NVML itself opens `/dev/nvidia*` and initializes
    the NVIDIA management library (which may wake target/active NVIDIA GPUs) while
    performing strictly read-only, non-PII queries.
  - When `:vulkan` is explicitly enabled (`vulkan: true`), `silico_gpu` lazily
    loads `libvulkan.so.1` on Linux/Android only when at least one active,
    non-suspended ready GPU exists, creates a minimal zero-layer Vulkan 1.1+
    instance, queries read-only physical device properties and features (zero
    logical device creation, zero queues, zero allocations), matches devices back
    to base OS discovery, and cleanly destroys the instance and `dlclose`s the
    library.
  - When `:metal` is explicitly enabled (`metal: true`), `silico_gpu` lazily
    loads `Metal.framework` on macOS only when at least one ready GPU exists,
    enumerates `MTLCopyAllDevices()` read-only properties and GPU family support
    (zero command queues), matches devices back to IOKit discovery, and cleanly
    releases the array and `dlclose`s the framework.
  - Excludes display-only KMS controllers, BMC/2D framebuffers, and software
    rasterizers.

  ## Probe Options

  - `:method` (`:auto` default) --
    - `:auto` uses the optional zero-dependency C11 NIF when loaded, falling back to
      pure-Erlang OS probing (Linux `sysfs`/`procfs` or macOS `ioreg`).
    - `:nif` requires the C11 NIF (`IOKit` on macOS; read-only `sysfs`/`procfs` +
      `stat`/`lstat`/`access` on Linux).
    - `:pure_erlang` never uses the NIF; reads Linux `sysfs`/`procfs` or macOS
      `ioreg` directly in pure Erlang.
  - `:nvml` (`false` default) -- when `true`, performs opt-in read-only NVML C ABI
    enrichment (`libnvidia-ml.so.1`) on Linux for eligible PCI GPUs bound to the
    `nvidia` driver (skipping non-`"active"`/`"unreadable"` devices as `:suspended`
    and devices without accessible `/dev/nvidiaN` + `/dev/nvidiactl` nodes as
    `:inaccessible`). Requires the C11 NIF (`method: :pure_erlang, nvml: true`
    returns `{:error, :nvml_requires_nif}`). Never loads `libnvidia-ml.so.1` when
    `false` or when no eligible Linux NVIDIA GPUs are present. Uses shared
    non-blocking dirty I/O session admission (`"nvml_unavailable:busy"` on
    concurrent contention; on hosts with `> 64` eligible GPUs, a mid-chunk busy
    result preserves earlier chunks, skips remaining chunks, and sets
    `probe.complete` to `false`).
  - `:vulkan` (`false` default) -- when `true`, performs opt-in read-only Vulkan
    1.1+ capability enrichment (`libvulkan.so.1`) on Linux/Android for active,
    non-suspended ready GPUs. Requires the C11 NIF (`method: :pure_erlang,
    vulkan: true` returns `{:error, :vulkan_requires_nif}`). Uses non-blocking
    dirty I/O session admission (`"vulkan_unavailable:busy"` on contention).
  - `:metal` (`false` default) -- when `true`, performs opt-in read-only Metal
    capability enrichment (`Metal.framework`) on macOS for ready GPUs. Requires
    the C11 NIF (`method: :pure_erlang, metal: true` returns
    `{:error, :metal_requires_nif}`). Uses non-blocking dirty I/O session
    admission (`"metal_unavailable:busy"` on contention).

  To disable NIF compilation and loading, set `SILICO_GPU_NO_NIF=1` or
  `SILICO_GPU_PURE_ERLANG=1`, or configure `config :silico_gpu, nif: false`.
  Environment variables strictly take precedence over application configuration.
  """

  alias Silico.GPU.Types.{Device, Host, PCI, Probe, Snapshot}

  @type opt ::
          {:method, :auto | :nif | :pure_erlang}
          | {:nvml, boolean()}
          | {:vulkan, boolean()}
          | {:metal, boolean()}

  @doc "Returns `true` if the optional C11 NIF is loaded and enabled in the current BEAM node."
  @spec nif_loaded?() :: boolean()
  def nif_loaded? do
    :silico_gpu.nif_loaded()
  end

  @doc "Performs a live read-only probe of host GPU devices."
  @spec probe([opt()]) :: {:ok, Snapshot.t()} | {:error, term()}
  def probe(opts \\ []) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts),
         {:ok, erl_map} <- :silico_gpu.probe(erl_opts) do
      {:ok, from_erlang(erl_map)}
    end
  end

  @doc "Bang variant of `probe/1`."
  @spec probe!([opt()]) :: Snapshot.t()
  def probe!(opts \\ []) do
    case probe(opts) do
      {:ok, snap} -> snap
      {:error, reason} -> raise RuntimeError, "Silico.GPU probe failed: #{inspect(reason)}"
    end
  end

  @doc "Returns the detected GPU devices from a `%Snapshot{}` or a live probe."
  @spec devices(Snapshot.t() | [opt()]) :: {:ok, [Device.t()]} | {:error, term()}
  def devices(arg \\ [])
  def devices(%Snapshot{devices: devs}), do: {:ok, devs}

  def devices(opts) when is_list(opts) do
    with {:ok, %Snapshot{devices: devs}} <- probe(opts), do: {:ok, devs}
  end

  @doc """
  Projects a snapshot into an open namespaced capability map (`"gpu.*"`),
  designed to merge cleanly with `Silico.CPU.capabilities/1` and
  `Silico.NPU.capabilities/1`.
  """
  @spec capabilities(Snapshot.t() | [opt()]) :: {:ok, %{String.t() => term()}} | {:error, term()}
  def capabilities(arg \\ [])

  def capabilities(%Snapshot{raw_erlang: raw}) when is_map(raw),
    do: :silico_gpu.capabilities(raw)

  def capabilities(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts) do
      :silico_gpu.capabilities(erl_opts)
    end
  end

  @doc "Formats detected GPU devices as a human-readable multi-line summary."
  @spec format_devices(Snapshot.t() | [opt()]) :: {:ok, String.t()} | {:error, term()}
  def format_devices(arg \\ [])

  def format_devices(%Snapshot{raw_erlang: raw}) when is_map(raw),
    do: :silico_gpu.format_devices(raw)

  def format_devices(opts) when is_list(opts) do
    with {:ok, erl_opts} <- normalize_opts(opts) do
      :silico_gpu.format_devices(erl_opts)
    end
  end

  @doc "Converts a normalized `:silico_gpu` Erlang map into a `%Silico.GPU.Types.Snapshot{}` struct."
  @spec from_erlang(map()) :: Snapshot.t()
  def from_erlang(%{vsn: vsn, probe: probe, host: host, devices: devices} = raw) do
    %Snapshot{
      vsn: vsn,
      probe: %Probe{
        method: probe.method,
        complete: probe.complete,
        warnings: Map.get(probe, :warnings, [])
      },
      host: %Host{
        os: host.os,
        arch: host.arch,
        kernel_release: u(Map.get(host, :kernel_release))
      },
      devices: Enum.map(devices, &to_device/1),
      raw_erlang: raw
    }
  end

  defp normalize_opts(opts) do
    case Keyword.validate(opts, method: :auto, nvml: false, vulkan: false, metal: false) do
      {:ok, valid} ->
        {:ok, Map.new(valid)}

      {:error, bad_keys} ->
        {:error, {:unknown_options, bad_keys |> Enum.uniq() |> Enum.sort()}}
    end
  end

  defp u(:undefined), do: nil
  defp u(val), do: val

  defp to_device(m) do
    %Device{
      id: u(Map.get(m, :id)),
      name: m.name,
      vendor: u(Map.get(m, :vendor)),
      family: u(Map.get(m, :family)),
      architecture: u(Map.get(m, :architecture)),
      model: u(Map.get(m, :model)),
      kind: m.kind,
      bus: m.bus,
      roles: Map.get(m, :roles, []),
      driver: u(Map.get(m, :driver)),
      driver_version: u(Map.get(m, :driver_version)),
      state: m.state,
      device_path: u(Map.get(m, :device_path)),
      accessible: u(Map.get(m, :accessible)),
      removable: u(Map.get(m, :removable)),
      memory_model: m.memory_model,
      vram_bytes: u(Map.get(m, :vram_bytes)),
      compute_units: u(Map.get(m, :compute_units)),
      min_freq_khz: u(Map.get(m, :min_freq_khz)),
      max_freq_khz: u(Map.get(m, :max_freq_khz)),
      cur_freq_khz: u(Map.get(m, :cur_freq_khz)),
      numa_node: u(Map.get(m, :numa_node)),
      iommu_groups: Map.get(m, :iommu_groups, []),
      pci: to_pci(u(Map.get(m, :pci))),
      details: Map.get(m, :details, %{})
    }
  end

  defp to_pci(nil), do: nil

  defp to_pci(m) when is_map(m) do
    %PCI{
      slot: u(Map.get(m, :slot)),
      vendor_id: u(Map.get(m, :vendor_id)),
      device_id: u(Map.get(m, :device_id)),
      subsystem_vendor_id: u(Map.get(m, :subsystem_vendor_id)),
      subsystem_device_id: u(Map.get(m, :subsystem_device_id)),
      revision: u(Map.get(m, :revision)),
      pci_class: u(Map.get(m, :pci_class)),
      current_link_speed_mts: u(Map.get(m, :current_link_speed_mts)),
      current_link_width: u(Map.get(m, :current_link_width)),
      max_link_speed_mts: u(Map.get(m, :max_link_speed_mts)),
      max_link_width: u(Map.get(m, :max_link_width))
    }
  end
end
