defmodule PiDcBridge.MixProject do
  use Mix.Project

  @release_target_env "RELEASE_TARGET"
  @release_label_regex ~r/\A[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?\z/

  def project do
    [
      app: :pi_dc_bridge,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: [],
      elixirc_paths: elixirc_paths(Mix.env()),
      releases: releases(),
      aliases: aliases()
    ]
  end

  defp aliases do
    [
      dialyzer: [&compile_for_dialyzer/1, &run_dialyzer_script/1]
    ]
  end

  defp compile_for_dialyzer(args) do
    unless dialyzer_help_requested?(args) do
      Mix.Task.run("compile")
    end

    :ok
  end

  defp dialyzer_help_requested?(args) do
    Enum.any?(args, &(&1 in ["-h", "--help"]))
  end

  defp run_dialyzer_script(args) do
    args =
      case args do
        ["--" | rest] -> rest
        other -> other
      end

    script = Path.join(__DIR__, "scripts/dialyzer.sh")

    case System.cmd("sh", [script | args], stderr_to_stdout: true, cd: __DIR__) do
      {output, 0} ->
        IO.write(output)
        :ok

      {output, status} ->
        IO.write(output)
        exit({:shutdown, status})
    end
  rescue
    error ->
      Mix.shell().error(
        "mix dialyzer: failed to run scripts/dialyzer.sh: #{Exception.message(error)}"
      )

      exit({:shutdown, 1})
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {PiDcBridge.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp releases do
    [
      pi_dc_bridge: [
        include_executables_for: [:unix],
        overlays: ["rel/overlays"],
        steps: release_steps()
      ]
    ]
  end

  @doc """
  Returns the release pipeline steps, in order.
  """
  def release_steps do
    [
      &validate_release_target/1,
      :assemble,
      :tar,
      &label_release_tarball/1
    ]
  end

  @doc """
  Validates the release target label and stores it on the release options so
  later steps use the same label.
  """
  def validate_release_target(release), do: validate_release_target(release, System.get_env())

  def validate_release_target(release, env) do
    target = release_target(env)
    Map.update!(release, :options, &Keyword.put(&1, :release_target, target))
  end

  defp label_release_tarball(release) do
    label_release_tarball!(release, Mix.Project.build_path())
    release
  end

  @doc """
  Returns the platform label for release artifacts.

  `RELEASE_TARGET` overrides the detected label when set to a non-blank value.
  Otherwise the label is derived from the build host's OS and architecture,
  for example `freebsd-amd64` or `linux-amd64`.
  """
  def release_target(env \\ System.get_env()) do
    case env |> Map.get(@release_target_env) |> normalize_target_override() do
      nil ->
        validate_target_label!(
          detect_release_target(),
          "detected release target (set #{@release_target_env} to override)"
        )

      value ->
        validate_target_label!(value, @release_target_env)
    end
  end

  @doc """
  Derives the platform label from an OS type tuple and architecture charlist
  or string.
  """
  def detect_release_target(
        os_type \\ :os.type(),
        arch \\ :erlang.system_info(:system_architecture)
      ) do
    "#{os_label(os_type)}-#{arch_label(arch)}"
  end

  @doc """
  Returns the platform-labeled tarball filename for a release.

  `target` must already be a valid platform label, such as one returned by
  `release_target/1`.
  """
  def release_tarball_filename(name, version, target) do
    "#{name}-#{version}-#{target}.tar.gz"
  end

  @doc """
  Renames the `mix release` archive to include the platform label.

  `build_path` is the Mix build directory. Unless the release uses a custom
  `:path`, `mix release` writes `NAME-VERSION.tar.gz` there.
  """
  def label_release_tarball!(release, build_path, env \\ System.get_env()) do
    name = to_string(release.name)
    version = to_string(release.version)
    target = stored_release_target(release) || release_target(env)
    dir = tarball_dir(release, build_path)
    source = Path.join(dir, "#{name}-#{version}.tar.gz")
    dest = Path.join(dir, release_tarball_filename(name, version, target))

    unless File.regular?(source) do
      Mix.raise("could not rename release tarball #{source}: no such file or directory")
    end

    case File.rm(dest) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Mix.raise(
          "could not remove existing release tarball #{dest}: #{:file.format_error(reason)}"
        )
    end

    case File.rename(source, dest) do
      :ok ->
        dest

      {:error, reason} ->
        Mix.raise("could not rename release tarball #{source}: #{:file.format_error(reason)}")
    end
  end

  defp stored_release_target(release) do
    case Map.get(release, :options) do
      options when is_list(options) ->
        case Keyword.get(options, :release_target) do
          nil -> nil
          value -> validate_target_label!(value, "release target")
        end

      _ ->
        nil
    end
  end

  defp tarball_dir(release, build_path) do
    name = to_string(release.name)
    default_path = Path.join([build_path, "rel", name])

    case Map.get(release, :path) do
      nil -> build_path
      ^default_path -> build_path
      path -> path
    end
  end

  defp normalize_target_override(nil), do: nil

  defp normalize_target_override(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_target_override(_), do: nil

  defp validate_target_label!(value, source) do
    if Regex.match?(@release_label_regex, value) do
      value
    else
      Mix.raise(
        "invalid #{source} #{inspect(value)}: " <>
          "use letters, digits, '.', '_' or '-' " <>
          "(starting and ending with a letter or digit)"
      )
    end
  end

  defp os_label({:unix, :freebsd}), do: "freebsd"
  defp os_label({:unix, :linux}), do: "linux"
  defp os_label({:unix, :darwin}), do: "macos"
  defp os_label({:win32, _}), do: "windows"
  defp os_label({_, other}), do: to_string(other)

  defp arch_label(arch) do
    arch = arch |> to_string() |> String.downcase()

    cond do
      String.starts_with?(arch, "amd64") or String.starts_with?(arch, "x86_64") ->
        "amd64"

      String.starts_with?(arch, "aarch64") or String.starts_with?(arch, "arm64") ->
        "arm64"

      true ->
        arch |> String.split("-") |> hd()
    end
  end
end
