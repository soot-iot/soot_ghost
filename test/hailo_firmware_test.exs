defmodule SootGhost.Hailo.FirmwareTest do
  use ExUnit.Case, async: true

  alias SootGhost.Hailo.Firmware

  doctest Firmware

  @moduletag :tmp_dir

  test "the defaults match what the systems build" do
    assert %{version: "5.3.0", format: :tar_gz, sha256: <<_::binary-size(64)>>} =
             Firmware.get(:hailo10h)

    assert Firmware.get(:hailo10h).url ==
             "https://hailo-hailort.s3.eu-west-2.amazonaws.com/Hailo10H/5.3.0/FW/hailo10h_fw.tar.gz"

    assert %{version: "4.24.0", format: :file, target_name: "hailo8_fw.bin"} =
             Firmware.get(:hailo8)

    assert Firmware.get(:hailo8).url ==
             "https://hailo-hailort.s3.eu-west-2.amazonaws.com/Hailo8/4.24.0/FW/hailo8_fw.4.24.0.bin"
  end

  test "an unknown version has no checksum unless one is given" do
    assert Firmware.get(:hailo10h, version: "5.5.0").sha256 == nil
    assert Firmware.get(:hailo10h, version: "5.5.0", sha256: "abc").sha256 == "abc"
    assert Firmware.get(:hailo10h, version: "5.5.0").url =~ "/Hailo10H/5.5.0/FW/"
  end

  test "the chip follows the target name" do
    assert Firmware.chip_for_target(:rpi5_hailo10) == :hailo10h
    assert Firmware.chip_for_target("rpi5_hailo8") == :hailo8
    assert Firmware.chip_for_target(:rpi5) == nil
    assert Firmware.chip_for_target(:host) == nil
  end

  test "verify compares the SHA-256", %{tmp_dir: dir} do
    file = Path.join(dir, "blob")
    File.write!(file, "firmware")
    sum = :sha256 |> :crypto.hash("firmware") |> Base.encode16(case: :lower)

    assert Firmware.sha256(file) == sum
    assert Firmware.verify(%{sha256: sum}, file) == :ok
    assert Firmware.verify(%{sha256: nil}, file) == :ok

    assert Firmware.verify(%{sha256: String.duplicate("0", 64)}, file) ==
             {:error, {:checksum, sum}}
  end

  test "the Hailo-8 file is installed under the name the driver asks for", %{tmp_dir: dir} do
    file = Path.join(dir, "hailo8_fw.4.24.0.bin")
    File.write!(file, "eight")
    overlay = Path.join(dir, "overlay")

    assert Firmware.install(Firmware.get(:hailo8), file, overlay) ==
             {:ok, ["lib/firmware/hailo/hailo8_fw.bin"]}

    assert File.read!(Path.join(overlay, "lib/firmware/hailo/hailo8_fw.bin")) == "eight"
  end

  test "the Hailo-10H archive's regular files are installed, nothing else", %{tmp_dir: dir} do
    source = Path.join(dir, "bundle")
    File.mkdir_p!(Path.join(source, "nested"))
    File.write!(Path.join(source, "scu_fw.bin"), "scu")
    File.write!(Path.join(source, "fitImage"), "fit")
    File.write!(Path.join(source, ".hidden"), "no")
    File.write!(Path.join(source, "nested/inner"), "no")
    File.ln_s!("scu_fw.bin", Path.join(source, "link.bin"))

    archive = Path.join(dir, "hailo10h_fw.tar.gz")

    entries =
      for name <- ["scu_fw.bin", "fitImage", ".hidden", "nested", "link.bin"] do
        {~c"./" ++ to_charlist(name), to_charlist(Path.join(source, name))}
      end

    :ok = :erl_tar.create(to_charlist(archive), entries, [:compressed])
    overlay = Path.join(dir, "overlay")

    assert Firmware.install(Firmware.get(:hailo10h), archive, overlay) ==
             {:ok,
              ["lib/firmware/hailo/hailo10h/fitImage", "lib/firmware/hailo/hailo10h/scu_fw.bin"]}

    assert overlay |> Path.join("lib/firmware/hailo/hailo10h") |> File.ls!() |> Enum.sort() ==
             ["fitImage", "scu_fw.bin"]

    refute File.exists?(archive <> ".unpacked")
  end

  test "an archive that is not one is an error", %{tmp_dir: dir} do
    file = Path.join(dir, "bad.tar.gz")
    File.write!(file, "not a tarball")

    assert {:error, _reason} =
             Firmware.install(Firmware.get(:hailo10h), file, Path.join(dir, "o"))
  end
end
