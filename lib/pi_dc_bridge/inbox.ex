defmodule PiDcBridge.Inbox do
  @moduledoc """
  Bounded in-memory inbox for external chats.

  Messages for chats listed in `external_chat_ids`, `external_chat_addresses`,
  or registered at runtime (for example by the pi extension) are stored here
  instead of starting a per-chat pi process. Each entry gets a monotonically
  increasing sequence number. The inbox keeps only the most recent
  `max_messages` entries per chat; the oldest entries are dropped first.

  `epoch` changes whenever the inbox starts, so clients can detect a bridge
  restart and reset their cursor. Runtime registrations have a TTL and are
  persisted to `storage_path` when configured: unexpired registrations survive
  a bridge restart and expire when the owning extension stops refreshing them.

  Entries and registrations are keyed by named session (see
  `PiDcBridge.Session`); the legacy unnamed session is `"default"`. Queues
  are per `(chat_id, session)` while sequence numbers stay globally
  monotonic, so a cursor (`after`) on one session never sees another
  session's messages. Persistence format v2 nests expiry timestamps by
  session (`chat_ids`/`addresses` map a target to a `session -> expires_at`
  object); the pre-session format (integer expiry per target) is migrated
  to session `"default"` on load and rewritten as v2 on the next persist
  (not on load).
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Json, Session}

  @default_max_messages 100
  @default_registration_ttl_ms 300_000
  @max_persist_interval_ms 30_000

  def default_max_messages, do: @default_max_messages
  def default_registration_ttl_ms, do: @default_registration_ttl_ms

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  @spec push(GenServer.server(), integer(), map() | keyword(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def push(server \\ __MODULE__, chat_id, entry, session \\ Session.default()) do
    case Session.normalize(session) do
      {:ok, session} -> GenServer.call(server, {:push, chat_id, entry, session})
      :error -> {:error, :invalid_session}
    end
  end

  @spec fetch(GenServer.server(), integer(), integer(), String.t() | nil) :: map()
  def fetch(server \\ __MODULE__, chat_id, after_seq, session \\ Session.default()) do
    normalized =
      case Session.normalize(session) do
        {:ok, session} -> session
        :error -> nil
      end

    GenServer.call(server, {:fetch, chat_id, after_seq, normalized})
  end

  @spec epoch(GenServer.server()) :: String.t()
  def epoch(server \\ __MODULE__), do: GenServer.call(server, :epoch)

  @spec register(
          GenServer.server(),
          {:chat_id, integer()} | {:address, String.t()},
          String.t() | nil
        ) ::
          :ok | {:error, term()}
  def register(server \\ __MODULE__, target, session \\ Session.default()) do
    case Session.normalize(session) do
      {:ok, session} -> GenServer.call(server, {:register, target, session})
      :error -> {:error, :invalid_session}
    end
  end

  @spec unregister(
          GenServer.server(),
          {:chat_id, integer()} | {:address, String.t()},
          String.t() | nil
        ) ::
          :ok | {:error, term()}
  def unregister(server \\ __MODULE__, target, session \\ Session.default()) do
    case Session.normalize(session) do
      {:ok, session} -> GenServer.call(server, {:unregister, target, session})
      :error -> {:error, :invalid_session}
    end
  end

  @spec registered_external?(
          GenServer.server(),
          integer() | String.t() | nil,
          String.t() | nil,
          String.t() | nil
        ) :: boolean()
  def registered_external?(server \\ __MODULE__, chat_id, address, session \\ nil) do
    normalized =
      case session do
        nil ->
          nil

        _ ->
          case Session.normalize(session) do
            {:ok, value} -> value
            :error -> :invalid
          end
      end

    if normalized == :invalid do
      false
    else
      try do
        GenServer.call(server, {:registered_external?, chat_id, address, normalized})
      catch
        _kind, _reason -> false
      end
    end
  end

  @doc """
  Sorted names of sessions with an unexpired registration matching the chat
  id or sender address. Expired registrations are pruned first.
  """
  @spec active_sessions(GenServer.server(), integer() | String.t() | nil, String.t() | nil) ::
          [String.t()]
  def active_sessions(server \\ __MODULE__, chat_id, address) do
    try do
      GenServer.call(server, {:active_sessions, chat_id, address})
    catch
      _kind, _reason -> []
    end
  end

  @impl true
  def init(opts) do
    epoch =
      case Keyword.get(opts, :epoch) do
        value when is_binary(value) and value != "" ->
          value

        _ ->
          Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      end

    max_messages =
      case Keyword.get(opts, :max_messages, @default_max_messages) do
        n when is_integer(n) and n > 0 -> n
        _ -> @default_max_messages
      end

    registration_ttl_ms =
      case Keyword.get(opts, :registration_ttl_ms, @default_registration_ttl_ms) do
        n when is_integer(n) and n > 0 -> n
        _ -> @default_registration_ttl_ms
      end

    persist_interval_ms =
      case Keyword.get(opts, :persist_interval_ms) do
        n when is_integer(n) and n >= 0 ->
          n

        _ ->
          min(@max_persist_interval_ms, max(1_000, div(registration_ttl_ms, 4)))
      end

    storage_path = Keyword.get(opts, :storage_path)
    now = now_ms()
    {external_chat_ids, external_addresses} = load_registrations(storage_path, now)

    {:ok,
     %{
       epoch: epoch,
       chats: %{},
       next_seq: 1,
       max_messages: max_messages,
       external_chat_ids: external_chat_ids,
       external_addresses: external_addresses,
       registration_ttl_ms: registration_ttl_ms,
       persist_interval_ms: persist_interval_ms,
       storage_path: storage_path,
       last_persist_at: now
     }}
  end

  @impl true
  def handle_call(:epoch, _from, state) do
    {:reply, state.epoch, state}
  end

  def handle_call({:push, chat_id, entry, session}, _from, state) do
    entry = normalize_entry(entry)
    seq = state.next_seq

    stored = %{
      seq: seq,
      msg_id: entry.msg_id,
      text: entry.text,
      sender: entry.sender
    }

    key = {chat_id, session}
    existing = Map.get(state.chats, key, [])
    updated = keep_recent(existing ++ [stored], state.max_messages)

    state = %{
      state
      | chats: Map.put(state.chats, key, updated),
        next_seq: seq + 1
    }

    {:reply, {:ok, stored}, state}
  end

  def handle_call({:fetch, chat_id, after_seq, session}, _from, state) do
    messages =
      if session do
        state.chats
        |> Map.get({chat_id, session}, [])
        |> Enum.filter(&(&1.seq > after_seq))
      else
        []
      end

    response = %{chat_id: chat_id, session: session, epoch: state.epoch, messages: messages}
    {:reply, response, state}
  end

  def handle_call({:register, {:chat_id, chat_id}, session}, _from, state)
      when is_integer(chat_id) and chat_id > 0 do
    now = now_ms()
    key = {chat_id, session}
    pruned_ids = prune_expired(state.external_chat_ids, now)
    # Compute existence after pruning so re-registration after expiry
    # counts as new and force-persists immediately.
    existed? = Map.has_key?(pruned_ids, key)

    state = %{
      state
      | external_chat_ids: Map.put(pruned_ids, key, now + state.registration_ttl_ms),
        external_addresses: prune_expired(state.external_addresses, now)
    }

    {:reply, :ok, maybe_persist(state, now, not existed?)}
  end

  def handle_call({:register, {:address, address}, session}, _from, state)
      when is_binary(address) do
    normalized = address |> String.trim() |> String.downcase()

    if normalized == "" do
      {:reply, {:error, :invalid_address}, state}
    else
      now = now_ms()
      key = {normalized, session}
      pruned_addresses = prune_expired(state.external_addresses, now)
      # Compute existence after pruning so re-registration after expiry
      # counts as new and force-persists immediately.
      existed? = Map.has_key?(pruned_addresses, key)

      state = %{
        state
        | external_addresses: Map.put(pruned_addresses, key, now + state.registration_ttl_ms),
          external_chat_ids: prune_expired(state.external_chat_ids, now)
      }

      {:reply, :ok, maybe_persist(state, now, not existed?)}
    end
  end

  def handle_call({:register, _target, _session}, _from, state) do
    {:reply, {:error, :invalid_target}, state}
  end

  def handle_call({:unregister, {:chat_id, chat_id}, session}, _from, state)
      when is_integer(chat_id) and chat_id > 0 do
    now = now_ms()

    state = %{
      state
      | external_chat_ids:
          state.external_chat_ids |> prune_expired(now) |> Map.delete({chat_id, session}),
        external_addresses: prune_expired(state.external_addresses, now)
    }

    {:reply, :ok, maybe_persist(state, now, true)}
  end

  def handle_call({:unregister, {:address, address}, session}, _from, state)
      when is_binary(address) do
    normalized = address |> String.trim() |> String.downcase()

    if normalized == "" do
      {:reply, {:error, :invalid_address}, state}
    else
      now = now_ms()

      state = %{
        state
        | external_addresses:
            state.external_addresses |> prune_expired(now) |> Map.delete({normalized, session}),
          external_chat_ids: prune_expired(state.external_chat_ids, now)
      }

      {:reply, :ok, maybe_persist(state, now, true)}
    end
  end

  def handle_call({:unregister, _target, _session}, _from, state) do
    {:reply, {:error, :invalid_target}, state}
  end

  def handle_call({:registered_external?, chat_id, address, session}, _from, state) do
    now = now_ms()

    id_match =
      case parse_chat_id(chat_id) do
        {:ok, id} -> registration_match?(state.external_chat_ids, id, session, now)
        :error -> false
      end

    address_match =
      case address do
        value when is_binary(value) ->
          normalized = value |> String.trim() |> String.downcase()

          normalized != "" and
            registration_match?(state.external_addresses, normalized, session, now)

        _ ->
          false
      end

    {:reply, id_match or address_match, state}
  end

  def handle_call({:active_sessions, chat_id, address}, _from, state) do
    now = now_ms()

    chat_ids = prune_expired(state.external_chat_ids, now)
    addresses = prune_expired(state.external_addresses, now)

    parsed_id =
      case parse_chat_id(chat_id) do
        {:ok, id} -> id
        :error -> nil
      end

    normalized_address =
      case address do
        value when is_binary(value) ->
          value |> String.trim() |> String.downcase()

        _ ->
          ""
      end

    sessions =
      []
      |> collect_sessions(chat_ids, parsed_id)
      |> collect_sessions(addresses, normalized_address)
      |> Enum.uniq()
      |> Enum.sort()

    state = %{state | external_chat_ids: chat_ids, external_addresses: addresses}
    {:reply, sessions, state}
  end

  @impl true
  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_request}, state}

  defp normalize_entry(entry) when is_map(entry) do
    %{
      msg_id: get_field(entry, :msg_id),
      text: get_field(entry, :text) || "",
      sender: get_field(entry, :sender) || ""
    }
  end

  defp normalize_entry(entry) when is_list(entry), do: entry |> Map.new() |> normalize_entry()
  defp normalize_entry(_entry), do: %{msg_id: nil, text: "", sender: ""}

  defp get_field(map, key) do
    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, to_string(key)) -> Map.get(map, to_string(key))
      true -> nil
    end
  end

  defp parse_chat_id(value) when is_integer(value), do: {:ok, value}

  defp parse_chat_id(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {id, ""} -> {:ok, id}
      _ -> :error
    end
  end

  defp parse_chat_id(_value), do: :error

  defp keep_recent(entries, max) do
    length = length(entries)

    if length > max do
      Enum.drop(entries, length - max)
    else
      entries
    end
  end

  defp now_ms, do: System.system_time(:millisecond)

  defp unexpired?(expires_at, now) when is_integer(expires_at) and expires_at > now, do: true
  defp unexpired?(_expires_at, _now), do: false

  defp prune_expired(entries, now) do
    entries
    |> Enum.filter(fn {_key, expires_at} -> unexpired?(expires_at, now) end)
    |> Map.new()
  end

  defp maybe_persist(%{storage_path: nil} = state, _now, _force), do: state

  defp maybe_persist(state, now, force) do
    due? =
      force or
        state.persist_interval_ms == 0 or
        now - state.last_persist_at >= state.persist_interval_ms

    if due? do
      persist(state)
      %{state | last_persist_at: now}
    else
      state
    end
  end

  defp registration_match?(registrations, key, nil, now) do
    Enum.any?(registrations, fn
      {{target, _session}, expires_at} -> target == key and unexpired?(expires_at, now)
      _ -> false
    end)
  end

  defp registration_match?(registrations, key, session, now) do
    unexpired?(Map.get(registrations, {key, session}), now)
  end

  defp collect_sessions(acc, _registrations, nil), do: acc
  defp collect_sessions(acc, _registrations, ""), do: acc

  defp collect_sessions(acc, registrations, target) do
    Enum.reduce(registrations, acc, fn
      {{key, session}, _expires_at}, inner_acc when key == target ->
        [session | inner_acc]

      _entry, inner_acc ->
        inner_acc
    end)
  end

  defp persist(state) do
    data = %{
      "version" => 2,
      "chat_ids" => nest_registrations(state.external_chat_ids, &Integer.to_string/1),
      "addresses" => nest_registrations(state.external_addresses, & &1)
    }

    path = state.storage_path
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

    try do
      File.mkdir_p!(Path.dirname(path))
      {:ok, fd} = File.open(tmp, [:write, :binary, :exclusive])

      # Single chmod before writing; the fd is closed (after block) before
      # any cleanup in the rescue below, and rename preserves the mode.
      try do
        :ok = File.chmod(tmp, 0o600)
        :ok = IO.binwrite(fd, Json.encode!(data) <> "\n")
      after
        File.close(fd)
      end

      File.rename!(tmp, path)
      :ok
    rescue
      error ->
        File.rm(tmp)
        Logger.warning("could not persist external registrations: #{Exception.message(error)}")
        :error
    catch
      kind, reason ->
        File.rm(tmp)
        Logger.warning("could not persist external registrations: #{inspect({kind, reason})}")
        :error
    end
  end

  defp load_registrations(nil, _now), do: {%{}, %{}}

  defp load_registrations(path, now) do
    case File.read(path) do
      {:ok, binary} ->
        decode_registrations(binary, now)

      {:error, :enoent} ->
        {%{}, %{}}

      {:error, reason} ->
        Logger.warning("could not load external registrations: #{inspect(reason)}")
        {%{}, %{}}
    end
  end

  defp nest_registrations(registrations, key_to_string) do
    Enum.reduce(registrations, %{}, fn {{target, session}, expires_at}, acc ->
      key = key_to_string.(target)
      inner = acc |> Map.get(key, %{}) |> Map.put(session, expires_at)
      Map.put(acc, key, inner)
    end)
  end

  defp decode_registrations(binary, now) do
    case Json.decode(binary) do
      %{"version" => 2} = map ->
        {parse_registered_ids(Map.get(map, "chat_ids"), now),
         parse_registered_addresses(Map.get(map, "addresses"), now)}

      %{} = map ->
        if Map.get(map, "version") in [nil, 1] do
          {parse_registered_ids(Map.get(map, "chat_ids"), now),
           parse_registered_addresses(Map.get(map, "addresses"), now)}
        else
          {%{}, %{}}
        end

      _ ->
        {%{}, %{}}
    end
  rescue
    error ->
      Logger.warning("could not load external registrations: #{Exception.message(error)}")
      {%{}, %{}}
  end

  # Each value is either a legacy integer expiry (session `"default"`) or a
  # v2/v1-tolerant `session -> expiry` object. Invalid sessions/values and
  # expired entries are skipped.
  defp session_expiries(value, now) when is_integer(value) do
    if unexpired?(value, now), do: [{Session.default(), value}], else: []
  end

  defp session_expiries(value, now) when is_map(value) do
    Enum.flat_map(value, fn {session, expires_at} ->
      if Session.valid?(session) and unexpired?(expires_at, now) do
        [{session |> String.trim() |> String.downcase(), expires_at}]
      else
        []
      end
    end)
  end

  defp session_expiries(_value, _now), do: []

  defp parse_registered_ids(map, now) when is_map(map) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      case parse_chat_id(key) do
        {:ok, chat_id} when chat_id > 0 ->
          Enum.reduce(session_expiries(value, now), acc, fn {session, expires_at}, inner ->
            Map.put(inner, {chat_id, session}, expires_at)
          end)

        _ ->
          acc
      end
    end)
  end

  defp parse_registered_ids(_map, _now), do: %{}

  defp parse_registered_addresses(map, now) when is_map(map) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      normalized = key |> to_string() |> String.trim() |> String.downcase()

      if normalized == "" do
        acc
      else
        Enum.reduce(session_expiries(value, now), acc, fn {session, expires_at}, inner ->
          Map.put(inner, {normalized, session}, expires_at)
        end)
      end
    end)
  end

  defp parse_registered_addresses(_map, _now), do: %{}
end
