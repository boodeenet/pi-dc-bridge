defmodule PiDcBridge.ProvisionedGroups do
  @moduledoc """
  Persisted tracker for groups provisioned via `POST /sessions`, plus a
  periodic sweeper that prunes inactive tracked groups.

  Only chat ids explicitly tracked here (by `SendControl` after a
  successful `POST /sessions` group provisioning) are eligible for pruning.
  The store lives at `data_dir/provisioned_groups.json` (mode `0600`, no
  secrets) with shape
  `{"version":1,"groups":{"<chat_id>":<last_activity_ms>},"pruned":{"<chat_id>":<pruned_at_ms>}}`.
  `pruned` tombstones let the bridge signal a previously tracked but
  pruned chat id on later `GET /inbox` polls. Tombstones are retained for
  `max(group_ttl_ms, 7 days)` and then garbage-collected; expired entries
  found on load are retained so the first sweep deletes the group and
  writes its tombstone instead of leaking it across downtime.

  Sweeps run in a separate monitored task process: the tracker stays
  responsive to `track`/`touch` calls while `delete_chat` RPCs are in
  flight, and the task re-checks each entry's last-activity snapshot with
  the tracker immediately before deleting it.
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Config, DCClient, Inbox, Json}

  @default_ttl_ms 604_800_000
  @max_sweep_interval_ms 3_600_000
  @min_sweep_interval_ms 1_000
  @max_persist_interval_ms 30_000
  @tombstone_retention_floor_ms 604_800_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  def track(server \\ __MODULE__, chat_id), do: safe_call(server, {:track, chat_id}, :ok)

  @doc """
  Like `track/2`, but reports `{:error, :unavailable}` when a non-nil
  tracker cannot be reached, so callers can roll back instead of silently
  leaking an untracked group. A nil server (no tracker configured) is `:ok`.
  """
  def track_checked(nil, _chat_id), do: :ok

  def track_checked(server, chat_id) do
    try do
      GenServer.call(server, {:track, chat_id}, 30_000)
    rescue
      _ ->
        log_unavailable(:track, chat_id)
        {:error, :unavailable}
    catch
      _kind, _reason ->
        log_unavailable(:track, chat_id)
        {:error, :unavailable}
    end
  end

  def touch(server \\ __MODULE__, chat_id), do: safe_call(server, {:touch, chat_id}, :ok)
  def remove(server \\ __MODULE__, chat_id), do: safe_call(server, {:remove, chat_id}, :ok)
  def tracked?(server \\ __MODULE__, chat_id), do: safe_call(server, {:tracked?, chat_id}, false)
  def pruned?(server \\ __MODULE__, chat_id), do: safe_call(server, {:pruned?, chat_id}, false)

  def last_activity(server \\ __MODULE__, chat_id),
    do: safe_call(server, {:last_activity, chat_id}, nil)

  def sweep_now(server \\ __MODULE__),
    do: safe_call(server, :sweep_now, %{pruned: [], failed: []})

  def flush(server \\ __MODULE__), do: safe_call(server, :flush, :ok)

  def sweep_interval_ms(ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    max(@min_sweep_interval_ms, min(@max_sweep_interval_ms, div(ttl_ms, 4)))
  end

  def sweep_interval_ms(_ttl_ms), do: 0

  @doc "Tombstones older than this are dropped on load and on sweep."
  def tombstone_retention_ms(ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0,
    do: max(ttl_ms, @tombstone_retention_floor_ms)

  def tombstone_retention_ms(_ttl_ms), do: @tombstone_retention_floor_ms

  defp log_unavailable(request, chat_id) do
    Logger.warning(
      "provisioned groups tracker unavailable request=#{format_request_label(request)} chat_id=#{inspect(chat_id)}"
    )
  end

  # Atoms/binaries render as before; any other term (e.g. the first
  # element of an unexpected request tuple) is inspected so logging a
  # failure can never raise Protocol.UndefinedError.
  defp format_request_label(label) do
    "#{label}"
  rescue
    _ -> inspect(label)
  end

  defp safe_call(server, _request, default) when is_nil(server), do: default

  defp safe_call(server, request, default) do
    try do
      GenServer.call(server, request, 30_000)
    catch
      _kind, _reason ->
        {label, chat_id} =
          if is_tuple(request) and tuple_size(request) == 2 do
            {elem(request, 0), elem(request, 1)}
          else
            {request, nil}
          end

        log_unavailable(label, chat_id)
        default
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    config = Keyword.get(opts, :config)
    dc = Keyword.get(opts, :dc, DCClient)
    inbox = Keyword.get(opts, :inbox, Inbox)
    clock = Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end)

    ttl_ms =
      cond do
        is_integer(Keyword.get(opts, :ttl_ms)) ->
          Keyword.get(opts, :ttl_ms)

        match?(%Config{}, config) ->
          config.group_ttl_ms || @default_ttl_ms

        is_map(config) ->
          Map.get(config, :group_ttl_ms) || Map.get(config, "group_ttl_ms") || @default_ttl_ms

        true ->
          @default_ttl_ms
      end

    storage_path =
      Keyword.get(opts, :storage_path) ||
        if match?(%Config{}, config),
          do: Path.join(config.data_dir, "provisioned_groups.json"),
          else: nil

    persist_interval_ms =
      case Keyword.get(opts, :persist_interval_ms) do
        n when is_integer(n) and n >= 0 -> n
        _ -> default_persist_interval_ms(ttl_ms)
      end

    now = clock_now(clock)
    {entries, pruned, dirty} = load_store(storage_path, ttl_ms, now)

    state = %{
      entries: entries,
      pruned: pruned,
      storage_path: storage_path,
      ttl_ms: ttl_ms,
      dc: dc,
      inbox: inbox,
      clock: clock,
      persist_interval_ms: persist_interval_ms,
      last_persist_at: now,
      dirty: dirty,
      prune_error_log: %{},
      sweeping: nil
    }

    if ttl_ms > 0 do
      delay = if expired_at?(entries, ttl_ms, now), do: 0, else: sweep_interval_ms(ttl_ms)
      Process.send_after(self(), :sweep, delay)
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:track, chat_id}, _from, state) when is_integer(chat_id) and chat_id > 0 do
    now = clock_now(state.clock)
    new? = not Map.has_key?(state.entries, chat_id)
    tombstone_changed? = Map.has_key?(state.pruned, chat_id)

    state = %{
      state
      | entries: Map.put(state.entries, chat_id, now),
        pruned: Map.delete(state.pruned, chat_id)
    }

    {:reply, :ok, maybe_persist(state, now, new? or tombstone_changed?)}
  end

  def handle_call({:track, _chat_id}, _from, state), do: {:reply, :ok, state}

  def handle_call({:touch, chat_id}, _from, state) when is_integer(chat_id) and chat_id > 0 do
    if Map.has_key?(state.entries, chat_id) do
      now = clock_now(state.clock)
      state = %{state | entries: Map.put(state.entries, chat_id, now)}
      {:reply, :ok, maybe_persist(state, now, false)}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:touch, _chat_id}, _from, state), do: {:reply, :ok, state}

  def handle_call({:remove, chat_id}, _from, state) when is_integer(chat_id) and chat_id > 0 do
    now = clock_now(state.clock)

    state = %{
      state
      | entries: Map.delete(state.entries, chat_id),
        pruned: Map.delete(state.pruned, chat_id),
        prune_error_log: Map.delete(state.prune_error_log, chat_id)
    }

    {:reply, :ok, maybe_persist(state, now, true)}
  end

  def handle_call({:remove, _chat_id}, _from, state), do: {:reply, :ok, state}

  def handle_call({:tracked?, chat_id}, _from, state) when is_integer(chat_id) and chat_id > 0,
    do: {:reply, Map.has_key?(state.entries, chat_id), state}

  def handle_call({:tracked?, _chat_id}, _from, state), do: {:reply, false, state}

  def handle_call({:pruned?, chat_id}, _from, state) when is_integer(chat_id) and chat_id > 0,
    do: {:reply, Map.has_key?(state.pruned, chat_id), state}

  def handle_call({:pruned?, _chat_id}, _from, state), do: {:reply, false, state}

  def handle_call({:last_activity, chat_id}, _from, state)
      when is_integer(chat_id) and chat_id > 0,
      do: {:reply, Map.get(state.entries, chat_id), state}

  def handle_call({:last_activity, _chat_id}, _from, state), do: {:reply, nil, state}

  def handle_call({:sweep_check, chat_id, snapshot_last}, _from, state) do
    now = clock_now(state.clock)

    ok? =
      state.ttl_ms > 0 and Map.get(state.entries, chat_id) == snapshot_last and
        now - snapshot_last > state.ttl_ms

    {:reply, ok?, state}
  end

  def handle_call(:flush, _from, state) do
    now = clock_now(state.clock)
    {:reply, :ok, persist_and_stamp(state, now)}
  end

  def handle_call(:sweep_now, from, state) do
    if state.ttl_ms <= 0 do
      {:reply, %{pruned: [], failed: []}, state}
    else
      case start_sweep(state, [from], false) do
        {:started, state} -> {:noreply, state}
        {:done, summary, state} -> {:reply, summary, state}
      end
    end
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :unknown_request}, state}

  @impl true
  def handle_info(:sweep, state) do
    cond do
      state.ttl_ms <= 0 ->
        {:noreply, state}

      state.sweeping ->
        Process.send_after(self(), :sweep, sweep_interval_ms(state.ttl_ms))
        {:noreply, state}

      true ->
        case start_sweep(state, [], true) do
          {:started, state} -> {:noreply, state}
          {:done, _summary, state} -> {:noreply, schedule_sweep(state)}
        end
    end
  end

  def handle_info({:sweep_finished, pid, results}, state) do
    case state.sweeping do
      %{pid: ^pid} = sweeping ->
        now = clock_now(state.clock)
        {summary, state} = apply_sweep_results(state, results, now)
        Enum.each(sweeping.froms, fn from -> GenServer.reply(from, summary) end)
        state = %{state | sweeping: nil}
        state = if sweeping.periodic, do: schedule_sweep(state), else: state
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case state.sweeping do
      %{monitor_ref: ^ref} = sweeping ->
        now = clock_now(state.clock)
        results = Enum.map(sweeping.expired, fn {chat_id, _last} -> {:error, chat_id} end)
        {summary, state} = apply_sweep_results(state, results, now)
        Enum.each(sweeping.froms, fn from -> GenServer.reply(from, summary) end)
        state = %{state | sweeping: nil}
        state = if sweeping.periodic, do: schedule_sweep(state), else: state
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.sweeping, do: Process.exit(state.sweeping.pid, :shutdown)

    try do
      _ = persist(state)
    rescue
      _ -> :ok
    catch
      _kind, _reason -> :ok
    end

    :ok
  end

  defp schedule_sweep(state) do
    if state.ttl_ms > 0, do: Process.send_after(self(), :sweep, sweep_interval_ms(state.ttl_ms))
    state
  end

  defp expired_at?(entries, ttl_ms, now),
    do: Enum.any?(entries, fn {_id, last} -> now - last > ttl_ms end)

  defp expired_snapshot(state, now) do
    state.entries |> Enum.filter(fn {_id, last} -> now - last > state.ttl_ms end) |> Enum.sort()
  end

  defp start_sweep(state, froms, periodic) do
    now = clock_now(state.clock)
    pruned = gc_pruned(state.pruned, state.ttl_ms, now)
    gc_changed? = pruned != state.pruned
    state = %{state | pruned: pruned}

    cond do
      state.sweeping ->
        {:started, %{state | sweeping: %{state.sweeping | froms: state.sweeping.froms ++ froms}}}

      true ->
        expired = expired_snapshot(state, now)

        if expired == [] do
          state = if gc_changed? or state.dirty, do: persist_and_stamp(state, now), else: state
          {:done, %{pruned: [], failed: []}, state}
        else
          tracker = self()
          dc = state.dc
          inbox = state.inbox
          ttl_ms = state.ttl_ms
          clock = state.clock

          {pid, ref} =
            spawn_monitor(fn ->
              results = run_sweep_task(tracker, dc, inbox, ttl_ms, clock, expired)
              send(tracker, {:sweep_finished, self(), results})
            end)

          sweeping = %{
            pid: pid,
            monitor_ref: ref,
            froms: froms,
            periodic: periodic,
            expired: expired
          }

          {:started, %{state | sweeping: sweeping}}
        end
    end
  end

  defp run_sweep_task(tracker, dc, inbox, _ttl_ms, _clock, expired) do
    fake_state = %{dc: dc, inbox: inbox}

    case resolve_account_id(fake_state) do
      {:ok, account_id} ->
        Enum.map(expired, fn {chat_id, last} ->
          cond do
            sweep_check(tracker, chat_id, last) != true ->
              {:skipped, chat_id}

            delete_chat_safe(fake_state, account_id, chat_id) == :ok ->
              drop_chat_safe(fake_state, chat_id)
              {:ok, chat_id}

            true ->
              {:error, chat_id}
          end
        end)

      :error ->
        Enum.map(expired, fn {chat_id, _last} -> {:error, chat_id} end)
    end
  end

  defp sweep_check(tracker, chat_id, last) do
    try do
      GenServer.call(tracker, {:sweep_check, chat_id, last}, 5_000)
    rescue
      _ -> true
    catch
      _kind, _reason -> true
    end
  end

  defp apply_sweep_results(state, results, now) do
    {pruned, failed, state} =
      Enum.reduce(results, {[], [], state}, fn
        {:ok, chat_id}, {p_acc, f_acc, acc} ->
          if Map.has_key?(acc.entries, chat_id) do
            Logger.info("pruned inactive provisioned group chat_id=#{chat_id}")

            acc = %{
              acc
              | entries: Map.delete(acc.entries, chat_id),
                pruned: Map.put(acc.pruned, chat_id, now),
                prune_error_log: Map.delete(acc.prune_error_log, chat_id)
            }

            {[chat_id | p_acc], f_acc, acc}
          else
            {p_acc, f_acc, acc}
          end

        {:error, chat_id}, {p_acc, f_acc, acc} ->
          acc =
            if Map.has_key?(acc.entries, chat_id),
              do: maybe_log_prune_failure(acc, chat_id, now),
              else: acc

          {p_acc, [chat_id | f_acc], acc}

        {:skipped, _chat_id}, {p_acc, f_acc, acc} ->
          {p_acc, f_acc, acc}
      end)

    pruned = Enum.reverse(pruned)
    failed = Enum.reverse(failed)
    pruned_gc = gc_pruned(state.pruned, state.ttl_ms, now)
    gc_changed? = pruned_gc != state.pruned
    state = %{state | pruned: pruned_gc}

    state =
      if pruned != [] or gc_changed? or state.dirty,
        do: persist_and_stamp(state, now),
        else: state

    {%{pruned: pruned, failed: failed}, state}
  end

  defp gc_pruned(pruned, ttl_ms, now) do
    retention = tombstone_retention_ms(ttl_ms)
    Map.filter(pruned, fn {_id, ts} -> now - ts <= retention end)
  end

  defp resolve_account_id(state) do
    result =
      try do
        DCClient.account_id(state.dc)
      rescue
        _ -> nil
      catch
        _kind, _reason -> nil
      end

    case result do
      id when is_integer(id) -> {:ok, id}
      _ -> :error
    end
  end

  defp maybe_log_prune_failure(state, chat_id, now) do
    last_logged = Map.get(state.prune_error_log, chat_id)
    interval = max(sweep_interval_ms(state.ttl_ms), @min_sweep_interval_ms)

    if is_nil(last_logged) or now - last_logged >= interval do
      Logger.warning("failed to prune inactive group chat_id=#{chat_id}; will retry")
      %{state | prune_error_log: Map.put(state.prune_error_log, chat_id, now)}
    else
      state
    end
  end

  defp delete_chat_safe(state, account_id, chat_id) do
    try do
      case DCClient.delete_chat(state.dc, account_id, chat_id) do
        {:ok, _} -> :ok
        _ -> :error
      end
    rescue
      _ -> :error
    catch
      _kind, _reason -> :error
    end
  end

  defp drop_chat_safe(state, chat_id) do
    try do
      Inbox.drop_chat(state.inbox, chat_id)
    rescue
      _ -> :ok
    catch
      _kind, _reason -> :ok
    end
  end

  defp default_persist_interval_ms(ttl_ms) when ttl_ms > 0,
    do: min(@max_persist_interval_ms, max(1_000, div(ttl_ms, 4)))

  defp default_persist_interval_ms(_ttl_ms), do: 30_000

  defp maybe_persist(%{storage_path: nil} = state, _now, _force), do: state

  defp maybe_persist(state, now, force) do
    due? =
      force or state.dirty or state.persist_interval_ms == 0 or
        now - state.last_persist_at >= state.persist_interval_ms

    if due?, do: persist_and_stamp(state, now), else: state
  end

  defp persist_and_stamp(state, now) do
    case persist(state) do
      :ok -> %{state | last_persist_at: now, dirty: false}
      _ -> %{state | dirty: true}
    end
  end

  defp persist(%{storage_path: nil}), do: :ok

  defp persist(state) do
    path = state.storage_path

    data = %{
      "version" => 1,
      "groups" => stringify_keys(state.entries),
      "pruned" => stringify_keys(state.pruned)
    }

    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

    # Only remove the temp file after this process created it, so a failed
    # exclusive open never deletes another writer's temp file.
    case create_tmp(tmp) do
      {:ok, fd} ->
        case write_and_rename(tmp, path, fd, data) do
          :ok ->
            :ok

          {:error, reason} ->
            File.rm(tmp)
            log_persist_failure(path, reason)
            :error
        end

      {:error, reason} ->
        log_persist_failure(path, reason)
        :error
    end
  end

  defp log_persist_failure(path, reason) when is_binary(reason) do
    Logger.warning("could not persist provisioned groups to #{path}: #{reason}")
  end

  defp log_persist_failure(path, reason) do
    Logger.warning("could not persist provisioned groups to #{path}: #{inspect(reason)}")
  end

  defp create_tmp(tmp) do
    case File.mkdir_p(Path.dirname(tmp)) do
      :ok ->
        File.open(tmp, [:write, :binary, :exclusive])

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_and_rename(tmp, path, fd, data) do
    result =
      try do
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- IO.binwrite(fd, Json.encode!(data) <> "\n") do
          :ok
        end
      rescue
        error -> {:error, Exception.message(error)}
      catch
        kind, reason -> {:error, {kind, reason}}
      after
        File.close(fd)
      end

    case result do
      :ok -> File.rename(tmp, path)
      {:error, _reason} = error -> error
    end
  end

  defp stringify_keys(map), do: Map.new(map, fn {chat_id, ts} -> {to_string(chat_id), ts} end)

  defp load_store(nil, _ttl_ms, _now), do: {%{}, %{}, false}

  defp load_store(path, ttl_ms, now) do
    case File.read(path) do
      {:ok, binary} ->
        decode_store(binary, path, ttl_ms, now)

      {:error, :enoent} ->
        {%{}, %{}, false}

      {:error, reason} ->
        Logger.warning("could not load provisioned groups from #{path}: #{inspect(reason)}")
        {%{}, %{}, false}
    end
  end

  defp decode_store(binary, path, ttl_ms, now) do
    decoded =
      try do
        Json.decode(binary)
      rescue
        _ -> :malformed
      catch
        _kind, _reason -> :malformed
      end

    case decoded do
      %{"version" => 1} = map ->
        raw_entries = parse_timestamps(Map.get(map, "groups"), now)
        raw_pruned = parse_timestamps(Map.get(map, "pruned"), now)
        # Retain expired entries: the first sweep deletes + tombstones
        # them (see init/1). Tombstones past retention are dropped.
        pruned = gc_pruned(raw_pruned, ttl_ms, now)
        dirty = pruned != raw_pruned
        {raw_entries, pruned, dirty}

      _ ->
        Logger.warning("ignoring malformed or unsupported provisioned groups store: #{path}")
        {%{}, %{}, false}
    end
  end

  defp parse_timestamps(map, now) when is_map(map) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      case parse_positive_int(key) do
        {:ok, chat_id} when is_integer(value) and value >= 0 ->
          Map.put(acc, chat_id, min(value, now))

        _ ->
          acc
      end
    end)
  end

  defp parse_timestamps(_value, _now), do: %{}

  defp parse_positive_int(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp parse_positive_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_positive_int(_value), do: :error

  defp clock_now(clock) when is_function(clock, 0) do
    try do
      clock.()
    rescue
      _ -> System.system_time(:millisecond)
    catch
      _kind, _reason -> System.system_time(:millisecond)
    end
  end

  defp clock_now(_clock), do: System.system_time(:millisecond)
end
