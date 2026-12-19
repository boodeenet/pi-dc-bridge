defmodule PiDcBridge.Inbox do
  @moduledoc """
  Bounded in-memory inbox for external chat ids.

  Messages for chats listed in `external_chat_ids` are stored here instead of
  starting a per-chat pi process. Each entry gets a monotonically increasing
  sequence number. The inbox keeps only the most recent `max_messages` entries
  per chat; the oldest entries are dropped first. `epoch` changes whenever the
  inbox starts, so clients can detect a bridge restart and reset their cursor.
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

    {:ok, %{epoch: epoch, chats: %{}, next_seq: 1, max_messages: max_messages}}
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

  defp keep_recent(entries, max) do
    length = length(entries)

    if length > max do
      Enum.drop(entries, length - max)
    else
      entries
    end
  end
end
