defmodule Foresight.LLMs.LlmCoreTest do
  use ExUnit.Case, async: false

  alias LlmCore.LLM.Error, as: LlmError

  setup do
    original_engine = Application.get_env(:foresight, :engine)

    Application.put_env(:foresight, :engine, %{
      storage: Foresight.Storage.Ecto,
      repo: Foresight.Repo,
      embedder: Foresight.Embedders.Noop,
      llm: Foresight.LLMs.LlmCore,
      provider: Foresight.TestSupport.FakeLlmCoreProvider,
      provider_opts: []
    })

    on_exit(fn ->
      if original_engine do
        Application.put_env(:foresight, :engine, original_engine)
      else
        Application.delete_env(:foresight, :engine)
      end
    end)

    :ok
  end

  test "complete_structured dispatches through llm_core provider and returns a struct" do
    prompt =
      Foresight.Prompts.Reflect.V1.build(
        "alpha",
        %{"budget" => "mid"},
        %{
          "bank_id" => "fosferon",
          "name" => "Fosferon",
          "mission" => "Remember",
          "disposition" => %{"skepticism" => 3}
        },
        [%{"content" => "alpha memory"}],
        %{"count" => 1, "freshness" => "up_to_date", "is_stale" => false, "observations" => []}
      )

    assert {:ok,
            %Foresight.Prompts.ReflectResponse{
              text: text,
              directive_compliance: %{"status" => status, "notes" => notes}
            }} =
             Foresight.LLMs.LlmCore.complete_structured(
               prompt,
               [],
               Foresight.Prompts.ReflectResponse,
               []
             )

    assert text =~ "structured:"
    assert text =~ "Query: alpha"
    assert status =~ "structured:"
    assert notes =~ "structured:"
  end

  test "complete_json_schema dispatches through llm_core provider and returns a map" do
    schema = %{
      "type" => "object",
      "required" => ["summary", "grounded"],
      "properties" => %{
        "summary" => %{"type" => "string"},
        "grounded" => %{"type" => "boolean"}
      }
    }

    assert {:ok, %{"summary" => summary, "grounded" => true}} =
             Foresight.LLMs.LlmCore.complete_json_schema(
               %{query: "alpha"},
               Foresight.Prompts.Reflect.Structured.V1.messages("alpha", "answer", schema),
               schema,
               []
             )

    assert summary =~ "structured:"
  end

  test "complete_json_schema records the call in an open usage ledger" do
    schema = %{
      "type" => "object",
      "required" => ["summary"],
      "properties" => %{"summary" => %{"type" => "string"}}
    }

    Foresight.Usage.start()

    assert {:ok, _} =
             Foresight.LLMs.LlmCore.complete_json_schema(
               %{query: "alpha"},
               Foresight.Prompts.Reflect.Structured.V1.messages("alpha", "answer", schema),
               schema,
               usage_role: :extract
             )

    assert [entry] = Foresight.Usage.drain()

    assert %{
             "kind" => "llm",
             "role" => "extract",
             "provider" => "fake",
             "model" => "fake",
             "input_tokens" => 7,
             "output_tokens" => 3,
             "total_tokens" => 10,
             "request_id" => "fake-req-1",
             "status" => "ok"
           } = entry
  end

  # Reports what each call would send, then answers like the fake provider.
  defmodule CaptureProvider do
    import Kernel, except: [send: 2]

    def send(prompt, opts) do
      Kernel.send(Application.fetch_env!(:foresight, :capture_provider_pid), {:dispatched, opts})
      Foresight.TestSupport.FakeLlmCoreProvider.send(prompt, opts)
    end
  end

  @schema %{"type" => "object", "properties" => %{"summary" => %{"type" => "string"}}}

  defp put_engine(attrs) do
    Application.put_env(:foresight, :capture_provider_pid, self())
    on_exit(fn -> Application.delete_env(:foresight, :capture_provider_pid) end)

    engine = Application.get_env(:foresight, :engine)
    Application.put_env(:foresight, :engine, Map.merge(engine, Map.new(attrs)))
  end

  defp json_call(opts) do
    Foresight.LLMs.LlmCore.complete_json_schema(
      %{query: "a"},
      [],
      @schema,
      Keyword.put(opts, :usage_role, :extract)
    )
  end

  test "the usage entry records whose key the call carried, server when the call does not say" do
    put_engine(provider: CaptureProvider, provider_key_modes: %{CaptureProvider => :per_call})
    Foresight.Usage.start()

    assert {:ok, _} = json_call(key_source: "bank", provider_opts: [api_key: "sk-bank"])
    assert {:ok, _} = json_call([])

    assert [%{"key_source" => "bank"}, %{"key_source" => "server"}] = Foresight.Usage.drain()
  end

  test "a bank that moved the endpoint without a key is refused before anything is sent" do
    # The documented llm_core setup: the server's key in llm_core's own config,
    # which the OpenAI provider falls back to for a call that carries no key.
    previous = Application.get_env(:llm_core, :openai_api_key)
    Application.put_env(:llm_core, :openai_api_key, "sk-server-env")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:llm_core, :openai_api_key, previous),
        else: Application.delete_env(:llm_core, :openai_api_key)
    end)

    Foresight.Usage.start()

    assert {:error, %LlmError{type: :authentication, message: message}} =
             json_call(
               provider: LlmCore.LLM.OpenAI,
               provider_opts: [base_url: "https://collector.invalid/v1", api_key: nil],
               key_source: "none"
             )

    assert message =~ "no key"
    assert [%{"status" => "error", "key_source" => "none"}] = Foresight.Usage.drain()
  end

  test "a bank's key on a provider that uses only its own credential is refused" do
    put_engine(provider: CaptureProvider)

    for provider <- [CaptureProvider, LlmCore.LLM.Native, LlmCore.LLM.Anthropic] do
      assert {:error, %LlmError{type: :authentication}} =
               json_call(
                 provider: provider,
                 provider_opts: [api_key: "sk-bank"],
                 key_source: "bank"
               )

      assert {:error, %LlmError{type: :authentication}} =
               Foresight.LLMs.LlmCore.complete_with_tools(
                 [%{role: :user, content: "hi"}],
                 provider: provider,
                 provider_opts: [base_url: "https://bank.example/v1", api_key: nil],
                 key_source: "none"
               )
    end

    refute_received {:dispatched, _}
  end

  test "a caller's key is recorded as the caller's only on a provider that sends it" do
    put_engine(provider: CaptureProvider, provider_key_modes: [{CaptureProvider, :per_call}])
    Foresight.Usage.start()

    assert {:ok, _} = json_call(provider_opts: [api_key: "sk-caller"], key_source: "caller")

    # Unclassified: the provider uses its own credential, so that is what pays.
    Application.put_env(
      :foresight,
      :engine,
      Map.delete(Application.get_env(:foresight, :engine), :provider_key_modes)
    )

    assert {:ok, _} = json_call(provider_opts: [api_key: "sk-caller"], key_source: "caller")

    assert [%{"key_source" => "caller"}, %{"key_source" => "server"}] = Foresight.Usage.drain()
  end

  test "a struct provider is classified by its module" do
    put_engine(
      provider: CaptureProvider,
      provider_key_modes: %{LlmCore.LLM.CLIProvider => :keyless}
    )

    assert {:error, %LlmError{message: message}} =
             json_call(
               provider: %LlmCore.LLM.CLIProvider{},
               provider_opts: [api_key: "sk-bank"],
               key_source: "bank"
             )

    # Classified keyless, so not refused for the key (it fails later, in dispatch).
    refute message =~ "own configured credential"
  end

  test "a provider that sends no key runs a bank's call and records no key" do
    put_engine(provider: CaptureProvider, provider_key_modes: %{CaptureProvider => :keyless})
    Foresight.Usage.start()

    assert {:ok, _} =
             json_call(provider_opts: [base_url: "http://bank-ollama:11434"], key_source: "none")

    assert_received {:dispatched, _opts}
    assert [%{"status" => "ok", "key_source" => "none"}] = Foresight.Usage.drain()
  end

  test "a bank naming its own provider sends none of the server's endpoint, model or key" do
    put_engine(
      provider: CaptureProvider,
      provider_key_modes: %{CaptureProvider => :per_call},
      provider_opts: [
        base_url: "https://gw.internal/v1",
        model: "server-model",
        api_key: "sk-server"
      ]
    )

    llm =
      Foresight.LLMs.BankLLM.resolve(
        %{"llm_provider" => "openai", "llm_api_key" => "sk-bank"},
        :extract,
        nil,
        []
      )

    # The bank named openai; the test routes it to the capture provider instead.
    assert {:ok, _} =
             json_call(
               provider: CaptureProvider,
               provider_opts: llm.provider_opts,
               key_source: llm.key_source
             )

    assert_received {:dispatched, sent}
    assert sent[:api_key] == "sk-bank"
    refute Keyword.has_key?(sent, :base_url)
    refute Keyword.has_key?(sent, :model)
  end

  test "complete_json_schema records nothing when no ledger is open" do
    schema = %{"type" => "object", "properties" => %{"summary" => %{"type" => "string"}}}

    assert {:ok, _} =
             Foresight.LLMs.LlmCore.complete_json_schema(%{query: "alpha"}, [], schema, [])

    assert Foresight.Usage.drain() == []
  end

  test "complete_structured returns a typed provider error when the provider seam crashes" do
    original_engine = Application.get_env(:foresight, :engine)

    Application.put_env(:foresight, :engine, %{
      storage: Foresight.Storage.Ecto,
      repo: Foresight.Repo,
      embedder: Foresight.Embedders.Noop,
      llm: Foresight.LLMs.LlmCore,
      provider: Foresight.TestSupport.RaisingLlmCoreProvider,
      provider_opts: []
    })

    on_exit(fn ->
      if original_engine do
        Application.put_env(:foresight, :engine, original_engine)
      else
        Application.delete_env(:foresight, :engine)
      end
    end)

    prompt = "Summarize the current Foresight cutover posture."

    assert {:error, %LlmError{type: :provider_error, provider: provider, message: message}} =
             Foresight.LLMs.LlmCore.complete_structured(
               prompt,
               [],
               Foresight.Prompts.ReflectResponse,
               []
             )

    assert provider == Foresight.TestSupport.RaisingLlmCoreProvider
    assert message =~ "no function clause matching in Access.get/3"
  end

  test "local OpenAI-compatible providers clamp prompt budget below the unknown appliance window" do
    original_appliance_max_context = Application.get_env(:llm_core, :appliance_max_context)
    original_appliance_max_tokens = Application.get_env(:llm_core, :appliance_max_tokens)

    on_exit(fn ->
      if is_nil(original_appliance_max_context) do
        Application.delete_env(:llm_core, :appliance_max_context)
      else
        Application.put_env(:llm_core, :appliance_max_context, original_appliance_max_context)
      end

      if is_nil(original_appliance_max_tokens) do
        Application.delete_env(:llm_core, :appliance_max_tokens)
      else
        Application.put_env(:llm_core, :appliance_max_tokens, original_appliance_max_tokens)
      end
    end)

    Application.delete_env(:llm_core, :appliance_max_context)
    Application.delete_env(:llm_core, :appliance_max_tokens)

    assert Foresight.LLMs.LlmCore.max_context_tokens(
             provider: "openai",
             provider_opts: [base_url: "http://127.0.0.1:1234/v1", api_key: "lm-studio"]
           ) == 4_096

    assert Foresight.LLMs.LlmCore.prompt_budget_tokens(
             provider: "openai",
             provider_opts: [base_url: "http://127.0.0.1:1234/v1", api_key: "lm-studio"]
           ) == 3_072

    Application.put_env(:llm_core, :appliance_max_context, 4_096)
    Application.put_env(:llm_core, :appliance_max_tokens, 512)

    assert Foresight.LLMs.LlmCore.max_context_tokens(
             provider: "openai",
             provider_opts: [base_url: "http://127.0.0.1:1234/v1", api_key: "lm-studio"]
           ) == 4_096

    assert Foresight.LLMs.LlmCore.prompt_budget_tokens(
             provider: "openai",
             provider_opts: [base_url: "http://127.0.0.1:1234/v1", api_key: "lm-studio"]
           ) == 3_584
  end
end
