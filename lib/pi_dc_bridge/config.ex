defmodule PiDcBridge.Config do
  @moduledoc """
  Bridge configuration.

  Precedence is CLI flags, then environment variables, then the optional JSON
  config file, then defaults. Secrets are never included in `inspect/1` output.
  """

  require Logger

  alias PiDcBridge.Json

  @all_commands ~w(/cd /pwd /abort /stop /mode /new /model /status /help)

  def all_commands, do: @all_commands

  defstruct addr: nil,
            password: nil,
            backup: nil,
            account_qr: nil,
            allowlist: [],
            data_dir: "data",
            dc_server: "deltachat-rpc-server",
            pi_bin: "pi",
            pi_args: ["--mode", "rpc"],
            default_cwd: ".",
            progress_debounce_ms: 2000,
            progress_min_interval_ms: 1000,
            max_reply_chars: 4000,
            max_attachment_bytes: 10 * 1024 * 1024,
            steer_mode: "steer",
            send_control_port: 4567,
            send_control_bind: "127.0.0.1",
            send_control_token: nil,
            metrics_port: 0,
            metrics_bind: "127.0.0.1",
            log_level: "info",
            log_max_no_bytes: 5 * 1024 * 1024,
            log_max_no_files: 5,
            ack_enabled: true,
            group_ttl_ms: 604_800_000,
            commands: @all_commands,
            chats: %{},
            external_chat_ids: [],
            external_chat_addresses: [],
            config_file: nil

  @type t :: %__MODULE__{}

  @known_flags ~w(config addr password backup account-qr allowlist allow data-dir dc-server pi pi-args cwd progress-debounce-ms progress-min-interval-ms max-reply-chars max-attachment-bytes steer-mode send-control-port send-control-bind send-control-token metrics-port metrics-bind log-level log-max-no-bytes log-max-bytes log-max-no-files log-max-files ack group-ttl-ms commands chats external-chat-ids external-chat-addresses)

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
        account_qr: get.("account_qr", "account-qr", "DC_ACCOUNT_QR", nil),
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
        max_attachment_bytes:
          get.(
            "max_attachment_bytes",
            "max-attachment-bytes",
            "MAX_ATTACHMENT_BYTES",
            10 * 1024 * 1024
          ),
        steer_mode: get.("steer_mode", "steer-mode", "STEER_MODE", "steer"),
        send_control_port:
          get.("send_control_port", "send-control-port", "SEND_CONTROL_PORT", 4567),
        send_control_bind:
          get.("send_control_bind", "send-control-bind", "SEND_CONTROL_BIND", "127.0.0.1"),
        send_control_token:
          get.("send_control_token", "send-control-token", "SEND_CONTROL_TOKEN", nil),
        metrics_port: get.("metrics_port", "metrics-port", "METRICS_PORT", 0),
        metrics_bind: get.("metrics_bind", "metrics-bind", "METRICS_BIND", "127.0.0.1"),
        log_level: get.("log_level", "log-level", "LOG_LEVEL", "info"),
        log_max_no_bytes:
          first_present([
            Map.get(flags, "log-max-no-bytes"),
            Map.get(flags, "log-max-bytes"),
            Map.get(env, "LOG_MAX_NO_BYTES"),
            Map.get(env, "LOG_MAX_BYTES"),
            Map.get(file_cfg, "log_max_no_bytes"),
            Map.get(file_cfg, "log_max_bytes"),
            5 * 1024 * 1024
          ]),
        log_max_no_files:
          first_present([
            Map.get(flags, "log-max-no-files"),
            Map.get(flags, "log-max-files"),
            Map.get(env, "LOG_MAX_NO_FILES"),
            Map.get(env, "LOG_MAX_FILES"),
            Map.get(file_cfg, "log_max_no_files"),
            Map.get(file_cfg, "log_max_files"),
            5
          ]),
        ack_enabled: get.("ack_enabled", "ack", "ACK_ENABLED", true),
        group_ttl_ms: get.("group_ttl_ms", "group-ttl-ms", "GROUP_TTL_MS", 604_800_000),
        commands:
          first_present_including_empty([
            Map.get(flags, "commands"),
            Map.get(env, "COMMANDS"),
            Map.get(file_cfg, "commands")
          ]),
        chats:
          first_present_including_empty([
            Map.get(flags, "chats"),
            Map.get(env, "CHATS"),
            Map.get(file_cfg, "chats")
          ]),
        external_chat_ids:
          get.("external_chat_ids", "external-chat-ids", "EXTERNAL_CHAT_IDS", []),
        external_chat_addresses:
          get.(
            "external_chat_addresses",
            "external-chat-addresses",
            "EXTERNAL_CHAT_ADDRESSES",
            []
          ),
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
      warn_if_loose_permissions(path)
      {:ok, decoded}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "bad path: config file cannot be read: #{path} (#{reason})"}

      {:error, message} when is_binary(message) ->
        {:error, "bad path: config file is not valid JSON: #{path} (#{message})"}
    end
  end

  # The config file may hold the account password or control token. Warn
  # (never log the content) when group or other permissions are set.
  defp warn_if_loose_permissions(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        Logger.warning(
          "config file #{path} is accessible by other users (mode #{Integer.to_string(Bitwise.band(mode, 0o777), 8)}); chmod 600 it"
        )

        :ok

      _ ->
        :ok
    end
  end

  @spec write_file(String.t(), t() | map()) :: :ok | {:error, String.t()}
  def write_file(path, %__MODULE__{} = cfg) do
    write_file(path, Map.from_struct(cfg))
  end

  def write_file(path, map) when is_binary(path) and is_map(map) do
    path = Path.expand(path)
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir) do
      tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

      case atomic_write_config(tmp, path, map) do
        :ok ->
          :ok

        {:error, reason, remove_note} ->
          {:error, "bad path: cannot write config file: #{path} (#{reason})" <> remove_note}
      end
    else
      {:error, reason} -> {:error, "bad path: cannot create config directory: #{dir} (#{reason})"}
    end
  end

  # The temp file is created exclusively, then chmod'ed to 0600
  # immediately before any content is written, so the secret never has a
  # window with looser permissions after that chmod. Every step is checked
  # and the fd is closed on all paths. The temp file is removed here, only
  # on paths after this process successfully created it, so a failed open
  # (e.g. :eexist from another process's temp file) never deletes that file.
  # Returns {:error, reason, remove_note} where remove_note is "" unless
  # removing a temp file this process created actually failed.
  defp atomic_write_config(tmp, path, map) do
    case encode_config(map) do
      {:error, reason} ->
        {:error, reason, ""}

      {:ok, encoded} ->
        case File.open(tmp, [:write, :binary, :exclusive]) do
          {:ok, fd} ->
            # Each phase converts unexpected raises to
            # {:error, Exception.message(error)}; the fd is closed exactly
            # once below even when the write phase raises. Write errors
            # take precedence over close errors, as before, and error
            # paths still clean up the temp file via remove_tmp_note/1.
            write_result =
              try do
                with :ok <- File.chmod(tmp, 0o600),
                     :ok <- IO.binwrite(fd, encoded) do
                  :ok
                end
              rescue
                error -> {:error, Exception.message(error)}
              end

            close_result =
              try do
                File.close(fd)
              rescue
                error -> {:error, Exception.message(error)}
              end

            result =
              cond do
                write_result != :ok ->
                  write_result

                close_result != :ok ->
                  close_result

                true ->
                  try do
                    with :ok <- File.chmod(tmp, 0o600),
                         :ok <- File.rename(tmp, path) do
                      :ok
                    end
                  rescue
                    error -> {:error, Exception.message(error)}
                  end
              end

            case result do
              :ok -> :ok
              {:error, reason} -> {:error, reason, remove_tmp_note(tmp)}
            end

          {:error, reason} ->
            {:error, reason, ""}
        end
    end
  end

  defp remove_tmp_note(tmp) do
    case File.rm(tmp) do
      :ok -> ""
      {:error, :enoent} -> ""
      {:error, rm_reason} -> " (could not remove temporary file #{tmp}: #{rm_reason})"
    end
  end

  defp encode_config(map) do
    {:ok, Json.encode!(map) <> "\n"}
  rescue
    error -> {:error, Exception.message(error)}
  end

  @spec redact(t() | map()) :: map()
  def redact(%__MODULE__{} = cfg), do: cfg |> Map.from_struct() |> redact()

  def redact(map) when is_map(map) do
    map
    |> redact_secret(:password)
    |> redact_secret(:send_control_token)
    |> redact_secret(:account_qr)
    |> redact_secret(:backup)
  end

  # Redact whichever key form (atom or string) is present; never add the
  # other form to a map.
  defp redact_secret(map, key) do
    map
    |> redact_secret_key(key)
    |> redact_secret_key(Atom.to_string(key))
  end

  defp redact_secret_key(map, key) do
    if Map.has_key?(map, key) do
      Map.update!(map, key, fn value ->
        if value in [nil, ""], do: nil, else: "***"
      end)
    else
      map
    end
  end

  @spec log_level(t()) :: atom()
  def log_level(%__MODULE__{log_level: level}) when is_binary(level) do
    case level |> String.trim() |> String.downcase() do
      "debug" -> :debug
      "info" -> :info
      "notice" -> :notice
      "warning" -> :warning
      "error" -> :error
      "critical" -> :critical
      _ -> :info
    end
  end

  def log_level(%__MODULE__{log_level: level})
      when level in [:debug, :info, :notice, :warning, :error, :critical],
      do: level

  def log_level(%__MODULE__{}), do: :info

  @spec logger_handler_config(t(), String.t()) :: map()
  def logger_handler_config(%__MODULE__{} = cfg, log_file) do
    %{
      file: String.to_charlist(log_file),
      max_no_bytes: cfg.log_max_no_bytes,
      max_no_files: cfg.log_max_no_files
    }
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

  @spec valid_address?(term()) :: boolean()
  def valid_address?(address) when is_binary(address) do
    case String.split(address, "@") do
      [local, domain] ->
        local != "" and domain != "" and not Regex.match?(~r/\s/, address)

      _ ->
        false
    end
  end

  def valid_address?(_address), do: false

  @doc """
  Allowlist entries that are email-address-shaped (excluding numeric
  chat-id entries), normalized (trimmed/lowercased) and deduplicated,
  in order.
  """
  @spec allowlisted_addresses(t()) :: [String.t()]
  def allowlisted_addresses(%__MODULE__{allowlist: allowlist}) when is_list(allowlist) do
    allowlist
    |> Enum.map(fn entry ->
      entry |> to_string() |> String.trim() |> String.downcase()
    end)
    |> Enum.filter(&valid_address?/1)
    |> Enum.uniq()
  end

  def allowlisted_addresses(_cfg), do: []

  @spec external_chat_id?(t(), integer() | String.t() | nil) :: boolean()
  def external_chat_id?(%__MODULE__{external_chat_ids: ids}, chat_id)
      when is_list(ids) and not is_nil(chat_id) do
    case parse_integer(chat_id) do
      {:ok, id} -> id in ids
      :error -> false
    end
  end

  def external_chat_id?(_cfg, _chat_id), do: false

  @spec external_chat_address?(t(), String.t() | nil) :: boolean()
  def external_chat_address?(%__MODULE__{external_chat_addresses: addresses}, address)
      when is_list(addresses) and is_binary(address) do
    normalized = address |> String.trim() |> String.downcase()
    normalized != "" and normalized in addresses
  end

  def external_chat_address?(_cfg, _address), do: false

  @spec external_chat?(t(), integer() | String.t() | nil, String.t() | nil) :: boolean()
  def external_chat?(cfg, chat_id, address) do
    external_chat_id?(cfg, chat_id) or external_chat_address?(cfg, address)
  end

  @spec chat_settings(t(), integer() | String.t() | nil, String.t() | nil) :: %{
          cwd: String.t(),
          mode: String.t(),
          commands: [String.t()]
        }
  def chat_settings(%__MODULE__{} = cfg, chat_id, address) do
    defaults = %{
      cwd: cfg.default_cwd,
      mode: cfg.steer_mode,
      commands: cfg.commands || @all_commands
    }

    addr_key =
      if is_binary(address),
        do: address |> String.trim() |> String.downcase(),
        else: nil

    id_key = if is_nil(chat_id), do: nil, else: to_string(chat_id)

    defaults
    |> apply_chat_entry(lookup_chat(cfg.chats, addr_key))
    |> apply_chat_entry(lookup_chat(cfg.chats, id_key))
  end

  defp lookup_chat(_chats, nil), do: nil
  defp lookup_chat(chats, _key) when not is_map(chats), do: nil

  defp lookup_chat(chats, key) do
    cond do
      Map.has_key?(chats, key) ->
        Map.get(chats, key)

      match?(n when is_integer(n), parse_digits(key)) ->
        Map.get(chats, parse_digits(key))

      true ->
        nil
    end
  rescue
    _ -> nil
  end

  defp parse_digits(key) do
    case Integer.parse(to_string(key)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp apply_chat_entry(settings, entry) when is_map(entry) do
    settings
    |> put_setting(:cwd, fetch_entry(entry, :cwd), fn v -> Path.expand(to_string(v)) end)
    |> put_setting(:mode, fetch_entry(entry, :mode), fn v ->
      v |> to_string() |> String.downcase()
    end)
    |> put_setting(:commands, fetch_entry(entry, :commands), &normalize_command_list/1)
  end

  defp apply_chat_entry(settings, _entry), do: settings

  defp fetch_entry(entry, key) do
    cond do
      Map.has_key?(entry, key) -> Map.get(entry, key)
      Map.has_key?(entry, to_string(key)) -> Map.get(entry, to_string(key))
      true -> nil
    end
  end

  defp put_setting(settings, _key, nil, _fun), do: settings
  defp put_setting(settings, key, value, fun), do: Map.put(settings, key, fun.(value))

  defp normalize_command_list(value) when is_list(value) do
    value
    |> Enum.flat_map(&command_tokens(to_string(&1)))
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_command_list(value) when is_binary(value) do
    value
    |> command_tokens()
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_command_list(_), do: []

  defp command_tokens(value) do
    value
    |> String.split([",", "\n", "\r"], trim: false)
    |> Enum.flat_map(&String.split(&1, ~r/\s+/, trim: true))
  end

  defp parse_flags(argv), do: parse_flags(argv, %{})

  defp parse_flags([], acc), do: {:ok, acc}

  defp parse_flags(["--no-ack" | rest], acc) do
    parse_flags(rest, Map.put(acc, "ack", "false"))
  end

  defp parse_flags(["--ack" | rest], acc) do
    parse_flags(rest, Map.put(acc, "ack", "true"))
  end

  defp parse_flags(["--" <> flag | rest], acc) do
    key = flag |> String.split("=", parts: 2) |> hd()

    if key not in @known_flags do
      {:error, "unknown flag --#{key}"}
    else
      case String.split(flag, "=", parts: 2) do
        [^key, value] ->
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
    |> put_alias("account_qr", Map.get(dc, "account_qr"))
    |> put_alias("allowlist", Map.get(file, "allow"))
    |> put_alias("default_cwd", Map.get(file, "projectCwd") || Map.get(file, "project_cwd"))
    |> put_alias("pi_bin", Map.get(file, "piBin"))
    |> put_alias("max_reply_chars", Map.get(file, "maxReplyChars"))
    |> put_alias("max_attachment_bytes", Map.get(file, "maxAttachmentBytes"))
    |> put_alias("ack_enabled", Map.get(file, "ack"))
    |> put_alias("send_control_port", Map.get(dc, "send_control_port"))
    |> put_alias("send_control_bind", Map.get(dc, "send_control_bind"))
    |> put_alias("send_control_token", Map.get(dc, "send_control_token"))
    |> put_legacy_pi_args()
  end

  defp put_alias(map, key, value) do
    if blank?(Map.get(map, key)) and not blank?(value) do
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
    # Pass elements through unvalidated; parse_pi_args/1 rejects non-binaries.
    if "--mode" in value, do: value, else: ["--mode", "rpc" | value]
  end

  defp legacy_pi_args(value) when is_binary(value) do
    args = split_args(value)
    if "--mode" in args, do: args, else: ["--mode", "rpc" | args]
  end

  defp legacy_pi_args(nil), do: ["--mode", "rpc"]

  # Malformed scalars (numbers, booleans, maps, ...) pass through so
  # parse_pi_args/1 rejects them with `invalid pi_args` instead of
  # silently defaulting.
  defp legacy_pi_args(value), do: value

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

  # Whitespace-only strings count as absent and fall through to the next
  # source. Non-binaries (false, 0, lists, ...) are never blank, so e.g. a
  # file `"ack_enabled" => false` or `"pi_args" => [...]` is preserved.
  defp blank?(value) when is_nil(value), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp first_present(values) do
    Enum.find(values, &(not blank?(&1)))
  end

  defp first_present_including_empty(values), do: Enum.find(values, &(not is_nil(&1)))

  defp normalize_and_validate(cfg) do
    with {:ok, cfg} <- normalize_types(cfg),
         :ok <- validate_addr(cfg),
         :ok <- validate_account_qr(cfg),
         :ok <- validate_credentials(cfg),
         :ok <- validate_allowlist(cfg),
         :ok <- validate_paths(cfg),
         :ok <- validate_steer_mode(cfg),
         :ok <- validate_log_level(cfg),
         :ok <- validate_commands(cfg),
         :ok <- validate_chat_entries(cfg),
         :ok <- validate_control_bind(cfg) do
      {:ok, cfg}
    end
  end

  defp normalize_types(cfg) do
    # Normalize account_qr first so validate_addr/validate_account_qr/
    # validate_credentials only ever see nil or a trimmed binary.
    with {:ok, account_qr} <- parse_account_qr(cfg.account_qr),
         {:ok, addr} <- parse_nullable_string(cfg.addr, "addr"),
         {:ok, password} <- parse_nullable_string(cfg.password, "password"),
         {:ok, backup} <- parse_nullable_string(cfg.backup, "backup"),
         {:ok, send_control_token} <-
           parse_nullable_string(cfg.send_control_token, "send control token"),
         {:ok, data_dir} <- parse_required_string(cfg.data_dir, "data dir"),
         {:ok, dc_server} <- parse_required_string(cfg.dc_server, "dc server"),
         {:ok, pi_bin} <- parse_required_string(cfg.pi_bin, "pi bin"),
         {:ok, default_cwd} <- parse_required_string(cfg.default_cwd, "default cwd"),
         {:ok, steer_mode} <- parse_required_string(cfg.steer_mode, "steer mode"),
         {:ok, log_level} <- parse_required_string(cfg.log_level, "log level"),
         {:ok, allowlist} <- parse_allowlist(cfg.allowlist),
         {:ok, pi_args} <- parse_pi_args(cfg.pi_args),
         {:ok, debounce} <- parse_int(cfg.progress_debounce_ms, "progress debounce"),
         {:ok, interval} <- parse_int(cfg.progress_min_interval_ms, "progress min interval"),
         {:ok, max_reply} <- parse_int(cfg.max_reply_chars, "max reply chars"),
         {:ok, max_attachment} <- parse_int(cfg.max_attachment_bytes, "max attachment bytes"),
         {:ok, log_max_no_bytes} <- parse_int(cfg.log_max_no_bytes, "log max no bytes"),
         {:ok, log_max_no_files} <- parse_int(cfg.log_max_no_files, "log max no files"),
         {:ok, group_ttl_ms} <- parse_int(cfg.group_ttl_ms, "group ttl"),
         {:ok, port} <- parse_int(cfg.send_control_port, "send control port"),
         {:ok, metrics_port} <- parse_int(cfg.metrics_port, "metrics port"),
         {:ok, metrics_bind} <- normalize_bind(cfg.metrics_bind, "metrics bind"),
         {:ok, send_control_bind} <- normalize_bind(cfg.send_control_bind, "send control bind"),
         {:ok, ack} <- parse_bool(cfg.ack_enabled),
         {:ok, commands} <- parse_commands(cfg.commands),
         {:ok, chats} <- parse_chats(cfg.chats, commands),
         {:ok, external_chat_ids} <- parse_external_chat_ids(cfg.external_chat_ids),
         {:ok, external_chat_addresses} <-
           parse_external_chat_addresses(cfg.external_chat_addresses) do
      cond do
        debounce <= 0 ->
          {:error, "invalid progress debounce: must be greater than 0"}

        interval <= 0 ->
          {:error, "invalid progress min interval: must be greater than 0"}

        max_reply <= 0 ->
          {:error, "invalid max reply chars: must be greater than 0"}

        max_attachment <= 0 ->
          {:error, "invalid max attachment bytes: must be greater than 0"}

        log_max_no_bytes <= 0 ->
          {:error, "invalid log max no bytes: must be greater than 0"}

        log_max_no_files < 0 ->
          {:error, "invalid log max no files: must not be negative"}

        group_ttl_ms < 0 ->
          {:error, "invalid group ttl: must not be negative"}

        port < 0 or port > 65535 ->
          {:error, "invalid send control port: #{port} is outside 0..65535"}

        metrics_port < 0 or metrics_port > 65535 ->
          {:error, "invalid metrics port: #{metrics_port} is outside 0..65535"}

        true ->
          {:ok,
           %{
             cfg
             | addr: addr,
               password: password,
               backup: backup,
               send_control_token: send_control_token,
               account_qr: account_qr,
               allowlist: allowlist,
               pi_args: pi_args,
               progress_debounce_ms: debounce,
               progress_min_interval_ms: interval,
               max_reply_chars: max_reply,
               max_attachment_bytes: max_attachment,
               log_max_no_bytes: log_max_no_bytes,
               log_max_no_files: log_max_no_files,
               group_ttl_ms: group_ttl_ms,
               send_control_port: port,
               metrics_port: metrics_port,
               metrics_bind: metrics_bind,
               send_control_bind: send_control_bind,
               ack_enabled: ack,
               commands: commands,
               chats: chats,
               external_chat_ids: external_chat_ids,
               external_chat_addresses: external_chat_addresses,
               data_dir: Path.expand(data_dir),
               dc_server: dc_server,
               pi_bin: pi_bin,
               default_cwd: Path.expand(default_cwd),
               steer_mode: steer_mode |> String.downcase(),
               log_level: log_level |> String.downcase()
           }}
      end
    end
  end

  defp parse_account_qr(nil), do: {:ok, nil}

  defp parse_account_qr(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      qr -> {:ok, qr}
    end
  end

  defp parse_account_qr(_), do: {:error, "invalid account_qr: expected a string"}

  defp parse_nullable_string(value, _label) when is_nil(value) or is_binary(value),
    do: {:ok, value}

  defp parse_nullable_string(_value, label),
    do: {:error, "invalid #{label}: expected a string"}

  defp parse_required_string(value, _label) when is_binary(value), do: {:ok, value}

  defp parse_required_string(_value, label),
    do: {:error, "invalid #{label}: expected a string"}

  defp parse_allowlist(value) when is_list(value) do
    case allowlist_items(value) do
      {:ok, items} ->
        {:ok,
         items
         |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
         |> Enum.reject(&(&1 == ""))
         |> Enum.uniq()}

      {:error, _message} = error ->
        error
    end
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

  defp parse_allowlist(value) do
    {:error, "invalid allowlist: #{inspect(value)} is not a string or a list"}
  end

  defp allowlist_items(values) do
    # Accumulate reversed chunks (prepend is O(1)) and reverse once at
    # the end, preserving order without quadratic list concatenation.
    result =
      Enum.reduce_while(values, {:ok, []}, fn
        item, {:ok, acc} when is_binary(item) ->
          {:cont, {:ok, [String.split(item, [",", "\n"]) | acc]}}

        item, {:ok, acc} when is_integer(item) ->
          {:cont, {:ok, [[Integer.to_string(item)] | acc]}}

        item, _acc ->
          {:halt, {:error, "invalid allowlist: #{inspect(item)} is not a string"}}
      end)

    case result do
      {:ok, chunks} -> {:ok, chunks |> Enum.reverse() |> Enum.concat()}
      {:error, _message} = error -> error
    end
  end

  defp parse_pi_args(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1) do
      {:ok, value}
    else
      {:error, "invalid pi_args: expected a list of strings"}
    end
  end

  defp parse_pi_args(nil), do: {:ok, []}

  defp parse_pi_args(value) when is_binary(value) do
    # Shell-like split that keeps quoted arguments together.
    {:ok, split_args(value)}
  end

  defp parse_pi_args(_value) do
    {:error, "invalid pi_args: expected a string or a list of strings"}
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

  defp normalize_bind(value, label) do
    bind = value |> to_string() |> String.trim()

    case :inet.parse_address(String.to_charlist(bind)) do
      {:ok, _ip} -> {:ok, bind}
      _ -> {:error, "invalid #{label}: #{inspect(bind)} is not an IP address"}
    end
  rescue
    _ -> {:error, "invalid #{label}: #{inspect(value)} is not an IP address"}
  end

  defp parse_bool(value) when is_boolean(value), do: {:ok, value}

  defp parse_bool(value) when is_binary(value) do
    case String.downcase(String.trim(value)) do
      v when v in ["true", "1", "yes", "on"] -> {:ok, true}
      v when v in ["false", "0", "no", "off"] -> {:ok, false}
      other -> {:error, "invalid boolean: #{inspect(other)}"}
    end
  end

  defp parse_bool(value), do: {:error, "invalid boolean: #{inspect(value)}"}

  defp command_tokens_for_parse(value) when is_binary(value) do
    value
    |> String.split([",", "\n", "\r"])
    |> Enum.flat_map(&String.split(&1, ~r/\s+/, trim: true))
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end

  defp command_tokens_for_parse(value) when is_list(value) do
    Enum.flat_map(value, fn item -> command_tokens_for_parse(item) end)
  end

  # Tokens for a commands value, or nil when any list element is not a
  # binary (so callers can return their existing invalid-command error).
  defp command_parse_tokens(value) when is_binary(value), do: command_tokens_for_parse(value)

  defp command_parse_tokens(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1) do
      command_tokens_for_parse(value)
    else
      nil
    end
  end

  defp command_parse_tokens(_value), do: nil

  defp parse_commands(nil), do: {:ok, @all_commands}

  defp parse_commands(value) do
    tokens = command_parse_tokens(value)

    cond do
      is_nil(tokens) ->
        {:error,
         "invalid command: #{inspect(value)} (expected one of #{Enum.join(@all_commands, ", ")})"}

      tokens == [] ->
        {:error, "invalid command: empty (expected one of #{Enum.join(@all_commands, ", ")})"}

      true ->
        invalid = Enum.find(tokens, &(&1 not in @all_commands))

        if invalid do
          {:error,
           "invalid command: #{invalid} (expected one of #{Enum.join(@all_commands, ", ")})"}
        else
          {:ok, Enum.uniq(tokens)}
        end
    end
  end

  defp parse_chats(nil, _global), do: {:ok, %{}}

  defp parse_chats(value, global) when is_binary(value) do
    case Json.decode(value) do
      map when is_map(map) -> parse_chats(map, global)
      _ -> {:error, "invalid chats: expected an object"}
    end
  rescue
    _ -> {:error, "invalid chats: expected an object"}
  end

  defp parse_chats(value, _global) when not is_map(value),
    do: {:error, "invalid chats: expected an object"}

  defp parse_chats(map, global) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, entry}, {:ok, acc} ->
      case parse_chat_entry(key, entry, global) do
        {:ok, normalized_key, normalized_entry} ->
          {:cont, {:ok, Map.put(acc, normalized_key, normalized_entry)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp parse_chat_entry(key, entry, global) do
    key_str = key |> to_string() |> String.trim()

    normalized_key =
      if Regex.match?(~r/^\d+$/, key_str), do: key_str, else: String.downcase(key_str)

    valid_key? = Regex.match?(~r/^\d+$/, key_str) or String.contains?(normalized_key, "@")

    cond do
      not valid_key? ->
        {:error, "invalid chat key: #{key_str} (expected numeric chat id or address)"}

      not is_map(entry) ->
        {:error, "invalid chat config for #{normalized_key}: expected an object"}

      true ->
        unknown = Enum.find(Map.keys(entry), &(to_string(&1) not in ~w(cwd mode commands)))

        if unknown do
          {:error, "invalid chat config for #{normalized_key}: unknown key #{unknown}"}
        else
          parse_chat_fields(normalized_key, entry, global)
        end
    end
  end

  defp parse_chat_fields(key, entry, global) do
    with {:ok, cwd} <- parse_chat_cwd(key, fetch_entry(entry, :cwd)),
         {:ok, mode} <- parse_chat_mode(key, fetch_entry(entry, :mode)),
         {:ok, commands} <- parse_chat_commands(key, fetch_entry(entry, :commands), global) do
      normalized =
        %{}
        |> put_present(:cwd, cwd)
        |> put_present(:mode, mode)
        |> put_present(:commands, commands)

      {:ok, key, normalized}
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp parse_chat_cwd(_key, nil), do: {:ok, nil}

  defp parse_chat_cwd(key, value) when is_binary(value) do
    path = Path.expand(value)

    if String.trim(value) != "" and File.dir?(path) do
      {:ok, path}
    else
      {:error, "bad path: chat #{key} cwd is not a directory: #{path}"}
    end
  end

  defp parse_chat_cwd(key, _value) do
    {:error, "invalid chat #{key} cwd: expected a string"}
  end

  defp parse_chat_mode(_key, nil), do: {:ok, nil}

  defp parse_chat_mode(key, value) when is_binary(value) do
    mode = value |> String.trim() |> String.downcase()

    if mode in @steer_modes do
      {:ok, mode}
    else
      {:error,
       "invalid chat #{key} mode: #{inspect(mode)} (expected one of #{Enum.join(@steer_modes, ", ")})"}
    end
  end

  defp parse_chat_mode(key, _value) do
    {:error, "invalid chat #{key} mode: expected a string"}
  end

  defp parse_external_chat_ids(nil), do: {:ok, []}

  defp parse_external_chat_ids(value) when is_integer(value) and value > 0, do: {:ok, [value]}

  defp parse_external_chat_ids(value) when is_integer(value),
    do: {:error, "invalid external chat id: #{inspect(value)} must be greater than 0"}

  defp parse_external_chat_ids(value) when is_binary(value) do
    value
    |> String.split([",", "\n", "\r"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> parse_external_chat_id_tokens()
  end

  defp parse_external_chat_ids(value) when is_list(value) do
    parse_external_chat_id_tokens(value)
  end

  defp parse_external_chat_ids(value) do
    {:error, "invalid external chat ids: #{inspect(value)} is not an integer"}
  end

  defp parse_external_chat_id_tokens(tokens) do
    Enum.reduce_while(tokens, {:ok, []}, fn token, {:ok, acc} ->
      case parse_integer(token) do
        {:ok, id} when id > 0 ->
          if id in acc,
            do: {:cont, {:ok, acc}},
            else: {:cont, {:ok, acc ++ [id]}}

        {:ok, id} ->
          {:halt, {:error, "invalid external chat id: #{inspect(id)} must be greater than 0"}}

        :error ->
          {:halt, {:error, "invalid external chat id: #{inspect(token)} is not an integer"}}
      end
    end)
  end

  defp parse_external_chat_addresses(nil), do: {:ok, []}
  defp parse_external_chat_addresses([]), do: {:ok, []}

  defp parse_external_chat_addresses(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        {:ok, []}

      String.starts_with?(trimmed, "[") ->
        case decode_json_list(trimmed) do
          {:ok, list} -> parse_external_chat_addresses(list)
          :error -> {:error, "invalid external chat address: #{inspect(value)}"}
        end

      true ->
        trimmed
        |> String.split([",", "\n", "\r"])
        |> parse_external_chat_address_tokens()
    end
  end

  defp parse_external_chat_addresses(value) when is_list(value) do
    tokens =
      Enum.flat_map(value, fn
        item when is_binary(item) ->
          String.split(item, [",", "\n", "\r"])

        other ->
          [other]
      end)

    parse_external_chat_address_tokens(tokens)
  end

  defp parse_external_chat_addresses(value) do
    {:error, "invalid external chat address: #{inspect(value)}"}
  end

  defp decode_json_list(value) do
    case Json.decode(value) do
      list when is_list(list) -> {:ok, list}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp parse_external_chat_address_tokens(tokens) do
    Enum.reduce_while(tokens, {:ok, []}, fn token, {:ok, acc} ->
      case normalize_external_chat_address(token) do
        {:ok, ""} ->
          {:cont, {:ok, acc}}

        {:ok, address} ->
          if address in acc,
            do: {:cont, {:ok, acc}},
            else: {:cont, {:ok, acc ++ [address]}}

        :error ->
          {:halt, {:error, "invalid external chat address: #{inspect(token)}"}}
      end
    end)
  end

  defp normalize_external_chat_address(token) when is_binary(token) do
    address = token |> String.trim() |> String.downcase()

    cond do
      address == "" -> {:ok, ""}
      valid_external_chat_address?(address) -> {:ok, address}
      true -> :error
    end
  end

  defp normalize_external_chat_address(_token), do: :error

  defp valid_external_chat_address?(address), do: valid_address?(address)

  defp parse_integer(value) when is_integer(value), do: {:ok, value}

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> {:ok, int}
      _ -> :error
    end
  end

  defp parse_integer(_), do: :error

  defp parse_chat_commands(_key, nil, _global), do: {:ok, nil}

  defp parse_chat_commands(key, value, global) do
    tokens = command_parse_tokens(value)

    cond do
      is_nil(tokens) ->
        {:error,
         "invalid chat #{key} command: #{inspect(value)} is not allowed by global commands"}

      tokens == [] ->
        {:error, "invalid chat #{key} command: empty is not allowed by global commands"}

      true ->
        invalid = Enum.find(tokens, &(&1 not in global))

        if invalid do
          {:error, "invalid chat #{key} command: #{invalid} is not allowed by global commands"}
        else
          {:ok, Enum.uniq(tokens)}
        end
    end
  end

  defp validate_commands(%__MODULE__{commands: commands})
       when is_list(commands) and commands != [] do
    invalid = Enum.find(commands, &(&1 not in @all_commands))

    if invalid,
      do:
        {:error,
         "invalid command: #{invalid} (expected one of #{Enum.join(@all_commands, ", ")})"},
      else: :ok
  end

  defp validate_commands(_cfg),
    do: {:error, "invalid command: empty (expected one of #{Enum.join(@all_commands, ", ")})"}

  defp validate_chat_entries(%__MODULE__{chats: chats, commands: global}) when is_map(chats) do
    Enum.reduce_while(chats, :ok, fn {key, entry}, :ok ->
      cond do
        not is_map(entry) ->
          {:halt, {:error, "invalid chat config for #{key}: expected an object"}}

        Map.has_key?(entry, :cwd) and not File.dir?(to_string(entry.cwd)) ->
          {:halt, {:error, "bad path: chat #{key} cwd is not a directory: #{entry.cwd}"}}

        Map.has_key?(entry, :mode) and entry.mode not in @steer_modes ->
          {:halt,
           {:error,
            "invalid chat #{key} mode: #{inspect(entry.mode)} (expected one of #{Enum.join(@steer_modes, ", ")})"}}

        Map.has_key?(entry, :commands) and
            not (is_list(entry.commands) and Enum.all?(entry.commands, &(&1 in global))) ->
          {:halt,
           {:error,
            "invalid chat #{key} command: #{inspect(entry.commands)} is not allowed by global commands"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp validate_chat_entries(_cfg), do: {:error, "invalid chats: expected an object"}

  defp validate_addr(%__MODULE__{addr: addr, account_qr: account_qr})
       when addr in [nil, ""] do
    if is_binary(account_qr) and String.trim(account_qr) != "" do
      :ok
    else
      {:error, "missing addr: set --addr/DC_ADDR or --account-qr/DC_ACCOUNT_QR"}
    end
  end

  defp validate_addr(%__MODULE__{addr: addr}) when is_binary(addr) do
    addr = String.trim(addr)

    if String.contains?(addr, "@"),
      do: :ok,
      else: {:error, "invalid addr: #{inspect(addr)} is not an email address"}
  end

  defp validate_account_qr(%__MODULE__{account_qr: nil}), do: :ok

  defp validate_account_qr(%__MODULE__{account_qr: qr}) when not is_binary(qr),
    do: {:error, "invalid account_qr: expected a string"}

  defp validate_account_qr(%__MODULE__{account_qr: qr, password: password, backup: backup}) do
    password_present = is_binary(password) and String.trim(password) != ""
    backup_present = is_binary(backup) and String.trim(backup) != ""
    trimmed = String.trim(qr)
    up = String.upcase(trimmed)

    cond do
      trimmed == "" ->
        :ok

      password_present or backup_present ->
        {:error, "invalid account_qr: cannot be combined with password or backup"}

      String.starts_with?(up, "DCACCOUNT:") or String.starts_with?(up, "DCLOGIN:") ->
        :ok

      true ->
        {:error, "invalid account_qr: expected DCACCOUNT: or DCLOGIN: QR"}
    end
  end

  defp validate_credentials(%__MODULE__{
         password: password,
         backup: backup,
         account_qr: account_qr
       }) do
    password_present = is_binary(password) and String.trim(password) != ""
    backup_present = is_binary(backup) and String.trim(backup) != ""
    account_qr_present = is_binary(account_qr) and String.trim(account_qr) != ""

    if not password_present and not backup_present and not account_qr_present do
      {:error,
       "missing password or backup: set --password/DC_PASSWORD, --backup/DC_BACKUP or --account-qr/DC_ACCOUNT_QR"}
    else
      :ok
    end
  end

  # A control listener reachable from other hosts must be authenticated:
  # anyone who can reach it can send messages and files through the bot.
  defp validate_control_bind(cfg) do
    if loopback_bind?(cfg.send_control_bind) or cfg.send_control_port == 0 or
         not blank?(cfg.send_control_token) do
      :ok
    else
      {:error,
       "non-loopback send control bind #{cfg.send_control_bind} requires a token: set --send-control-token/SEND_CONTROL_TOKEN or bind to loopback"}
    end
  end

  @doc """
  Returns true when `bind` is an IPv4/IPv6 loopback address literal.
  """
  @spec loopback_bind?(term()) :: boolean()
  def loopback_bind?(bind) when is_binary(bind) do
    case :inet.parse_address(String.to_charlist(bind)) do
      {:ok, {127, _a, _b, _c}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      {:ok, {0, 0, 0, 0, 0, 65535, hi, _lo}} -> Bitwise.band(hi, 0xFF00) == 0x7F00
      _ -> false
    end
  rescue
    _ -> false
  end

  def loopback_bind?(_bind), do: false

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
      hint =
        if String.contains?(path, "/") do
          " (check the path and its permissions and the current environment; " <>
            "for services, set PATH in /etc/pi_dc_bridge/pi_dc_bridge.env (Linux systemd) " <>
            "or pi_dc_bridge_env=\"PATH=...\" (FreeBSD) and the service user to a user that can execute it)"
        else
          " (not found on PATH; check PATH in the current environment and, for services, " <>
            "set PATH in /etc/pi_dc_bridge/pi_dc_bridge.env (Linux systemd) " <>
            "or pi_dc_bridge_env=\"PATH=...\" (FreeBSD) for the service user)"
        end

      {:error, "bad path: #{label} executable not found or not executable: #{path}#{hint}"}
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
