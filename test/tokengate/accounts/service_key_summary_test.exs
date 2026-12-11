defmodule Tokengate.Accounts.ServiceKeySummaryTest do
  @moduledoc """
  P5 — `Accounts.list_api_keys_for_service/1` selecciona sólo lo que el panel de
  claves renderiza (`id`, `label`, `key_prefix`, `status`).

  La fila traía la struct completa — `key_hash`, `hidden_at` y timestamps — en
  cada montaje del panel, sin que esa superficie leyera ninguno. La ruta que SÍ
  necesita el hash (autenticación y limpieza del ruteo sticky) tiene su propia
  lectura, así que nada de lo que autentica depende del select delgado.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Accounts.ApiKey

  defp service_fixture do
    {:ok, service} =
      Accounts.create_service(%{name: "Svc summary #{System.unique_integer([:positive])}"})

    service
  end

  defp key_fixture(service, label) do
    {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

    {:ok, key} =
      Accounts.create_api_key(%{
        "subject_type" => "service",
        "service_id" => service.id,
        "key_hash" => key_hash,
        "key_prefix" => key_prefix,
        "label" => label
      })

    {token, key}
  end

  test "devuelve sólo los campos del panel; el hash y el soft-hide no viajan" do
    service = service_fixture()
    {_token, key} = key_fixture(service, "ingest")

    assert [row] = Accounts.list_api_keys_for_service(service.id)

    # Sigue siendo la struct (el panel la renderiza como siempre)…
    assert %ApiKey{} = row

    # …con lo que el panel pinta.
    assert row.id == key.id
    assert row.label == "ingest"
    assert row.key_prefix == key.key_prefix
    assert row.status == "active"

    # …y nada más: ni el secreto, ni el soft-hide, ni timestamps.
    assert row.key_hash == nil
    assert row.hidden_at == nil
    assert row.inserted_at == nil
    assert row.updated_at == nil
  end

  test "la autenticación de keys de servicio sigue leyendo la fila completa" do
    service = service_fixture()
    {token, key} = key_fixture(service, "viva")

    assert {:ok, found} = Accounts.get_service_by_api_key(token)
    assert found.id == service.id
    assert found.api_key.id == key.id
    assert found.api_key.key_hash == key.key_hash
    assert found.api_key.key_prefix == key.key_prefix
  end

  test "la limpieza del ruteo sticky sigue resolviendo los hashes de las keys activas" do
    service = service_fixture()
    {_token, _key} = key_fixture(service, "sticky")

    assert :ok = Accounts.clear_service_sticky_routes(service.id)
  end

  test "las revocadas siguen fuera del listado delgado" do
    service = service_fixture()
    {_token, key} = key_fixture(service, "revocar")
    {_token2, _keep} = key_fixture(service, "seguir")

    assert {:ok, _new_key, _new_token} = Accounts.revoke_and_replace_api_key(key)

    labels =
      Accounts.list_api_keys_for_service(service.id) |> Enum.map(& &1.label) |> Enum.sort()

    assert labels == ["revocar", "seguir"]
  end
end
