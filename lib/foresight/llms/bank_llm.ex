defmodule Foresight.LLMs.BankLLM do
  @moduledoc """
  The LLM a bank's own settings choose for one pipeline role.

  A bank may carry its own LLM settings in its resolved config (bank, tenant and
  global config layers): `llm_provider`, `llm_model`, `llm_base_url`, `llm_api_key`,
  and per-role variants (`llm_reflect_*`, `llm_extract_*`, `llm_judge_*`). A host
  that bills each tenant on its own key ("bring your own key") sets the key on the
  tenant's banks. Every LLM call a bank causes must then use it: reflect and its
  answer check, retain's fact and entity extraction, and consolidation.

  `resolve/4` is the one rule for all of them. The bank's settings win over the
  server's for the role; a role-specific setting wins over the generic one. "The
  server's" means the provider and options the call would otherwise use: the
  engine configuration, or options the caller passed explicitly.

  ## Where a bank's calls go

  - A bank that sets only a key uses it on the server's provider and endpoint.
  - A bank that names its own provider leaves the server's endpoint, model and key
    behind: it gets its own `llm_base_url` and `llm_model` if it sets them, and that
    provider's defaults otherwise.
  - A bank that sets its own base URL keeps the server's provider and model.

  ## A server key never follows a bank

  When a bank moves the endpoint (its own provider or base URL) without bringing a
  key, the result carries `api_key: nil` and `key_source: "none"`. A nil here only
  blocks the server's configured options; llm_core providers would still fall back
  to their own credentials (`OPENAI_API_KEY`, application config) for a call without
  a key. So the adapter, `Foresight.LLMs.LlmCore`, refuses such a call before it is
  sent unless the provider sends no key at all (Ollama). It also refuses a bank's key
  on a provider that ignores per-call keys, because the call would be paid with the
  server's credential while the bank believes its own key pays.

  The result names where the key came from, `"bank"`, `"server"` or `"none"`; the
  adapter records on each usage entry, as `"key_source"`, what was actually sent.

  Roles without settings of their own: consolidation and entity extraction use the
  `llm_extract_*` settings (they are the same structured-JSON work as fact
  extraction, which the server also gives one model).
  """

  @type role :: :reflect | :extract | :consolidate | :entity | :judge
  @type key_source :: String.t()
  @type resolved :: %{provider: term() | nil, provider_opts: keyword(), key_source: key_source()}

  @fields [provider: "provider", model: "model", base_url: "base_url", api_key: "api_key"]

  # The options that say where a call goes and who pays for it. A bank naming its
  # own provider replaces all of them; nil blocks the server's engine-level value
  # (the adapter drops nils after merging, so the provider's default applies).
  @endpoint_keys [:base_url, :model, :api_key]

  @doc """
  Applies the bank's settings for `role` over the server's `provider` and
  `provider_opts`. `config` is the bank's resolved runtime config (`%{}` when none).
  """
  @spec resolve(map() | nil, role(), term() | nil, keyword() | nil) :: resolved()
  def resolve(config, role, server_provider, server_opts) do
    config = config || %{}
    server_opts = server_opts || []
    bank = bank_settings(config, role)

    own_provider? = Keyword.has_key?(bank, :provider)
    moved? = own_provider? or Keyword.has_key?(bank, :base_url)

    base =
      if own_provider? do
        Keyword.merge(
          Keyword.drop(server_opts, @endpoint_keys),
          Enum.map(@endpoint_keys, &{&1, nil})
        )
      else
        server_opts
      end

    provider_opts = Keyword.merge(base, Keyword.delete(bank, :provider))

    {provider_opts, key_source} =
      cond do
        Keyword.has_key?(bank, :api_key) -> {provider_opts, "bank"}
        moved? -> {Keyword.put(provider_opts, :api_key, nil), "none"}
        true -> {provider_opts, "server"}
      end

    %{
      provider: Keyword.get(bank, :provider, server_provider),
      provider_opts: provider_opts,
      key_source: key_source
    }
  end

  @doc "The bank's own settings for `role`, only those it actually sets."
  @spec bank_settings(map(), role()) :: keyword()
  def bank_settings(config, role) do
    prefix = role_prefix(role)

    Enum.flat_map(@fields, fn {key, field} ->
      case present(config["llm_#{prefix}_#{field}"]) || present(config["llm_#{field}"]) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  defp role_prefix(:extract), do: "extract"
  defp role_prefix(:consolidate), do: "extract"
  defp role_prefix(:entity), do: "extract"
  defp role_prefix(:judge), do: "judge"
  defp role_prefix(_reflect), do: "reflect"

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      _ -> value
    end
  end

  defp present(nil), do: nil
  defp present(value), do: value
end
