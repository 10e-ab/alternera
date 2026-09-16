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
  @max_xml_name_length 128

  # Feature 024 / FR-027: body-mutating transformations are retired.
  # See `docs/BODY_MUTATION_DEPRECATION.md` for migration guidance.
  # Refused at changeset time so rules can't be saved.
  @body_mutating_actions ~w(replace append prepend regex_replace)
  @body_mutating_dotted_types ~w(body.replace body.append body.prepend
                                 body.regex_replace body.json_set
                                 body.json_remove body.json_merge)
  @body_mutating_xml_types ~w(xml_set xml_remove xml_add_element xml_set_attribute)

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
    |> refuse_body_mutation()
  end

  # Feature 024 / FR-027: refuse body-mutating transformations.
  # See `docs/BODY_MUTATION_DEPRECATION.md`.
  defp refuse_body_mutation(changeset) do
    type = get_change(changeset, :type) || get_field(changeset, :type)
    action = get_change(changeset, :action) || get_field(changeset, :action)

    case body_mutation_error(type, action) do
      nil -> changeset
      {field, message} -> add_error(changeset, field, message)
    end
  end

  # Classify a (type, action) pair as a retired body-mutating transformation.
  # Returns `{field, message}` to add as an error, or `nil` if allowed.
  defp body_mutation_error(type, _action)
       when is_binary(type) and type in @body_mutating_dotted_types do
    {:type,
     "body-mutating transformations are retired (feature 024 / FR-027). " <>
       "Type '#{type}' is no longer supported — see docs/BODY_MUTATION_DEPRECATION.md."}
  end

  defp body_mutation_error(type, _action)
       when is_binary(type) and type in @body_mutating_xml_types do
    {:type,
     "XML body-mutating transformations are retired (feature 024 / FR-027). " <>
       "Type '#{type}' is no longer supported — see docs/BODY_MUTATION_DEPRECATION.md."}
  end

  defp body_mutation_error("body", action)
       when is_binary(action) and action in @body_mutating_actions do
    {:action,
     "body-mutating transformations are retired (feature 024 / FR-027). " <>
       "action '#{action}' on type 'body' is no longer supported — see " <>
       "docs/BODY_MUTATION_DEPRECATION.md."}
  end

  defp body_mutation_error(_type, _action), do: nil

  @doc """
  Whether a stored transformation is one of the retired body-mutating kinds
  the changeset refuses.

  Rules written before feature 024 can still hold one — the retirement was
  audited, never migrated — so a UI that renders stored transformations needs
  the same answer the changeset gives, not a copy of the lists.
  """
  @spec retired?(map()) :: boolean()
  def retired?(transformation) when is_map(transformation) do
    type = Map.get(transformation, "type") || Map.get(transformation, :type)
    action = Map.get(transformation, "action") || Map.get(transformation, :action)
    body_mutation_error(type, action) != nil
  end

  def retired?(_transformation), do: false

  # Validates that XML element/attribute names follow XML naming rules.
  # This prevents atom table exhaustion since these names are converted to atoms
  # by xmerl at runtime.
  defp validate_xml_name(changeset, field) do
    case get_change(changeset, field) do
      nil ->
        changeset

      value when is_binary(value) ->
        cond do
          String.length(value) > @max_xml_name_length ->
            add_error(
              changeset,
              field,
              "must not exceed #{@max_xml_name_length} characters"
            )

          not Regex.match?(@xml_name_pattern, value) ->
            add_error(
              changeset,
              field,
              "must be a valid XML name (start with letter/underscore, contain only letters, digits, hyphens, underscores, periods)"
            )

          true ->
            changeset
        end

      _ ->
        changeset
    end
  end

  @doc """
  Validates an XML name string and returns the atom if valid.

  This function is used by routing_rule_transformer.ex as defense in depth
  to ensure XML names are safe before converting to atoms, even if data
  bypasses the normal changeset validation.

  Returns `{:ok, atom}` if valid, `{:error, reason}` if invalid.
  """
  def validate_xml_name_to_atom(name) when is_binary(name) do
    cond do
      String.length(name) > @max_xml_name_length ->
        {:error, "XML name exceeds maximum length of #{@max_xml_name_length}"}

      not Regex.match?(@xml_name_pattern, name) ->
        {:error, "Invalid XML name format: must start with letter/underscore"}

      true ->
        {:ok, String.to_atom(name)}
    end
  end

  def validate_xml_name_to_atom(nil), do: {:error, "XML name cannot be nil"}
  def validate_xml_name_to_atom(_), do: {:error, "XML name must be a string"}
end
