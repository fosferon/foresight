defmodule Foresight.Usage.LogTest do
  @moduledoc """
  The durable usage log against real Postgres: every charged call becomes a
  `usage_log` row, written by the writer outside the caller's transaction, into
  the schema the bank lives in; a batch that cannot be written is logged and
  dropped; the listing reports totals over the filtered set.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias Ecto.Adapters.SQL
  alias Foresight.Context
  alias Foresight.Tenancy.SchemaProvisioner
  alias Foresight.TestSupport.PostgresHarness
  alias Foresight.Usage

  @moduletag :tier2
  @moduletag timeout: 120_000

  defmodule UsageRepo do
    use Ecto.Repo,
      otp_app: :foresight,
      adapter: Ecto.Adapters.Postgres
  end

  setup_all do
    harness = PostgresHarness.start!()
    repo_config = Application.get_env(:foresight, Foresight.Repo, [])

    {:ok, repo_pid} =
      start_supervised(
        {UsageRepo,
         Keyword.merge(repo_config,
           url: harness.url,
           pool_size: 4,
           after_connect: {Postgrex, :query!, ["RESET ROLE", []]}
         )}
      )

    migrations_path = Path.expand("../../../priv/repo/migrations", __DIR__)

    {:ok, _migrated, _apps} =
      Ecto.Migrator.with_repo(UsageRepo, fn repo ->
        Ecto.Migrator.run(repo, migrations_path, :up, all: true)
      end)

    on_exit(fn ->
      if Process.alive?(repo_pid), do: Supervisor.stop(repo_pid)
      PostgresHarness.stop!(harness)
    end)

    :ok
  end

  setup do
    originals =
      Map.new([:backend, :engine, :tenancy], &{&1, Application.get_env(:foresight, &1)})

    Application.put_env(:foresight, :backend, Foresight.Backend.Store)

    Application.put_env(:foresight, :engine,
      storage: Foresight.Storage.Ecto,
      repo: UsageRepo,
      embedder: Foresight.TestSupport.FakeEmbedder,
      reranker: Foresight.TestSupport.FakeReranker,
      llm: Foresight.TestSupport.FakeLLM,
      queue: Foresight.TestSupport.FakeAsyncQueue,
      oban_name: Foresight.Oban,
      reranker_serving_name: Foresight.ML.RerankerServing
    )

    Application.put_env(:foresight, :tenancy, rls_enabled: true)

    SQL.query!(UsageRepo, "TRUNCATE public.usage_log", [])

    on_exit(fn ->
      Enum.each(originals, fn
        {key, nil} -> Application.delete_env(:foresight, key)
        {key, value} -> Application.put_env(:foresight, key, value)
      end)
    end)

    # A long interval: tests flush explicitly, except the one about the interval.
    start_supervised!({Usage.Log, repo: UsageRepo, flush_interval_ms: 60_000})
    :ok
  end

  defp entry(n, attrs \\ %{}) do
    Map.merge(
      %{
        "kind" => "llm",
        "role" => "extract",
        "provider" => "stub",
        "model" => "stub-model",
        "input_tokens" => 10 * n,
        "output_tokens" => n,
        "total_tokens" => 11 * n,
        "key_source" => "bank",
        "request_id" => "req-#{n}"
      },
      attrs
    )
  end

  defp attach_dropped do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:foresight, :usage, :log_dropped],
      fn _event, measurements, metadata, _ ->
        send(test, {:log_dropped, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp rows(schema \\ "public") do
    %{columns: columns, rows: rows} =
      SQL.query!(UsageRepo, "SELECT * FROM #{schema}.usage_log ORDER BY occurred_at, id", [])

    Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))
  end

  test "a writer started under a host's own name still receives every charge" do
    stop_supervised!({:usage_log, Usage.Log})
    name = Module.concat(__MODULE__, HostWriter)
    start_supervised!({Usage.Log, name: name, repo: UsageRepo, flush_interval_ms: 60_000})

    Usage.operation(%Context{tenant_id: "t", mode: :mode_a, bank: "bank-named"}, "retain", fn ->
      Usage.charge(entry(1))
    end)

    :ok = Usage.Log.flush(name)
    assert [%{"bank_id" => "bank-named"}] = rows()
  end

  test "a call charged inside a scoped operation is written with its scope and entry" do
    ctx = %Context{tenant_id: "tenant-a", mode: :mode_a, bank: "bank-a"}

    Usage.with_scope(%{"origin" => "background", "job" => "consolidate"}, fn ->
      Usage.operation(ctx, "consolidate", fn -> Usage.charge(entry(1)) end)
    end)

    :ok = Usage.Log.flush()

    assert [row] = rows()
    assert row["bank_id"] == "bank-a"
    assert row["tenant_id"] == "tenant-a"
    assert row["mode"] == "mode_a"
    assert row["operation"] == "consolidate"
    assert row["origin"] == "background"
    assert row["job"] == "consolidate"
    assert row["kind"] == "llm"
    assert row["role"] == "extract"
    assert row["provider"] == "stub"
    assert row["model"] == "stub-model"
    assert {row["input_tokens"], row["output_tokens"], row["total_tokens"]} == {10, 1, 11}
    assert row["key_source"] == "bank"
    assert row["request_id"] == "req-1"
    assert row["status"] == "ok"
    assert row["entry"]["request_id"] == "req-1"
    assert %DateTime{} = row["occurred_at"]
  end

  test "a call outside any scoped operation is still logged, in the default schema" do
    Usage.charge(entry(2, %{"kind" => "embedding", "status" => "error"}))
    :ok = Usage.Log.flush()

    assert [row] = rows()
    assert row["bank_id"] == nil
    assert row["operation"] == nil
    assert row["kind"] == "embedding"
    assert row["status"] == "error"
  end

  test "a call made inside a transaction that rolls back still leaves its row" do
    ctx = %Context{tenant_id: "tenant-a", mode: :mode_a, bank: "bank-rollback"}

    assert {:error, :rolled_back} =
             UsageRepo.transaction(fn ->
               Usage.operation(ctx, "retain", fn -> Usage.charge(entry(3)) end)
               UsageRepo.rollback(:rolled_back)
             end)

    :ok = Usage.Log.flush()

    assert [%{"bank_id" => "bank-rollback", "input_tokens" => 30}] = rows()
  end

  test "rows are flushed on the interval and on shutdown" do
    stop_supervised!({:usage_log, Usage.Log})
    start_supervised!({Usage.Log, repo: UsageRepo, flush_interval_ms: 20})

    Usage.charge(entry(4))
    assert eventually(fn -> length(rows()) == 1 end)

    stop_supervised!({:usage_log, Usage.Log})
    start_supervised!({Usage.Log, repo: UsageRepo, flush_interval_ms: 60_000})

    Usage.charge(entry(5))
    stop_supervised!({:usage_log, Usage.Log})

    assert length(rows()) == 2
  end

  test "a Mode C tenant's bank logs into the tenant's schema, not the default one" do
    prefix = "usage_tenant_schema"
    role = "usage_tenant_role"
    provision_mode_c!(prefix, role)

    ctx = %Context{
      tenant_id: "usage-tenant",
      mode: :mode_c,
      bank: "tenant-bank",
      prefix: prefix,
      role_name: role
    }

    assert {:ok, _bank} = Foresight.put_bank(ctx, "tenant-bank", %{})

    Usage.operation(ctx, "recall", fn -> Usage.charge(entry(6)) end)
    :ok = Usage.Log.flush()

    assert rows() == []
    assert [%{"bank_id" => "tenant-bank", "mode" => "mode_c"}] = rows(prefix)

    # Read back through the tenant's own scope.
    assert {:ok, %{"items" => [item], "totals" => %{"calls" => 1, "input_tokens" => 60}}} =
             Foresight.list_usage_log(ctx, %{})

    assert item["request_id"] == "req-6"
  end

  test "a writer that falls behind drops new rows beyond max_queue and reports them" do
    stop_supervised!({:usage_log, Usage.Log})
    attach_dropped()

    pid =
      start_supervised!({Usage.Log, repo: UsageRepo, flush_interval_ms: 60_000, max_queue: 1})

    # A suspended writer stands in for one whose inserts are slow: casts queue up.
    :ok = :sys.suspend(pid)

    log =
      capture_log(fn ->
        Usage.charge(entry(1))
        Usage.charge(entry(2))
      end)

    :ok = :sys.resume(pid)
    :ok = Usage.Log.flush()

    assert log =~ "dropped 1 usage row"
    assert_received {:log_dropped, %{rows: 1}, %{reason: :overloaded}}
    assert [%{"request_id" => "req-1"}] = rows()
  end

  test "a batch that cannot be written is logged with its row count and dropped" do
    attach_dropped()

    missing = %Context{
      tenant_id: "ghost",
      mode: :mode_b,
      bank: "ghost-bank",
      prefix: "no_such_schema"
    }

    log =
      capture_log(fn ->
        Usage.operation(missing, "retain", fn ->
          Usage.charge(entry(7))
          Usage.charge(entry(8))
        end)

        :ok = Usage.Log.flush()
      end)

    assert log =~ "dropped 2 usage row(s)"
    assert log =~ "no_such_schema"
    assert_received {:log_dropped, %{rows: 2}, %{reason: :insert_failed}}

    # The writer survives and keeps writing.
    Usage.charge(entry(9))
    :ok = Usage.Log.flush()
    assert [%{"request_id" => "req-9"}] = rows()
  end

  test "GET usage-log lists the bank's rows with totals over the filtered set" do
    ctx = %Context{tenant_id: "default", mode: :mode_a, bank: "metered"}
    assert {:ok, _bank} = Foresight.put_bank(ctx, "metered", %{})

    Usage.operation(ctx, "retain", fn ->
      Usage.charge(entry(1))
      Usage.charge(entry(2))
      Usage.charge(entry(3, %{"status" => "error"}))
    end)

    Usage.with_scope(%{"origin" => "background", "job" => "consolidate"}, fn ->
      Usage.operation(ctx, "consolidate", fn -> Usage.charge(entry(4)) end)
    end)

    # Another bank's call never shows up.
    Usage.operation(%{ctx | bank: "other"}, "retain", fn -> Usage.charge(entry(5)) end)

    :ok = Usage.Log.flush()

    body = get_usage_log("metered", "operation=retain&limit=1")

    assert body["bank_id"] == "metered"
    assert body["total"] == 3
    assert body["limit"] == 1
    assert [item] = body["items"]
    assert item["operation"] == "retain"

    assert body["totals"] == %{
             "input_tokens" => 30,
             "output_tokens" => 3,
             "total_tokens" => 33,
             "calls" => 3,
             "failed_calls" => 1
           }

    background = get_usage_log("metered", "origin=background")
    assert background["total"] == 1
    assert [%{"request_id" => "req-4", "job" => "consolidate"}] = background["items"]

    by_job = get_usage_log("metered", "job=consolidate")
    assert by_job["total"] == 1
    assert by_job["totals"]["input_tokens"] == 40

    all = get_usage_log("metered", "")
    assert all["totals"]["calls"] == 4
    assert all["totals"]["input_tokens"] == 70

    future = get_usage_log("metered", "start_date=2999-01-01T00:00:00Z")
    assert future["total"] == 0
    assert future["totals"]["input_tokens"] == 0

    past = get_usage_log("metered", "end_date=2000-01-01T00:00:00Z")
    assert past["total"] == 0
  end

  defp get_usage_log(bank, query) do
    conn =
      conn(:get, "/v1/default/banks/#{bank}/usage-log?#{query}")
      |> Foresight.HTTP.Router.call(
        Foresight.HTTP.Router.init(
          config: %{
            auth: %{api_key: nil},
            http: %{enabled: true},
            health: %{checker: Foresight.Health},
            ml: %{enabled: false},
            oban: %{enabled: false},
            repo: %{enabled: false}
          }
        )
      )

    assert conn.status == 200, conn.resp_body
    assert get_resp_header(conn, "content-type") |> hd() =~ "application/json"
    Jason.decode!(conn.resp_body)
  end

  defp provision_mode_c!(prefix, role) do
    _ = SchemaProvisioner.drop(prefix, repo: UsageRepo, rls_enabled: true)
    SQL.query!(UsageRepo, ~s|DROP ROLE IF EXISTS "#{role}"|, [])
    assert {:ok, _} = SchemaProvisioner.provision(prefix, repo: UsageRepo, rls_enabled: true)

    SQL.query!(UsageRepo, ~s|CREATE ROLE "#{role}" NOINHERIT|, [])
    SQL.query!(UsageRepo, ~s|GRANT USAGE ON SCHEMA "#{prefix}" TO "#{role}"|, [])

    SQL.query!(
      UsageRepo,
      ~s|GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA "#{prefix}" TO "#{role}"|,
      []
    )

    SQL.query!(
      UsageRepo,
      ~s|GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA "#{prefix}" TO "#{role}"|,
      []
    )

    on_exit(fn ->
      _ = SchemaProvisioner.drop(prefix, repo: UsageRepo, rls_enabled: true)
      SQL.query!(UsageRepo, ~s|DROP ROLE IF EXISTS "#{role}"|, [])
    end)
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(fun, attempts - 1)
    end
  end
end
