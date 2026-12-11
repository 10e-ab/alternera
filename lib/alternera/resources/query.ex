defmodule Alternera.Resources.Query do
  @moduledoc """
  Searching the records of a hosted resource: the fields a search may name,
  and the Ash filter expression a search compiles to, which
  `Resources.Records.list/3` takes as `:where`.

  There are two searches, the same two the Search page has:

    * **Simple** (`simple/4`): one text, looked for in the columns the reader
      chose (`search_in`). A text column matches when it contains the text,
      ignoring case; a reference column when the lookup key of the record it
      names does; any other column when the text, read as that column's
      type, equals its value. A column the text cannot be read as is left
      out, and the columns are OR-ed.
    * **Advanced** (`compile/3`): the Search page's query structure, as its
      query builder (`AlterneraWeb.Components.AdvancedSearch`) and
      `Alternera.Search.QueryHelper` edit it: groups with an `and` or
      `or` combinator, a `not` flag and an `enabled` flag, holding conditions
      `%{"field", "operator", "value", "enabled"}` and nested groups.

  The fields are the resource's public attributes (`fields/1`, in the shape
  the query builder takes), so a search reaches what the grid and the API
  show and nothing else. Each field's kind picks its operators:

    * text: `contains`, `not_contains` (both ignore case), `eq`, `not_eq`,
      `starts_with` and `ends_with` (ignore case too);
    * a number, a date or a time: `eq`, `not_eq`, `gt`, `gte`, `lt`, `lte`;
    * a choice (an atom with `one_of`, or a boolean): `eq`, `not_eq`, `in`,
      `not_in`;
    * a reference (a `belongs_to`): `eq`, `not_eq`, the value being the
      target's lookup key;
    * anything else: `eq`, `not_eq`.

  `not_eq` and `not_contains` match a record whose value is empty, as a
  reader expects of "does not equal". A condition with an empty value is
  skipped, as on the Search page, so a row just added changes nothing. A
  value the field cannot be read as, an unknown field or an operator the
  field does not take is an error naming the condition, and the search does
  not run.
  """

  import Ash.Expr

  require Ash.Expr
  require Logger

  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry
  alias Ash.Resource.Info, as: ResourceInfo

  @text_ops ~w(contains not_contains eq not_eq starts_with ends_with)
  @ordered_ops ~w(eq not_eq gt gte lt lte)
  @choice_ops ~w(eq not_eq in not_in)
  @reference_ops ~w(eq not_eq)
  @other_ops ~w(eq not_eq)

  @text_types [Ash.Type.String, Ash.Type.CiString]
  @ordered_types [
    Ash.Type.Integer,
    Ash.Type.Decimal,
    Ash.Type.Float,
    Ash.Type.Date,
    Ash.Type.Time,
    Ash.Type.DateTime,
    Ash.Type.UtcDatetime,
    Ash.Type.UtcDatetimeUsec,
    Ash.Type.NaiveDatetime
  ]

  # A reference column of a simple search looks at most this many target
  # records whose key contains the text.
  @reference_matches 200

  @typedoc "A field of the query builder: `Alternera.Search.FieldCatalogue.field_config/0`."
  @type field_config :: %{
          required(:type) => atom(),
          required(:operators) => [String.t()],
          required(:label) => String.t(),
          optional(:values) => [String.t()],
          optional(:value_labels) => %{String.t() => String.t()}
        }

  @doc """
  The search type a saved search or a table layout of `entry` is stored
  under (`SavedSearch.search_type`, `TableLayout.search_type`): `resource:`
  and the resource's full name, apart from the Search page's types.
  """
  @spec search_type(Registry.entry()) :: String.t()
  def search_type(entry), do: "resource:" <> entry.name

  @doc """
  The fields of `entry` a search may name, keyed by attribute name, in the
  shape the query builder takes.
  """
  @spec fields(Registry.entry()) :: %{String.t() => field_config()}
  def fields(entry) do
    for attr <- ResourceInfo.public_attributes(entry.module), into: %{} do
      {to_string(attr.name), field_config(entry, attr)}
    end
  end

  defp field_config(entry, attr) do
    base = %{label: label(attr.name)}

    case kind(entry, attr) do
      :text ->
        Map.merge(base, %{type: :string, operators: @text_ops})

      :ordered ->
        type = if attr.type == Ash.Type.Integer, do: :integer, else: :string
        Map.merge(base, %{type: type, operators: @ordered_ops})

      {:choice, values, labels} ->
        Map.merge(base, %{
          type: :enum,
          operators: @choice_ops,
          values: values,
          value_labels: labels
        })

      {:reference, _target} ->
        Map.merge(base, %{type: :string, operators: @reference_ops})

      :other ->
        Map.merge(base, %{type: :string, operators: @other_ops})
    end
  end

  @doc "An attribute's name as a reader sees it: `base_unit_id` is Base unit."
  @spec label(atom() | String.t()) :: String.t()
  def label(field), do: Phoenix.Naming.humanize(field)

  @doc """
  The field a freshly added condition starts on: the lookup key, else the
  first text attribute, else the first public attribute.
  """
  @spec default_field(Registry.entry()) :: String.t()
  def default_field(entry) do
    attrs = ResourceInfo.public_attributes(entry.module)

    (entry.lookup_key ||
       Enum.find_value(attrs, &(&1.type in @text_types && &1.name)) ||
       hd(attrs).name)
    |> to_string()
  end

  @doc """
  The columns a simple search looks in until the reader chooses: the
  lookup key and the text columns among the list fields, in that order.
  """
  @spec default_search_in(Registry.entry()) :: [String.t()]
  def default_search_in(entry) do
    texts =
      for field <- entry.list_fields,
          attr = ResourceInfo.attribute(entry.module, field),
          attr && attr.public? && attr.type in @text_types,
          do: field

    [entry.lookup_key | texts]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.map(&to_string/1)
  end

  @doc """
  The columns of the tree's default grouping: the first reference among
  the list fields, else the first list field that is not the lookup key.
  """
  @spec default_group_by(Registry.entry()) :: [String.t()]
  def default_group_by(entry) do
    reference = Enum.find(entry.list_fields, &reference_field?(entry, &1))
    other = Enum.find(entry.list_fields, &(&1 != entry.lookup_key))

    case reference || other do
      nil -> []
      field -> [to_string(field)]
    end
  end

  defp reference_field?(entry, field) do
    case ResourceInfo.attribute(entry.module, field) do
      nil -> false
      attr -> reference_target(entry, attr) != nil
    end
  end

  # -- simple ----------------------------------------------------------------

  @doc """
  The filter of a simple search for `text` in the columns `search_in`
  (attribute names; unknown ones are ignored). `{:ok, nil}` for a blank
  text; a text no column can match gives a filter that matches nothing.
  """
  @spec simple(Registry.entry(), Records.ctx(), String.t() | nil, [String.t()]) ::
          {:ok, Ash.Expr.t() | nil}
  def simple(entry, ctx, text, search_in) do
    text = String.trim(text || "")

    if text == "" do
      {:ok, nil}
    else
      public = public_by_name(entry)

      parts =
        for name <- Enum.uniq(search_in),
            attr = Map.get(public, name),
            attr != nil,
            part = simple_part(entry, ctx, attr, text),
            part != nil,
            do: part

      {:ok, any_of(parts)}
    end
  end

  defp simple_part(entry, ctx, attr, text) do
    case kind(entry, attr) do
      :text ->
        text_condition(attr.name, "contains", text)

      {:reference, target} ->
        case reference_ids_containing(target, ctx, text) do
          [] -> nil
          ids -> expr(^ref(attr.name) in ^ids)
        end

      {:choice, values, labels} ->
        simple_choice(attr, values, labels, text)

      _ordered_or_other ->
        simple_equal(attr, text)
    end
  end

  # A choice column matches the values whose value or label is the text.
  defp simple_choice(attr, values, labels, text) do
    needle = String.downcase(text)

    matches =
      Enum.filter(values, fn value ->
        String.downcase(value) == needle or
          String.downcase(Map.get(labels, value, value)) == needle
      end)

    if matches == [], do: nil, else: choice_condition(attr, "in", matches)
  end

  # Any other column matches when the text casts to its type and equals it.
  defp simple_equal(attr, text) do
    case cast(attr, text) do
      {:ok, value} -> expr(^ref(attr.name) == ^value)
      :error -> nil
    end
  end

  # The ids of the records of `target` whose lookup key contains `text`.
  defp reference_ids_containing(%{lookup_key: nil}, _ctx, _text), do: []

  defp reference_ids_containing(target, ctx, text) do
    filter = %{to_string(target.lookup_key) => %{"op" => "contains", "value" => text}}

    case Records.list(target, ctx, filter: filter, limit: @reference_matches) do
      {:ok, %{records: records}} ->
        pk = primary_key(target)
        Enum.map(records, &Map.get(&1, pk))

      {:error, _logged} ->
        []
    end
  end

  # -- advanced --------------------------------------------------------------

  @doc """
  The filter an advanced query structure compiles to: `{:ok, nil}` when no
  enabled condition has a value, or `{:error, messages}`, one per condition
  that cannot be used.
  """
  @spec compile(Registry.entry(), Records.ctx(), map() | nil) ::
          {:ok, Ash.Expr.t() | nil} | {:error, [String.t()]}
  def compile(_entry, _ctx, nil), do: {:ok, nil}

  def compile(entry, ctx, structure) when is_map(structure) do
    case group(entry, ctx, public_by_name(entry), structure) do
      {expression, []} -> {:ok, expression}
      {_expression, errors} -> {:error, Enum.reverse(errors)}
    end
  end

  def compile(_entry, _ctx, structure) do
    Logger.warning("Resource search: a query structure that is not a map: #{inspect(structure)}")
    {:error, ["The search is not one the page can read"]}
  end

  defp group(entry, ctx, public, group) do
    if Map.get(group, "enabled") == false do
      {nil, []}
    else
      {parts, errors} =
        Enum.reduce(list(group["conditions"]), {[], []}, fn condition, {parts, errors} ->
          case condition(entry, ctx, public, condition) do
            {:ok, nil} -> {parts, errors}
            {:ok, part} -> {[part | parts], errors}
            {:error, message} -> {parts, [message | errors]}
          end
        end)

      {parts, errors} =
        Enum.reduce(list(group["groups"]), {parts, errors}, fn nested, {parts, errors} ->
          {part, nested_errors} = group(entry, ctx, public, nested)
          {if(part == nil, do: parts, else: [part | parts]), nested_errors ++ errors}
        end)

      {combine(Enum.reverse(parts), group), errors}
    end
  end

  # A group's parts joined by its combinator, turned round by its NOT.
  defp combine([], _group), do: nil

  defp combine(parts, group) do
    combined = if group["combinator"] == "or", do: any_of(parts), else: all_of(parts)
    if group["not"] == true, do: expr(not (^combined)), else: combined
  end

  defp list(value) when is_list(value), do: Enum.filter(value, &is_map/1)
  defp list(_value), do: []

  defp condition(entry, ctx, public, %{"field" => field} = condition) do
    op = condition["operator"] || "contains"
    value = condition["value"]

    with true <- Map.get(condition, "enabled") != false,
         false <- blank?(value),
         {:ok, attr} <- fetch_field(public, field),
         {:ok, kind} <- {:ok, kind(entry, attr)},
         :ok <- check_operator(kind, attr, op),
         {:ok, part} <- build(kind, attr, ctx, op, value) do
      if condition["not"] == true, do: {:ok, expr(not (^part))}, else: {:ok, part}
    else
      skip when skip in [false, true] -> {:ok, nil}
      {:error, _message} = error -> error
    end
  end

  defp condition(_entry, _ctx, _public, condition) do
    Logger.warning("Resource search: a condition without a field: #{inspect(condition)}")
    {:error, "A condition names no field"}
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?([]), do: true
  defp blank?(_value), do: false

  defp fetch_field(public, field) do
    case Map.get(public, to_string(field)) do
      nil -> {:error, "#{inspect(field)} is not a field of this resource"}
      attr -> {:ok, attr}
    end
  end

  defp check_operator(kind, attr, op) do
    if op in operators(kind),
      do: :ok,
      else: {:error, "#{label(attr.name)} cannot be searched with #{inspect(op)}"}
  end

  defp operators(:text), do: @text_ops
  defp operators(:ordered), do: @ordered_ops
  defp operators({:choice, _values, _labels}), do: @choice_ops
  defp operators({:reference, _target}), do: @reference_ops
  defp operators(:other), do: @other_ops

  defp build(:text, attr, _ctx, op, value) when op in ~w(eq not_eq) do
    compare(attr, op, value)
  end

  defp build(:text, attr, _ctx, op, value), do: {:ok, text_condition(attr.name, op, value)}

  defp build({:choice, values, _labels}, attr, _ctx, op, value) when op in ~w(in not_in) do
    chosen = multi(value)

    case Enum.reject(chosen, &(&1 in values)) do
      [] -> {:ok, choice_condition(attr, op, chosen)}
      unknown -> {:error, "#{label(attr.name)} has no choice #{Enum.join(unknown, ", ")}"}
    end
  end

  defp build({:reference, target}, attr, ctx, op, value) do
    key = value |> to_string() |> String.trim()

    case Records.get(target, ctx, {:key, key}) do
      {:ok, record} ->
        compare_cast(attr, op, Map.get(record, primary_key(target)))

      # No record has that key: nothing equals it, everything differs from it.
      {:error, _not_found} ->
        if op == "eq", do: {:ok, expr(false)}, else: {:ok, expr(true)}
    end
  end

  defp build(_kind, attr, _ctx, op, value), do: compare(attr, op, value)

  defp compare(attr, op, value) do
    case cast(attr, value) do
      {:ok, cast} ->
        compare_cast(attr, op, cast)

      :error ->
        {:error, "#{label(attr.name)}: #{inspect(value)} is not a #{type_name(attr)}"}
    end
  end

  defp compare_cast(%{name: name}, "eq", value), do: {:ok, expr(^ref(name) == ^value)}

  defp compare_cast(%{name: name}, "not_eq", value),
    do: {:ok, expr(is_nil(^ref(name)) or ^ref(name) != ^value)}

  defp compare_cast(%{name: name}, "gt", value), do: {:ok, expr(^ref(name) > ^value)}
  defp compare_cast(%{name: name}, "gte", value), do: {:ok, expr(^ref(name) >= ^value)}
  defp compare_cast(%{name: name}, "lt", value), do: {:ok, expr(^ref(name) < ^value)}
  defp compare_cast(%{name: name}, "lte", value), do: {:ok, expr(^ref(name) <= ^value)}

  defp text_condition(name, op, value) do
    needle = value |> to_string() |> String.downcase()

    case op do
      "contains" ->
        expr(contains(string_downcase(^ref(name)), ^needle))

      "not_contains" ->
        expr(is_nil(^ref(name)) or not contains(string_downcase(^ref(name)), ^needle))

      "starts_with" ->
        expr(string_starts_with(string_downcase(^ref(name)), ^needle))

      "ends_with" ->
        expr(string_ends_with(string_downcase(^ref(name)), ^needle))
    end
  end

  # The values of a choice, cast to the attribute's type (an atom, a boolean).
  defp choice_condition(attr, op, chosen) do
    values = for value <- chosen, {:ok, cast} <- [cast(attr, value)], do: cast

    case op do
      "in" -> expr(^ref(attr.name) in ^values)
      "not_in" -> expr(is_nil(^ref(attr.name)) or ^ref(attr.name) not in ^values)
    end
  end

  defp multi(value) when is_list(value), do: Enum.map(value, &to_string/1)

  defp multi(value) when is_binary(value),
    do: value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp multi(value), do: [to_string(value)]

  # -- kinds -----------------------------------------------------------------

  @doc false
  # How a search treats `attr`: `:text`, `:ordered`, `{:choice, values,
  # labels}`, `{:reference, target_entry}` or `:other`.
  def kind(entry, attr) do
    cond do
      target = reference_target(entry, attr) ->
        {:reference, target}

      attr.type in @text_types ->
        :text

      attr.type == Ash.Type.Boolean ->
        {:choice, ["true", "false"], %{"true" => "yes", "false" => "no"}}

      attr.type == Ash.Type.Atom and is_list(attr.constraints[:one_of]) ->
        values = Enum.map(attr.constraints[:one_of], &to_string/1)
        {:choice, values, Map.new(values, &{&1, &1})}

      attr.type in @ordered_types ->
        :ordered

      true ->
        :other
    end
  end

  defp reference_target(entry, attr) do
    with %{} = rel <-
           Enum.find(ResourceInfo.relationships(entry.module), fn rel ->
             rel.type == :belongs_to and rel.source_attribute == attr.name
           end),
         %{} = target <- Enum.find(Registry.all(), &(&1.module == rel.destination)) do
      target
    else
      _ -> nil
    end
  end

  defp cast(attr, value) do
    case Ash.Type.cast_input(attr.type, value, attr.constraints || []) do
      {:ok, nil} -> :error
      {:ok, cast} -> {:ok, cast}
      {:error, _} -> :error
      :error -> :error
    end
  end

  defp type_name(%{type: type}) do
    case type do
      Ash.Type.Integer -> "whole number"
      Ash.Type.Decimal -> "number"
      Ash.Type.Float -> "number"
      Ash.Type.Date -> "date (YYYY-MM-DD)"
      Ash.Type.Time -> "time (HH:MM:SS)"
      Ash.Type.UUID -> "id"
      type when type in @ordered_types -> "date and time (ISO 8601)"
      _ -> "valid value"
    end
  end

  defp public_by_name(entry) do
    entry.module |> ResourceInfo.public_attributes() |> Map.new(&{to_string(&1.name), &1})
  end

  defp primary_key(entry), do: hd(ResourceInfo.primary_key(entry.module))

  defp all_of([one]), do: one
  defp all_of([first | rest]), do: Enum.reduce(rest, first, &expr(^&2 and ^&1))

  defp any_of([]), do: expr(false)
  defp any_of([one]), do: one
  defp any_of([first | rest]), do: Enum.reduce(rest, first, &expr(^&2 or ^&1))
end
