defmodule Alternera.Intakes.Form do
  @moduledoc """
  The fields of an intake type version (spec 071, FR-002 to FR-004), and the
  check a version's fields pass before they are saved.

  A version's fields are a list of maps with string keys, stored as they
  are (`IntakeTypeVersion.fields`), in the order the form shows them:

    * `"key"`: unique in the version, `a-z`, digits and `_`, starting with
      a letter; the answers are keyed by it.
    * `"label"`, `"help"`: what the form shows.
    * `"type"`: one of `types/0`.
    * `"required"`: whether submitting needs an answer.
    * `"section"`: the tab of the request's page the answer is on, one of
      `sections/0` ("The request", "Systems and data", "Technical
      details"). Any other value, or none, places it by its kind: a long
      answer on The request, any other on Technical details (`tab/1`).
    * `"options"`: the choices of `single_choice` and `multiple_choice`.
    * `"max_length"`: the limit of `short_text`, `long_text` and `url`.
    * `"min"`, `"max"`: the limits of `number`.
    * `"show_when"`: `%{"field" => key, "values" => [...]}`, one rule: the
      field is shown, and required, only when the named EARLIER field (a
      choice or yes/no field) has one of the values. A yes/no field's values
      are `"true"` and `"false"`.

  Unknown keys are dropped. The field definition is meant to be reused for
  custom fields on systems later (spec 071, out of scope).
  """

  @types ~w(short_text long_text number date yes_no single_choice multiple_choice url system environment pipeline api_definition)

  @type_labels %{
    "short_text" => "Short text",
    "long_text" => "Long text",
    "number" => "Number",
    "date" => "Date",
    "yes_no" => "Yes/no",
    "single_choice" => "Single choice",
    "multiple_choice" => "Multiple choice",
    "url" => "URL",
    "system" => "System",
    "environment" => "Environment",
    "pipeline" => "Pipeline",
    "api_definition" => "API definition"
  }

  @choice_types ~w(single_choice multiple_choice)
  @text_types ~w(short_text long_text url)
  @reference_types ~w(system environment pipeline api_definition)

  @max_fields 200

  @typedoc "A field, as stored."
  @type field :: %{required(String.t()) => term()}

  @doc "The field types, in the order the form builder offers them."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "A field type's name on screen."
  @spec type_label(String.t()) :: String.t()
  def type_label(type), do: Map.get(@type_labels, type, type)

  @doc "The types whose answer is one or more of the field's options."
  def choice_types, do: @choice_types

  @doc ~s|The types whose answer names a record (`%{"id" => …, "name" => …}`).|
  def reference_types, do: @reference_types

  @doc "Whether a show-when rule may name a field of this type."
  def condition_type?(type), do: type in ["yes_no" | @choice_types]

  @doc """
  Checks and cleans a version's fields: `{:ok, fields}` with every field in
  its stored shape, or `{:error, messages}` naming each problem. A form with
  no fields is refused (spec 071: it cannot be published).
  """
  @spec normalize(term()) :: {:ok, [field()]} | {:error, [String.t()]}
  def normalize(fields) when is_list(fields) do
    cond do
      fields == [] ->
        {:error, ["A form needs at least one field."]}

      length(fields) > @max_fields ->
        {:error, ["A form has at most #{@max_fields} fields."]}

      true ->
        {cleaned, errors} =
          fields
          |> Enum.with_index(1)
          |> Enum.reduce({[], []}, fn {raw, index}, {done, errors} ->
            field = clean(raw)
            {[field | done], errors ++ field_errors(field, index, Enum.reverse(done))}
          end)

        case errors do
          [] -> {:ok, Enum.reverse(cleaned)}
          errors -> {:error, errors}
        end
    end
  end

  def normalize(_fields), do: {:error, ["The fields must be a list."]}

  @doc "One field in its stored shape: string keys, known keys only, trimmed text."
  @spec clean(term()) :: field()
  def clean(raw) when is_map(raw) do
    raw = Map.new(raw, fn {key, value} -> {to_string(key), value} end)
    type = text(raw["type"])

    base = %{
      "key" => text(raw["key"]),
      "label" => text(raw["label"]),
      "help" => text(raw["help"]),
      "type" => type,
      "required" => truthy?(raw["required"]),
      "section" => text(raw["section"])
    }

    base
    |> put_type_limits(type, raw)
    |> put_show_when(raw["show_when"])
  end

  def clean(_raw), do: %{"key" => "", "label" => "", "type" => "", "required" => false}

  defp put_type_limits(field, type, raw) when type in @choice_types,
    do: Map.put(field, "options", options(raw["options"]))

  defp put_type_limits(field, type, raw) when type in @text_types,
    do: put_integer(field, "max_length", raw["max_length"])

  defp put_type_limits(field, "number", raw),
    do: field |> put_number("min", raw["min"]) |> put_number("max", raw["max"])

  defp put_type_limits(field, _type, _raw), do: field

  defp put_show_when(field, %{} = rule) do
    rule = Map.new(rule, fn {key, value} -> {to_string(key), value} end)
    on = text(rule["field"])
    values = rule["values"] |> List.wrap() |> Enum.map(&text/1) |> Enum.reject(&(&1 == ""))

    if on == "",
      do: field,
      else: Map.put(field, "show_when", %{"field" => on, "values" => values})
  end

  defp put_show_when(field, _none), do: field

  defp field_errors(field, index, earlier) do
    name = "Field #{index}" <> if(field["label"] != "", do: " (#{field["label"]})", else: "")
    keys = Enum.map(earlier, & &1["key"])

    [
      field["label"] == "" && "#{name}: a label is required.",
      not Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, field["key"]) &&
        "#{name}: the key is 1 to 64 lower-case letters, digits or _, starting with a letter.",
      field["key"] in keys && "#{name}: another field has the key #{field["key"]}.",
      field["type"] not in @types &&
        "#{name}: the type must be one of #{Enum.join(@types, ", ")}.",
      (field["type"] in @choice_types and Map.get(field, "options", []) == []) &&
        "#{name}: a choice field needs at least one option.",
      number_range_error(field, name)
      | show_when_errors(field, name, earlier)
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp number_range_error(%{"min" => min, "max" => max}, name)
       when is_number(min) and is_number(max) and min > max,
       do: "#{name}: the minimum is above the maximum."

  defp number_range_error(_field, _name), do: nil

  defp show_when_errors(%{"show_when" => %{"field" => on, "values" => values}}, name, earlier) do
    case Enum.find(earlier, &(&1["key"] == on)) do
      nil ->
        ["#{name}: \"show when\" must name an earlier field; #{on} is not one."]

      target ->
        cond do
          not condition_type?(target["type"]) ->
            ["#{name}: \"show when\" can only name a choice or yes/no field."]

          values == [] ->
            ["#{name}: \"show when\" needs at least one value."]

          (bad = values -- condition_values(target)) != [] ->
            ["#{name}: #{Enum.join(bad, ", ")} is not a value of #{target["label"]}."]

          true ->
            []
        end
    end
  end

  defp show_when_errors(_field, _name, _earlier), do: []

  @doc "The values a show-when rule may name on `field`."
  @spec condition_values(field()) :: [String.t()]
  def condition_values(%{"type" => "yes_no"}), do: ["true", "false"]
  def condition_values(%{"options" => options}) when is_list(options), do: options
  def condition_values(_field), do: []

  @doc """
  Whether `field` is shown given `answers`: always without a show-when
  rule, otherwise when the named field's answer is one of the values (for
  a multiple choice, when any chosen option is).
  """
  @spec visible?(field(), map()) :: boolean()
  def visible?(%{"show_when" => %{"field" => on, "values" => values}}, answers) do
    case Map.get(answers, on) do
      nil -> false
      list when is_list(list) -> Enum.any?(list, &(to_string(&1) in values))
      value -> to_string(value) in values
    end
  end

  def visible?(_field, _answers), do: true

  @tabs [
    {"request", "The request"},
    {"systems", "Systems and data"},
    {"technical", "Technical details"}
  ]

  @doc """
  The sections a field can be in, `{tab, name}` in the page's order: the
  tabs of a request's page that hold answers. `"section"` stores the name.
  """
  @spec sections() :: [{String.t(), String.t()}]
  def sections, do: @tabs

  @doc """
  The tab a field's answer is on: `"request"`, `"systems"` or
  `"technical"`, from its section; a field without one of the three is
  placed by its kind, a long answer on The request and any other on
  Technical details.
  """
  @spec tab(map()) :: String.t()
  def tab(field) do
    case List.keyfind(@tabs, field["section"], 1) do
      {tab, _name} -> tab
      nil -> if field["type"] == "long_text", do: "request", else: "technical"
    end
  end

  @doc "A tab's name, as a section stores it."
  @spec tab_name(String.t()) :: String.t()
  def tab_name(tab) do
    {_tab, name} = List.keyfind(@tabs, tab, 0)
    name
  end

  @doc "A key for a field labelled `label`: lower case, words joined by `_`."
  @spec suggest_key(String.t() | nil) :: String.t()
  def suggest_key(label) do
    key =
      (label || "")
      |> String.downcase()
      |> String.normalize(:nfd)
      |> String.replace(~r/\p{Mn}/u, "")
      |> String.replace(~r/[^a-z0-9]+/u, "_")
      |> String.trim("_")
      |> String.replace(~r/\A[0-9_]+/, "")
      |> String.slice(0, 64)
      |> String.trim("_")

    if key == "", do: "field", else: key
  end

  defp options(list) when is_list(list),
    do: list |> Enum.map(&text/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

  defp options(text) when is_binary(text),
    do: text |> String.split(["\n", "\r\n"]) |> options()

  defp options(_none), do: []

  defp put_integer(field, key, value) do
    case number(value) do
      n when is_integer(n) and n > 0 -> Map.put(field, key, n)
      _ -> field
    end
  end

  defp put_number(field, key, value) do
    case number(value) do
      nil -> field
      n -> Map.put(field, key, n)
    end
  end

  defp number(n) when is_number(n), do: n

  defp number(text) when is_binary(text) do
    text = String.trim(text)

    case Integer.parse(text) do
      {n, ""} ->
        n

      _ ->
        case Float.parse(text) do
          {n, ""} -> n
          _ -> nil
        end
    end
  end

  defp number(_other), do: nil

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp text(_value), do: ""

  defp truthy?(value), do: value in [true, "true", "on", "1", 1]
end
