defmodule Alternera.Intakes.Answers do
  @moduledoc """
  An intake's answers (spec 071): a map from field key to value, stored as
  one JSON document on the intake (`Intake.answers`) beside the version of
  the form it was filled in against.

  A value's shape follows its field's type:

    * text, long text, URL, date (`YYYY-MM-DD`), single choice: a string;
    * number: a number; yes/no: a boolean; multiple choice: a list of strings;
    * system, environment, pipeline, API definition: `%{"id" => id,
      "name" => name}`, the name as it was when answered, so the intake
      still reads when the record is gone (spec 071, edge cases).

  `cast/2` turns what a form or a tool sent into that shape and keeps only
  the fields of the version: a draft saves whatever it has. `validate/2`
  is what submitting adds: required visible fields answered and the
  field's limits kept. A hidden field (its show-when rule unmet) is
  neither required nor kept on submit (`visible_only/2`).

  Two columns are derived from the answers on every save so a tenant with
  thousands of intakes searches and filters in the database:
  `search_text/2` (title and every answer as text, lower-cased, behind a
  trigram index) and `system_ids/2` (the systems named in system fields,
  behind a GIN index).
  """

  alias Alternera.Intakes.Form

  @doc """
  The answers in their stored shape: keys of `fields` only, empty answers
  dropped, values cast to their field's type where they can be. A value that
  cannot be cast is kept as text, so a draft loses nothing; `validate/2`
  refuses it on submit.
  """
  @spec cast([Form.field()], map() | nil) :: map()
  def cast(fields, answers) when is_map(answers) do
    answers = Map.new(answers, fn {key, value} -> {to_string(key), value} end)

    Enum.reduce(fields, %{}, fn %{"key" => key} = field, acc ->
      case cast_value(field, Map.get(answers, key)) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  def cast(_fields, _answers), do: %{}

  defp cast_value(_field, nil), do: nil

  defp cast_value(%{"type" => type}, value) when type in ~w(short_text long_text url date) do
    case blank(value) do
      nil -> nil
      text -> text
    end
  end

  defp cast_value(%{"type" => "single_choice"}, value), do: blank(value)

  defp cast_value(%{"type" => "number"}, value) when is_number(value), do: value

  defp cast_value(%{"type" => "number"}, value) do
    case blank(value) do
      nil ->
        nil

      text ->
        case Integer.parse(text) do
          {n, ""} ->
            n

          _ ->
            case Float.parse(text) do
              {n, ""} -> n
              _ -> text
            end
        end
    end
  end

  defp cast_value(%{"type" => "yes_no"}, value) when is_boolean(value), do: value
  defp cast_value(%{"type" => "yes_no"}, value) when value in ["true", "yes", "on"], do: true
  defp cast_value(%{"type" => "yes_no"}, value) when value in ["false", "no", "off"], do: false
  defp cast_value(%{"type" => "yes_no"}, _value), do: nil

  defp cast_value(%{"type" => "multiple_choice"}, value) do
    list =
      value
      |> List.wrap()
      |> Enum.map(&blank/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if list == [], do: nil, else: list
  end

  defp cast_value(%{"type" => type}, %{} = value)
       when type in ~w(system environment pipeline api_definition) do
    value = Map.new(value, fn {key, v} -> {to_string(key), v} end)

    case blank(value["id"]) do
      nil -> nil
      id -> %{"id" => id, "name" => blank(value["name"]) || id}
    end
  end

  defp cast_value(%{"type" => type}, value)
       when type in ~w(system environment pipeline api_definition) do
    case blank(value) do
      nil -> nil
      id -> %{"id" => id, "name" => id}
    end
  end

  defp cast_value(_field, value), do: blank(value)

  @doc """
  What submitting checks: `{:ok, answers}` with the answers of hidden fields
  dropped, or `{:error, errors}`, a map from field key to message.
  """
  @spec validate([Form.field()], map()) :: {:ok, map()} | {:error, %{String.t() => String.t()}}
  def validate(fields, answers) do
    answers = visible_only(fields, answers)

    errors =
      fields
      |> Enum.filter(&Form.visible?(&1, answers))
      |> Enum.reduce(%{}, fn %{"key" => key} = field, acc ->
        case field_error(field, Map.get(answers, key)) do
          nil -> acc
          message -> Map.put(acc, key, message)
        end
      end)

    if errors == %{}, do: {:ok, answers}, else: {:error, errors}
  end

  @doc "The required fields, shown, that have no answer: what the form marks on a draft."
  @spec missing_required([Form.field()], map()) :: [String.t()]
  def missing_required(fields, answers) do
    for %{"key" => key, "required" => true} = field <- fields,
        Form.visible?(field, answers),
        not Map.has_key?(answers, key),
        do: key
  end

  @doc "The answers of the fields shown given the answers (in form order, so a chain of rules resolves)."
  @spec visible_only([Form.field()], map()) :: map()
  def visible_only(fields, answers) do
    Enum.reduce(fields, %{}, fn %{"key" => key} = field, acc ->
      if Map.has_key?(answers, key) and Form.visible?(field, acc),
        do: Map.put(acc, key, Map.fetch!(answers, key)),
        else: acc
    end)
  end

  defp field_error(%{"required" => true}, nil), do: "is required"
  defp field_error(_field, nil), do: nil

  defp field_error(%{"type" => type} = field, value) when type in ~w(short_text long_text) do
    max_length_error(field, value)
  end

  defp field_error(%{"type" => "url"} = field, value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        max_length_error(field, value)

      _ ->
        "must be an http or https URL"
    end
  end

  defp field_error(%{"type" => "date"}, value) do
    case Date.from_iso8601(to_string(value)) do
      {:ok, _date} -> nil
      {:error, _} -> "must be a date (YYYY-MM-DD)"
    end
  end

  defp field_error(%{"type" => "number"} = field, value) when is_number(value) do
    cond do
      is_number(field["min"]) and value < field["min"] -> "must be at least #{field["min"]}"
      is_number(field["max"]) and value > field["max"] -> "must be at most #{field["max"]}"
      true -> nil
    end
  end

  defp field_error(%{"type" => "number"}, _value), do: "must be a number"
  defp field_error(%{"type" => "yes_no"}, value) when is_boolean(value), do: nil
  defp field_error(%{"type" => "yes_no"}, _value), do: "must be yes or no"

  defp field_error(%{"type" => "single_choice", "options" => options}, value) do
    if value in options, do: nil, else: "must be one of the options"
  end

  defp field_error(%{"type" => "multiple_choice", "options" => options}, values) do
    if is_list(values) and Enum.all?(values, &(&1 in options)),
      do: nil,
      else: "must be among the options"
  end

  defp field_error(%{"type" => type}, %{"id" => _})
       when type in ~w(system environment pipeline api_definition),
       do: nil

  defp field_error(%{"type" => _type}, _value), do: "is not a valid answer"

  defp max_length_error(%{"max_length" => max}, value) when is_integer(max) do
    if String.length(to_string(value)) > max, do: "must be at most #{max} characters", else: nil
  end

  defp max_length_error(_field, _value), do: nil

  @doc """
  The text an answer shows, for display, search and Markdown: yes/no as
  Yes/No, a list joined by commas, a reference by its kept name.
  """
  @spec display(Form.field() | nil, term()) :: String.t()
  def display(_field, nil), do: ""
  def display(_field, true), do: "Yes"
  def display(_field, false), do: "No"
  def display(_field, %{"name" => name}), do: to_string(name)
  def display(_field, list) when is_list(list), do: Enum.map_join(list, ", ", &to_string/1)
  def display(_field, value), do: to_string(value)

  @doc "The search text of an intake: its title and every answer, lower case."
  @spec search_text(String.t() | nil, map()) :: String.t()
  def search_text(title, answers) do
    [title | Enum.map(answers, fn {_key, value} -> display(nil, value) end)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
    |> String.downcase()
  end

  @doc "The ids of the systems the answers name in system fields."
  @spec system_ids([Form.field()], map()) :: [String.t()]
  def system_ids(fields, answers) do
    for %{"type" => "system", "key" => key} <- fields,
        %{"id" => id} <- [Map.get(answers, key)],
        match?({:ok, _}, Ecto.UUID.cast(id)),
        uniq: true,
        do: id
  end

  @doc """
  Which answers differ between `before` and `after`: `%{key => %{"from" =>
  …, "to" => …}}`, for the intake's history.
  """
  @spec diff(map(), map()) :: map()
  def diff(before, after_) do
    (Map.keys(before) ++ Map.keys(after_))
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn key, acc ->
      from = Map.get(before, key)
      to = Map.get(after_, key)
      if from == to, do: acc, else: Map.put(acc, key, %{"from" => from, "to" => to})
    end)
  end

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp blank(nil), do: nil
  defp blank(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp blank(_value), do: nil
end
