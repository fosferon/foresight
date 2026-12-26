defmodule Foresight.LLMs.BankLLMTest do
  use ExUnit.Case, async: true

  alias Foresight.LLMs.BankLLM

  @server_opts [
    model: "server-model",
    base_url: "https://server.example/v1",
    api_key: "sk-server"
  ]

  test "a bank with no LLM settings keeps the server's, and says the key is the server's" do
    assert %{provider: "openai", provider_opts: @server_opts, key_source: "server"} =
             BankLLM.resolve(%{}, :extract, "openai", @server_opts)

    assert %{provider_opts: @server_opts, key_source: "server"} =
             BankLLM.resolve(nil, :consolidate, "openai", @server_opts)
  end

  test "a bank's own key replaces the server's and keeps the server's endpoint" do
    result = BankLLM.resolve(%{"llm_api_key" => "sk-bank"}, :extract, "openai", @server_opts)

    assert result.key_source == "bank"
    assert result.provider == "openai"
    assert result.provider_opts[:api_key] == "sk-bank"
    assert result.provider_opts[:model] == "server-model"
    assert result.provider_opts[:base_url] == "https://server.example/v1"
  end

  test "a role setting wins over the generic one" do
    config = %{
      "llm_api_key" => "sk-generic",
      "llm_extract_api_key" => "sk-extract",
      "llm_model" => "generic-model",
      "llm_extract_model" => "extract-model"
    }

    assert BankLLM.resolve(config, :extract, nil, []).provider_opts[:api_key] == "sk-extract"
    assert BankLLM.resolve(config, :extract, nil, []).provider_opts[:model] == "extract-model"
    assert BankLLM.resolve(config, :reflect, nil, []).provider_opts[:api_key] == "sk-generic"
    assert BankLLM.resolve(config, :reflect, nil, []).provider_opts[:model] == "generic-model"
  end

  test "consolidation and entity extraction use the extract settings" do
    config = %{"llm_extract_api_key" => "sk-extract", "llm_reflect_api_key" => "sk-reflect"}

    for role <- [:consolidate, :entity] do
      assert %{key_source: "bank", provider_opts: opts} = BankLLM.resolve(config, role, nil, [])
      assert opts[:api_key] == "sk-extract"
    end

    # The judge has its own settings; a reflect-only key does not reach it.
    assert BankLLM.resolve(config, :judge, nil, []).key_source == "server"
  end

  test "the server's key never follows a bank to another endpoint" do
    moved_url = %{"llm_base_url" => "https://elsewhere.example/v1"}
    moved_provider = %{"llm_provider" => "anthropic"}

    for config <- [moved_url, moved_provider] do
      result = BankLLM.resolve(config, :extract, "openai", @server_opts)
      assert result.key_source == "none"
      assert Keyword.has_key?(result.provider_opts, :api_key)
      assert result.provider_opts[:api_key] == nil
    end

    assert BankLLM.resolve(moved_provider, :reflect, "openai", @server_opts).provider ==
             "anthropic"
  end

  test "a bank naming its own provider leaves the server's endpoint, model and key behind" do
    result =
      BankLLM.resolve(
        %{"llm_provider" => "openai", "llm_api_key" => "sk-bank"},
        :extract,
        "appliance",
        @server_opts ++ [max_tokens: 900]
      )

    assert result.provider == "openai"
    assert result.key_source == "bank"
    assert result.provider_opts[:api_key] == "sk-bank"
    # nil blocks the server's engine-level value; the adapter then drops it.
    assert Keyword.fetch!(result.provider_opts, :base_url) == nil
    assert Keyword.fetch!(result.provider_opts, :model) == nil
    # Tuning that does not say where the call goes is kept.
    assert result.provider_opts[:max_tokens] == 900

    with_model =
      BankLLM.resolve(
        %{"llm_provider" => "openai", "llm_model" => "bank-model", "llm_api_key" => "sk-bank"},
        :extract,
        "appliance",
        @server_opts
      )

    assert with_model.provider_opts[:model] == "bank-model"
  end

  test "a bank that moves the endpoint and brings its key uses its key there" do
    config = %{"llm_base_url" => "https://elsewhere.example/v1", "llm_api_key" => "sk-bank"}
    result = BankLLM.resolve(config, :reflect, "openai", @server_opts)

    assert result.key_source == "bank"
    assert result.provider_opts[:api_key] == "sk-bank"
    assert result.provider_opts[:base_url] == "https://elsewhere.example/v1"
  end

  test "blank settings count as unset" do
    config = %{"llm_api_key" => "  ", "llm_base_url" => ""}

    assert %{key_source: "server", provider_opts: @server_opts} =
             BankLLM.resolve(config, :extract, "openai", @server_opts)
  end
end
