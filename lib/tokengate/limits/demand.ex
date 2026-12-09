defmodule Tokengate.Limits.Demand do
  @moduledoc """
  Demanda por (modelo, sujeto) y los leases del gate de demanda de una ruta.

  Una ruta puede exigir que el sujeto traiga **más de** N requests en el último
  minuto — y, si el operador lo puso, más de X tokens — para que esa ruta le
  sirva. Es la forma de reservar la bolsa de una oferta barata/limitada para
  quien de verdad está consumiendo el modelo, sin dejar fuera a los demás: los
  que no califican caen a las otras rutas del modelo.

  ## El lease

  Calificar cuesta una lectura de contadores; hacerlo en cada request sería
  caro y además haría que el tráfico oscile. Por eso, al calificar, el sujeto
  recibe un lease de `demand_lease_seconds` (5 minutos por defecto): durante ese
  rato la ruta le sirve sin volver a mirar nada. Al vencer se re-evalúa el
  último minuto.

  La llave es `(ruta, sujeto)`, no la ruta sola: que un pesado califique no
  abre la ruta para los chicos.

  ## Por qué el contador es del MODELO y no de la oferta

  El contador de consumo se lleva por `(modelo, sujeto)`, no por
  `(oferta, sujeto)`. La razón no es comodidad: con la llave por oferta el gate
  se cierra solo. Un sujeto sólo calificaría consumiendo esa oferta, y no puede
  consumirla hasta calificar — el único modo de entrar sería la escotilla (la
  ruta como último recurso) o que la misma oferta esté montada en otra ruta sin
  gate. Medido por modelo, el contador crece con el tráfico que el sujeto SÍ
  hace, y el gate premia a quien ya está consumiendo el modelo.

  El costo de esa decisión: un sujeto puede calificar quemando tokens en otra
  ruta del mismo modelo. Es a propósito.

  ## Tablas

  - `:tokengate_demand` — `{:window, model_id, subject_key, minute}` =>
    `{requests, tokens}` del minuto, y `{:lease, route_id, subject_key}` =>
    `expires_at_ms`.

  ## Fail-open

  Igual que `Limits.Manager`: si la tabla no está (arranque, hot upgrade) el
  gate deja pasar en vez de tumbar el proxy. Un gate que no puede contar no
  debe convertir el proxy en un 403.
  """

  use GenServer

  @table :tokengate_demand
  @sweep_interval_ms 60_000
  # Dos minutos de ventana: el actual y el anterior (para el promedio
  # ponderado). Un bucket más viejo no lo lee nadie.
  @bucket_retention_minutes 2

  # --- API ---

  @doc """
  Llave del sujeto para los contadores: `user:<id>`, `service:<id>` o, cuando
  el miembro no trae ninguno de los dos (keys sueltas), `member:<id>`.

  El contador es del MODELO y el sujeto, no de la ruta: el sujeto consume el
  modelo, y dos rutas que montan la misma oferta no deben partir el conteo.
  """
  @spec subject_key(map() | nil) :: String.t()
  def subject_key(nil), do: "anon"

  def subject_key(member) when is_map(member) do
    cond do
      is_binary(Map.get(member, :user_id)) -> "user:" <> Map.get(member, :user_id)
      is_binary(Map.get(member, :service_id)) -> "service:" <> Map.get(member, :service_id)
      is_binary(Map.get(member, :id)) -> "member:" <> Map.get(member, :id)
      true -> "anon"
    end
  end

  @doc "Suma un request al minuto en curso del par (modelo, sujeto)."
  @spec note_request(binary(), String.t()) :: :ok
  def note_request(model_id, subject_key) do
    fail_open(:ok, fn ->
      :ets.update_counter(
        @table,
        window_key(model_id, subject_key),
        {2, 1},
        {window_key(model_id, subject_key), 0, 0}
      )

      :ok
    end)
  end

  @doc """
  Suma el consumo real (tokens) de un request al minuto en curso. Se llama al
  cerrar la request, con los tokens que reportó el upstream — no con la
  estimación previa.
  """
  @spec note_tokens(binary(), String.t(), non_neg_integer()) :: :ok
  def note_tokens(_model_id, _subject_key, tokens) when not is_integer(tokens) or tokens <= 0,
    do: :ok

  def note_tokens(model_id, subject_key, tokens) do
    fail_open(:ok, fn ->
      key = window_key(model_id, subject_key)
      :ets.update_counter(@table, key, {3, tokens}, {key, 0, 0})
      :ok
    end)
  end

  @doc """
  Consumo del último minuto del par (modelo, sujeto), con el mismo promedio
  ponderado que usa el RPM: el bucket anterior pesa lo que le queda por sangrar
  dentro de la ventana.
  """
  @spec usage(binary(), String.t()) :: %{requests: non_neg_integer(), tokens: non_neg_integer()}
  def usage(model_id, subject_key) do
    fail_open(%{requests: 0, tokens: 0}, fn ->
      now = System.system_time(:second)
      bucket = div(now, 60)
      elapsed = rem(now, 60)
      weight = 60 - elapsed

      {cur_req, cur_tok} = read(model_id, subject_key, bucket)
      {prev_req, prev_tok} = read(model_id, subject_key, bucket - 1)

      %{
        requests: div(prev_req * weight, 60) + cur_req,
        tokens: div(prev_tok * weight, 60) + cur_tok
      }
    end)
  end

  @doc "¿El sujeto tiene lease vivo en esta ruta?"
  @spec lease?(binary(), String.t()) :: boolean()
  def lease?(route_id, subject_key) do
    fail_open(false, fn ->
      case :ets.lookup(@table, lease_key(route_id, subject_key)) do
        [{_key, expires_at}] -> expires_at > now_ms()
        [] -> false
      end
    end)
  end

  @doc "Da (o renueva) el lease del sujeto en la ruta."
  @spec grant(binary(), String.t(), pos_integer()) :: :ok
  def grant(route_id, subject_key, seconds) do
    fail_open(:ok, fn ->
      expires_at = now_ms() + max(seconds, 1) * 1000
      :ets.insert(@table, {lease_key(route_id, subject_key), expires_at})
      :ok
    end)
  end

  @doc """
  Cuántos sujetos tienen lease vivo en esta ruta ahora mismo. Es lo que pinta la
  sección "Rutas por demanda": barato y sin tocar la base.
  """
  @spec active_leases(binary()) :: non_neg_integer()
  def active_leases(route_id) do
    fail_open(0, fn ->
      now = now_ms()

      :ets.select_count(@table, [
        {{{:lease, route_id, :_}, :"$1"}, [{:>, :"$1", now}], [true]}
      ])
    end)
  end

  @doc """
  ¿La ruta le sirve a este sujeto?

  `config` es lo que devuelve `ModelRoute.demand_config/1`; `nil` (ruta sin
  gate) siempre pasa. Si no hay lease vivo, se mira el último minuto: al
  calificar se otorga el lease y se devuelve `true`. La comparación es
  estricta — el umbral es "más de N", no "N o más".
  """
  @spec eligible?(binary(), binary(), String.t(), map() | nil) :: boolean()
  def eligible?(_route_id, _model_id, _subject_key, nil), do: true

  def eligible?(route_id, model_id, subject_key, %{min_requests: _min_requests} = config) do
    cond do
      not table?() ->
        true

      lease?(route_id, subject_key) ->
        true

      crossed?(usage(model_id, subject_key), config) ->
        grant(route_id, subject_key, Map.get(config, :lease_seconds) || 300)
        true

      true ->
        false
    end
  rescue
    # Fail-open también acá: si algo del contador explota, la ruta sirve.
    _error in [ArgumentError, ArithmeticError] -> true
  end

  def eligible?(_route_id, _model_id, _subject_key, _config), do: true

  @doc """
  Reescribe el contador del minuto en curso del par (modelo, sujeto). Lo usan
  las pruebas y la pantalla de diagnóstico; el camino caliente sólo incrementa.
  """
  @spec put_usage(binary(), String.t(), non_neg_integer(), non_neg_integer()) :: :ok
  def put_usage(model_id, subject_key, requests, tokens) do
    :ets.insert(@table, {window_key(model_id, subject_key), requests, tokens})
    :ok
  end

  @doc "Borra contadores y leases. Sólo para pruebas y para el arranque."
  @spec reset() :: :ok
  def reset do
    GenServer.call(__MODULE__, :reset)
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Recrea la tabla si no existe, desde el proceso que la posee. Lo usan las
  pruebas del fail-open (que la borran a propósito) para dejar el entorno sano.
  """
  @spec recreate() :: :ok
  def recreate do
    GenServer.call(__MODULE__, :recreate)
  catch
    :exit, _reason -> :ok
  end

  # --- Interno ---

  # Reloj de los leases. El monotónico de la BEAM puede ser negativo, y con un
  # `0` de "vencido" un lease muerto se leería vivo; el de pared siempre es
  # positivo y para una ventana de segundos da igual un salto del reloj: en el
  # peor caso el lease dura un poco más.
  defp now_ms, do: System.system_time(:millisecond)

  defp table?, do: :ets.whereis(@table) != :undefined

  defp crossed?(%{requests: requests, tokens: tokens}, config) do
    above_requests? = requests > config.min_requests

    above_tokens? =
      case Map.get(config, :min_tokens) do
        nil -> true
        min_tokens -> tokens > min_tokens
      end

    above_requests? and above_tokens?
  end

  defp crossed?(_usage, _config), do: false

  defp read(model_id, subject_key, bucket) do
    case :ets.lookup(@table, window_key(model_id, subject_key, bucket)) do
      [{_key, requests, tokens}] -> {requests, tokens}
      [] -> {0, 0}
    end
  end

  defp window_key(model_id, subject_key),
    do: window_key(model_id, subject_key, div(System.system_time(:second), 60))

  defp window_key(model_id, subject_key, bucket), do: {:window, model_id, subject_key, bucket}

  defp lease_key(route_id, subject_key), do: {:lease, route_id, subject_key}

  defp fail_open(default, fun) do
    fun.()
  rescue
    # `:ets.lookup` on a missing table raises; any other crash is also better
    # served by the default than by a 500 in the proxy.
    _error in [ArgumentError] -> default
  end

  # --- GenServer ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    schedule_sweep()
    {:ok, %{table: ensure_table()}}
  end

  # La tabla la posee este proceso. `:ets.whereis/1` la busca por nombre, así que
  # recrearla (tras un crash o porque una prueba la borró) es seguro: nadie más
  # guarda el tid.
  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [
          :named_table,
          :public,
          :set,
          read_concurrency: true,
          write_concurrency: true
        ])

      tid ->
        tid
    end
  end

  @impl true
  def handle_call(:reset, _from, state) do
    reset_table()
    {:reply, :ok, state}
  end

  def handle_call(:recreate, _from, state) do
    {:reply, :ok, %{state | table: ensure_table()}}
  end

  defp reset_table do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _tid -> :ets.delete_all_objects(@table)
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)

  # Los buckets viejos y los leases vencidos no le sirven a nadie y crecerían
  # con el tráfico. Un barrido por minuto es suficiente: la ventana es de dos.
  defp sweep do
    now_bucket = div(System.system_time(:second), 60)
    now_ms = now_ms()
    oldest = now_bucket - @bucket_retention_minutes

    :ets.select_delete(@table, [
      {{{:window, :_, :_, :"$1"}, :_, :_}, [{:<, :"$1", oldest}], [true]}
    ])

    :ets.select_delete(@table, [
      {{{:lease, :_, :_}, :"$1"}, [{:<, :"$1", now_ms}], [true]}
    ])

    :ok
  end
end
