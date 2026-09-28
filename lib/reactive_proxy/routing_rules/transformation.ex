defmodule ReactiveProxy.RoutingRules.Transformation do
  @moduledoc """
  Embedded schema for request and response transformations.

  Transformations define how requests and responses should be modified
  when a routing rule is applied.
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
  Types of transformations that can be applied.
  """
  def types do
    [
      # Standard transformation types
      "header",
      "headers",
      "query_param",
      "query",
      "path",
      "host",
      "scheme",
      "port",
      "method",
      # URL rewriting types
      "url",
      "rewrite",
      "rewrite_host",
      "rewrite_url",
      "protocol"
    ]
  end

  @doc """
  Actions available for transformations.
  """
  def actions do
    [
      "add",
      "remove",
      "replace",
      "append",
      "prepend",
      "regex_replace"
    ]
  end

  @doc """
  Positions for append/prepend operations.
  """
  def positions do
    [
      "beginning",
      "end"
    ]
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
  end
end
