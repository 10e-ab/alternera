defmodule ReactiveProxy.RoutingRules.Transformation do
  @moduledoc """
  Embedded schema for request and response transformations.

  Transformations define how requests and responses should be modified
  when a routing rule is applied.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ReactiveProxy.RoutingRules.BodyTransform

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
  used by the routing rule transformer. Only the `type` field is required.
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
    |> validate_body_transformation()
  end

  # A body transformation is refused when it would always be skipped (an
  # unknown action, a pattern that does not compile, a JSON transformation
  # without a field, a merge value that is not a JSON object). See
  # `RoutingRules.BodyTransform`.
  defp validate_body_transformation(changeset) do
    if get_field(changeset, :type) == "body" do
      fields = changeset |> apply_changes() |> Map.from_struct()

      case BodyTransform.validate(fields) do
        :ok -> changeset
        {:error, message} -> add_error(changeset, :action, message)
      end
    else
      changeset
    end
  end
end
