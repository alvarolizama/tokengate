defmodule TokengateWeb.Components.KeysPanelTest do
  @moduledoc """
  La línea de uso por clave es opt-in: el panel de servicios ya no agrega
  consumo (`Accounts.spend_by_api_key/2`) y por eso no pasa `spend`. Con
  `spend` en nil la fila es solo prefijo + etiqueta; los paneles que sí lo
  pasan (usuario, dashboard) siguen mostrando «N req · $X» o «sin consumo».
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias TokengateWeb.KeysPanel

  @keys [
    %{id: "k1", key_prefix: "abc12345", label: "ci", status: "active"},
    %{id: "k2", key_prefix: "def67890", label: "server", status: "active"}
  ]

  defp render(spend) do
    assigns = %{
      subject_kind: "service",
      subject_id: "s1",
      keys: @keys,
      spend: spend,
      new_token: nil,
      create_event: "create",
      revoke_event: "revoke",
      dismiss_event: "dismiss",
      editing_key_id: nil
    }

    KeysPanel.keys_panel(assigns) |> rendered_to_string()
  end

  test "sin spend (panel de servicios) no hay línea de uso" do
    html = render(nil)

    assert html =~ "abc12345••••"
    refute html =~ "req ·"
    refute html =~ "no usage"
    refute html =~ "sin consumo"
  end

  test "con spend la clave muestra su consumo y la que no tiene cae en «no usage»" do
    html = render(%{"k1" => %{requests: 3, cost_usd: Decimal.new("0.25")}})

    assert html =~ "3 req · $0.25"
    assert html =~ "no usage"
  end
end
