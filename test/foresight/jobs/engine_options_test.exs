defmodule Foresight.Jobs.EngineOptionsTest do
  @moduledoc """
  A background job runs its operation with the engine's settings, exactly as a
  synchronous call does: the job's args carry only the context, the payload and
  the serialisable options, so each worker rebuilds the rest from the engine.
  """
  use ExUnit.Case, async: false

  alias Foresight.Jobs.ConsolidateWorker
  alias Foresight.Jobs.RefreshMentalModelWorker
  alias Foresight.Jobs.RetainWorker

  defmodule StorageSpy do
    def retain(_ctx, _payload, opts), do: report(:retain, opts)
    def consolidate(_ctx, _payload, opts), do: report(:consolidate, opts)
    def refresh_mental_model_operation(_ctx, _payload, opts), do: report(:refresh, opts)

    defp report(operation, opts) do
      send(self(), {operation, opts})
      {:ok, %{"success" => true}}
    end
  end

  setup do
    original_engine = Application.get_env(:foresight, :engine)

    Application.put_env(:foresight, :engine,
      storage: StorageSpy,
      repo: Foresight.Repo,
      embedder: Foresight.Embedders.Noop,
      llm: Foresight.LLMs.Noop,
      queue: Foresight.AsyncQueues.Oban,
      oban_name: :host_oban,
      retain_extraction_mode: "concise",
      retain_extraction_provider_opts: [model: "extract-model"],
      consolidation_provider_opts: [model: "consolidate-model"],
      sleep_ms: 5,
      reflect_max_iterations: 3
    )

    on_exit(fn ->
      if original_engine,
        do: Application.put_env(:foresight, :engine, original_engine),
        else: Application.delete_env(:foresight, :engine)
    end)

    :ok
  end

  defp job(payload, extra \\ %{}) do
    %Oban.Job{
      args:
        Map.merge(
          %{
            "context" => %{"tenant_id" => "t", "mode" => "mode_a", "bank" => "b"},
            "payload" => payload
          },
          extra
        )
    }
  end

  test "the retain job extracts with the engine's extraction settings" do
    assert :ok = RetainWorker.perform(job(%{"items" => []}))
    assert_received {:retain, opts}

    assert opts[:retain_extraction_mode] == "concise"
    assert opts[:retain_extraction_provider_opts] == [model: "extract-model"]
    assert opts[:consolidation_provider_opts] == [model: "consolidate-model"]
    assert opts[:oban_name] == :host_oban
  end

  test "the consolidation job gets the engine's consolidation settings" do
    assert :ok = ConsolidateWorker.perform(job(%{}))
    assert_received {:consolidate, opts}

    assert opts[:consolidation_provider_opts] == [model: "consolidate-model"]
    assert opts[:sleep_ms] == 5
    assert opts[:oban_name] == :host_oban
  end

  test "the mental-model refresh job reflects with the engine's reflect settings" do
    assert :ok = RefreshMentalModelWorker.perform(job(%{}))
    assert_received {:refresh, opts}

    assert opts[:reflect_max_iterations] == 3
    assert opts[:llm] == Foresight.LLMs.Noop
  end

  test "with no oban_name in the engine, a job uses the top-level :oban_name" do
    original = Application.get_env(:foresight, :oban_name)
    engine = Application.get_env(:foresight, :engine)

    Application.put_env(:foresight, :engine, Keyword.delete(engine, :oban_name))
    Application.put_env(:foresight, :oban_name, :top_level_oban)

    on_exit(fn ->
      if original,
        do: Application.put_env(:foresight, :oban_name, original),
        else: Application.delete_env(:foresight, :oban_name)
    end)

    assert :ok = ConsolidateWorker.perform(job(%{}))
    assert_received {:consolidate, opts}
    assert opts[:oban_name] == :top_level_oban
  end

  test "the job's own serialised options win over the engine's" do
    assert :ok =
             RetainWorker.perform(
               job(%{"items" => []}, %{"foresight_options" => %{"rls_enabled" => false}})
             )

    assert_received {:retain, opts}
    assert opts[:rls_enabled] == false
    assert opts[:retain_extraction_mode] == "concise"
  end
end
