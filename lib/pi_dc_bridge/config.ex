defmodule PiDcBridge.Config do
  @moduledoc """
  Bridge configuration.

  Precedence is CLI flags, then environment variables, then the optional JSON
  config file, then defaults. Secrets are never included in `inspect/1` output.
  """

  alias PiDcBridge.Json

  defstruct addr: nil,
            password: nil,
            backup: nil,
            allowlist: [],
            data_dir: "data",
            dc_server: "deltachat-rpc-server",
            pi_bin: "pi",
            pi_args: ["--mode", "rpc"],
            default_cwd: ".",
            progress_debounce_ms: 2000,
            progress_min_interval_ms: 1000,
            max_reply_chars: 4000,
            steer_mode: "steer",
            send_control_port: 4567,
            send_control_bind: "127.0.0.1",
            send_control_token: nil,
            log_level: "info",
            ack_enabled: true,
            config_file: nil

  @type t :: %__MODULE__{}

  @steer_modes ~w(steer follow_up queue)
  @log_levels ~w(debug info notice warning error critical)

  @spec load([String.t()], map() | [{String.t(), String.t()}]) ::
          {:ok, t()} | {:error, String.t()}
  def load(argv \\ [], env \\ System.get_env()) do
    env = Map.new(env)

    with {:ok, flags} <- parse_flags(argv),
         {:ok, file_cfg} <- load_file_config(flags["config"] || env["PI_DC_CONFIG"]) do
      file_cfg = normalize_file_config(file_cfg)

      get = fn key, flag_name, env_name, default ->
        first_present([
          Map.get(flags, flag_name),
          Map.get(env, env_name),
          Map.get(file_cfg, key),
          default
        ])
      end

      cfg = %__MODULE__{
        addr: get.("addr", "addr", "DC_ADDR", nil),
        password: get.("password", "password", "DC_PASSWORD", nil),
        backup: get.("backup", "backup", "DC_BACKUP", nil),
        allowlist:
          get.("allowlist", "allowlist", "DC_ALLOWLIST", nil)
          |> then(fn value ->
            Map.get(flags, "allow") || Map.get(env, "DC_ALLOW") || value
          end),
        data_dir: get.("data_dir", "data-dir", "DATA_DIR", "data"),
        dc_server: get.("dc_server", "dc-server", "DC_SERVER", "deltachat-rpc-server"),
        pi_bin: get.("pi_bin", "pi", "PI_BIN", "pi"),
        pi_args: get.("pi_args", "pi-args", "PI_ARGS", ["--mode", "rpc"]),
        default_cwd: get.("default_cwd", "cwd", "DEFAULT_CWD", "."),
        progress_debounce_ms:
          get.("progress_debounce_ms", "progress-debounce-ms", "PROGRESS_DEBOUNCE_MS", 2000),
        progress_min_interval_ms:
          get.(
            "progress_min_interval_ms",
            "progress-min-interval-ms",
            "PROGRESS_MIN_INTERVAL_MS",
            1000
          ),
        max_reply_chars: get.("max_reply_chars", "max-reply-chars", "MAX_REPLY_CHARS", 4000),
        steer_mode: get.("steer_mode", "steer-mode", "STEER_MODE", "steer"),
        send_control_port:
          get.("send_control_port", "send-control-port", "SEND_CONTROL_PORT", 4567),
        send_control_bind:
          get.("send_control_bind", "send-control-bind", "SEND_CONTROL_BIND", "127.0.0.1"),
        send_control_token:
          get.("send_control_token", "send-control-token", "SEND_CONTROL_TOKEN", nil),
        log_level: get.("log_level", "log-level", "LOG_LEVEL", "info"),
        ack_enabled: get.("ack_enabled", "ack", "ACK_ENABLED", true),
        config_file: flags["config"] || env["PI_DC_CONFIG"]
      }

      with {:ok, cfg} <- normalize_and_validate(cfg) do
        {:ok, cfg}
      end
    end
  end

  @spec load!(keyword()) :: t()
  def load!(opts \\ []) do
    argv = Keyword.get(opts, :argv, [])
    env = Keyword.get(opts, :env, System.get_env())

    case load(argv, env) do
      {:ok, cfg} -> cfg
      {:error, message} -> raise ArgumentError, message
    end
  end

  @spec load_file(String.t()) :: {:ok, map()} | {:error, String.t()}
  def load_file(path) when is_binary(path) do
    with {:ok, binary} <- File.read(path),
         {:ok, decoded} <- decode_json(binary) do
      {:ok, decoded}
    else
      {:error, %File.Error{} = error} ->
        {:error, "bad path: config file cannot be read: #{path} (#{Exception.message(error)})"}

      {:error, reason} when is_atom(reason) ->
        {:error, "bad path: config file cannot be read: #{path} (#{reason})"}

      {:error, message} when is_binary(message) ->
        {:error, "bad path: config file is not valid JSON: #{path} (#{message})"}
    end
  end

  @spec write_file(String.t(), t() | map()) :: :ok | {:error, String.t()}
  def write_file(path, %__MODULE__{} = cfg) do
    cfg |> Map.from_struct() |> write_file(path)
  end

  def write_file(path, map) when is_binary(path) and is_map(map) do
    path = Path.expand(path)
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir) do
      tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

      try do
        # Create with 0600 before writing anything so the secret never has a
        # window with looser permissions.
        {:ok, fd} = File.open(tmp, [:write, :binary, :exclusive])
        File.chmod(tmp, 0o600)

        :ok =
          IO.binwrite(fd, Json.encode!(map) <> "\n")
          |> then(fn _ -> :ok end)

        :ok = File.close(fd)
        :ok = File.chmod(tmp, 0o600)
        :ok = File.rename(tmp, path)
        :ok
      rescue
        error ->
          File.rm(tmp)
          {:error, "bad path: cannot write config file: #{path} (#{Exception.message(error)})"}
      end
    else
      {:error, reason} -> {:error, "bad path: cannot create config directory: #{dir} (#{reason})"}
    end
  end

  @spec redact(t() | map()) :: map()
  def redact(%__MODULE__{} = cfg), do: cfg |> Map.from_struct() |> redact()

  def redact(map) when is_map(map) do
    map
    |> Map.put(:password, if(map[:password] in [nil, ""], do: nil, else: "***"))
    |> Map.put(
      :send_control_token,
      if(map[:send_control_token] in [nil, ""], do: nil, else: "***")
    )
  end

  @spec log_level(t()) :: atom()
  def log_level(%__MODULE__{log_level: level}) do
    level |> to_string() |> String.downcase() |> String.to_atom()
  end

  @spec allowlisted?(t(), String.t() | nil) :: boolean()
  def allowlisted?(%__MODULE__{allowlist: allowlist}, address) when is_binary(address) do
    normalized = String.downcase(String.trim(address))
    normalized != "" and Enum.any?(allowlist, &(&1 == normalized))
  end

  def allowlisted?(_cfg, _address), do: false

  @spec allowlisted_chat_id?(t(), integer() | String.t() | nil) :: boolean()
  def allowlisted_chat_id?(%__MODULE__{allowlist: allowlist}, chat_id)
      when not is_nil(chat_id) do
    id = to_string(chat_id)
    id in allowlist
  end

  def allowlisted_chat_id?(_cfg, _chat_id), do: false

  defp parse_flags(argv), do: parse_flags(argv, %{})

  defp parse_flags([], acc), do: {:ok, acc}

  defp parse_flags(["--no-ack" | rest], acc) do
    parse_flags(rest, Map.put(acc, "ack", "false"))
  end

  defp parse_flags(["--" <> flag | rest], acc) do
    case String.split(flag, "=", parts: 2) do
      [key, value] ->
        parse_flags(rest, Map.put(acc, key, value))

      [_key] ->
        case rest do
          [value | tail] ->
            if String.starts_with?(value, "--") do
              {:error, "missing value for flag --#{flag}"}
            else
              parse_flags(tail, Map.put(acc, flag, value))
            end

          [] ->
            {:error, "missing value for flag --#{flag}"}
        end
    end
  end

  defp parse_flags([arg | _rest], _acc), do: {:error, "invalid argument: #{arg}"}

  # Accept the old Node bridge flat/nested config shape as aliases while
  # keeping the documented flat snake_case keys authoritative.
  defp normalize_file_config(file) when is_map(file) do
    dc =
      case Map.get(file, "dc") do
        map when is_map(map) -> map
        _ -> %{}
      end

    file
    |> put_alias("addr", Map.get(dc, "addr"))
    |> put_alias("password", Map.get(dc, "password"))
    |> put_alias("backup", Map.get(dc, "backup"))
    |> put_alias("allowlist", Map.get(file, "allow"))
    |> put_alias("default_cwd", Map.get(file, "projectCwd") || Map.get(file, "project_cwd"))
    |> put_alias("pi_bin", Map.get(file, "piBin"))
    |> put_alias("max_reply_chars", Map.get(file, "maxReplyChars"))
    |> put_alias("ack_enabled", Map.get(file, "ack"))
    |> put_legacy_pi_args()
  end

  defp normalize_file_config(_), do: %{}

  defp put_alias(map, key, value) do
    if Map.get(map, key) in [nil, ""] and value not in [nil, ""] do
      Map.put(map, key, value)
    else
      map
    end
  end

  defp put_legacy_pi_args(map) do
    cond do
      Map.get(map, "pi_args") not in [nil, ""] ->
        map

      Map.has_key?(map, "piArgs") ->
        Map.put(map, "pi_args", legacy_pi_args(Map.get(map, "piArgs")))

      true ->
        map
    end
  end

  defp legacy_pi_args(value) when is_list(value) do
    args = Enum.map(value, &to_string/1)
    if "--mode" in args, do: args, else: ["--mode", "rpc" | args]
  end

  defp legacy_pi_args(value) when is_binary(value) do
    args = split_args(value)
    if "--mode" in args, do: args, else: ["--mode", "rpc" | args]
  end

  defp legacy_pi_args(_), do: ["--mode", "rpc"]

  defp load_file_config(nil), do: {:ok, %{}}
  defp load_file_config(""), do: {:ok, %{}}
  defp load_file_config(path), do: load_file(path)

  defp decode_json(binary) do
    case Json.decode(binary) do
      map when is_map(map) -> {:ok, map}
      _ -> {:error, "expected a JSON object"}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp first_present(values) do
    Enum.find(values, &(&1 not in [nil, ""]))
  end

  defp normalize_and_validate(cfg) do
    with {:ok, cfg} <- normalize_types(cfg),
         :ok <- validate_addr(cfg),
         :ok <- validate_credentials(cfg),
         :ok <- validate_allowlist(cfg),
         :ok <- validate_paths(cfg),
         :ok <- validate_steer_mode(cfg),
         :ok <- validate_log_level(cfg) do
      {:ok, cfg}
    end
  end

  defp normalize_types(cfg) do
    with {:ok, allowlist} <- parse_allowlist(cfg.allowlist),
         {:ok, pi_args} <- parse_pi_args(cfg.pi_args),
         {:ok, debounce} <- parse_int(cfg.progress_debounce_ms, "progress debounce"),
         {:ok, interval} <- parse_int(cfg.progress_min_interval_ms, "progress min interval"),
         {:ok, max_reply} <- parse_int(cfg.max_reply_chars, "max reply chars"),
         {:ok, port} <- parse_int(cfg.send_control_port, "send control port"),
         {:ok, ack} <- parse_bool(cfg.ack_enabled) do
      cond do
        debounce <= 0 ->
          {:error, "invalid progress debounce: must be greater than 0"}

        interval <= 0 ->
          {:error, "invalid progress min interval: must be greater than 0"}

        max_reply <= 0 ->
          {:error, "invalid max reply chars: must be greater than 0"}

        port < 0 or port > 65535 ->
          {:error, "invalid send control port: #{port} is outside 0..65535"}

        true ->
          {:ok,
           %{
             cfg
             | allowlist: allowlist,
               pi_args: pi_args,
               progress_debounce_ms: debounce,
               progress_min_interval_ms: interval,
               max_reply_chars: max_reply,
               send_control_port: port,
               ack_enabled: ack,
               data_dir: Path.expand(to_string(cfg.data_dir)),
               default_cwd: Path.expand(to_string(cfg.default_cwd)),
               steer_mode: cfg.steer_mode |> to_string() |> String.downcase(),
               log_level: cfg.log_level |> to_string() |> String.downcase()
           }}
      end
    end
  end

  defp parse_allowlist(value) when is_list(value) do
    items =
      value
      |> Enum.flat_map(fn item -> String.split(to_string(item), [",", "\n"]) end)
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    {:ok, items}
  end

  defp parse_allowlist(nil), do: {:ok, []}

  defp parse_allowlist(value) when is_binary(value) do
    {:ok,
     value
     |> String.split([",", "\n"])
     |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
     |> Enum.reject(&(&1 == ""))
     |> Enum.uniq()}
  end

  defp parse_pi_args(value) when is_list(value), do: {:ok, Enum.map(value, &to_string/1)}
  defp parse_pi_args(nil), do: {:ok, []}

  defp parse_pi_args(value) when is_binary(value) do
    # Shell-like split that keeps quoted arguments together.
    {:ok, split_args(value)}
  end

  defp split_args(value) do
    Regex.scan(~r/(?:[^\s"']+|"[^"]*"|'[^']*')+/, value)
    |> Enum.map(fn [arg] ->
      arg
      |> String.trim_leading("\"")
      |> String.trim_trailing("\"")
      |> String.trim_leading("'")
      |> String.trim_trailing("'")
    end)
  end

  defp parse_int(value, _label) when is_integer(value), do: {:ok, value}

  defp parse_int(value, label) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> {:ok, int}
      _ -> {:error, "invalid #{label}: #{inspect(value)} is not an integer"}
    end
  end

  defp parse_int(value, label),
    do: {:error, "invalid #{label}: #{inspect(value)} is not an integer"}

  defp parse_bool(value) when is_boolean(value), do: {:ok, value}

  defp parse_bool(value) when is_binary(value) do
    case String.downcase(String.trim(value)) do
      v when v in ["true", "1", "yes", "on"] -> {:ok, true}
      v when v in ["false", "0", "no", "off"] -> {:ok, false}
      other -> {:error, "invalid boolean: #{inspect(other)}"}
    end
  end

  defp parse_bool(value), do: {:error, "invalid boolean: #{inspect(value)}"}

  defp validate_addr(%__MODULE__{addr: addr}) when addr in [nil, ""],
    do: {:error, "missing addr: set --addr or DC_ADDR"}

  defp validate_addr(%__MODULE__{addr: addr}) when is_binary(addr) do
    addr = String.trim(addr)

    if String.contains?(addr, "@"),
      do: :ok,
      else: {:error, "invalid addr: #{inspect(addr)} is not an email address"}
  end

  defp validate_credentials(%__MODULE__{password: password, backup: backup}) do
    password_present = is_binary(password) and String.trim(password) != ""
    backup_present = is_binary(backup) and String.trim(backup) != ""

    if not password_present and not backup_present do
      {:error, "missing password or backup: set --password/DC_PASSWORD or --backup/DC_BACKUP"}
    else
      :ok
    end
  end

  defp validate_allowlist(%__MODULE__{allowlist: []}),
    do: {:error, "empty allowlist: set --allowlist or DC_ALLOWLIST"}

  defp validate_allowlist(%__MODULE__{}), do: :ok

  defp validate_paths(cfg) do
    with :ok <- validate_executable(cfg.dc_server, "deltachat-rpc-server"),
         :ok <- validate_executable(cfg.pi_bin, "pi"),
         :ok <- validate_cwd(cfg.default_cwd),
         :ok <- validate_data_dir(cfg.data_dir),
         :ok <- validate_backup(cfg.backup) do
      :ok
    end
  end

  defp validate_executable(value, label) do
    path = to_string(value)

    if executable?(path) do
      :ok
    else
      {:error, "bad path: #{label} executable not found or not executable: #{path}"}
    end
  end

  defp executable?(path) do
    resolved =
      if String.contains?(path, "/") do
        Path.expand(path)
      else
        System.find_executable(path)
      end

    case resolved && File.stat(resolved) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        Bitwise.band(mode, 0o111) != 0

      _ ->
        false
    end
  end

  defp validate_cwd(cwd) do
    if File.dir?(cwd) do
      :ok
    else
      {:error, "bad path: cwd is not a directory: #{cwd}"}
    end
  end

  defp validate_data_dir(data_dir) do
    cond do
      File.exists?(data_dir) and not File.dir?(data_dir) ->
        {:error, "bad path: data dir is not a directory: #{data_dir}"}

      not File.exists?(data_dir) ->
        parent = Path.dirname(data_dir)

        if File.dir?(parent),
          do: :ok,
          else: {:error, "bad path: data dir parent does not exist: #{parent}"}

      true ->
        :ok
    end
  end

  defp validate_backup(nil), do: :ok
  defp validate_backup(""), do: :ok

  defp validate_backup(path) do
    path = Path.expand(to_string(path))
    if File.regular?(path), do: :ok, else: {:error, "bad path: backup file not found: #{path}"}
  end

  defp validate_steer_mode(%__MODULE__{steer_mode: mode}) do
    if mode in @steer_modes,
      do: :ok,
      else:
        {:error,
         "invalid steer mode: #{inspect(mode)} (expected one of #{Enum.join(@steer_modes, ", ")})"}
  end

  defp validate_log_level(%__MODULE__{log_level: level}) do
    if level in @log_levels,
      do: :ok,
      else:
        {:error,
         "invalid log level: #{inspect(level)} (expected one of #{Enum.join(@log_levels, ", ")})"}
  end
end

defimpl Inspect, for: PiDcBridge.Config do
  def inspect(cfg, opts) do
    safe = PiDcBridge.Config.redact(cfg)
    Inspect.Algebra.to_doc(safe, opts)
  end
end
