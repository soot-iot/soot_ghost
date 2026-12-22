defmodule Mix.Tasks.SootGhost.Hailo.Firmware do
  @shortdoc "Fetches Hailo's accelerator firmware into the rootfs overlay"

  @moduledoc """
  Downloads the firmware for the Hailo accelerator from Hailo and puts it in
  the project's root filesystem overlay, so that `mix firmware` includes it.

      mix soot_ghost.hailo.firmware

  The Hailo systems (`nerves_system_rpi5_hailo10`, `nerves_system_rpi5_hailo8`)
  carry the driver and HailoRT but not this firmware, which is proprietary and
  not redistributable. Without it the driver finds the module and fails to
  start it.

  The files land under `rootfs_overlay/lib/firmware/hailo/`. Keep them out of
  version control:

      # .gitignore
      /rootfs_overlay/lib/firmware/hailo/

  To have every firmware build make sure they are there:

      # mix.exs
      defp aliases do
        [firmware: ["soot_ghost.hailo.firmware", "firmware"]]
      end

  The download is kept in the user cache directory and checked against a
  known SHA-256, so later runs do not touch the network.

  ## Options

    * `--chip` - `hailo10h` or `hailo8`. Default: from `MIX_TARGET`
      (`rpi5_hailo10`, `rpi5_hailo8`).
    * `--overlay` - the overlay directory. Default: `rootfs_overlay`.
    * `--version` - the HailoRT version the system runs. Default: 5.3.0 for
      the Hailo-10H, 4.24.0 for the Hailo-8.
    * `--sha256` - the expected checksum, for a version this task does not
      know. Without one such a download is not checked.
    * `--force` - download again even if the file is cached.
  """

  use Mix.Task

  alias SootGhost.Hailo.Firmware

  @switches [chip: :string, overlay: :string, version: :string, sha256: :string, force: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    spec = Firmware.get(chip(opts), Keyword.take(opts, [:version, :sha256]))
    overlay = opts[:overlay] || "rootfs_overlay"
    file = cached(spec, opts[:force] || false)

    case Firmware.install(spec, file, overlay) do
      {:ok, written} ->
        Mix.shell().info(
          "Hailo firmware #{spec.version} (#{spec.chip}): #{length(written)} file(s) in " <>
            Path.join(overlay, spec.target_dir)
        )

      {:error, reason} ->
        Mix.raise("Could not unpack #{file}: #{inspect(reason)}")
    end
  end

  defp chip(opts) do
    case opts[:chip] do
      nil -> Firmware.chip_for_target(Mix.target()) || Mix.raise(no_chip_message())
      "hailo10h" -> :hailo10h
      "hailo8" -> :hailo8
      other -> Mix.raise("Unknown --chip #{inspect(other)}; use hailo10h or hailo8")
    end
  end

  defp no_chip_message do
    "The target #{inspect(Mix.target())} does not say which Hailo chip it has; " <>
      "pass --chip hailo10h or --chip hailo8"
  end

  defp cached(spec, force?) do
    dir = :filename.basedir(:user_cache, ~c"soot_ghost")

    file =
      Path.join([
        dir,
        "hailo_firmware",
        "#{spec.chip}-#{spec.version}-#{Path.basename(spec.url)}"
      ])

    if force? or not File.regular?(file) or Firmware.verify(spec, file) != :ok do
      download(spec, file)
    end

    file
  end

  defp download(spec, file) do
    File.mkdir_p!(Path.dirname(file))
    partial = file <> ".part"
    File.rm(partial)
    Mix.shell().info("Downloading #{spec.url}")

    case fetch(spec.url, partial) do
      :ok -> :ok
      {:error, reason} -> Mix.raise("Download of #{spec.url} failed: #{inspect(reason)}")
    end

    case Firmware.verify(spec, partial) do
      :ok ->
        if spec.sha256 == nil do
          Mix.shell().info(
            "No known checksum for #{spec.chip} #{spec.version}; not checked. " <>
              "SHA-256: #{Firmware.sha256(partial)}"
          )
        end

        File.rename!(partial, file)

      {:error, {:checksum, actual}} ->
        File.rm(partial)

        Mix.raise(
          "#{spec.url} has SHA-256 #{actual}, expected #{spec.sha256}. " <>
            "If Hailo replaced the file, pass --sha256 after checking it."
        )
    end
  end

  defp fetch(url, file) do
    Mix.ensure_application!(:inets)
    Mix.ensure_application!(:ssl)
    {:ok, _apps} = Application.ensure_all_started([:inets, :ssl])

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    request = {String.to_charlist(url), []}

    case :httpc.request(:get, request, [ssl: ssl], stream: String.to_charlist(file)) do
      {:ok, :saved_to_file} -> :ok
      {:ok, {{_http, status, _reason}, _headers, _body}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end
end
