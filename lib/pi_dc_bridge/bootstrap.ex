defmodule PiDcBridge.Bootstrap do
  @moduledoc """
  Sends one first Delta Chat message to each allowlisted email address on
  startup, so a fresh bridge account can start a 1:1 chat without waiting for
  the contact to message first or scan a QR code.

  Existing DM chats that already have messages are left alone, which makes
  repeated starts idempotent. Numeric allowlist entries are skipped because
  they already refer to a chat id.
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Config, DCClient}

  @first_message "Hi, this is the pi-dc-bridge bot. Reply here to start chatting."

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary
    }
  end

  @impl true
  def init(opts) do
    send(self(), :run)
    {:ok, %{config: Keyword.fetch!(opts, :config), dc: Keyword.get(opts, :dc, DCClient)}}
  end

  @impl true
  def handle_info(:run, state) do
    run(state.config, state.dc)
    {:stop, :normal, state}
  end

  @spec run(Config.t(), GenServer.server()) :: :ok
  def run(%Config{} = config, dc \\ DCClient) do
    addresses = Config.allowlisted_addresses(config)

    if addresses != [] do
      case current_account(dc) do
        {:ok, account_id} ->
          Enum.each(addresses, &bootstrap_address(dc, account_id, &1))

        {:error, _reason} ->
          Logger.warning("deltachat bootstrap skipped: account not ready")
      end
    end

    :ok
  end

  defp current_account(dc) do
    case DCClient.account_id(dc) do
      id when is_integer(id) and id > 0 -> {:ok, id}
      _ -> {:error, :not_ready}
    end
  catch
    _kind, _reason -> {:error, :not_ready}
  end

  defp bootstrap_address(dc, account_id, address) do
    with {:ok, contact_id} <- contact_id(dc, account_id, address),
         {:ok, chat_id} <- chat_id(dc, account_id, contact_id, address) do
      case chat_has_user_messages?(dc, account_id, chat_id) do
        {:ok, false} -> send_first_message(dc, account_id, chat_id, address)
        {:ok, true} -> :ok
        {:error, step} -> fail(address, step)
      end
    end
  end

  defp chat_has_user_messages?(dc, account_id, chat_id) do
    with {:ok, ids} when is_list(ids) <-
           DCClient.get_message_ids(dc, account_id, chat_id, false, false) do
      Enum.reduce_while(ids, {:ok, false}, fn message_id, _acc ->
        case DCClient.get_message(dc, account_id, message_id) do
          {:ok, %{"isInfo" => true}} -> {:cont, {:ok, false}}
          {:ok, %{}} -> {:halt, {:ok, true}}
          _ -> {:halt, {:error, "get_message"}}
        end
      end)
    else
      _ -> {:error, "get_message_ids"}
    end
  end

  defp contact_id(dc, account_id, address) do
    case DCClient.lookup_contact_id_by_addr(dc, account_id, address) do
      {:ok, id} when is_integer(id) and id > 0 ->
        {:ok, id}

      {:ok, _missing} ->
        case DCClient.create_contact(dc, account_id, address, nil) do
          {:ok, id} when is_integer(id) and id > 0 -> {:ok, id}
          _ -> fail(address, "create_contact")
        end

      _ ->
        fail(address, "lookup_contact")
    end
  end

  defp chat_id(dc, account_id, contact_id, address) do
    case DCClient.get_chat_id_by_contact_id(dc, account_id, contact_id) do
      {:ok, id} when is_integer(id) and id > 0 ->
        {:ok, id}

      {:ok, _missing} ->
        case DCClient.create_chat_by_contact_id(dc, account_id, contact_id) do
          {:ok, id} when is_integer(id) and id > 0 -> {:ok, id}
          _ -> fail(address, "create_chat")
        end

      _ ->
        fail(address, "get_chat_id")
    end
  end

  defp send_first_message(dc, account_id, chat_id, address) do
    case DCClient.send_message(dc, account_id, chat_id, @first_message) do
      {:ok, message_id} ->
        Logger.info(
          "deltachat bootstrap first message sent address=#{address} chat_id=#{chat_id} message_id=#{message_id}"
        )

        :ok

      _ ->
        fail(address, "send_msg")
    end
  end

  defp fail(address, step) do
    Logger.warning("deltachat bootstrap failed address=#{address} step=#{step}")
    :error
  end
end
