defmodule AlterneraProxy.Search.Fields.CertificateError do
  @moduledoc """
  The advanced-search field catalogue for `AlterneraProxy.Proxy.CertificateError`.

  Eight fields. `host` and `error_message` are strings matched with ILIKE
  (the btree index on `host` cannot serve a `%term%` pattern, so both read
  every row the scan's chunk holds). `error_direction` and `error_type` are `:atom`
  attributes: a condition value arrives as a string and is turned into one
  of the attribute's own `one_of` atoms here, so a value the resource does
  not know fails the search with a message instead of reaching the database
  (`QueryBuilder.build_query/3` rescues the `ArgumentError`). The three ids
  take equality and a text fragment, as every id field does.

  There is no `url`, so a new condition row starts on `host`.
  """
  @behaviour AlterneraProxy.Search.FieldCatalogue

  alias AlterneraProxy.Proxy.CertificateError
  alias AlterneraProxy.Search.FieldOps

  @directions CertificateError
              |> Ash.Resource.Info.attribute(:error_direction)
              |> Map.fetch!(:constraints)
              |> Keyword.fetch!(:one_of)

  @error_types CertificateError
               |> Ash.Resource.Info.attribute(:error_type)
               |> Map.fetch!(:constraints)
               |> Keyword.fetch!(:one_of)

  @supported_fields %{
    "id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Error ID"
    },
    "host" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "Host"
    },
    "port" => %{
      type: :integer,
      operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
      label: "Port"
    },
    "error_message" => %{
      type: :text,
      operators: [:contains, :not_contains],
      label: "Error Message"
    },
    "error_direction" => %{
      type: :enum,
      operators: [:eq, :not_eq, :in, :not_in],
      values: Enum.map(@directions, &Atom.to_string/1),
      label: "Direction"
    },
    "error_type" => %{
      type: :enum,
      operators: [:eq, :not_eq, :in, :not_in],
      values: Enum.map(@error_types, &Atom.to_string/1),
      label: "Error Type"
    },
    "inbound_connection_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Inbound Conn ID"
    },
    "http_exchange_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "HTTP Exchange ID"
    },
    "instance_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Instance"
    }
  }

  @doc "The `error_type` values the resource accepts, in its declared order."
  @spec error_types() :: [atom()]
  def error_types, do: @error_types

  @impl true
  def default_field, do: "host"

  @impl true
  def supported_fields, do: @supported_fields

  @impl true
  def valid_field?(field), do: is_map_key(@supported_fields, field)

  @impl true
  def apply_condition(query, field, operator, value, negate)
      when field in ["id", "inbound_connection_id", "http_exchange_id"],
      do:
        FieldOps.apply_uuid_field(query, String.to_existing_atom(field), operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when field in ["host", "instance_id"],
      do:
        FieldOps.apply_string_field(
          query,
          String.to_existing_atom(field),
          operator,
          value,
          negate
        )

  def apply_condition(query, "error_message", operator, value, negate),
    do: FieldOps.apply_string_field(query, :error_message, operator, value, negate)

  def apply_condition(query, "port", operator, value, negate),
    do: FieldOps.apply_numeric_field(query, :port, operator, value, negate)

  def apply_condition(query, "error_direction", operator, value, negate) do
    value = to_known_atoms(operator, value, @directions, "direction")
    FieldOps.apply_enum_field(query, :error_direction, operator, value, negate)
  end

  def apply_condition(query, "error_type", operator, value, negate) do
    value = to_known_atoms(operator, value, @error_types, "error type")
    FieldOps.apply_enum_field(query, :error_type, operator, value, negate)
  end

  def apply_condition(query, field, operator, _value, _negate) do
    require Logger
    Logger.warning("[Search] Unsupported SSL error condition #{field} #{operator}, ignored")
    query
  end

  # `in` / `not_in` take a list (or a comma-separated string, see
  # `FieldOps.parse_list_value/1`); `eq` / `not_eq` one value. Every element
  # must name one of the attribute's atoms: the lookup is against that list,
  # never `String.to_atom/1` on query input.
  defp to_known_atoms(operator, value, known, what) when operator in ["in", "not_in"] do
    value
    |> List.wrap()
    |> Enum.flat_map(fn
      v when is_binary(v) -> FieldOps.parse_list_value(v)
      v -> [v]
    end)
    |> Enum.map(&to_known_atom(&1, known, what))
  end

  defp to_known_atoms(_operator, value, known, what), do: to_known_atom(value, known, what)

  defp to_known_atom(value, known, what) when is_binary(value) do
    case Enum.find(known, &(Atom.to_string(&1) == String.trim(value))) do
      nil -> raise ArgumentError, "unknown #{what}: #{inspect(value)}"
      atom -> atom
    end
  end

  defp to_known_atom(value, known, what) when is_atom(value) do
    if value in known, do: value, else: raise(ArgumentError, "unknown #{what}: #{inspect(value)}")
  end

  defp to_known_atom(value, _known, what),
    do: raise(ArgumentError, "unknown #{what}: #{inspect(value)}")
end
