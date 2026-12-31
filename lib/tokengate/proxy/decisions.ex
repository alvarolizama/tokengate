defmodule Tokengate.Proxy.Decisions do
  @moduledoc """
  The decisions service: one public contract, two wire shapes.

  `post/4` is the adapter_fun behind `POST /v1/decisions`. The provider's
  `decisions_shape` (Catalog) picks the wire:

    * `:openai` (default) — the request IS the wire: passthrough to
      `{base}` + the path `ProviderPaths` resolves for `:decisions`
      (OpenAI, Fireworks, Vercel AI Gateway…).
    * `:systemone` — the request translates through
      `Tokengate.Proxy.DecisionsTranslator` and posts to the provider's
      System One endpoint (TypeSafe's `/systemone`, OpenRouter's absolute
      alpha URL, Alibaba Token Plan's `/compatible-mode/v1/systemone`…).
      One translation covers every System One speaker: they all share the
      same envelope.

  A key the catalog has no entry for (a CUSTOM row — an oMLX host serves
  its decision model at `/v1/systemone`) declares its wire with the
  decisions path: `/systemone` means System One (`systemone?/1`). An
  operator can also declare the wire EXPLICITLY on the row
  (`providers.decisions_shape`), which wins over code and path alike — see
  the `systemone?/1` precedence.

  Error classification stays in `ProviderAdapter` via `OpenAIAdapter`, so
  the fallback matrix treats a decisions attempt like any other service.

  NOTE: `post/4` bypasses `ProviderAdapter.dispatch/1` on purpose — the
  decisions surface has ONE implementation for every OpenAI-dialect provider
  (the path is all that varies, and `ProviderPaths` owns it) and ONE
  translator for every System One speaker. The day a dialect needs its own
  decisions wire, this is the module that grows the branch — and the two
  knobs it reads are `Catalog.decisions_shape/1` and `ProviderPaths`.
  """

  alias Tokengate.Proxy.{DecisionsTranslator, OpenAIAdapter}
  alias Tokengate.Providers.{Catalog, ProviderPaths}

  @doc """
  POSTs one decisions request upstream, translating when the provider's
  wire is System One. Same result tuples as `OpenAIAdapter.service_post/5`.
  """
  @spec post(map(), map(), map(), keyword()) ::
          {:ok, map(), latency_ms :: non_neg_integer(),
           resp_headers :: [{String.t(), String.t()}]}
          | {:error, Tokengate.Proxy.ProviderAdapter.failure_reason(),
             status :: non_neg_integer() | nil, error_message :: String.t() | nil}
  def post(provider, credential, payload, opts) do
    result =
      if systemone?(provider) do
        DecisionsTranslator.post_systemone(provider, credential, payload, opts)
      else
        OpenAIAdapter.service_post(provider, credential, :decisions, payload, opts)
      end

    explain_dashscope_systemone_404(result, provider)
  end

  @doc """
  POSTs one decisions request upstream when the CLIENT spoke System One
  (`POST /v1/systemone`). Same rule both ways: the provider's wire decides
  whether a translation is needed — passthrough to a System One speaker,
  `DecisionsTranslator.post_decisions/4` to an OpenAI Decisions speaker.
  """
  @spec post(:systemone, map(), map(), map(), keyword()) ::
          {:ok, map(), latency_ms :: non_neg_integer(),
           resp_headers :: [{String.t(), String.t()}]}
          | {:error, Tokengate.Proxy.ProviderAdapter.failure_reason(),
             status :: non_neg_integer() | nil, error_message :: String.t() | nil}
  def post(:systemone, provider, credential, payload, opts) do
    result =
      if systemone?(provider) do
        OpenAIAdapter.service_post(provider, credential, :decisions, payload, opts)
      else
        DecisionsTranslator.post_decisions(provider, credential, payload, opts)
      end

    explain_dashscope_systemone_404(result, provider)
  end

  @doc """
  `true` when `provider` speaks the System One wire on the decisions surface.

  The precedence, highest first:

    1. **the row's explicit value** — `providers.decisions_shape`
       (`"systemone"` | `"openai"`, set from the Capacidades modal). What the
       operator declared wins over everything else, code included: it is the
       only knob that describes the server actually in front of them.
    2. **the catalog code** — `Catalog.decisions_shape/1` for the provider's
       key. A builtin's shape is code, not row data.
    3. **the decisions path** — only for a key the catalog has no
       customization entry for (a CUSTOM row, such as an oMLX host): a
       resolved path ending in `/systemone` is the System One wire, anything
       else is the OpenAI passthrough.
  """
  @spec systemone?(map()) :: boolean()
  def systemone?(provider) do
    case row_shape(provider) do
      "systemone" -> true
      "openai" -> false
      _ -> shape_from_code_or_path?(provider)
    end
  end

  # Tier 2 + 3: the catalog code, then the path when (and only when) the key
  # has no customization entry.
  defp shape_from_code_or_path?(provider) do
    key = Map.get(provider, :key) || Map.get(provider, "key")

    case Catalog.decisions_shape(key) do
      :systemone -> true
      :openai -> Catalog.customization(key) == nil and systemone_path?(provider)
    end
  end

  # Tier 1: what the row declares, atom or string — the routing cache hands
  # plain maps with string keys, the schema struct uses atom keys.
  defp row_shape(provider) do
    wrap = fn value ->
      case value do
        shape when shape in ["systemone", :systemone] -> "systemone"
        shape when shape in ["openai", :openai] -> "openai"
        _ -> nil
      end
    end

    wrap.(Map.get(provider, :decisions_shape)) || wrap.(Map.get(provider, "decisions_shape"))
  end

  defp systemone_path?(provider) do
    case ProviderPaths.resolve(provider, :decisions) do
      nil -> false
      path -> String.ends_with?(path, "/systemone")
    end
  end

  # DashScope hosts `/systemone` (`decision-model`) on Model Studio workspace
  # domains (`*.maas.aliyuncs.com`), while the legacy `dashscope-intl`/`dashscope`
  # domains answer an empty HTTP 404 (measured live). Keep the upstream reason
  # and status untouched, but make the 404 body actionable instead of blank.
  defp explain_dashscope_systemone_404({:error, reason, 404, _msg} = error, provider) do
    if dashscope_non_workspace_base?(provider) and systemone_path?(provider) do
      {:error, reason, 404,
       "DashScope /systemone (decision-model) is not hosted on this base_url (upstream HTTP 404). " <>
         "Point the provider base_url to your Model Studio workspace URL " <>
         "(e.g. https://<WorkspaceId>.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1, " <>
         "or the matching regional *.maas.aliyuncs.com host), or set the Decisions override " <>
         "in Capabilities to the full https://.../compatible-mode/v1/systemone URL."}
    else
      error
    end
  end

  defp explain_dashscope_systemone_404(result, _provider), do: result

  defp dashscope_non_workspace_base?(provider) do
    dialect = Map.get(provider, :dialect) || Map.get(provider, "dialect")
    base = Map.get(provider, :base_url) || Map.get(provider, "base_url") || ""

    dialect in ["dashscope", :dashscope] and is_binary(base) and
      not String.contains?(base, "maas.aliyuncs.com") and
      not String.contains?(base, "qwencloudapi.com")
  end
end
