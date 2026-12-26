defmodule PiDcBridge.ReleaseTest do
  use ExUnit.Case, async: true

  alias PiDcBridge.MixProject
  alias PiDcBridge.TestHelpers

  test "env.sh.eex uses a per-user RELEASE_TMP and rejects unsafe paths" do
    env = File.read!(Path.expand("../rel/env.sh.eex", __DIR__))

    assert env =~ "pi_dc_bridge-$(id -u)"
    assert env =~ ~s([ -L "${tmp_candidate}" ])
    assert env =~ ~s([ -O "${tmp_candidate}" ])
    assert env =~ "chmod 0700"
    refute env =~ "/tmp/pi_dc_bridge\""
  end

  test "detects platform labels from OS type and architecture" do
    assert MixProject.detect_release_target({:unix, :freebsd}, ~c"amd64-portbld-freebsd15.0") ==
             "freebsd-amd64"

    assert MixProject.detect_release_target({:unix, :linux}, ~c"x86_64-pc-linux-gnu") ==
             "linux-amd64"

    assert MixProject.detect_release_target({:unix, :linux}, ~c"aarch64-unknown-linux-gnu") ==
             "linux-arm64"

    assert MixProject.detect_release_target({:unix, :darwin}, ~c"arm64-apple-darwin") ==
             "macos-arm64"

    assert MixProject.detect_release_target({:win32, :nt}, ~c"x86_64-pc-windows") ==
             "windows-amd64"

    assert MixProject.detect_release_target({:unix, :linux}, ~c"i386-pc-linux-gnu") ==
             "linux-i386"

    assert MixProject.detect_release_target({:unix, :linux}, ~c"armv7l-unknown-linux-gnueabihf") ==
             "linux-armv7l"

    assert MixProject.detect_release_target({:unix, :dragonfly}, ~c"amd64-dragonfly") ==
             "dragonfly-amd64"
  end

  test "target uses RELEASE_TARGET override and trims blank values" do
    assert MixProject.release_target(%{"RELEASE_TARGET" => " custom-label "}) == "custom-label"
    assert MixProject.release_target(%{"RELEASE_TARGET" => "a"}) == "a"

    assert MixProject.release_target(%{"RELEASE_TARGET" => "  "}) ==
             MixProject.detect_release_target()

    assert MixProject.release_target(%{}) == MixProject.detect_release_target()
  end

  test "target rejects unsafe RELEASE_TARGET values" do
    for bad <- ["../evil", "..", "a/b", "a b", ".hidden", "-flag", "label-", "label.", "a\nb"] do
      error =
        assert_raise Mix.Error, fn ->
          MixProject.release_target(%{"RELEASE_TARGET" => bad})
        end

      assert error.message =~ "RELEASE_TARGET"
    end
  end

  test "tarball_filename includes the platform label" do
    assert MixProject.release_tarball_filename("pi_dc_bridge", "0.1.0", "freebsd-amd64") ==
             "pi_dc_bridge-0.1.0-freebsd-amd64.tar.gz"
  end

  test "label_release_tarball! renames the mix release archive" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    source = Path.join(tmp, "pi_dc_bridge-0.1.0.tar.gz")
    File.write!(source, "archive")

    dest =
      MixProject.label_release_tarball!(%{name: :pi_dc_bridge, version: "0.1.0"}, tmp, %{
        "RELEASE_TARGET" => "linux-amd64"
      })

    expected = Path.join(tmp, "pi_dc_bridge-0.1.0-linux-amd64.tar.gz")
    assert dest == expected
    assert File.read!(expected) == "archive"
    refute File.exists?(source)
  end

  test "label_release_tarball! overwrites an existing labeled archive" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    source = Path.join(tmp, "pi_dc_bridge-0.1.0.tar.gz")
    expected = Path.join(tmp, "pi_dc_bridge-0.1.0-linux-amd64.tar.gz")
    File.write!(source, "new archive")
    File.write!(expected, "stale archive")

    assert MixProject.label_release_tarball!(
             %{name: :pi_dc_bridge, version: "0.1.0"},
             tmp,
             %{"RELEASE_TARGET" => "linux-amd64"}
           ) == expected

    assert File.read!(expected) == "new archive"
  end

  test "label_release_tarball! uses the build path for the default release path" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    build_path = Path.join(tmp, "build")
    default_path = Path.join([build_path, "rel", "pi_dc_bridge"])
    File.mkdir_p!(default_path)
    source = Path.join(build_path, "pi_dc_bridge-0.1.0.tar.gz")
    File.write!(source, "archive")

    dest =
      MixProject.label_release_tarball!(
        %{name: :pi_dc_bridge, version: "0.1.0", path: default_path},
        build_path,
        %{"RELEASE_TARGET" => "linux-amd64"}
      )

    assert dest == Path.join(build_path, "pi_dc_bridge-0.1.0-linux-amd64.tar.gz")
    assert File.read!(dest) == "archive"
  end

  test "label_release_tarball! uses the release path when it differs from the default" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    build_path = Path.join(tmp, "build")
    custom_path = Path.join(tmp, "custom")
    File.mkdir_p!(build_path)
    File.mkdir_p!(custom_path)
    source = Path.join(custom_path, "pi_dc_bridge-0.1.0.tar.gz")
    File.write!(source, "archive")

    dest =
      MixProject.label_release_tarball!(
        %{name: :pi_dc_bridge, version: "0.1.0", path: custom_path},
        build_path,
        %{"RELEASE_TARGET" => "linux-amd64"}
      )

    assert dest == Path.join(custom_path, "pi_dc_bridge-0.1.0-linux-amd64.tar.gz")
    assert File.read!(dest) == "archive"
  end

  test "label_release_tarball! defaults the target to the build host" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    source = Path.join(tmp, "pi_dc_bridge-0.1.0.tar.gz")
    File.write!(source, "archive")

    dest = MixProject.label_release_tarball!(%{name: :pi_dc_bridge, version: "0.1.0"}, tmp, %{})

    assert dest ==
             Path.join(
               tmp,
               "pi_dc_bridge-0.1.0-#{MixProject.detect_release_target()}.tar.gz"
             )
  end

  test "label_release_tarball! fails with the source path when the archive is missing" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    error =
      assert_raise Mix.Error, fn ->
        MixProject.label_release_tarball!(%{name: :pi_dc_bridge, version: "0.1.0"}, tmp, %{
          "RELEASE_TARGET" => "linux-amd64"
        })
      end

    assert error.message =~ Path.join(tmp, "pi_dc_bridge-0.1.0.tar.gz")
  end

  test "validate_release_target stores the validated label on the release options" do
    release = %{name: :pi_dc_bridge, version: "0.1.0", options: [other: 1]}

    updated =
      MixProject.validate_release_target(release, %{"RELEASE_TARGET" => "linux-amd64"})

    assert updated.options[:release_target] == "linux-amd64"
    assert updated.options[:other] == 1

    assert_raise Mix.Error, fn ->
      MixProject.validate_release_target(release, %{"RELEASE_TARGET" => "../evil"})
    end
  end

  test "label_release_tarball! prefers the validated release target" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    File.write!(Path.join(tmp, "pi_dc_bridge-0.1.0.tar.gz"), "archive")

    dest =
      MixProject.label_release_tarball!(
        %{
          name: :pi_dc_bridge,
          version: "0.1.0",
          options: [release_target: "stored-target"]
        },
        tmp,
        %{"RELEASE_TARGET" => "env-target"}
      )

    assert Path.basename(dest) == "pi_dc_bridge-0.1.0-stored-target.tar.gz"
  end

  test "label_release_tarball! reports a destination that cannot be removed" do
    tmp = TestHelpers.tmp_dir("release")
    on_exit(fn -> File.rm_rf(tmp) end)

    source = Path.join(tmp, "pi_dc_bridge-0.1.0.tar.gz")
    dest = Path.join(tmp, "pi_dc_bridge-0.1.0-linux-amd64.tar.gz")
    File.write!(source, "archive")
    File.mkdir_p!(Path.join(dest, "blocker"))

    error =
      assert_raise Mix.Error, fn ->
        MixProject.label_release_tarball!(%{name: :pi_dc_bridge, version: "0.1.0"}, tmp, %{
          "RELEASE_TARGET" => "linux-amd64"
        })
      end

    assert error.message =~ "could not remove existing release tarball"
    assert File.exists?(source)
  end

  test "release_steps validates before assembling and labels after tar" do
    names =
      Enum.map(MixProject.release_steps(), fn
        step when is_atom(step) -> step
        fun -> fun |> Function.info(:name) |> elem(1)
      end)

    assert names == [:validate_release_target, :assemble, :tar, :label_release_tarball]
  end
end
