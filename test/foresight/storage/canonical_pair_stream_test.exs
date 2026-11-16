defmodule Foresight.Storage.CanonicalPairStreamTest do
  @moduledoc """
  Guards the pair generator behind a unit's co-occurrence links. Retain upserts
  one link per unordered pair of the unit's entities inside the tenant write
  transaction, in canonical order so concurrent retains lock rows in the same
  order. The generator must keep that order and must be lazy: a unit with n
  entities has n(n-1)/2 pairs, and holding them all is what made the upsert's
  memory grow with the square of n.
  """
  use ExUnit.Case, async: true

  alias Foresight.Storage.Ecto, as: StorageEcto

  # The eager definition the stream replaced: every pair of the sorted unique
  # ids with source < target, ordered by source and then target.
  defp reference_pairs(ids) do
    ids = ids |> Enum.uniq() |> Enum.sort()
    for source <- ids, target <- ids, source < target, do: {source, target}
  end

  test "yields no pairs for fewer than two distinct ids" do
    assert StorageEcto.canonical_pair_stream([]) |> Enum.to_list() == []
    assert StorageEcto.canonical_pair_stream(["a"]) |> Enum.to_list() == []
    assert StorageEcto.canonical_pair_stream(["a", "a", "a"]) |> Enum.to_list() == []
  end

  test "pairs each id with every greater id, in canonical order" do
    assert StorageEcto.canonical_pair_stream(["c", "a", "b", "a"]) |> Enum.to_list() ==
             [{"a", "b"}, {"a", "c"}, {"b", "c"}]
  end

  test "matches the eager definition, order included, for shuffled ids with repeats" do
    :rand.seed(:exsss, {7, 11, 13})

    for size <- [2, 3, 10, 61, 150] do
      ids = for _ <- 1..size, do: Ecto.UUID.generate()
      input = Enum.shuffle(ids ++ Enum.take_random(ids, div(size, 2)))

      pairs = StorageEcto.canonical_pair_stream(input) |> Enum.to_list()

      assert pairs == reference_pairs(input)
      assert length(pairs) == div(size * (size - 1), 2)
    end
  end

  # 20,000 ids have about 200 million pairs: an eager list of them would not
  # fit in a test's memory or time budget, so taking the first few proves the
  # pairs are produced on demand rather than all at once.
  test "is lazy: the first pairs of a huge unit come without building the rest" do
    ids = Enum.map(1..20_000, &String.pad_leading(Integer.to_string(&1), 5, "0"))

    assert StorageEcto.canonical_pair_stream(ids) |> Enum.take(3) ==
             [{"00001", "00002"}, {"00001", "00003"}, {"00001", "00004"}]

    assert StorageEcto.canonical_pair_stream(ids)
           |> Stream.drop(19_999)
           |> Enum.take(2) == [{"00002", "00003"}, {"00002", "00004"}]
  end

  describe "canonical_pair_counts/1" do
    test "merges several units' pairs into one canonical sequence with unit counts" do
      :rand.seed(:exsss, {3, 5, 8})
      pool = for _ <- 1..40, do: Ecto.UUID.generate()

      for units <- [1, 2, 5, 12] do
        lists =
          for _ <- 1..units do
            unit = Enum.take_random(pool, Enum.random(0..25))
            Enum.shuffle(unit ++ Enum.take(unit, 2))
          end

        counts = StorageEcto.canonical_pair_counts(lists) |> Enum.to_list()
        pairs = Enum.map(counts, &elem(&1, 0))

        expected =
          lists
          |> Enum.flat_map(&reference_pairs/1)
          |> Enum.frequencies()
          |> Enum.sort()

        assert counts == expected
        assert pairs == Enum.sort(pairs)
        assert pairs == Enum.uniq(pairs)
      end
    end

    test "is empty when no unit has two distinct ids" do
      assert StorageEcto.canonical_pair_counts([]) |> Enum.to_list() == []
      assert StorageEcto.canonical_pair_counts([[], ["a"], ["b", "b"]]) |> Enum.to_list() == []
    end

    test "is lazy across units: the first pairs come without building the rest" do
      ids = Enum.map(1..20_000, &String.pad_leading(Integer.to_string(&1), 5, "0"))

      assert StorageEcto.canonical_pair_counts([ids, ids]) |> Enum.take(2) ==
               [{{"00001", "00002"}, 2}, {{"00001", "00003"}, 2}]
    end
  end
end
