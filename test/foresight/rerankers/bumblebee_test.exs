defmodule Foresight.Rerankers.BumblebeeTest do
  use ExUnit.Case, async: true

  test "short-circuits on empty candidates without calling the serving" do
    # An empty bank gives no candidates; Bumblebee's tokenizer raises
    # Enum.EmptyError on an empty batch, so the serving must not be reached.
    assert {:ok, []} =
             Foresight.Rerankers.Bumblebee.rerank("query", [],
               reranker_serving_name: :no_such_serving
             )
  end
end
