defmodule Foresight.Storage.EmptyBankTest do
  @moduledoc """
  An empty bank, and a retain item without a context, must not crash: recall and
  reflect against a bank with no memories reach the Bumblebee reranker with no
  candidates, and Hindsight treats an item's context as optional.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Migrator
  alias Foresight.Context
  alias Foresight.Schemas.MemoryUnit
  alias Foresight.TestSupport.PostgresHarness

  @moduletag :tier2
  @moduletag timeout: 120_000

  setup_all do
    harness = PostgresHarness.start!()
    repo_config = Application.get_env(:foresight, Foresight.Repo, [])

    Application.put_env(
      :foresight,
      Foresight.Repo,
      Keyword.merge(repo_config, url: harness.url, pool_size: 5)
    )

    start_supervised!(Foresight.Repo)
    start_supervised!(Foresight.TestSupport.FakeAsyncQueue)

    migrations_path = Path.expand("../../../priv/repo/migrations", __DIR__)

    {:ok, _migrated, _apps} =
      Migrator.with_repo(Foresight.Repo, fn repo ->
        Migrator.run(repo, migrations_path, :up, all: true)
      end)

    on_exit(fn ->
      Application.put_env(:foresight, Foresight.Repo, repo_config)
      PostgresHarness.stop!(harness)
    end)

    :ok
  end

  setup do
    original_backend = Application.get_env(:foresight, :backend)
    original_engine = Application.get_env(:foresight, :engine)

    Application.put_env(:foresight, :backend, Foresight.Backend.Store)

    Application.put_env(:foresight, :engine,
      storage: Foresight.Storage.Ecto,
      repo: Foresight.Repo,
      embedder: Foresight.TestSupport.FakeEmbedder,
      reranker: Foresight.Rerankers.Bumblebee,
      llm: Foresight.TestSupport.FakeLLM,
      queue: Foresight.TestSupport.FakeAsyncQueue,
      oban_name: Foresight.Oban,
      reranker_serving_name: Foresight.ML.RerankerServing
    )

    on_exit(fn ->
      restore(:backend, original_backend)
      restore(:engine, original_engine)
    end)

    :ok
  end

  test "recall on an empty bank with the Bumblebee reranker returns no results" do
    ctx = %Context{tenant_id: "empty-tenant", mode: :mode_a, bank: "empty-bank"}
    assert {:ok, _} = Foresight.put_bank(ctx, "empty-bank", %{"name" => "empty-bank"})

    assert {:ok, %{"results" => []}} = Foresight.recall(ctx, %{"query" => "anything at all"})
  end

  test "reflect on an empty bank does not fail in the reranker" do
    ctx = %Context{tenant_id: "empty-tenant", mode: :mode_a, bank: "empty-reflect-bank"}

    assert {:ok, _} =
             Foresight.put_bank(ctx, "empty-reflect-bank", %{"name" => "empty-reflect-bank"})

    assert {:ok, %{"text" => _}} = Foresight.reflect(ctx, %{"query" => "what do you know?"})
  end

  test "a retain item without a context is stored with a blank context" do
    ctx = %Context{tenant_id: "empty-tenant", mode: :mode_a, bank: "no-context-bank"}

    {:ok, payload} =
      Foresight.HTTP.HindsightWire.normalize_retain_payload(%{
        "items" => [%{"content" => "The harbour ferry leaves at dawn"}]
      })

    assert {:ok, %{"success" => true}} = Foresight.retain(ctx, Map.put(payload, "async", false))

    assert [""] =
             Foresight.Repo.all(
               from(unit in MemoryUnit,
                 where: unit.bank_id == "no-context-bank",
                 select: unit.context
               )
             )
  end

  defp restore(key, nil), do: Application.delete_env(:foresight, key)
  defp restore(key, value), do: Application.put_env(:foresight, key, value)
end
