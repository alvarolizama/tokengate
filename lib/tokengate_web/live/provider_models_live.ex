defmodule TokengateWeb.ProviderModelsLive do
  @moduledoc """
  Legacy URL: `/catalog/providers/:id/models` redirects to the provider drawer.

  The offers of a provider are managed from the Models tab of the drawer that
  opens over `/catalog/providers` (`?provider=<id>&tab=models`), so this route
  survives only for bookmarks and for links that were shared while the page
  existed. `mount` keeps the old provider check — an unknown or non-UUID id
  lands on the index with a flash — and redirects to the drawer's tab.

  The admin gate is the router's (`live_session :admin`), exactly as before:
  the redirect target is gated too.
  """

  use TokengateWeb, :live_view

  alias Tokengate.Providers
  alias TokengateWeb.ProviderDrawer

  @impl true
  def mount(%{"id" => provider_id}, _session, socket) do
    case fetch_provider(provider_id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("Provider not found."))
         |> redirect(to: ~p"/catalog/providers")}

      provider ->
        {:ok, redirect(socket, to: ProviderDrawer.drawer_path(%{}, provider.id, "models"))}
    end
  end

  # `Repo.get/2` raises on an id that is not a UUID: a hand-typed URL would
  # crash the mount instead of landing on the index.
  defp fetch_provider(provider_id) do
    Providers.get_provider(provider_id)
  rescue
    Ecto.Query.CastError -> nil
  end
end
