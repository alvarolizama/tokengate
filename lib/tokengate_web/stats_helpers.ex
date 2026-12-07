defmodule TokengateWeb.StatsHelpers do
  @moduledoc """
  Helpers de formato y cálculo de presentación para las secciones de
  StatsLive (y reutilizables en otras vistas de analíticas).

  Extraído de `TokengateWeb.StatsLive` al separar el template monolítico
  en componentes por sección (`TokengateWeb.StatsLive.{Index,Models,Groups,Group,Services,Users,LiveSection
  Groups,Services,Member,Credits}`).

  Convención: los componentes de sección los importan como
      alias TokengateWeb.StatsHelpers, as: Stats
  y llaman `Stats.format_number/1`, `Stats.cache_hit_pct/2`, etc.
  """

  use TokengateWeb, :html

  alias Tokengate.Proxy.UsageNormalizer

  ## Template helpers -----------------------------------------------------
  def format_decimal(%Decimal{} = d) do
    d
    |> Decimal.round(4)
    |> Decimal.to_string()
  end

  def format_decimal(n) when is_number(n), do: to_string(n)
  def format_decimal(_), do: "0"

  @doc """
  Dinero en USD con precisión adaptativa, en Decimal puro (nunca
  `Decimal.to_float`): los modelos de fracciones de centavo (Rune, d1.1,
  imágenes por token) cuestan $0.000004 por request y un redondeo a 4
  decimales —o un float de 4— los mostraba como "$0", que se lee como
  "no se registró gasto".

    * `$0` exacto → "$0.00"
    * `< $0.01`   → 6 decimales ("$0.000004") — la resolución de la columna
      `provider_cost_usd` (numeric(12,6)) y del rollup (cost_micro). Un valor
      aún más fino (p. ej. un costo por 1M de tokens) sube a 9 decimales en
      vez de colapsar a "$0": un gasto real nunca se lee como «no hubo gasto».
    * `$0.01+`    → 4 decimales
  """
  def money(%Decimal{} = d) do
    cond do
      Decimal.compare(d, Decimal.new(0)) == :eq ->
        "$0.00"

      Decimal.compare(Decimal.abs(d), Decimal.new("0.01")) == :lt ->
        "$" <> sub_cent_amount(d)

      true ->
        "$" <> format_decimal(d)
    end
  end

  def money(_), do: "$0.00"

  # Importe por debajo del centavo: se recorta a la resolución de la columna
  # (6) y, si aun así se anulara, a 9 — nunca a "0".
  defp sub_cent_amount(d) do
    rounded = Decimal.round(d, 6)

    if Decimal.compare(rounded, Decimal.new(0)) == :eq do
      d |> Decimal.round(9) |> Decimal.normalize() |> Decimal.to_string(:normal)
    else
      rounded |> Decimal.normalize() |> Decimal.to_string(:normal)
    end
  end

  def format_number(n) when is_integer(n), do: with_thousands_separator(n)
  def format_number(n) when is_float(n), do: Float.to_string(n)
  def format_number(_), do: "0"

  @doc "Compact notation for big counters: 32.7K, 1.2M, 3.4B."
  def format_compact(n) when is_integer(n) and n >= 1_000_000_000,
    do: "#{Float.round(n / 1_000_000_000, 1)}B"

  def format_compact(n) when is_integer(n) and n >= 1_000_000,
    do: "#{Float.round(n / 1_000_000, 1)}M"

  def format_compact(n) when is_integer(n) and n >= 1_000,
    do: "#{Float.round(n / 1_000, 1)}K"

  def format_compact(n) when is_integer(n), do: Integer.to_string(n)
  def format_compact(n) when is_float(n), do: format_compact(trunc(n))
  def format_compact(_), do: "0"

  defp with_thousands_separator(n) do
    digits = Integer.to_string(abs(n))

    grouped =
      digits
      |> String.reverse()
      |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
      |> String.reverse()

    if n < 0, do: "-" <> grouped, else: grouped
  end

  def format_tps(nil), do: "—"
  def format_tps(n) when is_float(n), do: Float.round(n, 1) |> Float.to_string()
  def format_tps(n) when is_integer(n), do: to_string(n)

  def period_label("today"), do: gettext("Today")
  def period_label("yesterday"), do: gettext("Yesterday")
  def period_label("week"), do: gettext("This week")
  # Legacy labels for the monthly windows the pending surfaces still show
  # (dashboard/stats/calculator migrate in their own phase); not in the set.
  def period_label("month"), do: gettext("This month")
  def period_label("last_month"), do: gettext("Last month")
  def period_label("30d"), do: gettext("30 days")
  def period_label(_), do: gettext("Today")

  @doc """
  Set canónico de temporalidad de /stats: las mismas cuatro opciones en todas
  las páginas. La lista vive en `Tokengate.Periods.canonical_periods/0` — una
  sola fuente para el selector, las superficies y el export, así que ninguna
  página puede volver a crecer su propia copia literal.

  `yesterday` es el día UTC cerrado anterior; `today`, `week` y `30d` son
  ventanas abiertas que terminan en `now`.
  """
  def canonical_periods, do: Tokengate.Periods.canonical_periods()

  @doc "True cuando `period` pertenece al set canónico."
  def canonical_period?(period), do: Tokengate.Periods.canonical_period?(period)

  @doc """
  Periodo de apertura del área /stats: UNA sola constante para las cuatro
  LiveViews de la sección (hub, usuarios, servicios y servicios supervisados),
  para que ninguna página pueda volver a crecer su propio literal.
  """
  def default_period, do: "today"

  @doc """
  Estado de orden de UNA tabla: el campo activo del texto de la URL
  (`?sort[<table_id>]=campo:direccion`) o el default de la tabla cuando no
  trae estado. Cada tabla del hub guarda su propio orden, así que ordenar
  una lista no mueve a las demás.
  """
  def sort_field_of(sorts, table_id, default_field) do
    sorts |> default_entry(table_id, default_field) |> elem(0)
  end

  def sort_direction_of(sorts, table_id, default_direction \\ :desc) do
    sorts |> default_entry(table_id, nil) |> elem(1) || default_direction
  end

  defp default_entry(sorts, table_id, default_field) do
    Map.get(sorts, table_id, {default_field, :desc})
  end

  @doc """
  Selector de temporalidad compartido por todas las páginas de /stats.

  `target` es el path SIN query string (los tabs del hub, el detalle
  supervisado, etc.); el componente arma el patch con `?period=<value>`.
  Look: grupo DaisyUI `join` con botones `btn-sm` — el mismo que el hub
  tenía antes de la unificación (Constraint 1 del contract: misma UX).
  """
  attr :target, :string, required: true
  attr :period, :string, required: true
  attr :id, :string, default: "period-selector"
  attr :extra_query, :string, default: "", doc: "params extra de la URL (p. ej. `&tab=logs`)"

  def period_selector(assigns) do
    ~H"""
    <div class="join" id={@id}>
      <.link
        :for={value <- canonical_periods()}
        patch={"#{@target}?period=#{value}#{@extra_query}"}
        id={"period-#{value}"}
        class={[
          "btn btn-sm join-item",
          if(period_active?(@period, value), do: "btn-primary", else: "btn-ghost")
        ]}
      >
        {period_label(value)}
      </.link>
    </div>
    """
  end

  def period_active?(current, target), do: current == target

  def has_data?([]), do: false
  def has_data?(_), do: true

  def format_ms(nil), do: "—"
  def format_ms(ms) when is_integer(ms), do: "#{format_number(ms)} ms"
  def format_ms(ms) when is_float(ms), do: "#{Float.round(ms)} ms"
  def format_ms(_), do: "—"

  @doc """
  Fecha-hora corta en la zona del usuario (`HH:MM:SS`); usada por la
  pestaña En vivo para timestamps del feed y última sincronización.
  """
  def format_dt(dt, tz \\ nil)

  def format_dt(nil, _tz), do: "—"

  def format_dt(%DateTime{} = dt, tz) do
    case DateTime.shift_zone(dt, tz || "Etc/UTC") do
      {:ok, local} -> Calendar.strftime(local, "%H:%M:%S")
      _ -> Calendar.strftime(dt, "%H:%M:%S")
    end
  end

  def format_dt(%NaiveDateTime{} = dt, _tz) do
    Calendar.strftime(dt, "%H:%M")
  end

  @doc """
  Wall-clock time `HH:MM` for an instant, in the user's timezone.

  Used for "when does this happen" labels (e.g. the budget reset), where the
  seconds of `format_dt/2` are noise.
  """
  def format_time(dt, tz \\ nil)

  def format_time(nil, _tz), do: "—"

  def format_time(%DateTime{} = dt, tz) do
    case DateTime.shift_zone(dt, tz || "Etc/UTC") do
      {:ok, local} -> Calendar.strftime(local, "%H:%M")
      _ -> Calendar.strftime(dt, "%H:%M")
    end
  end

  @doc """
  Hours and zero-padded minutes left until `target`, for the split countdown
  display (`{hours}` + blinking `:` + `{minutes}`).

  Rounds **up** to whole minutes: with 30s left it reads `0:01` instead of
  `0:00`, so the label never claims the reset already happened while the
  boundary is still ahead. Past or nil targets render `{"0", "00"}`.

  The remaining span is a plain duration, so it reads the same in every
  timezone; the wall-clock moment it lands on is rendered separately with
  `format_time/2`.
  """
  def countdown_parts(target, now \\ nil)

  def countdown_parts(nil, _now), do: {"0", "00"}

  def countdown_parts(%DateTime{} = target, now) do
    total_minutes =
      target
      |> DateTime.diff(now || DateTime.utc_now(), :second)
      |> max(0)
      |> Kernel.+(59)
      |> div(60)

    minutes = total_minutes |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    {"#{div(total_minutes, 60)}", minutes}
  end

  @doc """
  Countdown as a single `"H:MM"` string — `countdown_parts/2` joined.

  Kept for non-HTML callers that just need the label (tooltips, logs, tests).
  """
  def format_countdown(target, now \\ nil) do
    {hours, minutes} = countdown_parts(target, now)
    "#{hours}:#{minutes}"
  end

  def format_percent(rate) when is_float(rate),
    do: "#{:erlang.float_to_binary(rate * 100, decimals: 1)}%"

  def format_percent(_), do: "—"

  @doc "Compute a total row from a breakdown list for display in table footers."
  def breakdown_total([]), do: nil

  def breakdown_total(rows) when is_list(rows) do
    %{
      request_count: Enum.reduce(rows, 0, &(&1.request_count + &2)),
      error_count: Enum.reduce(rows, 0, &(Map.get(&1, :error_count, 0) + &2)),
      cost_usd: Enum.reduce(rows, Decimal.new(0), fn r, acc -> Decimal.add(acc, r.cost_usd) end),
      prompt_tokens: Enum.reduce(rows, 0, &(&1.prompt_tokens + &2)),
      completion_tokens: Enum.reduce(rows, 0, &(&1.completion_tokens + &2)),
      cache_read_tokens: Enum.reduce(rows, 0, &(Map.get(&1, :cache_read_tokens, 0) + &2)),
      cache_creation_tokens: Enum.reduce(rows, 0, &(Map.get(&1, :cache_creation_tokens, 0) + &2)),
      # Coverage by cost of the listing: the lines the rows carry on
      # themselves (both breakdown halves of models publish them). The rest
      # of the breakdowns (users, groups…) don't carry the keys and stay
      # out of the footer.
      billable_request_count:
        Enum.reduce(rows, 0, &(Map.get(&1, :billable_request_count, 0) + &2)),
      zero_cost_request_count:
        Enum.reduce(rows, 0, &(Map.get(&1, :zero_cost_request_count, 0) + &2)),
      unpriced_request_count:
        Enum.reduce(rows, 0, &(Map.get(&1, :unpriced_request_count, 0) + &2)),
      paid_tokens: Enum.reduce(rows, 0, &(model_token_breakdown(&1).paid + &2)),
      free_tokens: Enum.reduce(rows, 0, &(model_token_breakdown(&1).free + &2)),
      unpriced_tokens: Enum.reduce(rows, 0, &(model_token_breakdown(&1).unpriced + &2)),
      total_tokens: Enum.reduce(rows, 0, &(total_tokens(&1) + &2))
    }
  end

  # ── Cobertura de coste por fila (tabla de modelos) ────────────────────────

  # Estado de precio de una fila, a partir de sus contadores de cobertura
  # (`:unpriced_request_count`, `:zero_cost_request_count`,
  # `:billable_request_count` — la MISMA población que su `request_count`).
  # El resto $0 (`'none'` y la NULL legada) ENTRA EN GRATIS: ya no existe el
  # estado "sin clasificar". Prioridad de exposición: cualquier request sin
  # precio domina la etiqueta, después el mixto de pago y gratis.
  # Tokens del vocabulario en `@price_statuses`; `nil` en una fila sin
  # tráfico (no debería llegar a renderizarse).
  @price_statuses ~w(paid free unpriced mixed)

  @doc "The price-status vocabulary of the models table filter (URL values)."
  def price_statuses, do: @price_statuses

  @doc "True when `value` is a filter state the UI accepts (never `String.to_existing_atom`)."
  def known_price_status?(value), do: value in @price_statuses

  @doc """
  Estado de una fila del desglose por modelo: `"paid"` (todo de pago),
  `"free"` (todo $0 —gratis conocido y el resto `'none'`/NULL legada, que
  entra en el cubo gratis—), `"unpriced"` (cualquier request sin precio —
  la exposición que va a buscar el operador) o `"mixed"` (pago y gratis).
  """
  def price_status_of(row) do
    billable = Map.get(row, :billable_request_count)
    zero_cost = Map.get(row, :zero_cost_request_count)
    unpriced = Map.get(row, :unpriced_request_count)

    # Una fila sin cubos (otra ruta del desglose) no se etiqueta: no hay de
    # dónde inferir la tarifa — la tabla de modelos siempre los lleva desde
    # F1 (las dos mitades del híbrido los publican con `|| 0`).
    if is_nil(billable) and is_nil(zero_cost) and is_nil(unpriced) do
      nil
    else
      billable = billable || 0
      zero_cost = zero_cost || 0
      unpriced = unpriced || 0
      requests = Map.get(row, :request_count, 0) || 0

      # Gratis efectivo = gratis conocido + el resto $0 que la fila no
      # publica en cubo ('none'/NULL legada).
      free = zero_cost + max(requests - billable - zero_cost - unpriced, 0)

      cond do
        unpriced > 0 -> "unpriced"
        billable > 0 and free > 0 -> "mixed"
        billable > 0 -> "paid"
        free > 0 -> "free"
        true -> nil
      end
    end
  end

  @doc "True when the URL filter selects this row (`nil` filter = everything)."
  def price_status_matches?(nil, _row), do: true
  def price_status_matches?(filter, row), do: price_status_of(row) == filter

  @doc "Etiqueta gettext del estado, para la badge de la tabla."
  def price_status_label("paid"), do: gettext("Paid")
  def price_status_label("free"), do: gettext("Free")
  def price_status_label("unpriced"), do: gettext("Unpriced")
  def price_status_label("mixed"), do: gettext("Mixed")
  def price_status_label(_), do: nil

  # Colores semánticos: verde lo de pago, azul lo gratis, AMARILLO la
  # exposición sin precio (la señal del operador), gris el resto.
  def price_status_badge_class("paid"), do: "badge-success"
  def price_status_badge_class("free"), do: "badge-info"
  def price_status_badge_class("unpriced"), do: "badge-warning"
  def price_status_badge_class(_), do: "badge-ghost"

  @doc """
  Detalle de la badge: N de pago · N gratis (el resto $0 entra aquí) ·
  N sin precio de la fila.
  """
  def price_status_detail(row) do
    billable = Map.get(row, :billable_request_count, 0)
    zero_cost = Map.get(row, :zero_cost_request_count, 0)
    unpriced = Map.get(row, :unpriced_request_count, 0)
    requests = Map.get(row, :request_count, 0)

    gettext("%{billable} paid · %{zero_cost} free · %{unpriced} unpriced",
      billable: billable,
      zero_cost: zero_cost + max((requests || 0) - billable - zero_cost - unpriced, 0),
      unpriced: unpriced
    )
  end

  @doc "Average USD cost per request formatted with adaptive precision, or `—`."
  def cost_per_request(_cost, count) when count in [0, nil], do: "—"

  def cost_per_request(%Decimal{} = cost, count) when is_integer(count) and count > 0 do
    cost
    |> Decimal.div(Decimal.new(count))
    |> money()
  end

  def cost_per_request(_, _), do: "—"

  @doc "Percentage of total USD cost (1 decimal float 0.0..100.0)."
  def cost_share_pct(_cost, nil), do: 0.0

  def cost_share_pct(%Decimal{} = cost, %Decimal{} = total) do
    if Decimal.compare(total, Decimal.new(0)) == :gt do
      cost
      |> Decimal.div(total)
      |> Decimal.mult(Decimal.new(100))
      |> Decimal.round(1, :half_up)
      |> Decimal.to_float()
    else
      0.0
    end
  end

  def cost_share_pct(_, _), do: 0.0

  @doc "Output / input token ratio formatted as `0.5x`, or `—` when input is 0."
  def out_in_ratio(_completion, prompt) when prompt in [0, nil], do: "—"

  def out_in_ratio(completion, prompt)
      when is_integer(completion) and is_integer(prompt) and prompt > 0 do
    ratio = Float.round(completion / prompt, 2)
    "#{:erlang.float_to_binary(ratio, [:compact, {:decimals, 2}])}x"
  end

  def out_in_ratio(_, _), do: "—"

  @doc "Effective observed cost per 1M total tokens (prompt + completion), or `—`."
  def effective_cost_per_1m(cost, prompt, completion)
      when is_struct(cost, Decimal) and is_integer(prompt) and is_integer(completion) do
    total_tokens = prompt + completion

    if total_tokens > 0 do
      cost
      |> Decimal.mult(Decimal.new(1_000_000))
      |> Decimal.div(Decimal.new(total_tokens))
      |> money()
    else
      "—"
    end
  end

  def effective_cost_per_1m(_, _, _), do: "—"

  @doc "Count distinct providers (by model_provider_id) in a provider breakdown."
  def distinct_providers(rows) when is_list(rows) do
    rows |> Enum.map(& &1.model_provider_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length()
  end

  @doc "Count distinct users (by user_email) in a member breakdown."
  def distinct_users(rows) when is_list(rows) do
    rows |> Enum.map(& &1.user_email) |> Enum.uniq() |> length()
  end

  def tier_badge_class("S"), do: "badge-success"
  def tier_badge_class("A"), do: "badge-info"
  def tier_badge_class("B"), do: "badge-warning"
  def tier_badge_class("C"), do: "badge-warning badge-outline"
  def tier_badge_class("D"), do: "badge-error"
  def tier_badge_class("alto"), do: "badge-error"
  def tier_badge_class("regular"), do: "badge-warning"
  def tier_badge_class("bajo"), do: "badge-ghost"
  def tier_badge_class(_), do: "badge-ghost"

  def hour_label(hour) when hour in 0..23, do: "#{pad2(hour)}:00"

  def hour_usage_stacked_max(rows) do
    rows |> Enum.map(& &1.total_requests) |> Enum.max(fn -> 0 end)
  end

  @doc """
  Altura de barra en % usando escala raíz cuadrada.

  Las distribuciones por hora tienen picos muy marcados (horas laborales)
  y valles casi en cero (madrugada). Con escala lineal las barras chicas
  se vuelven invisibles; sqrt comprime los picos y levanta los valles,
  manteniendo el orden relativo.
  """
  def hour_usage_bar_height(requests, max) when max > 0 do
    pct = :math.sqrt(requests / max) * 100
    max(Float.round(pct, 1), 8.0)
  end

  def hour_usage_bar_height(_requests, _max), do: 0

  @doc """
  "Nice number" para ticks del eje Y (1, 2, 5 × 10^n).
  """
  def nice_ceiling(value) when value <= 0, do: 10

  def nice_ceiling(value) do
    exp = :math.log10(value) |> Float.floor() |> round()
    base = :math.pow(10, exp)
    fraction = value / base

    nice_fraction =
      cond do
        fraction <= 1 -> 1
        fraction <= 2 -> 2
        fraction <= 5 -> 5
        true -> 10
      end

    round(nice_fraction * base)
  end

  @doc "Genera `count` ticks (sin incluir 0) hasta un techo 'nice' para el eje Y."
  def y_axis_ticks(max, count \\ 3) do
    ceiling = nice_ceiling(max)

    1..count
    |> Enum.map(fn i -> round(ceiling * i / count) end)
    |> Enum.uniq()
  end

  # ── Reparto del período: por modelo / por proveedor ───────────────────────

  @doc """
  Filas del listado "Por modelo": requests, costo y cuántos proveedores
  sirvieron cada modelo.

  Se deriva en memoria del agregado modelo × proveedor que el Resumen ya
  cargó (`Rollup.usage_by_model_provider_stacked/1`): ninguna query extra.
  """
  def model_rows(rows, sort_by \\ :requests) do
    mapped =
      Enum.map(rows, fn row ->
        %{
          model_id: Map.get(row, :model_id),
          model_name: row.model_name,
          requests: row.total_requests,
          cost_usd:
            Enum.reduce(row.providers, Decimal.new(0), fn p, acc ->
              Decimal.add(acc, p.cost_usd)
            end),
          provider_count: length(row.providers)
        }
      end)

    case sort_by do
      :cost ->
        Enum.sort(mapped, fn a, b ->
          case Decimal.compare(a.cost_usd, b.cost_usd) do
            :eq -> a.requests >= b.requests
            :gt -> true
            :lt -> false
          end
        end)

      _ ->
        Enum.sort_by(mapped, & &1.requests, :desc)
    end
  end

  @doc """
  Reparto de un valor sobre el total del período, en % (0.0 sin total).
  """
  def share_pct(_value, total) when total in [0, nil], do: 0.0

  def share_pct(value, total), do: Float.round(value / total * 100, 1)

  @doc "Requests totales del agregado modelo × proveedor (base del reparto)."
  def model_provider_total(rows) do
    Enum.reduce(rows, 0, &(&1.total_requests + &2))
  end

  @doc "Costo total del agregado modelo × proveedor (base del reparto por costo)."
  def model_provider_total_cost(rows) do
    Enum.reduce(rows, Decimal.new(0), fn r, acc ->
      row_cost =
        Map.get(r, :total_cost_usd) ||
          Enum.reduce(r.providers, Decimal.new(0), fn p, p_acc ->
            Decimal.add(p_acc, p.cost_usd)
          end)

      Decimal.add(acc, row_cost)
    end)
  end

  @provider_colors ~w(
    bg-blue-500
    bg-emerald-500
    bg-amber-500
    bg-rose-500
    bg-violet-500
    bg-cyan-500
    bg-orange-500
    bg-pink-500
    bg-teal-500
    bg-indigo-500
    bg-lime-500
    bg-fuchsia-500
    bg-sky-500
    bg-red-500
    bg-purple-500
    bg-green-500
  )

  @doc "Color de fondo para un proveedor por su índice en la leyenda."
  def provider_color(index) do
    Enum.at(@provider_colors, rem(index, length(@provider_colors)))
  end

  @doc """
  Etiqueta de proveedor lista para pintar.

  Los logs sin `provider_id` (fallo antes del routing, o provider borrado)
  llegan con el centinela `"no provider"`, que es un valor de DATOS: `Logs` y
  `Metrics.Rollup` lo devuelven sin traducir para que la tarjeta compartida no
  cambie de nombre entre pestañas. Aquí, ya en la vista, sí se traduce.
  """
  def provider_label("no provider"), do: gettext("no provider")
  def provider_label(provider_name), do: provider_name

  @doc """
  Color para un proveedor en la leyenda, buscando su índice por nombre.
  """
  def provider_legend_color(provider_name, legend) do
    idx =
      legend
      |> Enum.with_index()
      |> Enum.find_value(fn {entry, i} -> if entry.provider_name == provider_name, do: i end)

    provider_color(idx || 0)
  end

  @doc """
  Leyenda de proveedores agregados: nombre, logo del catálogo, requests
  totales y costo total. Ordenada por requests desc.

  El logo y el id del proveedor se colapsan por nombre (varios ids pueden
  compartir nombre): sirve el del primer id que traiga identidad del catálogo.
  """
  def provider_legend(rows, sort_by \\ :requests) do
    grouped =
      rows
      |> Enum.flat_map(& &1.providers)
      |> Enum.group_by(& &1.provider_name)
      |> Enum.map(fn {provider_name, entries} ->
        requests = Enum.reduce(entries, 0, &(&1.requests + &2))

        cost =
          Enum.reduce(entries, Decimal.new(0), fn e, acc ->
            Decimal.add(acc, e.cost_usd)
          end)

        %{
          provider_name: provider_name,
          provider_logo_url: Enum.find_value(entries, &Map.get(&1, :provider_logo_url)),
          provider_stats_id: Enum.find_value(entries, &Map.get(&1, :provider_stats_id)),
          requests: requests,
          cost_usd: cost
        }
      end)

    case sort_by do
      :cost ->
        Enum.sort(grouped, fn a, b ->
          case Decimal.compare(a.cost_usd, b.cost_usd) do
            :eq -> a.requests >= b.requests
            :gt -> true
            :lt -> false
          end
        end)

      _ ->
        Enum.sort_by(grouped, & &1.requests, :desc)
    end
  end

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc """
  Cache hit percentage: cache_read_tokens / prompt_tokens × 100.

  Un cero es un DATO, no una ausencia: con tráfico de entrada y ningún
  acierto rinde `"0.0%"`. `"—"` sólo cuando no hay denominador
  (`prompt_tokens` en 0/nil) o la entrada no es válida.
  """
  def cache_hit_pct(prompt_tokens, cache_read_tokens)
      when is_integer(prompt_tokens) and prompt_tokens > 0 and
             is_integer(cache_read_tokens) and cache_read_tokens >= 0 do
    pct = Float.round(cache_read_tokens / prompt_tokens * 100, 1)
    "#{:erlang.float_to_binary(pct, [:compact, {:decimals, 1}])}%"
  end

  def cache_hit_pct(_prompt_tokens, _cache_read_tokens), do: "—"

  @doc """
  Tokens a list row consumed in the period: input + output + cache writes.

  Cache reads already sit inside the input, so they are never added again.
  The formula lives in `UsageNormalizer.total_tokens/1`, next to the
  documentation of each counter.
  """
  def total_tokens(row), do: UsageNormalizer.total_tokens(row)

  def model_token_breakdown(row) when is_map(row) do
    total =
      Map.get(row, :total_tokens) ||
        (Map.get(row, :prompt_tokens, 0) || 0) + (Map.get(row, :completion_tokens, 0) || 0)

    paid =
      (Map.get(row, :billable_prompt_tokens, 0) || 0) +
        (Map.get(row, :billable_completion_tokens, 0) || 0)

    unpriced =
      (Map.get(row, :unpriced_prompt_tokens, 0) || 0) +
        (Map.get(row, :unpriced_completion_tokens, 0) || 0)

    free = max(total - paid - unpriced, 0)

    %{total: total, paid: paid, free: free, unpriced: unpriced}
  end

  def model_token_breakdown(_), do: %{total: 0, paid: 0, free: 0, unpriced: 0}

  @doc """
  Filtra filas de modelos por `provider_id` cuando el usuario selecciona un
  proveedor en `/stats/models`. En vista `:model`, conserva modelos cuyo
  resumen `:providers` incluye al proveedor (o la fila misma si es plana).
  """
  def filter_models_by_provider(rows, nil) when is_list(rows), do: rows
  def filter_models_by_provider(rows, "") when is_list(rows), do: rows

  def filter_models_by_provider(rows, provider_id)
      when is_list(rows) and is_binary(provider_id) do
    Enum.filter(rows, fn row ->
      cond do
        Map.has_key?(row, :provider_id) ->
          row.provider_id == provider_id

        is_list(Map.get(row, :providers)) ->
          Enum.any?(row.providers, &(&1.provider_id == provider_id))

        true ->
          false
      end
    end)
  end

  @doc """
  Devuelve la lista ordenada de opciones `{provider_id, provider_name}`
  presentes en las filas cargadas de `/stats/models`.
  """
  def model_provider_options(rows) when is_list(rows) do
    rows
    |> Enum.flat_map(fn row ->
      cond do
        is_list(Map.get(row, :providers)) -> row.providers
        Map.get(row, :provider_id) -> [row]
        true -> []
      end
    end)
    |> Enum.reject(&is_nil(&1.provider_id))
    |> Enum.uniq_by(& &1.provider_id)
    |> Enum.sort_by(& &1.provider_name)
    |> Enum.map(&{&1.provider_id, &1.provider_name})
  end

  def model_provider_options(_), do: []

  @doc """
  Formatea un porcentaje sobre un total entero (e.g. `"80%"` o `"0%"`).
  """
  def token_pct(_part, 0), do: "0%"

  def token_pct(part, total) when is_integer(total) and total > 0 do
    "#{round(part / total * 100)}%"
  end

  @doc """
  Adds `total_tokens` to every row of a list so tables, sorting and CSV
  exports all read the same key.
  """
  def with_total_tokens(rows) when is_list(rows) do
    Enum.map(rows, fn row ->
      total = total_tokens(row)
      updated = Map.put(row, :total_tokens, total)

      if Map.has_key?(row, :billable_prompt_tokens) do
        breakdown = model_token_breakdown(updated)

        updated
        |> Map.put(:paid_tokens, breakdown.paid)
        |> Map.put(:free_tokens, breakdown.free)
        |> Map.put(:unpriced_tokens, breakdown.unpriced)
      else
        updated
      end
    end)
  end

  @doc "The user-facing definition of the total, shown on the column headers."
  def total_tokens_hint,
    do:
      gettext(
        "Input + output + cache writes of the period. Cache reads are already included in the input."
      )

  # ── Drill-down sparkline helpers ─────────────────────────────────────────

  @doc """
  Pivot daily series rows into a day-bucketed map for the sparkline chart.

  Input rows: [%{date: DateTime, label: String, request_count: integer}]

  Output: %{
    days: [Date],           # ordered unique days
    series: %{
      "label" => %{date => count}
    }
  }
  """
  def pivot_daily_series(rows, metric \\ :requests) when is_list(rows) do
    days =
      rows
      |> Enum.map(&DateTime.to_date(&1.date))
      |> Enum.uniq()
      |> Enum.sort()

    series =
      rows
      |> Enum.group_by(& &1.label)
      |> Map.new(fn {label, entries} ->
        by_date =
          Map.new(entries, fn entry ->
            val =
              case metric do
                :cost ->
                  entry
                  |> Map.get(:total_cost_usd, Decimal.new(0))
                  |> Decimal.to_float()

                _ ->
                  entry.request_count
              end

            {DateTime.to_date(entry.date), val}
          end)

        {label, by_date}
      end)

    # Logo de la etiqueta para las leyendas del sparkline (sólo las series de
    # proveedores traen `label_logo`; las de modelos vienen nil → fallback).
    logos =
      rows
      |> Enum.group_by(& &1.label)
      |> Map.new(fn {label, entries} ->
        {label, Enum.find_value(entries, &Map.get(&1, :label_logo))}
      end)

    %{days: days, series: series, logos: logos}
  end

  @doc "Sparkline bar height in % using sqrt scale."
  def sparkline_bar_height(count, _max) when count in [0, 0.0], do: 0.0

  def sparkline_bar_height(count, max) when max > 0 and count > 0 do
    pct = :math.sqrt(count / max) * 100
    max(Float.round(pct, 1), 4.0)
  end

  def sparkline_bar_height(_count, _max), do: 0.0

  @doc "Color for a sparkline label by index (reuses provider color palette)."
  def sparkline_color(index) do
    provider_color(index)
  end

  @doc "Total requests for a label across all days."
  def sparkline_label_total(by_date) do
    by_date |> Map.values() |> Enum.sum()
  end

  def accent_bg("primary"), do: "bg-primary/10"
  def accent_bg("success"), do: "bg-success/10"
  def accent_bg("accent"), do: "bg-accent/10"
  def accent_bg(_), do: "bg-base-300"

  def accent_text("primary"), do: "text-primary"
  def accent_text("success"), do: "text-success"
  def accent_text("accent"), do: "text-accent"
  def accent_text(_), do: "text-base-content/60"

  @doc "Sort a breakdown list by field and direction."
  def sort_rows([], _field, _direction), do: []

  # The sort state is shared by every table of the page: a table that does not
  # carry the sort field keeps its own (rank) order instead of being shuffled.
  def sort_rows(rows, field, direction) when is_atom(field) do
    if Enum.any?(rows, &(Map.get(&1, field) != nil)),
      do: sort_ranked(rows, field, direction),
      else: rows
  end

  def sort_rows(rows, field, direction), do: sort_ranked(rows, field, direction)

  defp sort_ranked(rows, field, direction) do
    Enum.sort_by(rows, &Map.get(&1, field), fn a, b ->
      case {a, b} do
        {nil, nil} ->
          true

        {nil, _} ->
          direction == :asc

        {_, nil} ->
          direction == :desc

        {a, b} ->
          if direction == :asc do
            compare_values(a, b) != :gt
          else
            compare_values(a, b) != :lt
          end
      end
    end)
  end

  defp compare_values(a, b) when is_struct(a, Decimal) and is_struct(b, Decimal),
    do: Decimal.compare(a, b)

  defp compare_values(a, b) when is_binary(a) and is_binary(b), do: if(a <= b, do: :lt, else: :gt)
  defp compare_values(a, b), do: if(a <= b, do: :lt, else: :gt)

  @doc """
  True si el texto del buscador aparece en alguno de los campos dados.

  El buscador de los listados rankeados filtra en vivo por nombre/correo;
  texto vacío (o sólo espacios) deja pasar todo.
  """
  def matches?(query, fields)

  def matches?(query, _fields) when query in [nil, ""], do: true

  def matches?(query, fields) when is_binary(query) do
    q = query |> String.trim() |> String.downcase()

    q == "" or
      Enum.any?(List.wrap(fields), fn
        nil -> false
        field -> String.contains?(field |> to_string() |> String.downcase(), q)
      end)
  end

  # ── Identidad del proveedor (logo del catálogo) ─────────────────────────

  @doc """
  Chip con el logo del proveedor (identidad del catálogo models.dev) y el
  icono genérico de fallback para los customs, que no tienen logo.

  Delega en la primitiva compartida `CoreComponents.logo_chip/1` (el chip blanco
  fijo vive ahí para que catálogo, stats y dashboard no copien el markup).
  `size`: "sm" 24px para leyendas y listados, "md" 32px para cabeceras.
  """
  attr :logo_url, :any, default: nil
  attr :size, :string, default: "sm", values: ~w(sm md)
  attr :rest, :global

  def provider_logo(assigns) do
    ~H"""
    <.logo_chip logo_url={@logo_url} size={@size} {@rest} />
    """
  end

  # ── Ranked list (listados de Users, Models y Providers) ────────────────
  #
  # Los rankings del hub se muestran como LISTADO, no como tabla: un rango con
  # color para el top 3, el nombre como identificador y sus métricas a la
  # derecha. Los tres comparten estos componentes para verse iguales.

  @doc """
  Buscador en vivo de un listado. Emite `filter_list` con
  `%{"value" => texto}`; el LiveView re-renderiza el listado filtrado.
  """
  attr :id, :string, required: true
  attr :value, :any, default: ""
  attr :placeholder, :string, default: "Filtrar…"

  def list_search(assigns) do
    ~H"""
    <.form for={%{}} phx-change="filter_list" phx-submit="filter_list" id={"#{@id}-form"}>
      <div class="relative">
        <.icon
          name="hero-magnifying-glass"
          class="w-4 h-4 absolute left-3 top-1/2 -translate-y-1/2 text-base-content/40"
        />
        <input
          type="text"
          name="value"
          id={@id}
          value={@value}
          placeholder={@placeholder}
          phx-debounce="250"
          autocomplete="off"
          class="input input-sm input-bordered pl-9 w-full sm:w-64"
        />
      </div>
    </.form>
    """
  end

  @doc """
  Filas visibles de un listado largo: las primeras `per_page` (o las que el
  usuario ya haya desplegado con "Ver más").

  El conteo desplegado vive en el socket, por clave de listado, así que cada
  tabla del detalle se despliega por su cuenta sin tocar los datos cargados.
  """
  def shown_rows(rows, key, shown_counts, per_page) do
    Enum.take(rows, Map.get(shown_counts, key, per_page))
  end

  @doc """
  Botón "Ver más" de un listado largo: suelta la siguiente tanda de `per_page`
  filas sin recargar nada.

  Emite `show_more` con la clave del listado (`key`), que es la que el LiveView
  usa para llevar el conteo desplegado. El botón no pinta nada cuando ya se ve
  todo el listado.
  """
  attr :key, :string, required: true
  attr :id, :string, required: true
  attr :top, :integer, required: true
  attr :total, :integer, required: true

  def show_more(assigns) do
    ~H"""
    <div :if={@total > @top} class="flex justify-center mt-3">
      <button
        phx-click="show_more"
        phx-value-key={@key}
        class="btn btn-ghost btn-xs"
        id={@id}
      >
        {gettext("Show more (%{count} remaining)", count: @total - @top)}
      </button>
    </div>
    """
  end

  @doc """
  Botón CSV compartido de las superficies de /stats: el mismo marcado en
  cada vista (icono + etiqueta gettext "CSV"), un `href` por página. El id
  (`csv-<sufijo>`) es el que los tests fijan (`#csv-models`, `#csv-overview`, …).
  """
  attr :href, :string, required: true
  attr :id, :string, required: true

  def csv_link(assigns) do
    ~H"""
    <.link href={@href} class="btn btn-sm btn-ghost" id={@id}>
      <.icon name="hero-arrow-down-tray" class="w-4 h-4" /> {gettext("CSV")}
    </.link>
    """
  end

  @doc """
  Card skeleton shared by the six /stats ranked list tabs (models, providers,
  users, groups, services, agents): header (title + description), live search,
  CSV link, the table wrapper div, totals footer, "show more" button and the
  "no data for this period" paragraph.

  The tabs keep only what genuinely differs: the row computation (filter,
  rank-by-period) and the `<.table>` itself with its columns, passed through
  the `:table` slot (the default `*-list-empty` inner block is provided by
  `Stats.ranked_list_table_empty`), and the metric spans of the totals footer
  as a `:totals` slot. When `show_table_when_empty` is false (default) and
  `has_data` is false, everything after the header collapses to the "no data
  for this period" paragraph, exactly as the original tabs did; agents renders
  the table even with no data, so it passes `show_table_when_empty`.
  """
  attr :id_key, :string,
    required: true,
    doc: "prefix of the tab's DOM ids (`<id_key>-ranking`, `<id_key>-list-search`, …)"

  attr :icon, :string, required: true, doc: "hero icon of the card title"
  attr :title, :string, required: true
  attr :csv_type, :string, required: true, doc: "export type and `csv-*` link id suffix"
  attr :period, :any, required: true
  attr :search_placeholder, :string, required: true
  attr :list_search, :any, default: ""
  attr :has_data, :boolean, required: true

  attr :show_table_when_empty, :boolean,
    default: false,
    doc: "agents renders the table even with no data"

  attr :no_data_text, :string, default: nil

  attr :table_id, :string,
    required: true,
    doc: "id of the tab's `<.table>` (`*-table-totals` derives from it)"

  attr :rows, :list, required: true, doc: "filtered rows (show-more uses its length)"
  attr :list_rows, :list, required: true
  attr :totals_data, :any, default: nil, doc: "totals map; when nil the metric spans are skipped"
  attr :total_line, :string, required: true, doc: "`Total · N <noun>` line (already translated)"

  slot :table, required: true, doc: "the tab's `<.table>` with its columns and `:empty` block"
  slot :totals, doc: "metric spans of the totals footer (only rendered when `totals_data` is set)"
  slot :description, required: true
  slot :filter, doc: "optional extra filter controls rendered beside the search box"

  def ranked_list_card(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="card bg-base-100 border border-base-300 shadow-sm" id={"#{@id_key}-ranking"}>
        <div class="card-body">
          <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
            <div class="min-w-0">
              <h2 class="card-title text-base">
                <.icon name={@icon} class="w-5 h-5 text-base-content/60 shrink-0" />
                {@title}
              </h2>
              <p class="text-xs text-base-content/60 mt-1">
                {render_slot(@description)}
              </p>
            </div>
            <div class="flex flex-wrap items-center gap-2 shrink-0">
              {render_slot(@filter)}
              <.list_search
                :if={@has_data}
                id={"#{@id_key}-list-search"}
                value={@list_search}
                placeholder={@search_placeholder}
              />
              <.csv_link
                href={"/stats/export?type=#{@csv_type}&period=#{@period}"}
                id={"csv-#{@csv_type}"}
              />
            </div>
          </div>
          <%= if @has_data or @show_table_when_empty do %>
            <div class="mt-3 overflow-x-auto">
              {render_slot(@table)}
            </div>
            <div
              id={"#{@table_id}-totals"}
              class="mt-3 flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1 text-xs"
            >
              <span class="font-semibold text-base-content/70">
                {@total_line}
              </span>
              <%= if @totals_data do %>
                <div class="flex flex-wrap items-baseline gap-x-5 gap-y-1 font-mono tabular-nums text-base-content/80">
                  {render_slot(@totals)}
                </div>
              <% end %>
            </div>
            <.show_more
              key={"#{@id_key}-list"}
              id={"#{@id_key}-list-more"}
              top={length(@list_rows)}
              total={length(@rows)}
            />
          <% else %>
            <p id={"#{@id_key}-empty"} class="text-sm text-base-content/40 py-6 text-center">
              {@no_data_text}
            </p>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Default empty-state block of the ranked list tables: the `*-list-empty`
  inner block with the magnifying-glass icon and the "No matches." message.
  The id keeps the `<tab>-list-empty` shape each tab already pinned.
  """
  attr :id, :string, required: true, doc: "existing DOM id (`model-list-empty`, …)"

  def ranked_list_table_empty(assigns) do
    ~H"""
    <div id={@id}>
      <.icon name="hero-magnifying-glass" class="w-10 h-10 mx-auto mb-2 opacity-40" />
      <p>{gettext("No matches.")}</p>
    </div>
    """
  end

  @doc """
  Enlace al detalle de un perfil de límites desde un listado de usuarios o miembros.

  Los desgloses por usuario/miembro ya traen el perfil de límites de cada fila, así que el
  nombre del perfil de límites es siempre navegable a su detalle: sin esto, un listado de
  usuarios deja el perfil de límites como texto muerto y no hay camino de ida al perfil de límites.

  Dentro del hub (`/stats`) navega con `patch`: no se sale del LiveView y el
  enlace arrastra el período elegido, como el resto de los enlaces internos —
  por eso `period` es obligatorio ahí. Las vistas de stats que son su propio
  LiveView (`/stats/users/:id`) pasan `navigate: true`, que cruza de LiveView.
  """
  attr :group_id, :any, required: true
  attr :name, :any, required: true
  attr :period, :any, default: nil
  attr :navigate, :boolean, default: false
  attr :id, :string, default: nil

  def group_link(assigns) do
    ~H"""
    <.link
      :if={@navigate}
      navigate={~p"/stats/profiles/#{@group_id}"}
      class={group_link_class()}
      title={@name}
      id={@id}
    >{@name}</.link>
    <.link
      :if={not @navigate}
      patch={~p"/stats/profiles/#{@group_id}?period=#{@period}"}
      class={group_link_class()}
      title={@name}
      id={@id}
    >{@name}</.link>
    """
  end

  # Mismo badge en las dos variantes: si el enlace cambiara de forma al cruzar
  # de LiveView, la misma columna se vería distinta según la página.
  defp group_link_class,
    do: "badge badge-sm badge-ghost max-w-[140px] truncate hover:bg-base-300"

  @doc """
  Rango del listado: 1º/2º/3º destacados (oro/plata/bronce), el resto neutro.
  """
  attr :rank, :any, required: true

  def rank_badge(assigns) do
    ~H"""
    <span
      class={["badge badge-sm border w-8 justify-center font-mono tabular-nums", rank_class(@rank)]}
      aria-label={"Puesto #{@rank}"}
    >
      {@rank}
    </span>
    """
  end

  defp rank_class(1), do: "bg-warning text-warning-content border-warning"
  defp rank_class(2), do: "bg-base-300 text-base-content border-base-300"
  defp rank_class(3), do: "bg-secondary text-secondary-content border-secondary"
  defp rank_class(_), do: "bg-base-200 text-base-content/50 border-transparent"

  @doc """
  Puesto de una tabla de ranking: medalla (oro/plata/bronce) para el 1º, 2º y
  3º, número para el resto. El color vive en el `<span>` que también lleva el
  `aria-label="Puesto N"`, así el puesto es verificable en tests aunque el
  texto sea un icono.
  """
  attr :rank, :any, required: true

  def medal(assigns) do
    ~H"""
    <span
      class={["inline-flex items-center justify-center w-8 h-6", medal_class(@rank)]}
      aria-label={"Puesto #{@rank}"}
    >
      <%= if @rank in 1..3 do %>
        <.icon name="hero-trophy" class="w-4 h-4" />
      <% else %>
        {@rank}
      <% end %>
    </span>
    """
  end

  defp medal_class(1), do: "bg-warning text-warning-content rounded"
  defp medal_class(2), do: "bg-base-300 text-base-content rounded"
  defp medal_class(3), do: "bg-secondary text-secondary-content rounded"
  defp medal_class(_), do: "font-mono text-sm tabular-nums text-base-content/50"

  @doc """
  Fila de un listado rankeado: rango + título (con subtítulo opcional) y el
  slot `:metrics` a la derecha. Misma estructura en los tres rankings.

  El slot `:leading` pinta lo que va pegado al título por delante — hoy el chip
  del logo del proveedor en el reparto del Resumen — sin cambiar el ranking.
  """
  attr :rank, :any, required: true
  attr :title, :any, required: true
  attr :subtitle, :any, default: nil
  attr :href, :string, default: nil
  attr :rest, :global, include: ~w(id)
  slot :leading
  slot :metrics

  def ranked_row(assigns) do
    ~H"""
    <li class="flex items-center gap-3 px-1 py-2.5 border-b border-base-300 last:border-b-0" {@rest}>
      <.rank_badge rank={@rank} />
      <div :if={@leading != []} class="shrink-0">
        {render_slot(@leading)}
      </div>
      <div class="min-w-0 flex-1">
        <%= if @href do %>
          <.link navigate={@href} class="font-medium truncate link link-hover block">
            {@title}
          </.link>
        <% else %>
          <div class="font-medium truncate" title={@title}>{@title}</div>
        <% end %>
        <div :if={@subtitle} class="text-xs text-base-content/50 truncate">{@subtitle}</div>
      </div>
      <div class="flex items-center gap-3 shrink-0">
        {render_slot(@metrics)}
      </div>
    </li>
    """
  end

  @doc """
  Métrica del listado: etiqueta en mayúsculas sobre el valor, para que las
  columnas de la tabla anterior sigan siendo legibles sin encabezados. El
  valor puede venir en `value` o como bloque (badges, spans con color).

  El fallback va por `empty_block?/1` y no por `render_slot/2`: un componente
  con `slot :inner_block` recibe `[]` (lista vacía, *truthy* en Elixir) cuando
  se llama sin bloque, así que un `if @inner_block` mandaba todo valor escalar
  a un slot vacío y la celda se pintaba en blanco.
  """
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :class, :any, default: nil
  slot :inner_block

  def metric_cell(assigns) do
    ~H"""
    <div class="text-right">
      <div class="text-[10px] uppercase tracking-wide text-base-content/40 whitespace-nowrap">
        {@label}
      </div>
      <div class={["font-mono text-sm text-right tabular-nums", @class]}>
        <%= if empty_block?(@inner_block) do %>
          {@value}
        <% else %>
          {render_slot(@inner_block)}
        <% end %>
      </div>
    </div>
    """
  end

  defp empty_block?(nil), do: true
  defp empty_block?([]), do: true
  defp empty_block?(_slots), do: false

  # ── Budget usage components (compartidos por todas las secciones) ──────

  @doc """
  Barra de uso de presupuesto (gasto vs límite del mes UTC). El tamaño
  lo pone `pct` (0-100+); el color cruza el 80%. `nil` en pct = sin
  límite (barra neutra). Reutilizada por En vivo, Resumen, Usuarios,
  Perfiles de límites y Servicios.
  """
  attr :spend, :any, required: true, doc: "Decimal — gasto del mes UTC"
  attr :limit, :any, default: nil, doc: "Decimal | nil — límite mensual (nil = ilimitado)"
  attr :pct, :any, default: nil, doc: "float | nil — 0-100+ ya calculado"

  attr :label, :string,
    default: "Mes",
    doc: "Prefijo del texto (Mes, Perfil de límites, Servicio…)"

  attr :compact, :boolean, default: false, doc: "Versión mini para tablas"

  def budget_bar(assigns) do
    ~H"""
    <div class={if(@compact, do: "flex items-center gap-2", else: "space-y-1.5")}>
      <div class={[@compact && "flex-1", "w-full bg-base-300 rounded-full h-1.5 min-w-12"]}>
        <div
          class={[
            "h-1.5 rounded-full transition-all duration-500",
            budget_bar_color(@pct)
          ]}
          style={"width: #{budget_bar_width(@pct)}%"}
        >
        </div>
      </div>
      <span class={[
        "text-xs tabular-nums whitespace-nowrap",
        if(@compact, do: "text-base-content/60", else: "text-base-content/50")
      ]}>
        {format_decimal(@spend)}
        <span :if={@limit} class="text-base-content/40">
          / {format_decimal(@limit)}
        </span>
        <span :if={is_nil(@limit)} class="text-base-content/40"> · {gettext("No budget")}</span>
      </span>
    </div>
    """
  end

  defp budget_bar_color(nil), do: "bg-base-content/20"
  defp budget_bar_color(pct) when pct >= 100, do: "bg-error"
  defp budget_bar_color(pct) when pct >= 80, do: "bg-warning"
  defp budget_bar_color(_), do: "bg-success"

  defp budget_bar_width(nil), do: 0
  defp budget_bar_width(pct) when pct >= 100, do: 100
  defp budget_bar_width(pct) when pct < 1, do: 2
  defp budget_bar_width(pct), do: trunc(pct)

  @doc """
  Badge de estado de presupuesto para tablas: OK / ≥80% / agotado /
  sin presupuesto (sin techo mensual asignado).
  """
  attr :pct, :any, default: nil
  attr :exhausted?, :any, default: false

  def budget_badge(assigns) do
    ~H"""
    <span class={[
      "badge badge-sm whitespace-nowrap",
      cond do
        @exhausted? or (@pct != nil and @pct >= 100) -> "badge-error"
        @pct != nil and @pct >= 80 -> "badge-warning"
        @pct == nil -> "badge-ghost"
        true -> "badge-success"
      end
    ]}>
      <%= cond do %>
        <% @exhausted? or (@pct != nil and @pct >= 100) -> %>
          {gettext("Exhausted")}
        <% @pct != nil and @pct >= 80 -> %>
          ≥80%
        <% @pct == nil -> %>
          {gettext("No budget")}
        <% true -> %>
          OK
      <% end %>
    </span>
    """
  end

  @doc """
  Monto en USD con 2 decimales: los techos y top-ups se leen como dinero, y
  `format_decimal/1` deja 4 decimales (útil para métricas, ruidoso aquí).
  """
  def format_usd(%Decimal{} = d) do
    d
    |> Decimal.round(2, :half_up)
    |> Decimal.to_string(:normal)
  end

  @doc """
  Porcentaje consumido del techo mensual (`nil` = sin techo definido → sin
  barra). Un techo en cero está al 100%: bloquea todo.
  """
  def credit_pct(%{limit_usd: limit, limit_spend_usd: spent}) when not is_nil(limit) do
    if Decimal.compare(limit, Decimal.new(0)) == :gt do
      spent
      |> Decimal.div(limit)
      |> Decimal.mult(Decimal.new(100))
      |> Decimal.round(1)
      |> Decimal.to_float()
      |> min(100.0)
    else
      100.0
    end
  end

  def credit_pct(_), do: nil

  @doc """
  ¿Trae crédito de top-up vigente? Sin techo mensual es el único camino de gasto
  del sujeto.
  """
  def has_topup_credit?(credit) do
    case Map.get(credit, :remaining_topup_usd) do
      %Decimal{} = remaining -> Decimal.compare(remaining, Decimal.new(0)) == :gt
      _ -> false
    end
  end

  @doc """
  Celda de techo mensual compartida por las tablas de Usuarios y Servicios:
  ilimitado, sin presupuesto (con o sin top-up) o barra de consumo contra el
  techo. Un solo componente para que las dos tablas no deriven en lecturas
  distintas del mismo dato.

  `credit` es el resumen del motor (`Credits.summaries/1` / `service_summaries/1`)
  y el contenedor (`<td id="credit-…">`) lo pone quien la usa.
  """
  attr :credit, :any, required: true, doc: "resumen del motor (map) o nil"

  def budget_cell(assigns) do
    ~H"""
    <%= case @credit do %>
      <% nil -> %>
        <span class="text-base-content/30">—</span>
      <% %{unlimited?: true} -> %>
        <span
          class="badge badge-sm badge-success badge-outline"
          title={gettext("Marked unlimited: no monthly ceiling")}
        >
          {gettext("Unlimited")}
        </span>
      <% %{limit_usd: nil} = credit -> %>
        <%!-- Sin techo mensual sólo hay camino de gasto si trae top-ups
             vigentes. Sin ellos el proxy responde 402, así que el estado real
             es «sin presupuesto», no «sin límite» (que se leía como si no
             tuviera tope). --%>
        <%= if has_topup_credit?(credit) do %>
          <span
            class="badge badge-sm badge-info badge-outline"
            title={
              gettext("No monthly budget: it only spends against its top-ups (single-use credit)")
            }
          >
            Top-up ${format_usd(credit.remaining_topup_usd)}
          </span>
        <% else %>
          <span
            class="badge badge-sm badge-warning badge-outline"
            title={
              gettext(
                "No monthly budget and no top-ups: it cannot spend until a budget or a top-up is assigned"
              )
            }
          >
            {gettext("No budget")}
          </span>
        <% end %>
      <% credit -> %>
        <%!-- Consumo debitado al techo contra el techo (la misma lectura que
             /stats y el dashboard): cifra y barra crecen en el mismo sentido. --%>
        <% cpct = credit_pct(credit) %>
        <div class="flex items-center gap-2">
          <.budget_bar
            compact
            spend={credit.limit_spend_usd}
            limit={credit.limit_usd}
            pct={cpct}
          />
          <.budget_badge pct={cpct} />
        </div>
    <% end %>
    """
  end
end
