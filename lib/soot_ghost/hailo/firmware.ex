defmodule SootGhost.Hailo.Firmware do
  @moduledoc """
  The firmware Hailo's PCIe driver loads onto the accelerator when it finds
  it. Hailo publishes it as prebuilt, proprietary files that may not be
  redistributed, so the `nerves_system_rpi5_hailo10` and
  `nerves_system_rpi5_hailo8` systems do not carry it. A firmware project
  fetches it from Hailo when it builds, into its root filesystem overlay:

      mix soot_ghost.hailo.firmware

  The driver asks the kernel for the files by name under `/lib/firmware`, and
  the version has to match the HailoRT the system was built with.

      iex> SootGhost.Hailo.Firmware.get(:hailo10h).target_dir
      "lib/firmware/hailo/hailo10h"
  """

  @site "https://hailo-hailort.s3.eu-west-2.amazonaws.com"

  @type chip :: :hailo10h | :hailo8

  @type t :: %{
          chip: chip(),
          version: String.t(),
          url: String.t(),
          sha256: String.t() | nil,
          format: :tar_gz | :file,
          target_dir: String.t(),
          target_name: String.t() | nil
        }

  # Checksums are of the files as Hailo served them when each system was
  # built; Hailo publishes none.
  @known %{
    {:hailo10h, "5.3.0"} => "01f8624d57e6b0a9892e9c8a71c5a2d6c3b4a794fc5848c81d5443e345c3d1db",
    {:hailo8, "4.24.0"} => "3ebeb209987bb0e484353be23774d3893908de84069016c4e37361c871d8433a"
  }

  @defaults %{hailo10h: "5.3.0", hailo8: "4.24.0"}

  @doc "The chips there is firmware for."
  @spec chips() :: [chip()]
  def chips, do: [:hailo10h, :hailo8]

  @doc """
  What to download for a chip and where it goes in the root filesystem.

  `:version` is the HailoRT version (default: the one the matching system
  builds, 5.3.0 for the Hailo-10H and 4.24.0 for the Hailo-8). `:sha256`
  sets or overrides the expected checksum; for a version this module does
  not know, the checksum is nil and the download is not checked.
  """
  @spec get(chip(), keyword()) :: t()
  def get(chip, opts \\ [])

  def get(:hailo10h, opts) do
    version = opts[:version] || @defaults.hailo10h

    %{
      chip: :hailo10h,
      version: version,
      url: "#{@site}/Hailo10H/#{version}/FW/hailo10h_fw.tar.gz",
      sha256: checksum(:hailo10h, version, opts),
      format: :tar_gz,
      target_dir: "lib/firmware/hailo/hailo10h",
      target_name: nil
    }
  end

  def get(:hailo8, opts) do
    version = opts[:version] || @defaults.hailo8

    %{
      chip: :hailo8,
      version: version,
      url: "#{@site}/Hailo8/#{version}/FW/hailo8_fw.#{version}.bin",
      sha256: checksum(:hailo8, version, opts),
      format: :file,
      target_dir: "lib/firmware/hailo",
      target_name: "hailo8_fw.bin"
    }
  end

  @doc """
  The chip a Nerves target is for, going by its name (`rpi5_hailo10` is the
  Hailo-10H, `rpi5_hailo8` the Hailo-8 and 8L), or nil.
  """
  @spec chip_for_target(atom() | String.t()) :: chip() | nil
  def chip_for_target(target) do
    target = to_string(target)

    cond do
      String.contains?(target, "hailo10") -> :hailo10h
      String.contains?(target, "hailo8") -> :hailo8
      true -> nil
    end
  end

  @doc """
  Checks a downloaded file against the expected checksum. A spec without a
  checksum passes.
  """
  @spec verify(t(), Path.t()) :: :ok | {:error, {:checksum, String.t()}}
  def verify(%{sha256: nil}, _file), do: :ok

  def verify(%{sha256: expected}, file) do
    case sha256(file) do
      ^expected -> :ok
      actual -> {:error, {:checksum, actual}}
    end
  end

  @doc "The SHA-256 of a file, in lowercase hex."
  @spec sha256(Path.t()) :: String.t()
  def sha256(file) do
    file
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc """
  Puts a downloaded firmware file into a root filesystem overlay directory and
  returns the files written, relative to the overlay.

  For the Hailo-10H the archive's regular files go into the target
  directory by name; anything else in the archive (directories, links, hidden
  files) is left out, which is what the driver needs and what the Buildroot
  package installed.
  """
  @spec install(t(), Path.t(), Path.t()) :: {:ok, [String.t()]} | {:error, term()}
  def install(%{format: :file} = spec, file, overlay) do
    relative = Path.join(spec.target_dir, spec.target_name)
    target = Path.join(overlay, relative)
    File.mkdir_p!(Path.dirname(target))
    File.cp!(file, target)
    {:ok, [relative]}
  end

  # The archive is Hailo's own, run on the build host by the developer, and
  # checked against a known SHA-256 before it gets here.
  # sobelow_skip ["DOS.Tar"]
  def install(%{format: :tar_gz} = spec, file, overlay) do
    scratch = file <> ".unpacked"
    File.rm_rf!(scratch)
    File.mkdir_p!(scratch)

    try do
      with :ok <- :erl_tar.extract(to_charlist(file), [:compressed, cwd: to_charlist(scratch)]) do
        target_dir = Path.join(overlay, spec.target_dir)
        File.mkdir_p!(target_dir)

        written =
          for name <- scratch |> File.ls!() |> Enum.sort(),
              not String.starts_with?(name, "."),
              source = Path.join(scratch, name),
              File.lstat!(source).type == :regular do
            File.cp!(source, Path.join(target_dir, name))
            Path.join(spec.target_dir, name)
          end

        if written == [], do: {:error, :empty_archive}, else: {:ok, written}
      end
    after
      File.rm_rf!(scratch)
    end
  end

  defp checksum(chip, version, opts), do: opts[:sha256] || Map.get(@known, {chip, version})
end
