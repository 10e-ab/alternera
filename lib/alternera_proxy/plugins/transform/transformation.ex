defmodule AlterneraProxy.Plugins.Transform.Transformation do
  @moduledoc """
  Embedded schema for one entry of a Rewrite step's `transformations`
  list (`Plugins.Rewrite`). A Transform step's entries are body actions,
  checked by `Plugins.Transform.Body.validate/1`.

  Transformations define how requests and responses should be modified
  when a pipeline is applied.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :type, :string
    field :field, :string
    field :action, :string
    field :value, :string
    field :pattern, :string
    field :replacement, :string
    field :position, :string
    # URL rewriting fields
    field :target_host, :string
    field :target_url, :string
    field :path, :string
  end

  @doc """
  Creates a changeset for transformation validation.

  The validation is intentionally minimal to support various transformation formats
  used by the pipeline transformer. Only the `type` field is required.
  """
  def changeset(transformation, attrs) do
    transformation
    |> cast(attrs, [
      :type,
      :field,
      :action,
      :value,
      :pattern,
      :replacement,
      :position,
      :target_host,
      :target_url,
      :path
    ])
    |> validate_required([:type])
  end
end
