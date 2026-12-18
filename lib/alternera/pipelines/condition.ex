defmodule Alternera.Pipelines.Condition do
  @moduledoc """
  Embedded schema for pipeline conditions.

  Conditions define when a pipeline should be applied based on various
  request attributes like method, headers, query parameters, etc.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Alternera.Matching.Conditions
  alias Alternera.Matching.PathTemplate

  @primary_key false
  embedded_schema do
    field :type, :string
    field :field, :string
    field :operator, :string
    field :value, :string
    # Alternative field for pattern-based matching (alias for value in some contexts)
    field :pattern, :string
    field :case_sensitive, :boolean, default: false
    field :negate, :boolean, default: false
  end

  @doc """
  Creates a changeset for condition validation.

  The validation is intentionally minimal to support various condition formats
  used by the pipeline transformer. Only the `type` field is required.

  `negate` inverts the condition in both matchers. `case_sensitive` has no
  reader — every operator has a fixed case behaviour — so `true` is refused
  rather than stored as a promise the engines do not keep.
  """
  def changeset(condition, attrs) do
    # Pre-process attrs to convert non-string values to strings for casting
    attrs = normalize_string_fields(attrs)
    {cast_fields, method_list} = method_value_list(attrs)

    condition
    |> cast(attrs, cast_fields)
    |> validate_required([:type])
    |> validate_method_list(method_list)
    |> validate_change(:case_sensitive, fn
      :case_sensitive, true ->
        [case_sensitive: "is not supported: each operator has a fixed case behaviour"]

      :case_sensitive, _ ->
        []
    end)
    |> validate_readable_negate(attrs)
    |> validate_operator()
    |> validate_template()
    |> validate_client()
    |> validate_client_group()
    |> validate_client_scope()
    |> validate_key_exchange()
  end

  # A connection other than the two, or a value none of them ever has,
  # would match nothing and say nothing about why.
  defp validate_key_exchange(changeset) do
    if get_field(changeset, :type) == "key_exchange" do
      field = get_field(changeset, :field)
      value = get_field(changeset, :value)

      cond do
        field not in [nil, "" | Conditions.key_exchange_fields()] ->
          add_error(changeset, :field, "must be client or upstream")

        value not in Conditions.key_exchange_values() ->
          add_error(
            changeset,
            :value,
            "must be one of: " <> Enum.join(Conditions.key_exchange_values(), ", ")
          )

        true ->
          changeset
      end
    else
      changeset
    end
  end

  # A path template that does not parse matches nothing
  # (`Matching.PathTemplate`): refuse it, saying what is wrong.
  defp validate_template(changeset) do
    if get_field(changeset, :type) == "path" and get_field(changeset, :operator) == "template" do
      field = if get_field(changeset, :pattern), do: :pattern, else: :value

      case PathTemplate.parse(get_field(changeset, field)) do
        {:ok, _segments} -> changeset
        {:error, message} -> add_error(changeset, field, message)
      end
    else
      changeset
    end
  end

  # An operator its type does not tell apart is read as the type's default
  # (`Matching.Conditions`): a path condition with `ends_with` silently
  # compared for equality and never matched what its author meant. Refuse
  # it on a write, naming the ones the type takes. Stored conditions are
  # not re-checked (only a write that changes the conditions runs this).
  defp validate_operator(changeset) do
    type = get_field(changeset, :type)
    operator = get_field(changeset, :operator)

    case Conditions.operators(type) do
      :any ->
        changeset

      allowed ->
        # `=` is read as equality by every type (and named so by the
        # legacy content_type condition): a spelling of `equals`.
        if operator in [nil, ""] or operator in allowed or
             (operator == "=" and "equals" in allowed) do
          changeset
        else
          add_error(
            changeset,
            :operator,
            "#{inspect(operator)} is not an operator of a #{type} condition " <>
              "(it takes #{Enum.join(allowed, ", ")})"
          )
        end
    end
  end

  # A client condition names one client by id. A blank or malformed
  # one can never equal an authenticated user's id, so it would quietly match
  # nothing (or, negated, everything).
  defp validate_client(changeset) do
    if get_field(changeset, :type) == "client" do
      case Ecto.UUID.cast(get_field(changeset, :value) || "") do
        {:ok, _} -> changeset
        :error -> add_error(changeset, :value, "must be the id of a client")
      end
    else
      changeset
    end
  end

  # A client_group condition names one group, in the form groups are stored
  # in (`Accounts.Client`); any other spelling could never be a client's
  # group, so it would quietly match nothing (or, negated, everything).
  @group_name ~r/^[a-z0-9][a-z0-9._-]{0,63}$/

  # A client_scope condition names one scope, in the grammar a token's scope
  # has (RFC 6749 3.3, as `Pipeline.access_scopes`): a space or a quote could
  # never be one, so it would match nothing (or, negated, everything).
  @scope ~r/^[\x21\x23-\x5B\x5D-\x7E]{1,128}$/

  defp validate_client_scope(changeset) do
    if get_field(changeset, :type) == "client_scope" and
         not Regex.match?(@scope, get_field(changeset, :value) || "") do
      add_error(
        changeset,
        :value,
        "must be a scope: printable characters other than spaces, `\"` and `\\`, " <>
          "at most 128"
      )
    else
      changeset
    end
  end

  defp validate_client_group(changeset) do
    if get_field(changeset, :type) == "client_group" do
      if Regex.match?(@group_name, get_field(changeset, :value) || "") do
        changeset
      else
        add_error(
          changeset,
          :value,
          "must be a group name: lower-case letters, digits, `.`, `_` and `-`, " <>
            "starting with a letter or digit, at most 64 characters"
        )
      end
    else
      changeset
    end
  end

  # This changeset validates; it does not write. What reaches the engines is
  # the raw map, and `Matching.negated?/1` — the one predicate the
  # interpreted matcher and the compiler both ask — reads only `true` and
  # `"true"`. Ecto's boolean cast is wider than that, so `"negate": "1"`
  # validated here and then matched the opposite of what its author asked
  # for, with nothing to show for it. Refuse the forms the engines will not
  # read rather than accept them and quietly ignore them.
  @readable_negate [nil, true, false, "true", "false"]

  defp validate_readable_negate(changeset, attrs) do
    raw = Map.get(attrs, "negate", Map.get(attrs, :negate))

    if raw in @readable_negate do
      changeset
    else
      add_error(
        changeset,
        :negate,
        "must be true or false (got #{inspect(raw)}): the matchers read the stored value literally"
      )
    end
  end

  @cast_fields [:type, :field, :operator, :value, :pattern, :case_sensitive, :negate]

  # A method condition may name several methods. Both engines read a list
  # `value` as "any of these": `Pipelines.Matcher` directly, and the compiler
  # leaves a list to it rather than building a head. The schema's `value` is a
  # string and cannot cast a list, so a method list is kept out of the cast and
  # checked here instead; refusing it made a stored pipeline with one impossible to
  # save again once `:update` began validating conditions.
  defp method_value_list(attrs) do
    type = Map.get(attrs, "type", Map.get(attrs, :type))
    value = Map.get(attrs, "value", Map.get(attrs, :value))

    if type == "method" and is_list(value) do
      {List.delete(@cast_fields, :value), value}
    else
      {@cast_fields, nil}
    end
  end

  defp validate_method_list(changeset, nil), do: changeset

  defp validate_method_list(changeset, methods) do
    if methods != [] and Enum.all?(methods, &(is_binary(&1) and &1 != "")) do
      changeset
    else
      add_error(changeset, :value, "must be a method name or a list of method names")
    end
  end

  # Convert integer/float values to strings for value and pattern fields
  defp normalize_string_fields(attrs) when is_map(attrs) do
    attrs
    |> maybe_stringify("value")
    |> maybe_stringify("pattern")
    |> maybe_stringify(:value)
    |> maybe_stringify(:pattern)
  end

  defp maybe_stringify(attrs, key) do
    case Map.get(attrs, key) do
      value when is_integer(value) or is_float(value) ->
        Map.put(attrs, key, to_string(value))

      _ ->
        attrs
    end
  end
end
