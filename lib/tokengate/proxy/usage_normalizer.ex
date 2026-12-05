defmodule Tokengate.Proxy.UsageNormalizer do
  @moduledoc """
  Normalizes provider usage payloads into TokenGate's internal usage shape:

      %{
        prompt_tokens: non_neg_integer,
        completion_tokens: non_neg_integer,
        cache_read_tokens: non_neg_integer,
        cache_creation_tokens: non_neg_integer
      }

  **Semantics**: `prompt_tokens` is the provider's raw total — for
  OpenAI-compatible APIs it INCLUDES cached tokens. `cache_read_tokens` is
  the cached subset of that total (from `prompt_tokens_details.cached_tokens`),
  kept for observability and so `CostCalculator` can price it at the cache
  rate: `(prompt − cached) × input + cached × cache + completion × output`.
  `cache_creation_tokens` mirrors `prompt_tokens_details.cache_write_tokens`
  when the provider reports it (OpenRouter, explicit-caching upstreams);
  0 otherwise. It is a DISTINCT counter, not a subset of `prompt_tokens`:
  `CostCalculator` bills it additively at the lane's optional
  `cache_write_cost_per_million`, never by subtracting it from the prompt.

  Only `:openai` (OpenAI-compatible APIs) is supported. Streaming: the final
  chunk carries `usage` when the request sets
  `stream_options: {include_usage: true}` (the proxy forces it).

  Returns `nil` when the payload contains no usage data.
  """

  @type usage :: %{
          prompt_tokens: non_neg_integer(),
          completion_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_creation_tokens: non_neg_integer()
        }

  @doc """
  Tokens a usage record consumed: `prompt_tokens` + `completion_tokens` +
  `cache_creation_tokens`.

  Cache reads are NOT added again: `prompt_tokens` already includes them
  (see the semantics above). Cache writes are a separate counter, so they
  count. Accepts any map carrying the counters (one request, or the sums of
  a period); a missing counter counts as zero.
  """
  @spec total_tokens(map()) :: non_neg_integer()
  def total_tokens(usage) when is_map(usage) do
    get_int(usage, :prompt_tokens) + get_int(usage, :completion_tokens) +
      get_int(usage, :cache_creation_tokens)
  end

  # Fireworks Serverless response header carrying the cached portion of the
  # input tokens. Caching is on by default for every Serverless model, so the
  # discount applies on every cache hit; without reading this header the
  # saving is invisible in the logs (it looks like full-price input).
  @fireworks_cached_tokens_header "fireworks-cached-prompt-tokens"

  @doc """
  Normalizes a complete (non-streaming) provider response body.

  `resp_headers` (optional) carries the upstream response headers, used to
  recover the cached-prompt-token count on upstreams that report it there
  instead of in the body — Fireworks sets `fireworks-prompt-tokens` and
  `fireworks-cached-prompt-tokens` on every Serverless response, and
  streaming responses carry no `usage` in the chunked body.
  """
  @spec normalize(:openai, map(), [{String.t(), String.t()}] | nil) :: usage() | nil
  def normalize(:openai, %{"usage" => usage}, resp_headers) when is_map(usage) do
    # prompt_tokens stays raw (includes cached tokens) — CostCalculator
    # subtracts the cached subset to price it at the cache rate.
    cached = cached_tokens(usage)
    # OpenRouter (and some explicit-caching providers) report cache WRITES
    # separately — `cache_write_tokens`. Anthropic-style upstreams bill
    # writes at a premium (25–100%), so persisting them lets the calculator
    # charge them when the lane declares `cache_write_cost_per_million`.
    cache_write = get_in_int(usage, ["prompt_tokens_details", "cache_write_tokens"])

    %{
      prompt_tokens: prompt_tokens(usage),
      completion_tokens: completion_tokens(usage),
      # A body-reported cached count wins; headers are the fallback for
      # upstreams that only expose it there (or for streaming).
      cache_read_tokens: max(cached, cached_from_headers(resp_headers)),
      cache_creation_tokens: cache_write
    }
  end

  # Non-OpenAI dialects, and OpenAI-compatible bodies without a `usage`
  # object, yield no usage (the original behaviour).
  def normalize(_provider, _body, _resp_headers), do: nil

  @doc """
  Arity-2 convenience: normalizes without upstream headers.
  """
  @spec normalize(:openai, map()) :: usage() | nil
  def normalize(provider, body), do: normalize(provider, body, nil)

  # Fireworks Serverless reports the cached-prompt-token split in headers:
  #   fireworks-prompt-tokens         — total input tokens
  #   fireworks-cached-prompt-tokens  — the cached portion (billed at a
  #                                     discount, default 50% of input)
  # Reads the cached count only; the total is redundant with the body's
  # `prompt_tokens` and the body is authoritative for the other counters.
  defp cached_from_headers(nil), do: 0

  defp cached_from_headers(headers) when is_list(headers) do
    case List.keyfind(headers, @fireworks_cached_tokens_header, 0) do
      {@fireworks_cached_tokens_header, value} -> parse_int(value)
      _ -> 0
    end
  end

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, _} when n >= 0 -> n
      _ -> 0
    end
  end

  defp parse_int(_), do: 0

  @doc """
  Extracts the cost reported by the provider, if any.

  Checks, in order of preference:
    1. Body: `buyer_cost_micro` (`usage.buyer_cost_micro` or top-level) — micro-USD
       charged to the buyer (e.g. SurplusIntelligence), which supersedes raw
       upstream `usage.cost` when both are present.
    2. Headers: `x-si-buyer-cost-micro` (SurplusIntelligence, micro-USD)
    3. Body: `usage.cost`, `cost`, `usage.cost_usd`, or `cost_usd` (OpenRouter / OpenAI-compatible)
    4. Headers: `x-litellm-response-cost` (LiteLLM proxy, USD)

  Returns a `Decimal.t()` or `nil` when the provider doesn't report a cost.

  ## The `resp_headers` argument

  Pass the upstream's HTTP response headers (as a list of `{binary, binary}`
  tuples, lowercase keys). When `nil`, only the body is searched — matching
  the original behaviour before header support was added.
  """
  @spec extract_reported_cost(:openai, map(), [{String.t(), String.t()}] | nil) ::
          Decimal.t() | nil
  def extract_reported_cost(provider, body, resp_headers \\ nil)

  def extract_reported_cost(:openai, body, resp_headers) when is_map(body) do
    buyer_micro =
      map_get_in(body, ["usage", "buyer_cost_micro"]) ||
        Map.get(body, "buyer_cost_micro")

    body_cost =
      map_get_in(body, ["usage", "cost"]) ||
        Map.get(body, "cost") ||
        map_get_in(body, ["usage", "cost_usd"]) ||
        Map.get(body, "cost_usd")

    micro_to_decimal(buyer_micro) ||
      extract_micro_header_cost(resp_headers) ||
      to_decimal(body_cost) ||
      extract_header_cost(resp_headers)
  end

  def extract_reported_cost(:openai, _body, resp_headers) do
    extract_micro_header_cost(resp_headers) || extract_header_cost(resp_headers)
  end

  def extract_reported_cost(_provider, _body, _resp_headers), do: nil

  # Extracts cost from LiteLLM / SurplusIntelligence proxy response headers.
  # - `x-si-buyer-cost-micro`: integer micro-USD charged to the buyer (e.g. "17" -> $0.000017)
  # - `x-litellm-response-cost`: USD float string (e.g. "4.608e-05")
  # Returns nil when the header is absent or unparseable.
  @litellm_cost_header "x-litellm-response-cost"
  @si_buyer_cost_micro_header "x-si-buyer-cost-micro"
  @micro_divisor Decimal.new(1_000_000)

  defp extract_micro_header_cost(nil), do: nil

  defp extract_micro_header_cost(headers) when is_list(headers) do
    case List.keyfind(headers, @si_buyer_cost_micro_header, 0) do
      {@si_buyer_cost_micro_header, value} -> micro_to_decimal(value)
      _ -> nil
    end
  end

  defp extract_header_cost(nil), do: nil

  defp extract_header_cost(headers) when is_list(headers) do
    case List.keyfind(headers, @litellm_cost_header, 0) do
      {@litellm_cost_header, value} ->
        to_decimal(value)

      _ ->
        nil
    end
  end

  defp map_get_in(map, [k1, k2]) when is_map(map) do
    case Map.get(map, k1) do
      inner when is_map(inner) -> Map.get(inner, k2)
      _ -> nil
    end
  end

  defp micro_to_decimal(nil), do: nil

  defp micro_to_decimal(value) do
    case to_decimal(value) do
      %Decimal{} = d ->
        d
        |> Decimal.div(@micro_divisor)
        |> Decimal.round(6)

      nil ->
        nil
    end
  end

  defp to_decimal(nil), do: nil
  defp to_decimal(%Decimal{} = d), do: d
  defp to_decimal(n) when is_number(n), do: Decimal.new("#{n}")

  defp to_decimal(s) when is_binary(s) do
    case s |> String.trim() |> Decimal.parse() do
      {decimal, ""} -> decimal
      _ -> nil
    end
  end

  defp to_decimal(_), do: nil

  @doc """
  Normalizes the usage payload of an OpenAI streaming final chunk.

  Same shape as the non-streaming response; returns nil when the chunk
  has no usage (all chunks except the last one).

  `resp_headers` (optional) is the upstream's response headers — streaming
  responses on some upstreams (Fireworks Serverless) carry the
  cached-prompt-token split ONLY in headers, so the body's `usage` alone
  undercounts cache reads.
  """
  @spec from_openai_stream_chunk(map(), [{String.t(), String.t()}] | nil) :: usage() | nil
  def from_openai_stream_chunk(chunk, resp_headers \\ nil)

  def from_openai_stream_chunk(%{"usage" => usage}, resp_headers) when is_map(usage) do
    normalize(:openai, %{"usage" => usage}, resp_headers)
  end

  def from_openai_stream_chunk(_chunk, _resp_headers), do: nil

  defp get_int(map, key) when is_map(map) do
    case Map.get(map, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp get_in_int(map, [k1, k2]) do
    case Map.get(map, k1) do
      inner when is_map(inner) -> get_int(inner, k2)
      _ -> 0
    end
  end

  # Decision-model dialects report the same counters under other names:
  # OpenRouter Decisions and Fireworks' OpenAI-compatible /v1/decisions use
  # `input_tokens`/`output_tokens` (cached inside `input_tokens_details`),
  # and Fireworks' native System One uses a flat `cached_input_tokens`.
  # Deepseek-verified live shapes (2026-11): both dialects must land in the
  # same usage map or decision models price against the char estimate.
  defp prompt_tokens(usage) do
    max(get_int(usage, "prompt_tokens"), get_int(usage, "input_tokens"))
  end

  defp completion_tokens(usage) do
    max(get_int(usage, "completion_tokens"), get_int(usage, "output_tokens"))
  end

  defp cached_tokens(usage) do
    # `min/2` blinda la semántica: se asume cached ⊆ input (OpenAI). Si un
    # upstream lo reportara exclusivo, cobrar de más sería peor que cobrar
    # el total — el min acota el daño a la tasa de cache.
    candidates = [
      get_in_int(usage, ["prompt_tokens_details", "cached_tokens"]),
      get_in_int(usage, ["input_tokens_details", "cached_tokens"]),
      get_int(usage, "cached_input_tokens")
    ]

    Enum.reduce(candidates, 0, &max/2)
    |> min(prompt_tokens(usage))
  end
end
