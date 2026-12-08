defmodule Tokengate.MCP.ToolSetting do
  @moduledoc """
  Per-tool enable/disable decision written by the operator.

  A missing row means "inherit `mcp_settings.tool_default_enabled`" — the
  table only stores explicit operator decisions, so catalog rollouts inherit
  the default without a backfill. Never read this table directly: go through
  `Tokengate.MCP` (the registry is the source of truth for what a tool IS;
  this table only says whether the operator turned it off).
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "mcp_tool_settings" do
    field :tool_name, :string
    field :enabled, :boolean
    field :updated_by_user_id, :binary_id

    timestamps(type: :utc_datetime)
  end

  @permitted ~w(tool_name enabled)a
  @required ~w(tool_name enabled)a

  @doc false
  def changeset(tool_setting, attrs) do
    tool_setting
    |> cast(attrs, @permitted)
    |> validate_required(@required)
    |> validate_length(:tool_name, max: 64)
    |> unique_constraint(:tool_name)
  end
end
