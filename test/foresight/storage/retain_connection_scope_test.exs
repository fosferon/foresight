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

    # Deleting the dense unit decrements the tenant's own links: the bulk
    # decrement, its locking subquery included, runs under the same prefix.
    [dense_id] = unit_ids_with_content(ctx, "A dense brochure page")
    assert {:ok, _} = Foresight.delete_memory(ctx, ctx.bank, dense_id)
    assert link_weight_histogram(ctx) == %{1 => 3}
  end

  # Deleting a unit takes back the weight it added to each of its pairs and
  # drops the links that reach zero. The decrements are one UPDATE per 1,000
  # pairs, where they were one per pair: 1,770 statements for this unit.
  test "deleting a many-entity unit decrements its links in bounded queries" do
    ctx = mode_c_ctx("delete-many-entities")
    names = many_entity_names()
    [a, b, c | _] = names

    assert {:ok, %{"success" => true}} =
             retain_one(ctx, %{"content" => "A dense brochure page", "entities" => names})

    assert {:ok, %{"success" => true}} =
             retain_one(ctx, %{"content" => "A follow-up note", "entities" => [a, b, c]})

    pairs = div(@many_entities * (@many_entities - 1), 2)
    assert link_weight_histogram(ctx) == %{1 => pairs - 3, 2 => 3}

    [dense_id] = unit_ids_with_content(ctx, "A dense brochure page")

    counts =
      count_queries_by_source(fn ->
        assert {:ok, _} = Foresight.delete_memory(ctx, ctx.bank, dense_id)
      end)

    # Two decrement statements for 1,770 pairs, then one delete of the links at
    # zero.
    assert Map.get(counts, {"entity_links", :write}, 0) == div(pairs + 999, 1_000) + 1

    # Only the follow-up's three pairs survive, back at weight 1.
    assert link_weight_histogram(ctx) == %{1 => 3}
  end

  # A pair shared by several deleted units is decremented once per unit, even
  # when its repeats land in the same statement. A unit outside the document
  # keeps the entities alive: once no unit mentions an entity, its links go by
  # cascade whatever their weight.
  test "deleting a document takes back a shared pair once per unit" do
    ctx = mode_c_ctx("delete-shared-pairs")

    assert {:ok, %{"success" => true}} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{
                   "content" => "Ada met Babbage and Lovelace",
                   "context" => "letters",
                   "document_id" => "letters-1",
                   "entities" => ["Ada", "Babbage", "Lovelace"]
                 },
                 %{
                   "content" => "Ada wrote to Babbage",
                   "context" => "letters",
                   "document_id" => "letters-1",
                   "entities" => ["Ada", "Babbage"]
                 }
               ]
             })

    assert {:ok, %{"success" => true}} =
             retain_one(ctx, %{
               "content" => "Ada, Babbage and Lovelace again",
               "entities" => ["Ada", "Babbage", "Lovelace"]
             })

    # Ada-Babbage is in all three units; the other two pairs in two.
    assert link_weight_histogram(ctx) == %{2 => 2, 3 => 1}

    assert {:ok, _} = Foresight.delete_document(ctx, ctx.bank, "letters-1")

    assert link_weight_histogram(ctx) == %{1 => 3}
  end

  # A batch whose units share a pair already linked adds one per unit through
  # the conflict path: the batch's row carries weight 2, and ON CONFLICT adds
  # it to the existing link.
  test "a two-unit batch over an existing link adds two to it" do
    ctx = mode_c_ctx("retain-batch-over-link")

    assert {:ok, %{"success" => true}} =
             retain_one(ctx, %{"content" => "Ada met Babbage", "entities" => ["Ada", "Babbage"]})

    assert link_weight_histogram(ctx) == %{1 => 1}

    assert {:ok, %{"success" => true}} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{
                   "content" => "Ada wrote to Babbage",
                   "context" => "letters",
                   "entities" => ["Ada", "Babbage"]
                 },
                 %{
                   "content" => "Babbage replied to Ada",
                   "context" => "letters",
                   "entities" => ["Babbage", "Ada"]
                 }
               ]
             })

    assert link_weight_histogram(ctx) == %{3 => 1}
  end

  # A retraction over several units decrements their pairs as one canonical
  # sequence: every pair, across all of its UPDATE statements, sorts after the
  # one before it. Two overlapping 50-entity units have 2,150 distinct pairs,
  # so three statements; streamed per unit, the sequence would restart at the
  # second unit's lowest pair.
  test "a multi-unit retraction decrements one canonical pair sequence" do
    ctx = mode_c_ctx("delete-canonical-sequence")
    names = Enum.map(1..75, &"Figure #{&1}")

    assert {:ok, %{"success" => true}} =
             Foresight.retain(ctx, %{
               "async" => false,
               "items" => [
                 %{
                   "content" => "The first roll call",
                   "context" => "doc",
                   "document_id" => "rolls",
                   "entities" => Enum.slice(names, 0, 50)
                 },
                 %{
                   "content" => "The second roll call",
                   "context" => "doc",
                   "document_id" => "rolls",
                   "entities" => Enum.slice(names, 25, 50)
                 }
               ]
             })

    decrements =
      capture_link_decrements(fn ->
        assert {:ok, _} = Foresight.delete_document(ctx, ctx.bank, "rolls")
      end)

    assert length(decrements) == 3

    pairs =
      Enum.flat_map(decrements, fn [sources, targets, _deltas | _] ->
        Enum.zip(sources, targets)
      end)

    assert length(pairs) == 1_225 + 1_225 - 300
    assert pairs == Enum.sort(pairs)
    assert pairs == Enum.uniq(pairs)

    deltas = Enum.flat_map(decrements, fn [_, _, deltas | _] -> deltas end)
    assert Enum.frequencies(deltas) == %{1 => 1_850, 2 => 300}
  end

  # The link upsert runs inside the retain transaction, so a failure in a later
  # chunk takes the whole retain back with it: the unit, its entities, its
  # mentions and the links of the chunk that did succeed. A statement trigger
  # stands in for the failure, raising on the second link statement of the
  # transaction.
  test "a link chunk that fails after the first rolls back the whole retain" do
    ctx = mode_c_ctx("retain-link-chunk-failure")

    SQL.query!(Foresight.Repo, """
    CREATE OR REPLACE FUNCTION public.fail_second_entity_link_statement() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      seen integer := coalesce(nullif(current_setting('foresight_test.link_statements', true), ''), '0')::integer + 1;
    BEGIN
      PERFORM set_config('foresight_test.link_statements', seen::text, true);
      IF seen = 2 THEN
        RAISE EXCEPTION 'entity link chunk 2 failed';
      END IF;
      RETURN NULL;
    END
    $$
    """)

    SQL.query!(Foresight.Repo, """
    CREATE TRIGGER fail_second_entity_link_statement
    AFTER INSERT ON public.entity_links
    FOR EACH STATEMENT EXECUTE FUNCTION public.fail_second_entity_link_statement()
    """)

    on_exit(fn ->
      SQL.query!(
        Foresight.Repo,
        "DROP TRIGGER IF EXISTS fail_second_entity_link_statement ON public.entity_links",
        []
      )

      SQL.query!(
        Foresight.Repo,
        "DROP FUNCTION IF EXISTS public.fail_second_entity_link_statement()",
        []
      )
    end)

    result =
      try do
        retain_one(ctx, %{"content" => "A dense brochure page", "entities" => many_entity_names()})
      rescue
        error in Postgrex.Error -> {:raised, error}
      end

    refute match?({:ok, %{"success" => true}}, result)
    assert inspect(result) =~ "entity link chunk 2 failed"

    for table <- ["memory_units", "entities", "entity_links"] do
      assert %{rows: [[0]]} =
               SQL.query!(
                 Foresight.Repo,
                 "SELECT count(*) FROM public.#{table} WHERE bank_id = $1",
                 [ctx.bank]
               ),
             "#{table} kept rows from the failed retain"
    end

    assert %{rows: [[0]]} =
             SQL.query!(
               Foresight.Repo,
               """
               SELECT count(*) FROM public.memory_unit_entities m
               JOIN public.memory_units u ON u.id = m.memory_unit_id
               WHERE u.bank_id = $1
               """,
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
  # tests above. This pins the outcome, not the mechanism: the Elixir-side uniq
  # and the conflict target each give one row per entity on their own.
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

  defp many_entity_names do
    for n <- 1..@many_entities, do: "Topic #{String.duplicate(<<?a + rem(n, 26)>>, 3)}#{n}"
  end

  defp retain_one(ctx, item) do
    Foresight.retain(ctx, %{"async" => false, "items" => [Map.put(item, "context", "doc")]})
  end

  defp unit_ids_with_content(ctx, content) do
    Foresight.Tenancy.with_tenant_role(ctx, fn ->
      Foresight.Repo.all(
        from(u in MemoryUnit,
          where: u.bank_id == ^ctx.bank and u.content == ^content,
          select: u.id
        ),
        prefix: ctx.prefix
      )
    end)
  end

  defp assert_bounded_many_entity_writes(ctx) do
    names = many_entity_names()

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

  # The bound parameters of each entity-link decrement statement, in order.
  defp capture_link_decrements(fun) do
    owner = self()
    handler = "link-decrements-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:foresight, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          query = metadata[:query] || ""

          if String.starts_with?(query, "UPDATE") and query =~ "unnest(" and
               query =~ "entity_links" do
            send(owner, {:link_decrement, metadata[:params]})
          end
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    drain_link_decrements([])
  end

  defp drain_link_decrements(acc) do
    receive do
      {:link_decrement, params} -> drain_link_decrements([params | acc])
    after
      0 -> Enum.reverse(acc)
    end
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
