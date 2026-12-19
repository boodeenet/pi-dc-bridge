defmodule PiDcBridge.Inbox do
  @moduledoc """
  Bounded in-memory inbox for external chat ids.

  Messages for chats listed in `external_chat_ids`, `external_chat_addresses`,
  or registered at runtime (for example by the pi extension) are stored here
  instead of starting a per-chat pi process. Each entry gets a monotonically
  increasing sequence number. The inbox keeps only the most recent
  `max_messages` entries per chat; the oldest entries are dropped first.
  `epoch` changes whenever the inbox starts, so clients can detect a bridge
  restart and reset their cursor. Runtime registrations are in-memory and clear
  on restart as well.
  """

  use GenServer

  @default_max_messages 100

  def default_max_messages, do: @default_max_messages

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  @spec push(GenServer.server(), integer(), map() | keyword()) :: {:ok, map()} | {:error, term()}
  def push(server \\ __MODULE__, chat_id, entry) do
    GenServer.call(server, {:push, chat_id, entry})
  end

  @spec fetch(GenServer.server(), integer(), integer()) :: map()
  def fetch(server \\ __MODULE__, chat_id, after_seq) do
    GenServer.call(server, {:fetch, chat_id, after_seq})
  end

  @spec epoch(GenServer.server()) :: String.t()
  def epoch(server \\ __MODULE__), do: GenServer.call(server, :epoch)

  @spec register(GenServer.server(), {:chat_id, integer()} | {:address, String.t()}) ::
          :ok | {:error, term()}
  def register(server \\ __MODULE__, target) do
    GenServer.call(server, {:register, target})
  end

  @spec registered_external?(GenServer.server(), integer() | String.t() | nil, String.t() | nil) ::
          boolean()
  def registered_external?(server \\ __MODULE__, chat_id, address) do
    try do
      GenServer.call(server, {:registered_external?, chat_id, address})
    catch
      _kind, _reason -> false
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

    {:ok,
     %{
       epoch: epoch,
       chats: %{},
       next_seq: 1,
       max_messages: max_messages,
       external_chat_ids: MapSet.new(),
       external_addresses: MapSet.new()
     }}
  end

  @impl true
  def handle_call(:epoch, _from, state) do
    {:reply, state.epoch, state}
  end

  def handle_call({:push, chat_id, entry}, _from, state) do
    entry = normalize_entry(entry)
    seq = state.next_seq

    stored = %{
      seq: seq,
      msg_id: entry.msg_id,
      text: entry.text,
      sender: entry.sender
    }

    existing = Map.get(state.chats, chat_id, [])
    updated = keep_recent(existing ++ [stored], state.max_messages)

    state = %{
      state
      | chats: Map.put(state.chats, chat_id, updated),
        next_seq: seq + 1
    }

    {:reply, {:ok, stored}, state}
  end

  def handle_call({:fetch, chat_id, after_seq}, _from, state) do
    messages =
      state.chats
      |> Map.get(chat_id, [])
      |> Enum.filter(&(&1.seq > after_seq))

    response = %{chat_id: chat_id, epoch: state.epoch, messages: messages}
    {:reply, response, state}
  end

  def handle_call({:register, {:chat_id, chat_id}}, _from, state)
      when is_integer(chat_id) and chat_id > 0 do
    {:reply, :ok, %{state | external_chat_ids: MapSet.put(state.external_chat_ids, chat_id)}}
  end

  def handle_call({:register, {:address, address}}, _from, state) when is_binary(address) do
    normalized = address |> String.trim() |> String.downcase()

    if normalized == "" do
      {:reply, {:error, :invalid_address}, state}
    else
      {:reply, :ok,
       %{state | external_addresses: MapSet.put(state.external_addresses, normalized)}}
    end
  end

  def handle_call({:register, _target}, _from, state) do
    {:reply, {:error, :invalid_target}, state}
  end

  def handle_call({:registered_external?, chat_id, address}, _from, state) do
    id_match =
      case parse_chat_id(chat_id) do
        {:ok, id} -> MapSet.member?(state.external_chat_ids, id)
        :error -> false
      end

    address_match =
      case address do
        value when is_binary(value) ->
          normalized = value |> String.trim() |> String.downcase()
          normalized != "" and MapSet.member?(state.external_addresses, normalized)

        _ ->
          false
      end

    {:reply, id_match or address_match, state}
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
end
