defmodule AlterneraProxy.Search.FieldCatalogue do
  @moduledoc """
  The per-resource half of advanced search.

  `AlterneraProxy.Search.QueryBuilder` walks an advanced-search query
  structure — nested groups, AND/OR combinators, NOT flags, enabled
  toggles — without knowing what the conditions inside it mean. A field
  catalogue supplies that meaning for one Ash resource: which fields a
  query may name, how each one is applied to an `Ash.Query`, and which of
  them the condition-row UI offers.

  `apply_condition/5` is the dispatch for advanced-search conditions. The
  builder calls it once per enabled condition with the field name, operator
  and value exactly as the query structure holds them — plain URL or
  saved-search JSON, so the value's shape is whatever a client wrote — and
  the row's NOT toggle. A field or operator the catalogue does not handle
  returns the query unchanged rather than raising: a condition it cannot
  use leaves the rest of the query standing.

  `supported_fields/0` drives the condition-row UI. Its keys fill the field
  picker, `:operators` the operator dropdown (the first one is the default
  a freshly-switched row gets), `:type` chooses the value widget and
  `:values` the options of an enum. `valid_field?/1` is what a query may
  CONTAIN, which is a superset: a retired alias may be accepted there while
  absent from `supported_fields/0`, so a saved search that still names it
  runs instead of failing validation.

  `AlterneraProxy.Search.Fields.HttpExchange` is the catalogue for HTTP
  exchanges and the one every 1- and 2-arity `QueryBuilder` entry point
  defaults to. The generic condition primitives a catalogue composes —
  uuid, string, enum, numeric and boolean fields — live in
  `AlterneraProxy.Search.FieldOps`.
  """

  @type field_config :: %{
          required(:type) => atom(),
          required(:operators) => [atom()],
          required(:label) => String.t(),
          optional(:values) => [String.t()]
        }

  @doc "The fields the condition-row UI offers, keyed by field name."
  @callback supported_fields() :: %{String.t() => field_config()}

  @doc """
  The field a freshly added condition row starts on. It must be a key of
  `supported_fields/0` that takes `contains`: the row starts as
  `<field> contains ""`. HTTP and WebSocket messages start on `url`; a type
  without a URL names its most-searched text field.
  """
  @callback default_field() :: String.t()

  @doc """
  Whether a query structure may name this field. A superset of the keys of
  `supported_fields/0` when retired aliases are still honoured.
  """
  @callback valid_field?(String.t()) :: boolean()

  @doc """
  Apply one advanced-search condition to the query. `negate` is the row's
  NOT toggle; a `not_*` operator and the toggle cancel each other out.
  """
  @callback apply_condition(
              Ash.Query.t(),
              field :: String.t(),
              operator :: String.t(),
              value :: term(),
              negate :: boolean()
            ) :: Ash.Query.t()
end
