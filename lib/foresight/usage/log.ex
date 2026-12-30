defmodule Foresight.Usage.Log do
  @moduledoc """
  The durable usage log: a supervised writer that persists every chargeable call
  `Foresight.Usage.charge/1` reports into the `usage_log` table.

  `Foresight.Supervisor` starts it when the repo is enabled. `charge/1` hands each
  entry and its scope to it with a cast, so charging never waits on the database,
  and the row is written by this process, outside any transaction the caller has
  open: an operation that rolls back still logs the tokens it spent. When the
  writer is not running (no repo, the Noop backend, a test that does not start
  it) charging is unchanged and nothing is written.

  Rows live where the bank lives, the same rule as `audit_log`: a call made for a
  Mode C (or Mode B) tenant's bank is written into that tenant's schema, under the
  same tenancy scope Foresight uses for its own writes
  (`Foresight.Tenancy.with_tenant_role/3`); a call made outside any scoped
  operation is written into the default schema.

  Rows are buffered and inserted in batches, on a short interval, when a batch
  fills, and on shutdown. A batch that fails to insert is logged with its row
  count and dropped; the writer carries on. When inserts fall behind and the
  writer already has `max_queue` rows waiting (default 10 000), a new row is
  dropped rather than queued without limit. Rows charged while the writer is not
  running (before it starts, after it stops) are not written either.

  Every dropped row is reported with the telemetry event
  `[:foresight, :usage, :log_dropped]`, measurements `%{rows: n}` and metadata
  `%{reason: :overloaded | :insert_failed}`, so a host can alert on lost rows.
  """

  use GenServer

  require Logger

  alias Foresight.Context
  alias Foresight.Schemas.UsageLog

  @default_name __MODULE__
  @default_flush_interval_ms 1_000
  @default_max_batch 500
  @default_max_queue 10_000

  # Entry fields that get a column of their own; the whole entry is kept in `entry`.
  @entry_columns ~w(kind role provider model key_source request_id status)a

  @doc """
  Hand one normalized usage entry and the scope it was charged under to the
  writer named `name`. Always returns `:ok`, whether or not the writer runs.
  """
  @spec log(map(), map() | nil, GenServer.server() | nil) :: :ok
  def log(entry, scope, name \\ nil) do
    %{name: default_name, max_queue: max_queue} = writer()

    case whereis(name || default_name) do
      nil ->
        :ok

      pid ->
        if overloaded?(pid, max_queue),
          do: overloaded(),
          else: GenServer.cast(pid, {:log, build(entry, scope || %{})})
    end

    :ok
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  @doc "Write everything buffered now. For tests and orderly shutdown."
  @spec flush(GenServer.server()) :: :ok
  def flush(name \\ nil), do: GenServer.call(name || writer().name, :flush, 30_000)

  # The name the running writer registered under: a host may start it under its
  # own name (`runtime_names[:usage_log]`), and `charge/1` has no way to pass one.
  @writer_key {__MODULE__, :writer}
  defp writer,
    do: :persistent_term.get(@writer_key, %{name: @default_name, max_queue: @default_max_queue})

  defp overloaded?(pid, max_queue) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} -> len >= max_queue
      nil -> false
    end
  end

  defp overloaded do
    Logger.warning("Foresight.Usage.Log is behind on inserts; dropped 1 usage row")
    report_dropped(1, :overloaded)
  end

  defp report_dropped(rows, reason) do
    :telemetry.execute([:foresight, :usage, :log_dropped], %{rows: rows}, %{reason: reason})
  end

  @doc false
  def child_spec(opts) do
    %{
      id: {:usage_log, Keyword.get(opts, :name, @default_name)},
      start: {__MODULE__, :start_link, [opts]},
      shutdown: 10_000
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, @default_name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    # Trap exits so the supervisor's shutdown runs terminate/2 and the last
    # batch is written.
    Process.flag(:trap_exit, true)
    name = Keyword.get(opts, :name, @default_name)
    max_queue = Keyword.get(opts, :max_queue, @default_max_queue)
    :persistent_term.put(@writer_key, %{name: name, max_queue: max_queue})

    state = %{
      name: name,
      repo: Keyword.fetch!(opts, :repo),
      flush_interval_ms: Keyword.get(opts, :flush_interval_ms, @default_flush_interval_ms),
      max_batch: Keyword.get(opts, :max_batch, @default_max_batch),
      buffer: [],
      count: 0,
      timer: nil
    }

    {:ok, schedule(state)}
  end

  @impl true
  def handle_cast({:log, row}, state) do
    state = %{state | buffer: [row | state.buffer], count: state.count + 1}

    if state.count >= state.max_batch,
      do: {:noreply, write(state)},
      else: {:noreply, state}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, write(state)}

  @impl true
  def handle_info(:flush, state), do: {:noreply, state |> write() |> schedule()}
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = write(state)

    if match?(%{name: name} when name == state.name, :persistent_term.get(@writer_key, nil)),
      do: :persistent_term.erase(@writer_key)

    :ok
  end

  defp schedule(state) do
    %{state | timer: Process.send_after(self(), :flush, state.flush_interval_ms)}
  end

  defp write(%{count: 0} = state), do: state

  defp write(state) do
    state.buffer
    |> Enum.reverse()
    |> Enum.group_by(& &1.target, & &1.row)
    |> Enum.each(fn {target, rows} -> insert(state.repo, target, rows) end)

    %{state | buffer: [], count: 0}
  end

  defp insert(repo, target, rows) do
    repo_opts = repo_opts(target)
    fun = fn -> repo.insert_all(UsageLog, rows, repo_opts) end

    case target.mode do
      nil -> fun.()
      _mode -> Foresight.Tenancy.with_tenant_role(context(target), fun, repo: repo)
    end

    :ok
  rescue
    error -> dropped(rows, target, Exception.message(error))
  catch
    kind, reason -> dropped(rows, target, Exception.format_banner(kind, reason))
  end

  defp dropped(rows, target, message) do
    Logger.error(
      "Foresight.Usage.Log dropped #{length(rows)} usage row(s) for " <>
        "schema #{inspect(target.prefix || "default")}: #{message}"
    )

    report_dropped(length(rows), :insert_failed)
  end

  defp repo_opts(%{prefix: prefix}) when is_binary(prefix) and prefix != "", do: [prefix: prefix]
  defp repo_opts(_target), do: []

  defp context(target) do
    %Context{
      tenant_id: target.tenant_id,
      mode: target.mode,
      bank: target.bank,
      prefix: target.prefix,
      role_name: target.role_name
    }
  end

  # Built in the charging process: cheap, and it captures the moment of the call.
  defp build(entry, scope) do
    target = %{
      mode: mode(scope["mode"]),
      prefix: scope["prefix"],
      role_name: scope["role_name"],
      tenant_id: scope["tenant_id"],
      bank: scope["bank"]
    }

    row =
      %{
        id: Ecto.UUID.generate(),
        occurred_at: DateTime.utc_now(),
        bank_id: text(scope["bank"]),
        tenant_id: text(scope["tenant_id"]),
        operation: text(scope["operation"]),
        origin: text(scope["origin"]),
        job: text(scope["job"]),
        mode: text(scope["mode"]),
        input_tokens: tokens(entry["input_tokens"]),
        output_tokens: tokens(entry["output_tokens"]),
        total_tokens: tokens(entry["total_tokens"]),
        entry: json_safe(entry)
      }
      |> Map.merge(Map.new(@entry_columns, &{&1, text(entry[Atom.to_string(&1)])}))

    %{target: target, row: row}
  end

  # A known mode becomes the atom the tenancy scope expects; anything else is
  # kept as given, so with_tenant_role/3 refuses it and the batch is dropped
  # and logged rather than written into the wrong schema.
  defp mode(nil), do: nil
  defp mode("mode_a"), do: :mode_a
  defp mode("mode_b"), do: :mode_b
  defp mode("mode_c"), do: :mode_c
  defp mode(mode) when is_atom(mode), do: mode
  defp mode(other), do: other

  defp text(nil), do: nil
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_atom(value), do: Atom.to_string(value)
  defp text(value), do: inspect(value)

  defp tokens(n) when is_integer(n), do: n
  defp tokens(_other), do: 0

  defp json_safe(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), json_safe(value)} end)
  end

  defp json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)

  defp json_safe(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: value

  defp json_safe(value) when is_atom(value), do: Atom.to_string(value)
  defp json_safe(value), do: inspect(value)

  defp whereis(name) when is_atom(name), do: Process.whereis(name)
  defp whereis(pid) when is_pid(pid), do: pid
  defp whereis(name), do: GenServer.whereis(name)
end
