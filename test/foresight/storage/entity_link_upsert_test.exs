defmodule Foresight.Storage.EntityLinkUpsertTest do
  @moduledoc """
  Guards the consumer side of the entity-link upsert against a probe repo: the
  rows reach the database a chunk at a time, in canonical pair order, and the
  upsert never holds more than about one chunk of them. The pair generator's own
  laziness is pinned in CanonicalPairStreamTest; this pins that the upsert does
  not undo it by mapping or chunking eagerly.
  """
  use ExUnit.Case, async: true

  alias Foresight.Schemas.EntityLink
  alias Foresight.Storage.Ecto, as: StorageEcto

  defmodule ProbeRepo do
    @moduledoc false

    # Records each chunk's size, first pair and the caller's live heap (after a
    # full collection, so only data still referenced counts), and raises on the
    # chunk number stored under :probe_fail_on, if any.
    def insert_all(EntityLink, rows, opts) do
      chunk = Process.get(:probe_chunks, 0) + 1
      Process.put(:probe_chunks, chunk)

      :erlang.garbage_collect()
      {:memory, heap} = Process.info(self(), :memory)
      first = hd(rows)

      send(
        self(),
        {:chunk, chunk, length(rows), {first.source_entity_id, first.target_entity_id}, heap,
         Keyword.take(opts, [:conflict_target, :on_conflict])}
      )

      if Process.get(:probe_fail_on) == chunk, do: raise("chunk #{chunk} failed")

      {length(rows), nil}
    end
  end

  setup do
    Process.delete(:probe_chunks)
    Process.delete(:probe_fail_on)
    :ok
  end

  defp ids(n), do: Enum.map(1..n, &String.pad_leading(Integer.to_string(&1), 5, "0"))

  test "writes 1,000-row chunks in canonical order and returns the total" do
    # 60 entities: 1,770 pairs, so two chunks.
    assert {:ok, 1_770} =
             StorageEcto.upsert_entity_links(ProbeRepo, "bank", Enum.shuffle(ids(60)), [])

    assert_received {:chunk, 1, 1_000, {"00001", "00002"}, _heap, opts}
    assert opts[:conflict_target] == [:bank_id, :source_entity_id, :target_entity_id, :link_type]
    assert [inc: [weight: 1], set: [updated_at: %DateTime{}]] = opts[:on_conflict]

    # Source "00001" owns 59 pairs, "00002" 58, ...; sources up to "00020" own
    # 990, so the 1,001st pair is the 11th of source "00021".
    assert_received {:chunk, 2, 770, {"00021", "00032"}, _heap, _opts}
    refute_received {:chunk, 3, _, _, _, _}
  end

  # 1,500 entities have 1,124,250 pairs. Built eagerly, their row maps take
  # hundreds of megabytes; streamed, the live heap at each insert holds the ids
  # and one 1,000-row chunk, well under a megabyte. The 32 MB bound leaves a
  # wide margin on both sides.
  test "holds about one chunk of rows, not every pair" do
    :erlang.garbage_collect()
    {:memory, baseline} = Process.info(self(), :memory)
    Process.put(:probe_fail_on, 2)

    assert_raise RuntimeError, "chunk 2 failed", fn ->
      StorageEcto.upsert_entity_links(ProbeRepo, "bank", ids(1_500), [])
    end

    assert_received {:chunk, 1, 1_000, _first, heap_1, _opts}
    assert_received {:chunk, 2, 1_000, _first2, heap_2, _opts2}
    refute_received {:chunk, 3, _, _, _, _}

    for heap <- [heap_1, heap_2] do
      assert heap - baseline < 32 * 1024 * 1024,
             "upsert held #{div(heap - baseline, 1024)} KB of rows at an insert"
    end
  end

  test "a failing chunk stops the write: no later chunk is attempted" do
    Process.put(:probe_fail_on, 1)

    assert_raise RuntimeError, "chunk 1 failed", fn ->
      StorageEcto.upsert_entity_links(ProbeRepo, "bank", ids(60), [])
    end

    assert_received {:chunk, 1, 1_000, _, _, _}
    refute_received {:chunk, 2, _, _, _, _}
  end
end
