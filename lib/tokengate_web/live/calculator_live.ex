defmodule TokengateWeb.CalculatorLive do
  @moduledoc """
  Cost calculator: contrasts the REAL spend reported by the upstream with an
  ESTIMATE computed from the selected route's prices (or from hand-typed ones).

  A model opens up into routes (`Providers.list_routes/1`): each option is one
  offer — `provider.name · provider_models.upstream_model` — and picking one
  prefills its four prices and narrows the real spend to that route. The route
  may mount several API keys (`provider_model_api_keys`, or the provider's
  default key), so the operator can narrow down to ONE of its keys. With no
  route selected the real spend is the sum of every provider of the model.

  The real number uses the same source as StatsLive (`Logs.cost_summary/1`,
  with `model_id`/`model_provider_id`/`credential_id`), and the hourly series
  comes from `Rollup.hourly_series_for_model/2` with the SAME filters, so the
  numbers match the stats page for the same period and timezone.

  A route whose offer does not bill tokens (`Pricing.token_unit?/1` false: per
  request, per image, per minute…) has no estimable cost: the form warns and the
  estimate card/line/column are not rendered. The real number still renders.

  The estimate always applies the four typed rates. `CostCalculator` has a
  fallback that prices the whole prompt at the input rate when an offer
  declares no cache price; this page does not replicate it, so an offer without
  a cache price prefills an EMPTY field and the form says which rates carry no
  price (an empty field is not "free": it is flagged and counted as $0).

  Money is rendered with `TokengateWeb.StatsHelpers.money/1` — the same source
  as the rest of the repo — so a sub-cent spend stays visible instead of
  collapsing to "$0.00".

  The period is part of the URL (`?period=`), normalized against the canonical
  set; the same `period_selector` component the stats pages use drives it.
  """

  use TokengateWeb, :live_view
  alias Tokengate.Logs
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Periods
  alias Tokengate.Providers
  alias Tokengate.Providers.{Model, Pricing}
  alias Tokengate.Repo
  alias TokengateWeb.StatsHelpers

  import TokengateWeb.KpiHelpers, only: [kpi_card: 1, format_compact: 1]
  import TokengateWeb.StatsHelpers, only: [period_selector: 1]

  @default_prices %{input: "3.00", cache: "0.30", cache_write: "0.00", output: "15.00"}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]
    # Use the timezone already assigned by UserAuth on_mount — the sidebar
    # selector can change it dynamically, so prefer socket assigns over the
    # user record.
    timezone = socket.assigns[:timezone] || (user && user.timezone) || Periods.default_timezone()

    models =
      Providers.list_models()
      |> Enum.filter(fn m -> m.model_type == "llm" end)
      |> Enum.sort_by(& &1.name)

    socket =
      socket
      |> assign(:page_title, "Calculadora · Tokengate")
      |> assign(:is_admin, user && user.global_role == "admin")
      |> assign(:timezone, timezone)
      |> assign(:models, models)
      |> assign(:selected_model_id, nil)
      |> assign(:lanes, [])
      |> assign(:selected_lane_id, nil)
      |> assign(:selected_credential_id, nil)
      |> assign(:lane_unit, "per_1m_tokens")
      |> assign(:lane_non_token, false)
      |> assign(:period, Periods.default_period())
      |> assign(:price_issues, [])
      |> assign(:cost_input, @default_prices.input)
      |> assign(:cost_cache, @default_prices.cache)
      |> assign(:cost_output, @default_prices.output)
      |> assign(:cost_cache_write, @default_prices.cache_write)
      |> assign(:chart_data, [])
      |> assign(:summary, nil)
      |> assign(:raw_summary, nil)
      |> assign(:raw_series, [])
      |> assign(:loaded_scope, nil)

    {:ok, socket}
  end

  # The period lives in the URL (shareable/bookmarkable). Anything outside the
  # canonical set (`?period=month`, `?period=7d`, garbage) degrades to the
  # period already in the socket — the default on a fresh mount — instead of
  # raising or silently reinterpreting the window.
  @impl true
  def handle_params(params, _uri, socket) do
    period = Periods.normalize_period(params["period"], socket.assigns.period)
    socket = assign(socket, :period, period)

    {:noreply, reload_selected(socket)}
  end

  # A period patch must repaint the numbers of the model already selected
  # (changing the period does not re-run `calculate`: no form event fired).
  defp reload_selected(socket) do
    {prices, issues} = parse_prices(current_prices(socket))
    socket = assign(socket, :price_issues, issues)

    case socket.assigns.selected_model_id do
      model_id when is_binary(model_id) and model_id != "" ->
        load_chart_data(
          socket,
          model_id,
          socket.assigns.period,
          prices,
          socket.assigns.selected_lane_id,
          socket.assigns.selected_credential_id
        )

      _ ->
        socket
    end
  end

  @impl true
  def handle_event("calculate", params, socket) do
    model_id = cast_model_id(params["model_id"])

    model_changed = model_id != (socket.assigns.selected_model_id || "")

    lanes =
      cond do
        not model_changed -> socket.assigns.lanes
        model_id == "" -> []
        true -> load_lanes(model_id)
      end

    # Changing the model repaints the lane select: the previous model's lane
    # (and the key hanging from it) no longer exists.
    lane_id = if model_changed, do: "", else: params["lane_id"] || ""
    lane_changed = lane_id != (socket.assigns.selected_lane_id || "")

    socket =
      socket
      |> assign(:selected_model_id, model_id)
      |> assign(:lanes, lanes)

    socket =
      if model_changed or lane_changed do
        # Picking a lane (or changing the model) REPLACES the typed prices: the
        # lane brings its own. Without a change, typed prices survive every
        # phx-change.
        apply_lane(socket, Enum.find(lanes, &(&1.id == lane_id)))
      else
        keep_typed_prices(socket, params)
      end

    # The key can only be one of the selected route's effective keys; any other
    # id (or a route without keys) is dropped.
    credential_id =
      if model_changed or lane_changed, do: "", else: params["credential_id"] || ""

    socket =
      assign(
        socket,
        :selected_credential_id,
        pool_credential_id(lanes, socket.assigns.selected_lane_id, credential_id)
      )

    # Parsed once per event: the fields with no usable number are surfaced (an
    # empty price is not a free lane, and a comma/invalid string no longer
    # falls back to the hardcoded rate).
    {prices, issues} = parse_prices(current_prices(socket))
    socket = assign(socket, :price_issues, issues)

    socket =
      if model_id != "" do
        load_chart_data(
          socket,
          model_id,
          socket.assigns.period,
          prices,
          socket.assigns.selected_lane_id,
          socket.assigns.selected_credential_id
        )
      else
        socket
        |> assign(:chart_data, [])
        |> assign(:summary, nil)
        |> assign(:raw_summary, nil)
        |> assign(:raw_series, [])
        |> assign(:loaded_scope, nil)
      end

    {:noreply, socket}
  end

  def handle_event("use_market_prices", _params, socket) do
    case selected_market_model(socket.assigns.models, socket.assigns.selected_model_id) do
      nil ->
        {:noreply, socket}

      model ->
        socket =
          socket
          |> assign(:cost_input, price_string(model.market_input_price_per_1m))
          |> assign(:cost_cache, price_string(model.market_cache_price_per_1m))
          |> assign(:cost_output, price_string(model.market_output_price_per_1m))
          |> assign(:cost_cache_write, "0.00")

        {:noreply, reload_selected(socket)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # ── Lane selection ────────────────────────────────────────────────────────

  # Cada opción del selector es una RUTA (`model_routes`) con su oferta
  # (`provider_models`): el par proveedor · modelo upstream que de verdad sirve
  # el alias. La ruta aporta prioridad; la oferta aporta precios, unidad y las
  # keys efectivas (default del proveedor o el pool ordenado).
  #
  # `Providers.list_routes/1` preloadea sólo `provider_model.provider`; el
  # formulario necesita además la oferta completa con sus keys, así que se
  # completa el preload aquí (una query por asociación, no por ruta).
  defp load_lanes(model_id) do
    model_id
    |> Providers.list_routes()
    |> Repo.preload(provider_model: [api_key_links: :api_key, provider: :default_api_key])
    |> Enum.map(&lane_from_route/1)
  end

  defp lane_from_route(route) do
    offer = route.provider_model

    %{
      id: route.id,
      provider_model_id: offer.id,
      provider_model: offer.upstream_model,
      priority: route.priority,
      provider: offer.provider,
      pricing_unit: offer.pricing_unit,
      input_cost_per_million: offer.input_cost_per_million,
      output_cost_per_million: offer.output_cost_per_million,
      cache_cost_per_million: offer.cache_cost_per_million,
      cache_write_cost_per_million: offer.cache_write_cost_per_million,
      unit_cost: offer.unit_cost,
      api_keys: Providers.effective_api_keys(offer)
    }
  end

  # No lane: the typed prices belonged to a lane that is gone, so the form
  # returns to the defaults along with the unit (a previous per_request lane
  # cannot leave the whole model without an estimate).
  defp apply_lane(socket, nil) do
    socket
    |> assign(:selected_lane_id, nil)
    |> assign(:lane_unit, "per_1m_tokens")
    |> assign(:lane_non_token, false)
    |> assign(:cost_input, @default_prices.input)
    |> assign(:cost_cache, @default_prices.cache)
    |> assign(:cost_cache_write, @default_prices.cache_write)
    |> assign(:cost_output, @default_prices.output)
  end

  defp apply_lane(socket, lane) do
    unit = lane.pricing_unit || "per_1m_tokens"
    non_token = not Pricing.token_unit?(unit)

    {cost_input, cost_cache, cost_output, cost_cache_write} =
      if non_token do
        # The four `*_cost_per_million` fields mean nothing under a non-token
        # unit (the lane bills `unit_cost`): do not overwrite whatever the
        # operator typed, because the estimate does not apply.
        {socket.assigns.cost_input, socket.assigns.cost_cache, socket.assigns.cost_output,
         socket.assigns.cost_cache_write}
      else
        {price_string(lane.input_cost_per_million), price_string(lane.cache_cost_per_million),
         price_string(lane.output_cost_per_million),
         price_string(lane.cache_write_cost_per_million)}
      end

    socket
    |> assign(:selected_lane_id, lane.id)
    |> assign(:lane_unit, unit)
    |> assign(:lane_non_token, non_token)
    |> assign(:cost_input, cost_input)
    |> assign(:cost_cache, cost_cache)
    |> assign(:cost_output, cost_output)
    |> assign(:cost_cache_write, cost_cache_write)
  end

  defp keep_typed_prices(socket, params) do
    socket
    |> assign(:cost_input, params["cost_input"] || socket.assigns.cost_input)
    |> assign(:cost_cache, params["cost_cache"] || socket.assigns.cost_cache)
    |> assign(:cost_output, params["cost_output"] || socket.assigns.cost_output)
    |> assign(:cost_cache_write, params["cost_cache_write"] || socket.assigns.cost_cache_write)
  end

  defp current_prices(socket) do
    %{
      input: socket.assigns.cost_input,
      cache: socket.assigns.cost_cache,
      cache_write: socket.assigns.cost_cache_write,
      output: socket.assigns.cost_output
    }
  end

  # The key is only valid when it is one of the selected lane's effective keys
  # (the provider's default key or a key mounted on the offer's ordered pool).
  defp pool_credential_id(_lanes, _lane_id, ""), do: nil

  defp pool_credential_id(lanes, lane_id, credential_id) do
    with %{api_keys: keys} when is_list(keys) <- Enum.find(lanes, &(&1.id == lane_id)),
         true <- Enum.any?(keys, &(&1.id == credential_id)) do
      credential_id
    else
      _ -> nil
    end
  end

  # ── Data loading ──────────────────────────────────────────────────────────

  # El gasto real y la serie horaria de un alcance (modelo, ventana, zona,
  # ruta y llave) son idénticos para todos los que miran la calculadora: dos
  # vistas del mismo alcance dentro del TTL comparten un cómputo, y el
  # single-flight de `DashboardCache` evita la estampida en la primera carga.
  # Mismo interruptor que los caches de /stats (`:stats_structural_cache`):
  # apagado en tests, donde cada caso debe ver sus propias filas.
  defp cached_scope_data(scope, compute_fun) do
    if structural_cache?() and DashboardCache.available?() do
      DashboardCache.fetch_or_compute({:calculator_scope, scope}, compute_fun)
    else
      compute_fun.()
    end
  end

  defp structural_cache?,
    do: Application.get_env(:tokengate, :stats_structural_cache, enabled: true)[:enabled] != false

  defp load_chart_data(socket, model_id, period, prices, lane_id, credential_id) do
    timezone = socket.assigns.timezone
    lane_unit = socket.assigns.lane_unit
    lane_non_token = socket.assigns.lane_non_token
    scope = {model_id, period, timezone, nilify(lane_id), nilify(credential_id)}

    {socket, summary_data, series} =
      if socket.assigns[:loaded_scope] == scope and not is_nil(socket.assigns[:raw_summary]) do
        {socket, socket.assigns.raw_summary, socket.assigns.raw_series}
      else
        bounds = Periods.period_bounds(period, timezone)

        # Source of truth for totals: the same cost_summary that Stats uses, with
        # the same from/to/filter. This guarantees identical numbers.
        filters =
          %{model_id: model_id, from: bounds.from, to: bounds.to}
          |> put_filter(:model_provider_id, lane_id)
          |> put_filter(:credential_id, credential_id)

        {summary_data, series} =
          cached_scope_data(
            {model_id, bounds.from, bounds.to, timezone, nilify(lane_id), nilify(credential_id)},
            fn ->
              {
                Logs.cost_summary(filters),
                # Hourly series for the chart breakdown only — same lane/key filters.
                Rollup.hourly_series_for_model(model_id,
                  from: bounds.from,
                  to: bounds.to,
                  timezone: timezone,
                  model_provider_id: nilify(lane_id),
                  credential_id: nilify(credential_id)
                )
              }
            end
          )

        socket =
          socket
          |> assign(:loaded_scope, scope)
          |> assign(:raw_summary, summary_data)
          |> assign(:raw_series, series)

        {socket, summary_data, series}
      end

    cost_input = prices.input
    cost_cache = prices.cache
    cost_cache_write = prices.cache_write
    cost_output = prices.output

    # The price is in the lane's unit (1M, 1K or a plain unit): one formula
    # `quantity × price / divisor`, with Pricing's divisor.
    divisor = Decimal.new(Pricing.divisor(lane_unit))

    chart_data =
      Enum.map(series, fn row ->
        prompt = row.prompt_tokens
        completion = row.completion_tokens
        cached = row.cache_read_tokens
        cache_creation = row.cache_creation_tokens
        non_cached = max(prompt - cached, 0)

        # 4 ADDITIVE terms: non-cached × input + cache read × cache + cache
        # write × write + completion × output.
        estimated_cost =
          if lane_non_token do
            nil
          else
            cost_input
            |> Decimal.mult(Decimal.new(non_cached))
            |> Decimal.add(Decimal.mult(cost_cache, Decimal.new(cached)))
            |> Decimal.add(Decimal.mult(cost_cache_write, Decimal.new(cache_creation)))
            |> Decimal.add(Decimal.mult(cost_output, Decimal.new(completion)))
            |> Decimal.div(divisor)
            |> Decimal.round(6)
          end

        %{
          hour: row.hour,
          request_count: row.request_count,
          real_cost: row.cost_usd,
          estimated_cost: estimated_cost,
          prompt_tokens: prompt,
          completion_tokens: completion,
          cache_read_tokens: cached,
          cache_creation_tokens: cache_creation
        }
      end)

    # Total estimated cost (sum of per-hour estimates)
    total_estimated =
      if lane_non_token do
        nil
      else
        chart_data
        |> Enum.reduce(Decimal.new(0), fn row, acc -> Decimal.add(acc, row.estimated_cost) end)
        |> Decimal.round(6)
      end

    # Total real cost from cost_summary (same source as Stats). NOT rounded to
    # cents (or to 4 decimals): the column is numeric(12,6) and a sub-cent
    # spend must stay visible — rounding here was half of the "$0.00" bug.
    total_real = summary_data.total_cost_usd

    # SIGN matters: real − estimated, so a POSITIVE difference means the
    # operator paid MORE than the estimate (error accent) and a negative one
    # means the estimate was pessimistic (success accent). The old
    # estimated − real made overpaying look green.
    difference =
      if total_estimated do
        Decimal.sub(total_real, total_estimated) |> Decimal.round(6)
      end

    summary = %{
      total_real: total_real,
      total_estimated: total_estimated,
      difference: difference,
      total_requests: summary_data.request_count,
      total_prompt: summary_data.total_prompt_tokens,
      total_completion: summary_data.total_completion_tokens,
      total_cache_read: summary_data.total_cache_read_tokens,
      total_cache_creation: summary_data.total_cache_creation_tokens
    }

    socket
    |> assign(:chart_data, chart_data)
    |> assign(:summary, summary)
  end

  defp put_filter(filters, _key, nil), do: filters
  defp put_filter(filters, _key, ""), do: filters
  defp put_filter(filters, key, value), do: Map.put(filters, key, value)

  defp nilify(""), do: nil
  defp nilify(nil), do: nil
  defp nilify(value), do: value

  # `model_id` comes from the client: a non-UUID value used to reach Ecto as a
  # binary_id and raised `Ecto.Query.CastError`, killing the LiveView. Anything
  # that is not a UUID becomes "no model selected".
  defp cast_model_id(nil), do: ""

  defp cast_model_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> ""
    end
  end

  defp cast_model_id(_), do: ""

  # ── Parsing helpers ────────────────────────────────────────────────────────

  # Parses the four typed rates. Every field yields a Decimal (so the estimate
  # is always computable) PLUS a status the form shows:
  #
  #   * `:ok`      — a finite, non-negative number
  #   * `:empty`   — nothing typed: counted as $0 but FLAGGED. An empty price is
  #                  not a free lane, and it no longer silently becomes the
  #                  hardcoded default.
  #   * `:invalid` — not a number (after accepting the Spanish decimal comma),
  #                  negative, NaN or infinite: counted as $0 and FLAGGED.
  defp parse_prices(raw) do
    Enum.reduce([:input, :cache, :cache_write, :output], {%{}, []}, fn key, {prices, issues} ->
      {decimal, status} = parse_price(Map.get(raw, key))
      prices = Map.put(prices, key, decimal)

      if status == :ok do
        {prices, issues}
      else
        {prices, [{key, status} | issues]}
      end
    end)
  end

  defp parse_price(nil), do: {Decimal.new(0), :empty}

  defp parse_price(value) when is_binary(value) do
    # "1,5" is a decimal comma (ES keyboard), not an invalid number.
    normalized = value |> String.trim() |> String.replace(",", ".")

    case Decimal.parse(normalized) do
      {d, ""} -> if finite_price?(d), do: {d, :ok}, else: {Decimal.new(0), :invalid}
      _ -> {Decimal.new(0), :invalid}
    end
  end

  defp parse_price(_), do: {Decimal.new(0), :invalid}

  defp finite_price?(%Decimal{} = d) do
    not Decimal.nan?(d) and not Decimal.inf?(d) and
      Decimal.compare(d, Decimal.new(0)) != :lt
  end

  @doc """
  Human label for a price field, keyed by the same atoms `:price_issues` uses.
  """
  def price_field_label(:input), do: gettext("input")
  def price_field_label(:cache), do: gettext("cache")
  def price_field_label(:cache_write), do: gettext("cache write")
  def price_field_label(:output), do: gettext("output")
  def price_field_label(_), do: "—"

  @doc """
  Notice for the rates that carry no usable number: says WHICH field and what
  the estimate does with it, so a missing price never reads as "free".
  """
  def price_issues_text(issues) do
    empty = for {key, :empty} <- issues, do: price_field_label(key)
    invalid = for {key, :invalid} <- issues, do: price_field_label(key)

    [empty_text(empty), invalid_text(invalid)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp empty_text([]), do: nil

  defp empty_text(fields),
    do:
      gettext("No price for %{fields}: the estimate counts $0 there.",
        fields: Enum.join(fields, ", ")
      )

  defp invalid_text([]), do: nil

  defp invalid_text(fields),
    do:
      gettext("Invalid price for %{fields}: the estimate counts $0 there.",
        fields: Enum.join(fields, ", ")
      )

  # Lane price as a decimal string that keeps the lane's precision: per_1K
  # prices are stored as 0.0035, so rounding to 2 decimals would zero them.
  # Trailing zeros are trimmed but at least two decimals stay.
  #
  # A lane WITHOUT a price prefills an EMPTY field (and the form flags it):
  # "0.00" would read as a free lane.
  defp price_string(nil), do: ""

  defp price_string(%Decimal{} = d), do: d |> Decimal.round(6) |> decimal_price_string()

  defp price_string(value) when is_number(value) do
    value |> Decimal.from_float() |> Decimal.round(6) |> decimal_price_string()
  end

  defp decimal_price_string(%Decimal{} = d) do
    case String.split(Decimal.to_string(d, :normal), ".") do
      [int, dec] ->
        dec = String.trim_trailing(dec, "0")
        dec = if String.length(dec) < 2, do: String.pad_trailing(dec, 2, "0"), else: dec
        int <> "." <> dec

      [int] ->
        int <> ".00"
    end
  end

  # ── Template helpers ──────────────────────────────────────────────────────

  @doc """
  Lane label: `provider — upstream model (P<priority>)`, plus `· <n> keys` when
  the offer mounts an ordered key pool (more than one effective key).
  """
  def lane_label(lane) do
    provider_name = lane_provider_name(lane)

    base = "#{provider_name} — #{lane.provider_model} (P#{lane.priority || 0})"

    case lane.api_keys do
      keys when is_list(keys) and length(keys) > 1 ->
        base <> " · #{length(keys)} keys"

      _ ->
        base
    end
  end

  defp lane_provider_name(%{provider: %{name: name}}) when is_binary(name), do: name
  defp lane_provider_name(_lane), do: "—"

  @doc """
  The selected lane, only when it has effective keys to choose from (nil
  otherwise). A route with no key can never serve traffic, so the absence of
  keys is what decides whether the form offers narrowing down to a key.
  """
  def selected_pool_lane(lanes, lane_id) do
    case Enum.find(lanes, &(&1.id == lane_id)) do
      %{api_keys: [_ | _]} = lane -> lane
      _ -> nil
    end
  end

  @doc "Effective keys of a lane, in the order the offer mounts them."
  def pool_credentials(%{api_keys: keys}) when is_list(keys), do: keys

  def pool_credentials(_lane), do: []

  def credential_label(%{name: name}) when is_binary(name) and name != "", do: name

  def credential_label(%{id: id}) when is_binary(id), do: "key #{String.slice(id, 0, 8)}"

  def credential_label(_cred), do: "key"

  # Money goes through the repo-wide formatter: `money/1` keeps sub-cent
  # amounts visible ($0.000004) and returns "$0.00" only for a true zero — the
  # old round-to-2 printed a real sub-cent spend as "0.00".
  def format_cost(%Decimal{} = d), do: StatsHelpers.money(d)

  # No Decimal means no number was computed (a non-token lane has no estimate):
  # an em dash, never a fake "0.00".
  def format_cost(_), do: "—"

  def format_number(n) when is_integer(n) do
    n
    |> Integer.to_charlist()
    |> Enum.reverse()
    |> Enum.chunk_every(3, 3, [])
    |> Enum.join(",")
    |> String.reverse()
  end

  def format_number(_), do: "0"

  # ── Chart helpers ──────────────────────────────────────────────────────────

  # Build SVG dual-line chart. Returns a map with point strings and axis info.
  def chart_points(chart_data) do
    if chart_data == [] do
      %{real_points: "", est_points: "", max_val: 0.0, y_ticks: [], x_labels: []}
    else
      width = 800
      height = 220
      pad_left = 70
      pad_right = 20
      pad_top = 10
      pad_bottom = 35

      plot_w = width - pad_left - pad_right
      plot_h = height - pad_top - pad_bottom
      count = length(chart_data)

      max_val =
        chart_data
        |> Enum.map(fn row ->
          max(Decimal.to_float(row.real_cost), est_float(row.estimated_cost))
        end)
        |> Enum.max()
        |> max(0.01)
        |> (&(&1 * 1.1)).()

      step_x = if count > 1, do: plot_w / (count - 1), else: 0.0

      points =
        chart_data
        |> Enum.with_index()
        |> Enum.map(fn {row, i} ->
          x = pad_left + i * step_x
          real_y = pad_top + plot_h - Decimal.to_float(row.real_cost) / max_val * plot_h
          est_y = pad_top + plot_h - est_float(row.estimated_cost) / max_val * plot_h

          {Float.round(x, 1), Float.round(real_y, 1), Float.round(est_y, 1)}
        end)

      real_pts = points |> Enum.map(fn {x, y, _} -> "#{x},#{y}" end) |> Enum.join(" ")
      est_pts = points |> Enum.map(fn {x, _, y} -> "#{x},#{y}" end) |> Enum.join(" ")

      # Real cost area path (for fill)
      {first_x, _, _} = List.first(points)
      {last_x, _, _} = List.last(points)
      real_area = "M#{first_x},#{pad_top + plot_h} L#{real_pts} L#{last_x},#{pad_top + plot_h} Z"

      y_ticks = build_y_ticks(max_val, plot_h, pad_top, pad_left)
      x_labels = build_x_labels(chart_data, pad_left, plot_w)

      %{
        real_points: real_pts,
        est_points: est_pts,
        real_area: real_area,
        max_val: max_val,
        y_ticks: y_ticks,
        x_labels: x_labels,
        pad_top: pad_top,
        pad_bottom: pad_bottom,
        plot_h: plot_h
      }
    end
  end

  # A lane that does not bill tokens has no estimate (nil): the axis scales
  # from the real number alone.
  defp est_float(nil), do: 0.0
  defp est_float(%Decimal{} = d), do: Decimal.to_float(d)

  defp build_y_ticks(max_val, plot_h, pad_top, pad_left) do
    for i <- 0..4 do
      val = max_val * i / 4
      y = pad_top + plot_h - val / max_val * plot_h
      %{value: format_tick(val), y: Float.round(y, 1), x: pad_left}
    end
  end

  defp format_tick(val) do
    cond do
      val >= 1.0 -> :erlang.float_to_binary(val, decimals: 1)
      val > 0 -> :erlang.float_to_binary(val, decimals: 4)
      true -> "0"
    end
  end

  defp build_x_labels(chart_data, pad_left, plot_w) do
    count = length(chart_data)
    step = max(div(count, 6), 1)

    chart_data
    |> Enum.with_index()
    |> Enum.filter(fn {_row, i} -> rem(i, step) == 0 end)
    |> Enum.map(fn {row, i} ->
      label = format_hour_label(row.hour)
      x = pad_left + if count > 1, do: i / (count - 1) * plot_w, else: 0.0
      %{label: label, x: Float.round(x, 1)}
    end)
  end

  defp format_hour_label(%DateTime{} = dt) do
    Calendar.strftime(dt, "%d/%m %H:%M")
  end

  defp format_hour_label(_), do: "—"

  # The difference is `real − estimate`, so these classes read directly:
  # paying MORE than estimated is an error accent, paying LESS is success.
  def difference_class(%Decimal{} = d) do
    cond do
      Decimal.compare(d, 0) == :gt -> "text-error"
      Decimal.compare(d, 0) == :lt -> "text-success"
      true -> "text-base-content/50"
    end
  end

  def difference_class(_), do: "text-base-content/50"

  def difference_sign(%Decimal{sign: -1}), do: "−"
  def difference_sign(_), do: "+"

  # Absolute difference as money (sub-cent included) — the template adds the
  # sign in front, so this never doubles the dollar prefix.
  def abs_decimal(%Decimal{} = d), do: StatsHelpers.money(Decimal.abs(d))
  def abs_decimal(_), do: StatsHelpers.money(Decimal.new(0))

  # Same criterion as difference_class/1: positive means paying more than the
  # estimate (error accent); everything else keeps the primary accent.
  def difference_accent(d) do
    if difference_class(d) == "text-error", do: "error", else: "primary"
  end

  def difference_pct(%{difference: nil}), do: nil

  # Percentage over the ESTIMATE: "you paid X% more/less than the estimate".
  def difference_pct(%{difference: diff, total_estimated: estimated}) do
    if is_nil(estimated) or Decimal.equal?(estimated, Decimal.new(0)) do
      nil
    else
      diff
      |> Decimal.div(estimated)
      |> Decimal.mult(100)
      |> Decimal.round(1)
      |> Decimal.to_string(:normal)
    end
  end

  defp selected_market_model(_models, nil), do: nil
  defp selected_market_model(_models, ""), do: nil

  defp selected_market_model(models, model_id) do
    case Enum.find(models || [], &(&1.id == model_id)) do
      %Model{} = model -> if Model.has_market_prices?(model), do: model, else: nil
      _ -> nil
    end
  end

  defp fmt_market_ref(nil), do: "—"

  defp fmt_market_ref(%Decimal{} = d),
    do: "$" <> (d |> Decimal.round(6) |> Decimal.normalize() |> Decimal.to_string(:normal))
end
