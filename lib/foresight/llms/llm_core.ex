# This adapter pattern-matches %LlmCore.LLM.Response{} and %LlmCore.LLM.Error{},
# which are compile-time references to an OPTIONAL dependency. Without this guard a
# consumer that does not want llm_core could not compile Foresight at all — the whole
# library failed on one adapter for a backend they had chosen not to use.
#
# Same shape as Foresight.MCP.Server: real module when the dependency is present, a
# stub that fails loudly and legibly when it is not. The stub matters — silently
# returning {:error, ...} would look like an LLM outage rather than a missing dep.
if Code.ensure_loaded?(LlmCore.LLM.Response) do
  defmodule Foresight.LLMs.LlmCore do
    @moduledoc false

    @behaviour Foresight.LLM
    @default_local_max_context 4_096
    @default_local_output_reserve 1_024

    alias Foresight.LLMs.StructuredRecovery
    alias LlmCore.LLM.Error, as: LlmError

    @impl true
    def complete_structured(prompt, messages, response_module, opts) do
      provider_opts = call_provider_opts(opts)

      {provider, provider_opts} =
        resolve_provider_and_opts(
          Keyword.get(opts, :provider) || config(:provider) || llm_core_native(),
          provider_opts,
          {:json_schema, schema_for(response_module)}
        )

      with_key_check(provider, opts, fn opts ->
        prompt_input = if messages == [], do: prompt_messages(prompt), else: messages
        response_format = {:json_schema, schema_for(response_module)}
        provider_call_opts = Keyword.put(provider_opts, :response_format, response_format)

        with {:ok, dispatch_result} <- safe_dispatch(provider, prompt_input, provider_call_opts),
             {:ok, response} <- safe_process_response(provider, dispatch_result, response_format) do
          record_usage(response, provider, opts)
          {:ok, to_struct(response_module, response.structured)}
        else
          # A fenced/loose-JSON body (gpt-oss:20b wraps structured output in ```json)
          # would otherwise hard-fail every caller — including the reflect agentic loop,
          # which then aborts the whole reflect. Best-effort recover into the struct
          # (same fix retain/consolidation already have via the same fix); unrecoverable
          # errors (connection, non-JSON) fall through unchanged.
          {:error, reason} = error ->
            record_usage_error(provider, opts)

            case StructuredRecovery.recover_struct(reason, response_module) do
              {:ok, recovered} -> {:ok, recovered}
              :error -> error
            end
        end
      end)
    end

    # Every call is charged (Foresight.Usage.charge/1): written to the operation's
    # usage ledger when one is open, and always emitted as a [:foresight, :usage,
    # :call] telemetry event, so background work no reply reports is still counted.
    # `:usage_role` names the pipeline stage (extract, consolidate, ...) so
    # consumers can attribute cost per stage.
    # `:key_source` records whose key the call carried: "bank", "server", "caller"
    # (a key the caller passed explicitly) or "none". It is set by
    # with_key_check/3 from what the provider actually sends; a call that did not
    # say records "server".
    defp record_usage(response, _provider, opts) do
      response
      |> Foresight.Usage.llm_entry(Keyword.get(opts, :usage_role))
      |> Map.put("key_source", key_source(opts))
      |> Foresight.Usage.charge()
    end

    defp record_usage_error(provider, opts) do
      provider
      |> Foresight.Usage.llm_error_entry(Keyword.get(opts, :usage_role))
      |> Map.put("key_source", key_source(opts))
      |> Foresight.Usage.charge()
    end

    defp key_source(opts), do: Keyword.get(opts, :key_source) || "server"

    # The engine's provider options under the call's own. A nil the call sets (see
    # Foresight.LLMs.BankLLM) blocks the engine's value; it is then dropped, so the
    # provider applies its own default rather than receiving nil.
    defp call_provider_opts(opts) do
      config(:provider_opts, [])
      |> Keyword.merge(Keyword.get(opts, :provider_opts) || [])
      |> Enum.reject(fn {key, value} ->
        key in [:base_url, :model, :api_key] and is_nil(value)
      end)
    end

    # Which providers send a per-call `api_key`, which send no key at all, and
    # which use only their own configured credential (everything else, including
    # llm_core's Native router and Anthropic). A host can classify its own
    # providers with `engine: [provider_key_modes: %{MyProvider => :per_call}]`.
    @per_call_key_providers [:"Elixir.LlmCore.LLM.OpenAI", :"Elixir.LlmCore.LLM.Appliance"]
    @keyless_providers [:"Elixir.LlmCore.LLM.Ollama"]

    defp key_mode(provider) do
      # A struct provider (llm_core's CLIProvider) is classified by its module.
      provider = if is_struct(provider), do: provider.__struct__, else: provider
      configured = config(:provider_key_modes, %{}) |> Map.new() |> Map.get(provider)

      cond do
        configured in [:per_call, :keyless] -> configured
        provider in @per_call_key_providers -> :per_call
        provider in @keyless_providers -> :keyless
        true -> :own
      end
    end

    # A bank's key must be what pays for its calls, and the server's credential
    # must never go to an endpoint a bank chose. The options cannot guarantee
    # either: a provider that gets no key falls back to its own credential
    # (OPENAI_API_KEY, application config), and some providers ignore a per-call
    # key altogether. So the call is refused before it is sent when the bank moved
    # the endpoint without a key, or brought a key the provider would not use.
    defp with_key_check(provider, opts, fun) do
      case checked_key_source(provider, Keyword.get(opts, :key_source) || "server") do
        {:ok, source} ->
          fun.(Keyword.put(opts, :key_source, source))

        {:error, message} ->
          record_usage_error(provider, opts)
          {:error, LlmError.new(:authentication, message: message, provider: provider)}
      end
    end

    defp checked_key_source(provider, source) when source in ["bank", "none"] do
      case {key_mode(provider), source} do
        {:keyless, _source} ->
          {:ok, "none"}

        {:per_call, "bank"} ->
          {:ok, "bank"}

        {:per_call, "none"} ->
          {:error,
           "the bank sets its own LLM provider or base URL but no key; " <>
             "the server's key is not sent to an endpoint the bank chose"}

        {:own, _source} ->
          {:error,
           "#{inspect(provider)} uses only its own configured credential, so a bank's " <>
             "own LLM settings cannot be honoured on it; use a provider that takes a " <>
             "per-call key (openai, appliance) or ollama, or classify your provider " <>
             "with engine provider_key_modes"}
      end
    end

    # A caller's key on a provider that ignores per-call keys is not what pays: the
    # provider's own credential is, so the entry says so.
    defp checked_key_source(provider, "caller") do
      if key_mode(provider) == :own, do: {:ok, "server"}, else: {:ok, "caller"}
    end

    defp checked_key_source(_provider, source), do: {:ok, source}

    @impl true
    def complete_json_schema(prompt, messages, schema, opts) when is_map(schema) do
      provider_opts = call_provider_opts(opts)

      {provider, provider_opts} =
        resolve_provider_and_opts(
          Keyword.get(opts, :provider) || config(:provider) || llm_core_native(),
          provider_opts,
          {:json_schema, schema}
        )

      with_key_check(provider, opts, fn opts ->
        prompt_input = if messages == [], do: prompt_messages(prompt), else: messages
        response_format = {:json_schema, schema}
        provider_call_opts = Keyword.put(provider_opts, :response_format, response_format)

        with {:ok, dispatch_result} <- safe_dispatch(provider, prompt_input, provider_call_opts),
             {:ok, response} <- safe_process_response(provider, dispatch_result, response_format) do
          record_usage(response, provider, opts)
          {:ok, response.structured}
        else
          {:error, _reason} = error ->
            record_usage_error(provider, opts)
            error
        end
      end)
    end

    @impl true
    def complete_with_tools(messages, opts) do
      provider_opts = call_provider_opts(opts)

      # No response_format for tool-calling — keeps the real (OpenAI/Ollama)
      # provider instead of redirecting local base URLs to the structured-output
      # Appliance provider, which does not do tool-calling.
      {provider, provider_opts} =
        resolve_provider_and_opts(
          Keyword.get(opts, :provider) || config(:provider) || llm_core_native(),
          provider_opts,
          nil
        )

      with_key_check(provider, opts, fn opts ->
        provider_call_opts =
          provider_opts
          |> Keyword.put(:tools, Keyword.get(opts, :tools, []))
          |> maybe_put_opt(:tool_choice, opts[:tool_choice])
          |> maybe_put_opt(:max_tokens, opts[:max_tokens])

        # Charged like the structured calls: reflect's agentic loop runs on this one,
        # and its tokens must reach the ledger and the usage event too.
        case safe_dispatch(provider, messages, provider_call_opts) do
          {:ok, {:ok, %LlmCore.LLM.Response{} = response}} ->
            record_usage(response, provider, opts)
            {:ok, response}

          {:ok, {:error, error}} ->
            record_usage_error(provider, opts)
            {:error, error}

          {:error, error} ->
            record_usage_error(provider, opts)
            {:error, error}
        end
      end)
    end

    defp maybe_put_opt(opts, _key, nil), do: opts
    defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

    def max_context_tokens(opts \\ []) do
      provider_opts = call_provider_opts(opts)

      {provider, provider_opts} =
        resolve_provider_and_opts(
          Keyword.get(opts, :provider) || config(:provider) || llm_core_native(),
          provider_opts,
          :structured_output
        )

      provider_opts[:max_context] ||
        provider_capability(provider, :max_context) ||
        local_provider_fallback_max_context(provider)
    end

    def prompt_budget_tokens(opts \\ []) do
      provider_opts = call_provider_opts(opts)

      {provider, provider_opts} =
        resolve_provider_and_opts(
          Keyword.get(opts, :provider) || config(:provider) || llm_core_native(),
          provider_opts,
          :structured_output
        )

      max_context_tokens =
        provider_opts[:max_context] ||
          provider_capability(provider, :max_context) ||
          local_provider_fallback_max_context(provider)

      output_reserve_tokens =
        Keyword.get(opts, :max_tokens) ||
          provider_opts[:max_tokens] ||
          local_provider_output_reserve(provider)

      case {max_context_tokens, output_reserve_tokens} do
        {max_context, reserve}
        when is_integer(max_context) and max_context > 0 and is_integer(reserve) and reserve > 0 ->
          max(max_context - reserve, div(max_context, 2))

        {max_context, _reserve} when is_integer(max_context) and max_context > 0 ->
          max_context

        _other ->
          nil
      end
    end

    defp prompt_messages(%{contract_version: "reflect.v1"} = prompt),
      do: Foresight.Prompts.Reflect.V1.messages(prompt)

    defp prompt_messages(%{contract_version: "reflect.plan.v1"} = prompt),
      do: Foresight.Prompts.Reflect.Plan.V1.messages(prompt)

    defp prompt_messages(prompt) when is_binary(prompt), do: prompt
    defp prompt_messages(prompt) when is_list(prompt), do: prompt
    defp prompt_messages(prompt), do: inspect(prompt)

    defp schema_for(Foresight.Prompts.ReflectResponse), do: Foresight.Prompts.Reflect.V1.schema()

    defp schema_for(Foresight.Prompts.ReflectPlanResponse),
      do: Foresight.Prompts.Reflect.Plan.V1.schema()

    defp schema_for(_module) do
      %{
        type: "object",
        additionalProperties: true
      }
    end

    defp config(key, default \\ nil) do
      Foresight.Config.get(:engine, key, default)
    end

    defp resolve_provider_and_opts(provider, provider_opts, response_format) do
      provider = normalize_provider(provider, llm_core_native())
      provider = maybe_redirect_local_openai(provider, provider_opts, response_format)
      provider_opts = normalize_provider_opts(provider, provider_opts, response_format)

      {provider, provider_opts}
    end

    defp normalize_provider(nil, default), do: normalize_provider(default, llm_core_native())

    defp normalize_provider(provider, _default) when is_atom(provider), do: provider

    defp normalize_provider(provider, default) when is_binary(provider) do
      case provider do
        "native" ->
          :"Elixir.LlmCore.LLM.Native"

        "openai" ->
          :"Elixir.LlmCore.LLM.OpenAI"

        "ollama" ->
          :"Elixir.LlmCore.LLM.Ollama"

        "appliance" ->
          :"Elixir.LlmCore.LLM.Appliance"

        provider_name ->
          provider_name |> Macro.camelize() |> then(&Module.concat(LlmCore.LLM, &1))
      end
      |> ensure_loaded_provider(default)
    end

    defp normalize_provider(provider, _default), do: provider

    defp ensure_loaded_provider(provider, default) when is_atom(provider) do
      if Code.ensure_loaded?(provider), do: provider, else: default
    end

    defp normalize_provider_opts(provider, provider_opts, _response_format)
         when provider in [:"Elixir.LlmCore.LLM.Appliance", LlmCore.LLM.Appliance] do
      Keyword.update(provider_opts, :base_url, nil, &strip_v1_suffix/1)
    end

    defp normalize_provider_opts(_provider, provider_opts, _response_format), do: provider_opts

    defp maybe_redirect_local_openai(provider, provider_opts, response_format)
         when provider in [:"Elixir.LlmCore.LLM.OpenAI", LlmCore.LLM.OpenAI] and
                not is_nil(response_format) do
      if local_openai_compatible_base_url?(provider_opts[:base_url]) do
        :"Elixir.LlmCore.LLM.Appliance"
      else
        provider
      end
    end

    defp maybe_redirect_local_openai(provider, _provider_opts, _response_format), do: provider

    defp local_openai_compatible_base_url?(base_url) when is_binary(base_url) do
      case URI.parse(base_url) do
        %URI{host: host} when host in ["127.0.0.1", "localhost"] -> true
        _other -> false
      end
    end

    defp local_openai_compatible_base_url?(_base_url), do: false

    defp strip_v1_suffix(base_url) when is_binary(base_url) do
      String.replace_suffix(base_url, "/v1", "")
    end

    defp strip_v1_suffix(base_url), do: base_url

    defp provider_capability(provider, capability) do
      if function_exported?(provider, :capabilities, 0) do
        provider.capabilities()
        |> Map.get(capability)
      end
    end

    defp local_provider_fallback_max_context(provider) do
      if function_exported?(provider, :provider_type, 0) and provider.provider_type() == :local do
        @default_local_max_context
      end
    end

    defp local_provider_output_reserve(provider) do
      if function_exported?(provider, :provider_type, 0) and provider.provider_type() == :local do
        Application.get_env(:llm_core, :appliance_max_tokens, @default_local_output_reserve)
      end
    end

    defp to_struct(module, %{} = value) do
      allowed_keys = module.__struct__() |> Map.keys() |> Enum.reject(&(&1 == :__struct__))

      attrs =
        Enum.reduce(allowed_keys, %{}, fn key, acc ->
          string_key = Atom.to_string(key)

          case Map.fetch(value, string_key) do
            {:ok, field_value} -> Map.put(acc, key, field_value)
            :error -> acc
          end
        end)

      struct(module, attrs)
    end

    defp llm_core_native, do: :"Elixir.LlmCore.LLM.Native"
    defp provider_module, do: :"Elixir.LlmCore.LLM.Provider"
    defp structured_module, do: :"Elixir.LlmCore.Structured"

    defp safe_dispatch(provider, prompt_input, provider_opts) do
      {:ok,
       apply(provider_module(), :dispatch, [
         provider,
         prompt_input,
         provider_opts
       ])}
    rescue
      error ->
        {:error, provider_dispatch_error(provider, error, __STACKTRACE__)}
    catch
      kind, reason ->
        {:error, provider_dispatch_error(provider, {kind, reason}, __STACKTRACE__)}
    end

    defp safe_process_response(provider, dispatch_result, response_format) do
      apply(structured_module(), :process, [dispatch_result, response_format])
    rescue
      error ->
        {:error, provider_dispatch_error(provider, error, __STACKTRACE__)}
    catch
      kind, reason ->
        {:error, provider_dispatch_error(provider, {kind, reason}, __STACKTRACE__)}
    end

    defp provider_dispatch_error(provider, %_{} = error, stacktrace) do
      LlmError.new(:provider_error,
        message: Exception.message(error),
        provider: provider,
        details: %{
          error: inspect(error.__struct__),
          stacktrace: Exception.format_stacktrace(stacktrace)
        }
      )
    end

    defp provider_dispatch_error(provider, reason, stacktrace) do
      LlmError.new(:provider_error,
        message: inspect(reason),
        provider: provider,
        details: %{
          stacktrace: Exception.format_stacktrace(stacktrace)
        }
      )
    end
  end
else
  defmodule Foresight.LLMs.LlmCore do
    @moduledoc false

    @behaviour Foresight.LLM

    @message "Foresight.LLMs.LlmCore requires the optional :llm_core dependency. " <>
               "Add {:llm_core, \"~> 0.9.0\"} to your deps, or configure a different " <>
               "engine[:llm] module."

    @impl true
    def complete_structured(_prompt, _messages, _response_module, _opts),
      do: {:error, Foresight.Error.new(:unavailable, %{message: @message})}

    @impl true
    def complete_json_schema(_prompt, _messages, _schema, _opts),
      do: {:error, Foresight.Error.new(:unavailable, %{message: @message})}

    # complete_with_tools is deliberately NOT defined. It is an optional callback, and
    # Foresight.LLM.supports_tool_calling?/1 dispatches on function_exported?/2 — so
    # omitting it makes reflect fall back to the fixed pipeline rather than attempt an
    # agentic loop against a backend that is not installed.
  end
end
