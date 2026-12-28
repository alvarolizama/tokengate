defmodule Tokengate.Providers.ServiceTiers do
  @moduledoc """
  Los grados de capacidad (`service_tier`) que cada proveedor vende bajo un
  mismo modelo, y cómo se piden.

  Todos viajan como `service_tier` en el body de la petición. La oferta los
  guarda en su `extra_body` (`Tokengate.Providers.ProviderModel`) y el proxy
  los fusiona al payload al final del pipeline (`apply_request_overrides`), así
  que el proxy no sabe de tiers: sólo ve un override más. Sin el parámetro la
  oferta se sirve en el tier Standard del proveedor.

  Un proveedor sin entrada aquí (una fila custom, sin catálogo) no ofrece
  ninguno y su formulario no muestra el select.

  Lo que NO es un `service_tier` no vive aquí: Fireworks Fast, Ultra-fast y
  Flex se eligen con OTRO model ID
  (`accounts/fireworks/routers/glm-5p3-flex`), igual que las variantes
  `:floor` / `:nitro` de OpenRouter. Eso pertenece a `upstream_model`.
  """

  @tiers %{
    # `priority` cuesta más y se sirve antes que el Standard; `spot` cuesta la
    # mitad y es best-effort (429/503 bajo carga, sin fallback a Standard).
    "fireworks-ai" => ~w(priority spot),
    # `flex` baja el precio y la prioridad de procesamiento. `default` FIJA el
    # tier estándar: sin fijarlo, en modelos de pesos abiertos el tráfico por
    # defecto también compite por endpoints priority, que cuestan más.
    "openrouter" => ~w(default flex priority ultrafast),
    # `priority` es el Fast mode de OpenAI: la respuesta reporta `priority`
    # aunque se haya pedido `fast`.
    "openai" => ~w(flex priority)
  }

  @doc """
  Tiers que el proveedor ofrece, en el orden en que el select los lista.
  Vacío cuando el proveedor no vende más de un tier.
  """
  @spec values_for(String.t() | nil) :: [String.t()]
  def values_for(nil), do: []

  def values_for(provider_key), do: Map.get(@tiers, provider_key, [])

  @doc "True cuando el proveedor vende más de un tier: su formulario muestra el select."
  @spec tiered?(String.t() | nil) :: boolean()
  def tiered?(provider_key), do: values_for(provider_key) != []

  @doc "Todos los tiers del catálogo: lo que el changeset acepta como valor."
  @spec known_values() :: [String.t()]
  def known_values, do: @tiers |> Map.values() |> List.flatten() |> Enum.uniq() |> Enum.sort()

  @doc """
  Tier a NEW offer of this provider opens with. Always Standard (`""`): a paid
  tier (`priority` on Fireworks, `priority`/`ultrafast` on OpenRouter, `flex`
  anywhere) is served ahead of Standard traffic and costs more, so it has to be
  an explicit choice and never a default.
  """
  @spec default_for(String.t() | nil) :: String.t()
  def default_for(_provider_key), do: ""
end
