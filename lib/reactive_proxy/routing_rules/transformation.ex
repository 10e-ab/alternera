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
    # XML transformation fields
    field :element, :string
    field :attribute, :string
    field :path, :string
  end

  # Valid XML name pattern: starts with letter/underscore, followed by letters/digits/hyphens/underscores/periods
  # This prevents atom table exhaustion from arbitrary user input
  @xml_name_pattern ~r/^[a-zA-Z_][a-zA-Z0-9_\-\.]*$/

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
      "body",
      "method",
      # URL rewriting types
      "url",
      "rewrite",
      "rewrite_host",
      "rewrite_url",
      "protocol",
      # XML transformation types
      "xml_set",
      "xml_remove",
      "xml_add_element",
      "xml_set_attribute"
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

  XML element and attribute names are validated against XML naming rules to prevent
  atom table exhaustion from arbitrary user input.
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
      :element,
      :attribute,
      :path
    ])
    |> validate_required([:type])
    |> validate_xml_name(:element)
    |> validate_xml_name(:attribute)
  end

  # Validates that XML element/attribute names follow XML naming rules.
  # This prevents atom table exhaustion since these names are converted to atoms
  # by xmerl at runtime.
  defp validate_xml_name(changeset, field) do
    case get_change(changeset, field) do
      nil ->
        changeset

      value when is_binary(value) ->
        if Regex.match?(@xml_name_pattern, value) do
          changeset
        else
          add_error(
            changeset,
            field,
            "must be a valid XML name (start with letter/underscore, contain only letters, digits, hyphens, underscores, periods)"
          )
        end

      _ ->
        changeset
    end
  end
end
