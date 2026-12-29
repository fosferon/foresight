defmodule Foresight.UsageTest do
  @moduledoc """
  The usage ledger and the `[:foresight, :usage, :call]` event: every chargeable
  call is emitted with its scope, whether or not a ledger is open; ledgers nest;
  a task keeps its caller's scope and returns its entries; an operation closes
  any ledger it leaves open.
  """
  use ExUnit.Case, async: true

  alias Foresight.Usage

  setup do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :ok = :telemetry.attach(handler_id, Usage.event(), &__MODULE__.forward/4, test_pid)

    on_exit(fn -> :telemetry.detach(handler_id) end)
    %{tag: inspect(test_pid)}
  end

  # Handlers run in the calling process, and other async tests emit too, so only
  # this test's calls, tagged by request id, are forwarded.
  def forward(_event, measurements, metadata, test_pid) do
    request_id = metadata.entry["request_id"]

    if is_binary(request_id) and String.starts_with?(request_id, inspect(test_pid)) do
      send(test_pid, {:usage_call, measurements, metadata})
    end
  end

  defp entry(tag, n, tokens \\ 10) do
    %{
      "kind" => "llm",
      "role" => "consolidate",
      "provider" => "stub",
      "model" => "stub-model",
      "input_tokens" => tokens,
      "output_tokens" => 2,
      "total_tokens" => tokens + 2,
      "request_id" => "#{tag}-#{n}"
    }
  end

  defp ctx, do: %Foresight.Context{tenant_id: "tenant-a", mode: :mode_a, bank: "bank-a"}

  # --- tests carried from 0.5.1 ---

  test "recording without an open ledger is a no-op and drain returns nothing" do
    assert :ok = Usage.record(%{"kind" => "llm", "input_tokens" => 5})
    assert Usage.drain() == []
    assert Usage.report([]) == nil
  end

  test "a ledger collects calls in order and reports totals over successful calls" do
    Usage.start()

    Usage.record(%{
      "kind" => "llm",
      "role" => "extract",
      "input_tokens" => 10,
      "output_tokens" => 4
    })

    Usage.record(%{
      "kind" => "embedding",
      "provider" => "remote",
      "input_tokens" => 7,
      "total_tokens" => 7
    })

    Usage.record(%{"kind" => "llm", "role" => "extract", "status" => "error"})

    entries = Usage.drain()
    assert Enum.map(entries, & &1["kind"]) == ["llm", "embedding", "llm"]
    assert Usage.drain() == []

    report = Usage.report(entries)
    assert report["input_tokens"] == 17
    assert report["output_tokens"] == 4
    assert report["total_tokens"] == 7
    assert report["failed_calls"] == 1
    assert length(report["calls"]) == 3
  end

  test "llm_entry reads llm_core response usage, provider, model and request id" do
    response = %{
      provider: :openai,
      model: "gpt-x",
      usage: %{prompt_tokens: 12, completion_tokens: 3, total_tokens: 15},
      metadata: %{request_id: "req-1"},
      raw: nil
    }

    assert %{
             "kind" => "llm",
             "role" => "extract",
             "provider" => "openai",
             "model" => "gpt-x",
             "input_tokens" => 12,
             "output_tokens" => 3,
             "total_tokens" => 15,
             "request_id" => "req-1",
             "status" => "ok"
           } = Usage.llm_entry(response, :extract)

    assert %{"status" => "error", "provider" => "ollama", "total_tokens" => 0} =
             Usage.llm_error_entry(:ollama, :consolidate)
  end

  # --- the durable usage log ---

  test "with no usage-log writer running, charging is unchanged", %{tag: tag} do
    refute Process.whereis(Foresight.Usage.Log)

    ctx = %Foresight.Context{
      tenant_id: "tenant-c",
      mode: :mode_c,
      bank: "bank-c",
      prefix: "tenant_c_schema",
      role_name: "tenant_c_role"
    }

    Usage.start()
    assert :ok = Usage.operation(ctx, "retain", fn -> Usage.charge(entry(tag, 1)) end)
    assert [%{"request_id" => _}] = Usage.drain()

    assert_receive {:usage_call, _, metadata}
    assert metadata.bank == "bank-c"
    # The scope carries prefix and role for the log's writer; the event does not.
    refute Map.has_key?(metadata, :prefix)
    refute Map.has_key?(metadata, :role_name)

    {dead, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}

    assert :ok = Foresight.Usage.Log.log(entry(tag, 2), %{}, :no_such_usage_log)
    assert :ok = Foresight.Usage.Log.log(entry(tag, 3), nil, dead)
  end

  test "ctx_scope carries the ctx's prefix and role name" do
    ctx = %Foresight.Context{
      tenant_id: "t",
      mode: :mode_c,
      bank: "b",
      prefix: "p",
      role_name: "r"
    }

    assert %{"mode" => "mode_c", "prefix" => "p", "role_name" => "r"} =
             Usage.ctx_scope(ctx, "recall")
  end

  # --- background usage and the usage event ---

  test "charge emits the event even with no ledger open, and records nothing", %{tag: tag} do
    assert :ok = Usage.charge(entry(tag, 1))

    assert_receive {:usage_call, %{input_tokens: 10, output_tokens: 2, total_tokens: 12},
                    %{entry: %{"request_id" => _}, origin: nil, operation: nil}}

    assert Usage.current() == []
  end

  test "charge carries the scope, and a background job's origin survives inner operations",
       %{tag: tag} do
    scope =
      Map.merge(Usage.ctx_scope(ctx(), "consolidate"), %{
        "origin" => "background",
        "job" => "consolidate"
      })

    Usage.with_scope(scope, fn ->
      Usage.operation(ctx(), "reflect", fn -> Usage.charge(entry(tag, 1)) end)
    end)

    assert_receive {:usage_call, _,
                    %{
                      operation: "reflect",
                      origin: "background",
                      job: "consolidate",
                      bank: "bank-a",
                      tenant_id: "tenant-a",
                      mode: "mode_a"
                    }}
  end

  test "a request operation defaults to origin request", %{tag: tag} do
    Usage.operation(ctx(), "recall", fn -> Usage.charge(entry(tag, 1)) end)
    assert_receive {:usage_call, _, %{operation: "recall", origin: "request", job: nil}}
  end

  test "ledgers nest: the inner one reports its own entries and the outer one counts them",
       %{tag: tag} do
    Usage.start()
    Usage.charge(entry(tag, 1))

    Usage.start()
    Usage.charge(entry(tag, 2))
    assert [%{"request_id" => inner}] = Usage.drain()
    assert inner == "#{tag}-2"

    assert Enum.map(Usage.drain(), & &1["request_id"]) == ["#{tag}-1", "#{tag}-2"]
    assert Usage.drain() == []
  end

  test "in_task keeps the caller's scope and returns the task's entries", %{tag: tag} do
    Usage.start()

    {result, entries} =
      Usage.operation(ctx(), "reflect", fn ->
        Task.async(Usage.in_task(fn -> Usage.charge(entry(tag, 1)) && :done end))
        |> Task.await()
      end)

    assert result == :done
    assert [%{"request_id" => _}] = entries
    assert_receive {:usage_call, _, %{operation: "reflect", bank: "bank-a"}}

    Usage.merge(entries)
    assert [%{"request_id" => _}] = Usage.drain()
  end

  test "in_task wraps one-argument functions for async_stream", %{tag: tag} do
    results =
      [1, 2]
      |> Task.async_stream(Usage.in_task(fn n -> Usage.charge(entry(tag, n)) && n end))
      |> Enum.map(fn {:ok, {n, entries}} -> {n, length(entries)} end)

    assert results == [{1, 1}, {2, 1}]
  end

  test "an operation closes a ledger its error path left open, keeping the entries",
       %{tag: tag} do
    Usage.start()

    assert {:error, :boom} =
             Usage.operation(ctx(), "recall", fn ->
               Usage.start()
               Usage.charge(entry(tag, 1))
               {:error, :boom}
             end)

    assert [%{"request_id" => id}] = Usage.drain()
    assert id == "#{tag}-1"
    assert Usage.drain() == []
  end
end
