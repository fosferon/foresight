defmodule Foresight.Storage.EntityLinkUpsertTest do
  @moduledoc """
  Guards the consumer side of the entity-link upsert against a probe repo: the
  rows reach the database a chunk at a time, in canonical pair order across the
  whole batch of units, and the upsert never holds more than about one chunk of
  them. The pair generator's own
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
    # chunk number stored under :probe_fail_on, if any. Every row's
    # {source, target, weight} is kept under :probe_rows.
    def insert_all(EntityLink, rows, opts) do
      chunk = Process.get(:probe_chunks, 0) + 1
      Process.put(:probe_chunks, chunk)

      :erlang.garbage_collect()
      {:memory, heap} = Process.info(self(), :memory)
      first = hd(rows)

      Process.put(
        :probe_rows,
        Process.get(:probe_rows, []) ++
          Enum.map(rows, &{&1.source_entity_id, &1.target_entity_id, &1.weight})
      )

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
    Process.delete(:probe_rows)
    :ok
  end

  defp ids(n), do: Enum.map(1..n, &String.pad_leading(Integer.to_string(&1), 5, "0"))

  test "writes 1,000-row chunks in canonical order and returns the total" do
    # 60 entities: 1,770 pairs, so two chunks.
    assert {:ok, 1_770} =
             StorageEcto.upsert_entity_links(ProbeRepo, "bank", [Enum.shuffle(ids(60))], [])

    assert_received {:chunk, 1, 1_000, {"00001", "00002"}, _heap, opts}
    assert opts[:conflict_target] == [:bank_id, :source_entity_id, :target_entity_id, :link_type]

    # An existing link gains the row's weight: the number of the batch's units
    # the pair occurs in.
    assert %Ecto.Query{} = opts[:on_conflict]
    assert inspect(opts[:on_conflict]) =~ "EXCLUDED.weight"
    assert Enum.all?(Process.get(:probe_rows), fn {_, _, weight} -> weight == 1 end)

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
      StorageEcto.upsert_entity_links(ProbeRepo, "bank", [ids(1_500)], [])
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
      StorageEcto.upsert_entity_links(ProbeRepo, "bank", [ids(60)], [])
    end

    assert_received {:chunk, 1, 1_000, _, _, _}
    refute_received {:chunk, 2, _, _, _, _}
  end

  # A batch of several units writes one canonical sequence, not one per unit:
  # every row sorts after the one before it across chunk boundaries, so the
  # batch locks links in the same order as any other retain or retraction. A
  # pair shared by k units is one row of weight k.
  test "a batch of units writes one canonical sequence with per-pair unit counts" do
    high = Enum.map(41..80, &String.pad_leading(Integer.to_string(&1), 5, "0"))
    low = ids(40)
    shared = ["00001", "00002", "00079", "00080"]

    # 780 + 780 + 6 pairs, two of them (00001-00002 and 00079-00080) shared.
    assert {:ok, written} =
             StorageEcto.upsert_entity_links(ProbeRepo, "bank", [high, low, shared], [])

    rows = Process.get(:probe_rows)
    keys = Enum.map(rows, fn {source, target, _} -> {source, target} end)

    assert written == length(rows)
    assert keys == Enum.sort(keys)
    assert keys == Enum.uniq(keys)
    assert length(rows) == 780 + 780 + 6 - 2

    weights = Map.new(rows, fn {source, target, weight} -> {{source, target}, weight} end)
    assert weights[{"00001", "00002"}] == 2
    assert weights[{"00079", "00080"}] == 2
    assert weights[{"00001", "00079"}] == 1
    assert weights[{"00041", "00042"}] == 1

    assert_received {:chunk, 1, 1_000, {"00001", "00002"}, _, _}
    assert_received {:chunk, 2, 564, _, _, _}
  end
end
