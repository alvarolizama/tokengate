defmodule Tokengate.Repo.Migrations.AddDecisionsShapeToProviders do
  @moduledoc """
  Explicit per-row decisions wire: `providers.decisions_shape`.

  Values `"openai"` | `"systemone"`, NULL to inherit today's behaviour. NULL
  is the normal state: the wire keeps being decided by the catalog code first
  (`Tokengate.Providers.Catalog.decisions_shape/1`) and, for a key with no
  code entry, by the decisions path (`Proxy.Decisions.systemone?/1`). A
  non-NULL value is the operator's word and wins over both.
  """

  use Ecto.Migration

  def change do
    alter table(:providers) do
      add :decisions_shape, :string, null: true
    end
  end
end
