defmodule Silico.GPU.Types do
  @moduledoc """
  Structured types returned by `Silico.GPU`.
  """

  defmodule Probe do
    @moduledoc "Metadata describing how the GPU snapshot was collected."
    @enforce_keys [:method, :complete]
    defstruct [:method, :complete, warnings: []]

    @type method :: :nif | :pure_erlang
    @type t :: %__MODULE__{
            method: method(),
            complete: boolean(),
            warnings: [String.t()]
          }
  end

  defmodule Host do
    @moduledoc "Host OS, architecture, and kernel release string."
    @enforce_keys [:os, :arch]
    defstruct [:os, :arch, :kernel_release]

    @type t :: %__MODULE__{
            os: atom(),
            arch: atom(),
            kernel_release: String.t() | nil
          }
  end

  defmodule PCI do
    @moduledoc """
    PCIe attachment and link metadata for PCI-connected GPUs.

    Link speeds are normalized to integer megatransfers per second (`*_link_speed_mts`,
    for example `16000` for `16.0 GT/s PCIe`). `max_link_*` reflects the endpoint device's
    advertised capability, not necessarily the upstream slot capability.
    """
    defstruct [
      :slot,
      :vendor_id,
      :device_id,
      :subsystem_vendor_id,
      :subsystem_device_id,
      :revision,
      :pci_class,
      :current_link_speed_mts,
      :current_link_width,
      :max_link_speed_mts,
      :max_link_width
    ]

    @type t :: %__MODULE__{
            slot: String.t() | nil,
            vendor_id: non_neg_integer() | nil,
            device_id: non_neg_integer() | nil,
            subsystem_vendor_id: non_neg_integer() | nil,
            subsystem_device_id: non_neg_integer() | nil,
            revision: non_neg_integer() | nil,
            pci_class: non_neg_integer() | nil,
            current_link_speed_mts: pos_integer() | nil,
            current_link_width: pos_integer() | nil,
            max_link_speed_mts: pos_integer() | nil,
            max_link_width: pos_integer() | nil
          }
  end

  defmodule Device do
    @moduledoc """
    Normalized GPU descriptor.

    `accessible` is populated if and only if `device_path` is present, and reflects a
    read-only filesystem permission check (`access(path, R_OK | W_OK)` in the NIF or
    `file:read_file_info/2` in `pure_erlang`) without opening the device node. For
    NVIDIA character devices (`/dev/nvidia<N>`), both `/dev/nvidia<N>` and `/dev/nvidiactl`
    must be readable and writable for `accessible` to be `true`.

    `vram_bytes` is populated only when `memory_model` is `:dedicated` and the OS
    explicitly reports actual VRAM capacity (never inferred from PCI BAR apertures and
    always `nil` for `:unified` memory GPUs).
    """
    @enforce_keys [:name, :kind, :bus, :state, :memory_model]
    defstruct [
      :id,
      :name,
      :vendor,
      :family,
      :architecture,
      :model,
      :kind,
      :bus,
      :driver,
      :driver_version,
      :state,
      :device_path,
      :accessible,
      :removable,
      :memory_model,
      :vram_bytes,
      :compute_units,
      :min_freq_khz,
      :max_freq_khz,
      :cur_freq_khz,
      :numa_node,
      :pci,
      roles: [],
      iommu_groups: [],
      details: %{}
    ]

    @type kind :: :integrated | :discrete | :virtual | :unknown
    @type bus :: :soc | :pci | :virtual | :unknown
    @type role :: :compute | :graphics
    @type state :: :ready | :passthrough | :unbound | :offline | :unknown
    @type memory_model :: :dedicated | :unified | :unknown
    @type detail_value :: String.t() | integer() | boolean() | [String.t()] | [integer()]

    @type t :: %__MODULE__{
            id: String.t() | nil,
            name: String.t(),
            vendor: String.t() | nil,
            family: String.t() | nil,
            architecture: String.t() | nil,
            model: String.t() | nil,
            kind: kind(),
            bus: bus(),
            roles: [role()],
            driver: String.t() | nil,
            driver_version: String.t() | nil,
            state: state(),
            device_path: String.t() | nil,
            accessible: boolean() | nil,
            removable: boolean() | nil,
            memory_model: memory_model(),
            vram_bytes: pos_integer() | nil,
            compute_units: pos_integer() | nil,
            min_freq_khz: pos_integer() | nil,
            max_freq_khz: pos_integer() | nil,
            cur_freq_khz: pos_integer() | nil,
            numa_node: non_neg_integer() | nil,
            iommu_groups: [non_neg_integer()],
            pci: PCI.t() | nil,
            details: %{String.t() => detail_value()}
          }
  end

  defmodule Snapshot do
    @moduledoc "Live read-only GPU discovery snapshot."
    @derive {Inspect, except: [:raw_erlang]}
    @enforce_keys [:vsn, :probe, :host]
    defstruct [:vsn, :probe, :host, devices: [], raw_erlang: nil]

    @type t :: %__MODULE__{
            vsn: pos_integer(),
            probe: Probe.t(),
            host: Host.t(),
            devices: [Device.t()],
            raw_erlang: map() | nil
          }
  end
end

if Code.ensure_loaded?(Jason.Encoder) do
  for mod <- [
        Silico.GPU.Types.Probe,
        Silico.GPU.Types.Host,
        Silico.GPU.Types.PCI,
        Silico.GPU.Types.Device
      ] do
    defimpl Jason.Encoder, for: mod do
      def encode(struct, opts) do
        struct |> Map.from_struct() |> Jason.Encode.map(opts)
      end
    end
  end

  defimpl Jason.Encoder, for: Silico.GPU.Types.Snapshot do
    def encode(snap, opts) do
      snap
      |> Map.from_struct()
      |> Map.delete(:raw_erlang)
      |> Jason.Encode.map(opts)
    end
  end
end

if Code.ensure_loaded?(JSON.Encoder) do
  for mod <- [
        Silico.GPU.Types.Probe,
        Silico.GPU.Types.Host,
        Silico.GPU.Types.PCI,
        Silico.GPU.Types.Device
      ] do
    defimpl JSON.Encoder, for: mod do
      def encode(struct, encoder) do
        struct |> Map.from_struct() |> encoder.(encoder)
      end
    end
  end

  defimpl JSON.Encoder, for: Silico.GPU.Types.Snapshot do
    def encode(snap, encoder) do
      snap
      |> Map.from_struct()
      |> Map.delete(:raw_erlang)
      |> encoder.(encoder)
    end
  end
end
