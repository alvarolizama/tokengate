defmodule TokengateWeb.ProviderKeysLive do
  @moduledoc """
  Legacy URL: `/catalog/providers/:id/keys` redirects to the provider drawer.

  Keys are managed from the API Keys tab of the drawer that opens over
  `/catalog/providers` (`?provider=<id>&tab=keys`), so this route survives only
  for bookmarks and for links that were shared while the page existed. `mount`
  keeps the old provider check — an unknown or non-UUID id lands on the index
  with a flash — and redirects to the drawer's tab.

  `?new=1` (the activation flow of a catalog provider) rides along, so the alta
  modal still opens on arrival. The admin gate is the router's
  (`live_session :admin`), exactly as before: the redirect target is gated too.
  """

  use TokengateWeb, :live_view

  alias Tokengate.Providers
  alias TokengateWeb.ProviderDrawer

  @impl true
  def mount(%{"id" => provider_id} = params, _session, socket) do
    case fetch_provider(provider_id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("Provider not found."))
         |> redirect(to: ~p"/catalog/providers")}

      provider ->
        {:ok, redirect(socket, to: drawer_path(provider.id, params["new"]))}
    end
  end

  # `Repo.get/2` raises on an id that is not a UUID: a hand-typed URL would
  # crash the mount instead of landing on the index.
  defp fetch_provider(provider_id) do
    Providers.get_provider(provider_id)
  rescue
    Ecto.Query.CastError -> nil
  end

  # `new=1` is the only query the old page understood, and the drawer honours
  # it: keeping it turns the old activation link into the drawer with the alta
  # modal already open.
  defp drawer_path(provider_id, "1"),
    do: ProviderDrawer.drawer_path(%{"new" => "1"}, provider_id, "keys")

  defp drawer_path(provider_id, _new), do: ProviderDrawer.drawer_path(%{}, provider_id, "keys")
end
