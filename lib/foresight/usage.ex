defmodule Foresight.Usage do
  @moduledoc """
  Ledger of the chargeable calls made while serving one operation, and the
  telemetry event that reports every such call.

  Retain, recall and consolidation open a ledger in the calling process, the LLM
  adapter and the remote embedder record every call they make into it, and the
  operation closes it and reports the entries on its result under `"usage"`.
  Each entry names the kind of call, the provider and model, the token counts the
  provider reported, the request id when one was returned, and whether the call
  succeeded, so a consumer can attribute cost deterministically and audit it
  against the provider's own records.

  `"usage"` is `nil` when no chargeable call happened: local embedders and the Noop
  LLM record nothing, so the default configuration is unchanged.

  ## Ledgers nest

  A ledger opened while another is open in the same process stacks on top of it.
  Closing it returns its own entries and adds them to the ledger below, so an
  operation run inside another (a mental-model refresh inside consolidation, a
  recall inside reflect) is reported on its own result and still counted by the
  enclosing one.

  ## Every call, whoever asked for it

  A ledger only reaches a caller that waits for a result. Work no request waits
  for, such as consolidation run by a background job, has nobody to return it to.
  So every chargeable call also emits one telemetry event, whether or not a ledger
  is open:

      [:foresight, :usage, :call]

  - measurements: `%{input_tokens: n, output_tokens: n, total_tokens: n}`
  - metadata: `%{entry: entry, operation: op, bank: bank, tenant_id: id,
    mode: mode, origin: "request" | "background", job: job | nil}`

  `operation` is the innermost operation that made the call (a refresh's reflect
  reports `"reflect"`); `job` names the background job that started the work
  (`"consolidate"`, `"retain"`, `"refresh_mental_model"`), `nil` for a request.

  The event stream is the complete record of chargeable calls. `origin` says
  whether the call was made for a request whose reply already carries it under
  `"usage"` (`"request"`), or for work no reply reports, such as a background
  consolidation or an async retain run by its job (`"background"`). A host that
  meters from the event must not also add the `"usage"` of replies, or it counts
  `"request"` calls twice. The scope fields are `nil` when a call runs outside
  any scoped operation.

  ## The usage log

  Foresight also keeps every charged call itself, whatever host runs it: when
  the repo is enabled, `charge/1` hands each entry and its scope to
  `Foresight.Usage.Log`, which writes one `usage_log` row per call, outside the
  caller's transaction. Rows live where the bank lives, the same rule as
  `audit_log`: in a Mode C tenant's schema for that tenant's banks, in the
  default schema otherwise (including calls made outside any scoped operation).
  `Foresight.list_usage_log/3` reads them back with totals.

  The log is a record, not a second meter: it holds the same calls the event
  reports, `"request"` and `"background"` alike. A host that meters from the
  event keeps the rule above, and must not also add the log's rows, or every
  call is counted twice.
  """

  @key :foresight_usage_ledger
  @scope_key :foresight_usage_scope
  @event [:foresight, :usage, :call]

  @type entry :: %{required(String.t()) => term()}

  @doc "The telemetry event emitted for every chargeable call."
  @spec event() :: [atom()]
  def event, do: @event

  @doc "Open a fresh ledger in the current process, on top of any open one."
  @spec start() :: :ok
  def start do
    Process.put(@key, [[] | stack()])
    :ok
  end

  @doc """
  Record one call into the open ledger. A no-op when no ledger is open. Missing
  token counts default to zero; `"status"` defaults to `"ok"`.

  This does **not** emit the telemetry event: it is also used to carry entries
  from a task's ledger back into its parent's (`in_task/1`). Adapters that make a
  chargeable call use `charge/1`.
  """
  @spec record(map()) :: :ok
  def record(entry) when is_map(entry) do
    case stack() do
      [] -> :ok
      [top | rest] -> Process.put(@key, [[normalize(entry) | top] | rest])
    end

    :ok
  end

  @doc """
  Account for one chargeable call made in this process: emit the telemetry event
  with the current scope, hand the entry to the durable usage log
  (`Foresight.Usage.Log`) when its writer runs, and record the entry into the open
  ledger, if any.
  """
  @spec charge(map()) :: :ok
  def charge(entry) when is_map(entry) do
    entry = normalize(entry)
    scope = Process.get(@scope_key) || %{}
    emit(entry, scope)
    Foresight.Usage.Log.log(entry, scope)
    record(entry)
  end

  @doc """
  Close the top ledger and return its entries in call order. The entries are also
  added to the ledger below it, if one is open.
  """
  @spec drain() :: [entry()]
  def drain do
    case stack() do
      [] ->
        Process.delete(@key)
        []

      [top] ->
        Process.delete(@key)
        Enum.reverse(top)

      [top, below | rest] ->
        Process.put(@key, [top ++ below | rest])
        Enum.reverse(top)
    end
  end

  @doc "The entries of the top ledger so far, in call order, without closing it."
  @spec current() :: [entry()]
  def current do
    case stack() do
      [] -> []
      [top | _] -> Enum.reverse(top)
    end
  end

  @doc """
  Run `fun` with `attrs` merged into the usage scope that `charge/1` reports.
  Keys already set by an enclosing scope are overridden by `attrs`; `"origin"`
  defaults to `"request"` and is inherited when `attrs` does not set it, so a
  background job that sets `"origin" => "background"` keeps it for every
  operation it runs. The previous scope is restored afterwards.
  """
  @spec with_scope(map(), (-> result)) :: result when result: term()
  def with_scope(attrs, fun) when is_map(attrs) and is_function(fun, 0) do
    previous = Process.get(@scope_key)

    Process.put(
      @scope_key,
      %{"origin" => "request"} |> Map.merge(previous || %{}) |> Map.merge(attrs)
    )

    try do
      fun.()
    after
      if previous,
        do: Process.put(@scope_key, previous),
        else: Process.delete(@scope_key)
    end
  end

  @doc """
  Run one operation on `ctx` named `operation`: its chargeable calls carry that
  scope, and any ledger it leaves open (an error path that returned before
  draining) is closed afterwards, its entries added to the ledger below, so
  nothing is lost and the stack never grows across operations.
  """
  @spec operation(map(), String.t(), (-> result)) :: result when result: term()
  def operation(ctx, operation, fun) when is_function(fun, 0) do
    depth = length(stack())

    with_scope(ctx_scope(ctx, operation), fn ->
      try do
        fun.()
      after
        close_to(depth)
      end
    end)
  end

  defp close_to(depth) do
    if length(stack()) > depth do
      _ = drain()
      close_to(depth)
    else
      :ok
    end
  end

  @doc """
  Scope attributes for an operation on `ctx`.

  Besides the fields the telemetry event reports, the scope carries the ctx's
  `"prefix"` and `"role_name"`, so the usage log can write the call's row into the
  bank's own schema under the bank's tenancy scope. They are not added to the
  event's metadata.
  """
  @spec ctx_scope(map(), String.t()) :: map()
  def ctx_scope(ctx, operation) do
    %{
      "operation" => operation,
      "bank" => Map.get(ctx, :bank),
      "tenant_id" => Map.get(ctx, :tenant_id),
      "mode" => stringify(Map.get(ctx, :mode)),
      "prefix" => Map.get(ctx, :prefix),
      "role_name" => Map.get(ctx, :role_name)
    }
  end

  @doc """
  Wrap a function that will run in another process (a `Task`), so the calls it
  makes keep the caller's scope and reach the caller's ledger. The wrapped
  function returns `{result, entries}`; pass the entries to `merge/1` in the
  caller. Accepts functions of arity 0 and 1.
  """
  @spec in_task(function()) :: function()
  def in_task(fun) when is_function(fun, 0) do
    scope = Process.get(@scope_key)
    fn -> run_in_task(scope, fun) end
  end

  def in_task(fun) when is_function(fun, 1) do
    scope = Process.get(@scope_key)
    fn arg -> run_in_task(scope, fn -> fun.(arg) end) end
  end

  @doc "Add entries returned by an `in_task/1` function to the open ledger."
  @spec merge([entry()]) :: :ok
  def merge(entries) when is_list(entries) do
    Enum.each(entries, &record/1)
  end

  defp run_in_task(scope, fun) do
    if scope, do: Process.put(@scope_key, scope)
    start()
    result = fun.()
    {result, drain()}
  end

  defp emit(entry, scope) do
    :telemetry.execute(
      @event,
      %{
        input_tokens: entry["input_tokens"],
        output_tokens: entry["output_tokens"],
        total_tokens: entry["total_tokens"]
      },
      %{
        entry: entry,
        operation: scope["operation"],
        bank: scope["bank"],
        tenant_id: scope["tenant_id"],
        mode: scope["mode"],
        origin: scope["origin"],
        job: scope["job"]
      }
    )
  end

  defp stack do
    Process.get(@key) || []
  end

  @doc """
  Summarise entries for a result: token totals over successful calls plus the
  calls themselves. `nil` for an empty ledger.
  """
  @spec report([entry()]) :: map() | nil
  def report([]), do: nil

  def report(entries) when is_list(entries) do
    ok = Enum.filter(entries, &(&1["status"] == "ok"))

    %{
      "input_tokens" => sum(ok, "input_tokens"),
      "output_tokens" => sum(ok, "output_tokens"),
      "total_tokens" => sum(ok, "total_tokens"),
      "calls" => entries,
      "failed_calls" => length(entries) - length(ok)
    }
  end

  @doc "Build an LLM entry from an `LlmCore.LLM.Response`-shaped struct or map."
  @spec llm_entry(map(), atom() | String.t() | nil) :: entry()
  def llm_entry(response, role) do
    usage = Map.get(response, :usage) || %{}

    %{
      "kind" => "llm",
      "role" => stringify(role),
      "provider" => stringify(Map.get(response, :provider)),
      "model" => Map.get(response, :model),
      "input_tokens" => token(usage, [:prompt_tokens, :input_tokens]),
      "output_tokens" => token(usage, [:completion_tokens, :output_tokens]),
      "total_tokens" => token(usage, [:total_tokens]),
      "request_id" => request_id(Map.get(response, :metadata), Map.get(response, :raw)),
      "status" => "ok"
    }
  end

  @doc "Build an LLM entry for a call that failed before any usage was reported."
  @spec llm_error_entry(term(), atom() | String.t() | nil) :: entry()
  def llm_error_entry(provider, role) do
    %{
      "kind" => "llm",
      "role" => stringify(role),
      "provider" => stringify(provider),
      "model" => nil,
      "input_tokens" => 0,
      "output_tokens" => 0,
      "total_tokens" => 0,
      "request_id" => nil,
      "status" => "error"
    }
  end

  defp normalize(entry) do
    entry
    |> Map.put_new("status", "ok")
    |> Map.update("input_tokens", 0, &(&1 || 0))
    |> Map.update("output_tokens", 0, &(&1 || 0))
    |> Map.update("total_tokens", 0, &(&1 || 0))
  end

  defp sum(entries, key), do: Enum.reduce(entries, 0, &((&1[key] || 0) + &2))

  defp token(usage, keys) do
    Enum.find_value(keys, 0, fn key ->
      case Map.get(usage, key) || Map.get(usage, to_string(key)) do
        n when is_integer(n) -> n
        _ -> nil
      end
    end)
  end

  defp request_id(metadata, raw) do
    [metadata, raw]
    |> Enum.filter(&is_map/1)
    |> Enum.find_value(fn map ->
      Map.get(map, :request_id) || Map.get(map, "request_id") || Map.get(map, "id")
    end)
    |> case do
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  defp stringify(nil), do: nil
  defp stringify(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify(value) when is_binary(value), do: value
  defp stringify(value), do: inspect(value)
end
