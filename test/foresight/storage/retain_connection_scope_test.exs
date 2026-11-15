defmodule Foresight.Storage.RetainConnectionScopeTest do
  @moduledoc """
  Retain must not hold the tenant's database connection while conversion, entity
  extraction or embedding runs. In Mode C a tenant scope is a checked-out
  connection, and the pool's checkout timeout counts everything run inside it: a
  slow converter or embedder used to turn a retain into a dropped connection.
  These tests observe the connection state from inside the slow work itself.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias Ecto.Migrator
  alias Foresight.Context
  alias Foresight.Schemas.Bank
  alias Foresight.Schemas.Document
  alias Foresight.Schemas.Entity
  alias Foresight.Schemas.MemoryUnit
  alias Foresight.Schemas.MemoryUnitEntity
  alias Foresight.TestSupport.PostgresHarness

  @moduletag :tier2
  @moduletag timeout: 120_000

  @role "retain_scope_writer"
  @repo_timeout_ms 1_000
  @backfill_unit_count 201

  defmodule ProbeEmbedder do
    @moduledoc false
    @behaviour Foresight.Embedder

    @slow_ms 2_500

    @impl true
    def dimension(opts), do: Foresight.TestSupport.FakeEmbedder.dimension(opts)

    @impl true
    def embed(text, opts) do
      send(self(), {:embedder_checked_out, text, Foresight.Repo.checked_out?()})

      maybe_block_name_embedding(text)

      if slow_text?(text), do: Process.sleep(@slow_ms)

      Foresight.TestSupport.FakeEmbedder.embed(text, opts)
    end

    # Lets a test hold one retain at a known point in its pre-write model work
    # (name embedding) while another retain commits a competing entity.
    defp maybe_block_name_embedding(text) do
      if Process.get(:probe_block_name) == text do
        send(Process.get(:probe_owner), {:name_embedding_blocked, self()})

        receive do
          :release_name_embedding -> :ok
        after
          15_000 -> :ok
        end
      end

      :ok
    end

    defp slow_text?(text) do
      case Process.get(:probe_slow_prefix) do
        nil -> false
        prefix -> is_binary(text) and String.starts_with?(text, prefix)
      end
    end
  end

  defmodule ProbeLLM do
    @moduledoc false
    @behaviour Foresight.LLM

    @impl true
    def complete_structured(prompt, messages, response_module, opts) do
      send(self(), {:llm_checked_out, Foresight.Repo.checked_out?()})
      Foresight.TestSupport.FakeLLM.complete_structured(prompt, messages, response_module, opts)
    end

    @impl true
    def complete_json_schema(prompt, messages, schema, opts) do
      send(self(), {:llm_checked_out, Foresight.Repo.checked_out?()})
      Foresight.TestSupport.FakeLLM.complete_json_schema(prompt, messages, schema, opts)
    end
  end

  defmodule SlowProbeConverter do
    @moduledoc false
    @behaviour Foresight.DocumentConverter

    @impl true
    def convert(file, _opts) do
      send(self(), {:converter_checked_out, Foresight.Repo.checked_out?()})

      if ms = Process.get(:probe_converter_sleep_ms), do: Process.sleep(ms)

      {:ok,
       %{
         text: "Converted body for #{file["filename"] || "upload"}",
         title: "Converted #{file["filename"] || "upload"}",
         metadata: %{"source" => "probe"},
         content_type: "application/pdf"
       }}
    end
  end

  setup_all do
    harness = PostgresHarness.start!()
    repo_config = Application.get_env(:foresight, Foresight.Repo, [])

    Application.put_env(
      :foresight,
      Foresight.Repo,
      Keyword.merge(repo_config,
        url: harness.url,
        pool_size: 5,
        timeout: @repo_timeout_ms,
        after_connect: {Foresight.Tenancy, :reset_connection, []}
      )
    )

    start_supervised!(Foresight.Repo)
    start_supervised!(Foresight.TestSupport.FakeAsyncQueue)

    migrations_path = Path.expand("../../../priv/repo/migrations", __DIR__)

    {:ok, _migrated, _apps} =
      Migrator.with_repo(Foresight.Repo, fn repo ->
        Migrator.run(repo, migrations_path, :up, all: true)
      end)

    SQL.query!(Foresight.Repo, ~s|DROP ROLE IF EXISTS "#{@role}"|, [])
    SQL.query!(Foresight.Repo, ~s|CREATE ROLE "#{@role}" NOINHERIT|, [])
    SQL.query!(Foresight.Repo, ~s|GRANT "#{@role}" TO CURRENT_USER|, [])
    SQL.query!(Foresight.Repo, ~s|GRANT USAGE ON SCHEMA public TO "#{@role}"|, [])

    SQL.query!(
      Foresight.Repo,
      ~s|GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO "#{@role}"|,
      []
    )

    SQL.query!(
      Foresight.Repo,
      ~s|GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO "#{@role}"|,
      []
    )

    on_exit(fn ->
      Application.put_env(:foresight, Foresight.Repo, repo_config)
      PostgresHarness.stop!(harness)
    end)

    :ok
  end

  setup do
    original_backend = Application.get_env(:foresight, :backend)
    original_engine = Application.get_env(:foresight, :engine)
    original_ingestion = Application.get_env(:foresight, :file_ingestion)
    original_semantic = Application.get_env(:foresight, :entity_semantic_recall)

    Application.put_env(:foresight, :backend, Foresight.Backend.Store)

    Application.put_env(:foresight, :engine,
      storage: Foresight.Storage.Ecto,
      repo: Foresight.Repo,
      embedder: ProbeEmbedder,
      reranker: Foresight.Rerankers.Passthrough,
      llm: Foresight.TestSupport.FakeLLM,
      queue: Foresight.TestSupport.FakeAsyncQueue,
      oban_name: Foresight.Oban,
      reranker_serving_name: Foresight.ML.RerankerServing
    )

    Application.put_env(:foresight, :file_ingestion,
      enabled: true,
      converter: SlowProbeConverter,
      converter_opts: []
    )

    Application.delete_env(:foresight, :entity_semantic_recall)
    Process.delete(:probe_slow_prefix)
    Process.delete(:probe_converter_sleep_ms)
    Process.delete(:probe_block_name)
    Process.delete(:probe_owner)

    on_exit(fn ->
      restore(:backend, original_backend)
      restore(:engine, original_engine)
      restore(:file_ingestion, original_ingestion)
      restore(:entity_semantic_recall, original_semantic)
      Process.delete(:probe_slow_prefix)
      Process.delete(:probe_converter_sleep_ms)
      Process.delete(:probe_block_name)
      Process.delete(:probe_owner)
    end)

    :ok
  end

  test "retain with an embedder slower than the checkout timeout still succeeds" do
    Process.put(:probe_slow_prefix, "I renewed")

    ctx = mode_c_ctx("retain-slow-embed")

    assert {:ok, result} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{"content" => "I renewed my passport in Lisbon", "context" => "chat"}
               ]
             })

    assert result["success"] == true
    assert result["items_count"] == 1
    assert Map.has_key?(result, "usage")

    assert_received {:embedder_checked_out, "I renewed my passport in Lisbon", false}
  end

  test "retain_files with a converter slower than the checkout timeout still succeeds" do
    Process.put(:probe_converter_sleep_ms, 2_500)

    ctx = mode_c_ctx("retain-slow-converter")

    assert {:ok, result} =
             Foresight.retain_files(ctx, %{
               "files" => [%{"filename" => "slow.pdf", "document_id" => "slow-doc"}],
               "request" => %{"async" => false}
             })

    assert result["operation_ids"] == []

    assert_received {:converter_checked_out, false}
    assert_received {:embedder_checked_out, "Converted body for slow.pdf", false}
  end

  test "entity-name embedding runs with no connection checked out" do
    Application.put_env(:foresight, :entity_semantic_recall, true)

    ctx = mode_c_ctx("retain-entity-embed")

    assert {:ok, result} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{
                   "content" => "The harbour ferry leaves at dawn",
                   "context" => "chat",
                   "entities" => [%{"name" => "Lisbon", "type" => "LOCATION"}]
                 }
               ]
             })

    assert result["success"] == true

    assert_received {:embedder_checked_out, "The harbour ferry leaves at dawn", false}
    assert_received {:embedder_checked_out, "Lisbon", false}
  end

  test "mental-model refresh embeds with no connection checked out" do
    ctx = mode_c_ctx("refresh-scope")

    opts = [
      repo: Foresight.Repo,
      embedder: ProbeEmbedder,
      llm: Foresight.TestSupport.FakeLLM,
      reranker: Foresight.Rerankers.Passthrough,
      queue: Foresight.TestSupport.FakeAsyncQueue
    ]

    document =
      Foresight.Tenancy.with_tenant_role(ctx, fn ->
        Foresight.Repo.insert!(%Bank{id: ctx.bank, name: ctx.bank, mission: ""})

        %Document{}
        |> Document.changeset(%{
          bank_id: ctx.bank,
          external_id: "mm-1",
          title: "Scope model",
          original_text: "old content",
          tags: [],
          metadata: %{
            "document_type" => "mental_model",
            "source_query" => "summarize the scope",
            "reflect_response" => %{}
          }
        })
        |> Foresight.Repo.insert!()
      end)

    assert {:ok, %{"content_updated" => true}} =
             Foresight.Storage.Ecto.refresh_mental_model_operation(
               ctx,
               %{"bank_id" => ctx.bank, "mental_model_id" => document.external_id},
               opts
             )

    assert_received {:embedder_checked_out, _text, false}
    refute_received {:embedder_checked_out, _text, true}
  end

  test "consolidate runs its LLM and embedding work with no connection checked out" do
    ctx = mode_c_ctx("consolidate-scope")

    seed_facts!(ctx, [{"alice likes tea", ["user:alice"]}, {"alice likes coffee", ["user:alice"]}])

    assert {:ok, %{"success" => true, "observations_created" => 1}} =
             Foresight.consolidate(ctx, %{}, llm: ProbeLLM, embedder: ProbeEmbedder)

    assert_received {:llm_checked_out, false}
    refute_received {:llm_checked_out, true}
    assert_received {:embedder_checked_out, _text, false}
    refute_received {:embedder_checked_out, _text, true}
  end

  test "embedding backfill walks bounded chunks with no connection checked out" do
    ctx = mode_c_ctx("backfill-scope")
    seed_stale_units!(ctx, @backfill_unit_count)

    assert {:ok, %{"updated_count" => @backfill_unit_count}} =
             Foresight.Storage.Ecto.backfill_embeddings(
               ctx,
               %{"bank_id" => ctx.bank},
               repo: Foresight.Repo,
               embedder: ProbeEmbedder
             )

    assert_received {:embedder_checked_out, _text, false}
    refute_received {:embedder_checked_out, _text, true}
  end

  # A unit's co-occurrence links are every pair of its entities, n(n-1)/2 of
  # them, all written inside the tenant write transaction. Written a pair at a
  # time (a SELECT and an INSERT/UPDATE each), a large unit outlasted the
  # connection checkout; they are now one bulk upsert. The repo timeout here is
  # 1s, standing in for the pool's checkout timeout.
  @many_entities 60

  test "a many-entity unit writes its links in bounded queries inside the checkout" do
    assert_bounded_many_entity_writes(mode_c_ctx("retain-many-entities"))
  end

  # The same under a provisioned tenant schema: Mode C as a request resolver
  # builds it, with both a role and a schema prefix, so the bulk inserts run
  # with `prefix:` against the tenant's own copies of the conflict indexes.
  test "a many-entity unit writes its links in bounded queries in a tenant schema" do
    prefix = "t_retain_links_#{System.unique_integer([:positive])}"
    role = "#{prefix}_writer"
    provision_tenant_schema!(prefix, role)
    on_exit(fn -> drop_tenant_schema!(prefix, role) end)

    for index <- ["entity_links_unique_idx", "memory_unit_entities_unique_idx"] do
      assert %{num_rows: 1} =
               SQL.query!(
                 Foresight.Repo,
                 "SELECT 1 FROM pg_indexes WHERE schemaname = $1 AND indexname = $2",
                 [prefix, index]
               ),
             "#{index} missing from tenant schema #{prefix}"
    end

    ctx = %Context{
      tenant_id: prefix,
      mode: :mode_c,
      role_name: role,
      prefix: prefix,
      bank: "retain-many-entities-tenant"
    }

    assert_bounded_many_entity_writes(ctx)

    # The links landed in the tenant schema, not in public.
    assert %{rows: [[0]]} =
             SQL.query!(
               Foresight.Repo,
               "SELECT count(*) FROM public.entity_links WHERE bank_id = $1",
               [ctx.bank]
             )
  end

  # A unit's mentions are one insert_all with ON CONFLICT DO NOTHING on
  # (memory_unit_id, entity_id). A unit that names the same entity more than
  # once gets one mention row for it, and repeating that insert adds nothing.
  # Identical names are already collapsed when the item's entity specs are
  # read, so the repeats here differ in case: they survive as separate specs
  # and resolve to the same entity, reaching the mention insert as repeated ids.
  # Link weights for pairs repeated across units are pinned by the many-entity
  # tests above.
  test "a unit naming an entity more than once records one mention per entity" do
    ctx = mode_c_ctx("retain-repeated-mentions")

    assert {:ok, %{"success" => true}} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{
                   "content" => "Ada wrote to Babbage, and Ada wrote again",
                   "context" => "letters",
                   "entities" => ["Ada", "Babbage", "ada", "BABBAGE", "ADA"]
                 }
               ]
             })

    {units, mentions, link_weights} =
      Foresight.Tenancy.with_tenant_role(ctx, fn ->
        {
          Foresight.Repo.all(from(u in MemoryUnit, where: u.bank_id == ^ctx.bank)),
          Foresight.Repo.all(
            from(m in MemoryUnitEntity,
              join: e in Entity,
              on: e.id == m.entity_id,
              where: e.bank_id == ^ctx.bank,
              select: {m.memory_unit_id, m.entity_id}
            )
          ),
          Foresight.Repo.all(
            from(l in "entity_links",
              where: l.bank_id == ^ctx.bank and l.link_type == "co_occurrence",
              select: l.weight
            )
          )
        }
      end)

    assert [unit] = units
    assert length(mentions) == 2
    assert Enum.uniq(mentions) == mentions
    assert Enum.all?(mentions, fn {unit_id, _} -> unit_id == unit.id end)

    # One distinct pair, counted once for the unit however often it repeats.
    assert link_weights == [1]

    # The unit's insert run again: every row conflicts, so nothing is added.
    now = DateTime.utc_now()

    rows =
      Enum.map(mentions, fn {unit_id, entity_id} ->
        %{memory_unit_id: unit_id, entity_id: entity_id, inserted_at: now}
      end)

    {inserted, after_rerun} =
      Foresight.Tenancy.with_tenant_role(ctx, fn ->
        {inserted, _} =
          Foresight.Repo.insert_all(MemoryUnitEntity, rows,
            on_conflict: :nothing,
            conflict_target: [:memory_unit_id, :entity_id]
          )

        {inserted,
         Foresight.Repo.aggregate(
           from(m in MemoryUnitEntity, where: m.memory_unit_id == ^unit.id),
           :count
         )}
      end)

    assert inserted == 0
    assert after_rerun == 2
  end

  test "entity resolution inside the write transaction sees a concurrent retain's entity" do
    Application.put_env(:foresight, :entity_semantic_recall, true)

    ctx = mode_c_ctx("retain-entity-race")
    test_pid = self()

    # Hold this retain at entity-name embedding, which is before its write
    # transaction, then let the other retain commit the entity it should merge with.
    task =
      Task.async(fn ->
        Process.put(:probe_owner, test_pid)
        Process.put(:probe_block_name, "Lisboa")

        Foresight.retain(ctx, %{
          "async" => false,
          "items" => [
            %{
              "content" => "The harbour ferry leaves at dawn",
              "context" => "chat",
              "entities" => [%{"name" => "Lisboa", "type" => "LOCATION"}]
            }
          ]
        })
      end)

    assert_receive {:name_embedding_blocked, blocked_pid}, 5_000

    assert {:ok, %{"success" => true}} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{
                   "content" => "I live in Lisbon",
                   "context" => "chat",
                   "entities" => [%{"name" => "Lisbon", "type" => "LOCATION"}]
                 }
               ]
             })

    send(blocked_pid, :release_name_embedding)
    assert {:ok, %{"success" => true}} = Task.await(task, 30_000)

    entities =
      Foresight.Tenancy.with_tenant_role(ctx, fn ->
        Foresight.Repo.all(from(e in Entity, where: e.bank_id == ^ctx.bank))
      end)

    assert [entity] = entities
    assert entity.normalized_name == "lisbon"
    assert entity.mention_count == 2
  end

  defp seed_facts!(ctx, facts) do
    profile = probe_profile()
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    Foresight.Tenancy.with_tenant_role(ctx, fn ->
      Foresight.Repo.insert!(%Bank{id: ctx.bank, name: ctx.bank, mission: ""})

      Enum.each(facts, fn {content, tags} ->
        %MemoryUnit{}
        |> MemoryUnit.changeset(%{
          bank_id: ctx.bank,
          fact_type: :experience,
          content: content,
          context: "test",
          tags: tags,
          embedded_by: profile["model_id"],
          embedded_dim: profile["embedding_dim"],
          mentioned_at: now,
          occurred_at: now
        })
        |> Foresight.Repo.insert!()
      end)
    end)
  end

  defp seed_stale_units!(ctx, count) do
    profile = probe_profile()
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    rows =
      for index <- 1..count do
        %{
          id: Ecto.UUID.generate(),
          bank_id: ctx.bank,
          fact_type: :experience,
          content: "stale fact #{index}",
          context: "test",
          tags: [],
          metadata: %{},
          proof_count: 1,
          source_memory_ids: [],
          observation_scopes: %{},
          embedded_by: profile["model_id"],
          embedded_dim: profile["embedding_dim"],
          mentioned_at: now,
          inserted_at: now,
          updated_at: now
        }
      end

    Foresight.Tenancy.with_tenant_role(ctx, fn ->
      Foresight.Repo.insert!(%Bank{id: ctx.bank, name: ctx.bank, mission: ""})
      Foresight.Repo.insert_all(MemoryUnit, rows)
    end)
  end

  defp assert_bounded_many_entity_writes(ctx) do
    names =
      for n <- 1..@many_entities, do: "Topic #{String.duplicate(<<?a + rem(n, 26)>>, 3)}#{n}"

    counts =
      count_queries_by_source(fn ->
        assert {:ok, result} =
                 Foresight.retain(ctx, %{
                   "async" => false,
                   "items" => [
                     %{
                       "content" => "A dense brochure page",
                       "context" => "doc",
                       "entities" => names
                     }
                   ]
                 })

        assert result["success"] == true
      end)

    pairs = div(@many_entities * (@many_entities - 1), 2)

    # Writes: one bulk statement per 1,000 pairs (1,770 pairs: two) and one for
    # the unit's entity rows, where the per-row form issued `pairs`
    # INSERT/UPDATEs plus as many SELECTs, and n INSERTs. Reads of entity_links
    # elsewhere in retain (the co-occurrence index) do not grow with the unit.
    assert Map.get(counts, {"entity_links", :write}, 0) == div(pairs + 999, 1_000)
    assert Map.get(counts, {"memory_unit_entities", :write}, 0) == 1
    assert Map.get(counts, {"entity_links", :read}, 0) <= 4

    assert link_weight_histogram(ctx) == %{1 => pairs}

    # A later unit repeating three of the entities adds one to exactly their
    # three pairs: Hindsight's ON CONFLICT ... weight = weight + 1.
    [a, b, c | _] = names

    assert {:ok, _} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{"content" => "A follow-up note", "context" => "doc", "entities" => [a, b, c]}
               ]
             })

    assert link_weight_histogram(ctx) == %{1 => pairs - 3, 2 => 3}
  end

  defp count_queries_by_source(fun) do
    owner = self()
    handler = "query-count-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:foresight, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          send(owner, {:query_source, {metadata[:source], statement_kind(metadata[:query])}})
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    drain_query_sources(%{})
  end

  defp statement_kind(sql) when is_binary(sql) do
    if sql
       |> String.trim_leading()
       |> String.upcase()
       |> String.starts_with?(["INSERT", "UPDATE", "DELETE"]),
       do: :write,
       else: :read
  end

  defp statement_kind(_), do: :read

  defp drain_query_sources(acc) do
    receive do
      {:query_source, source} -> drain_query_sources(Map.update(acc, source, 1, &(&1 + 1)))
    after
      0 -> acc
    end
  end

  defp link_weight_histogram(ctx) do
    Foresight.Tenancy.with_tenant_role(ctx, fn ->
      Foresight.Repo.all(
        from(l in "entity_links",
          where: l.bank_id == ^ctx.bank and l.link_type == "co_occurrence",
          group_by: l.weight,
          select: {l.weight, count(l.id)}
        ),
        prefix: ctx.prefix
      )
    end)
    |> case do
      {:ok, rows} -> rows
      rows when is_list(rows) -> rows
    end
    |> Map.new()
  end

  defp provision_tenant_schema!(prefix, role) do
    assert {:ok, _} =
             Foresight.Tenancy.SchemaProvisioner.provision(prefix,
               repo: Foresight.Repo,
               tenant_id: prefix
             )

    SQL.query!(Foresight.Repo, ~s|DROP ROLE IF EXISTS "#{role}"|, [])
    SQL.query!(Foresight.Repo, ~s|CREATE ROLE "#{role}" NOINHERIT|, [])
    SQL.query!(Foresight.Repo, ~s|GRANT "#{role}" TO CURRENT_USER|, [])
    SQL.query!(Foresight.Repo, ~s|GRANT USAGE ON SCHEMA "#{prefix}" TO "#{role}"|, [])

    SQL.query!(
      Foresight.Repo,
      ~s|GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA "#{prefix}" TO "#{role}"|,
      []
    )

    SQL.query!(
      Foresight.Repo,
      ~s|GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA "#{prefix}" TO "#{role}"|,
      []
    )
  end

  defp drop_tenant_schema!(prefix, role) do
    _ =
      Foresight.Tenancy.SchemaProvisioner.drop(prefix, repo: Foresight.Repo, tenant_id: prefix)

    SQL.query!(Foresight.Repo, ~s|DROP SCHEMA IF EXISTS "#{prefix}" CASCADE|, [])
    SQL.query!(Foresight.Repo, ~s|DROP ROLE IF EXISTS "#{role}"|, [])
  end

  defp probe_profile do
    {:ok, profile} =
      Foresight.Embeddings.Profile.resolve(%{},
        embedder: ProbeEmbedder,
        runtime_config: []
      )

    profile
  end

  defp mode_c_ctx(bank) do
    %Context{
      tenant_id: "scope-tenant",
      mode: :mode_c,
      role_name: @role,
      bank: bank
    }
  end

  defp restore(key, nil), do: Application.delete_env(:foresight, key)
  defp restore(key, value), do: Application.put_env(:foresight, key, value)
end
