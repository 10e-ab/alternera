defmodule AlterneraProxy.Plugins.Validate.JsonSchema do
  @moduledoc """
  The Validate JSON plugin's JSON Schema checks, on `JsonXema` (drafts 4, 6 and 7).

  `check/1` refuses a schema `JsonXema` cannot build, with its reason.
  `validate/2` checks a decoded JSON value against a schema, compiling it
  once per distinct schema (`Plugin.Provisional.Cache`, keyed by the schema,
  about 512 entries).
  A `$schema` naming 2019-09 or 2020-12, which `JsonXema` does
  not read, is dropped first, as the test assertions do.

  The errors name where in the value a constraint failed and what the
  schema asked for (`$.texts[0]: type must be string`), never the value
  itself: they are recorded on the execution and can reach an answer, and
  the value is the body.
  """

  alias AlterneraProxy.Plugin.Provisional.Cache

  @type error :: %{path: String.t(), message: String.t()}

  @doc "`:ok` when `schema` builds, or `{:error, reason}`."
  @spec check(map()) :: :ok | {:error, String.t()}
  def check(schema) when is_map(schema) do
    _ = build(schema)
    :ok
  rescue
    error -> {:error, schema_error(error)}
  end

  @doc """
  Checks `value` (decoded JSON) against `schema`: `:ok`, or
  `{:error, errors}` with one entry per failed constraint, in a stable
  order.
  """
  @spec validate(map(), term()) :: :ok | {:error, [error()]}
  def validate(schema, value) when is_map(schema) do
    case JsonXema.validate(compiled(schema), value) do
      :ok -> :ok
      {:error, %JsonXema.ValidationError{reason: reason}} -> {:error, errors(reason)}
    end
  end

  # A tenant writes the schemas, so the cache's limit is what holds them back.
  defp compiled(schema), do: Cache.fetch("validate", schema, fn -> build(schema) end)

  defp build(schema), do: schema |> clean() |> JsonXema.new()

  defp clean(%{"$schema" => uri} = schema) when is_binary(uri) do
    if String.contains?(uri, ["2019-09", "2020-12"]),
      do: Map.delete(schema, "$schema"),
      else: schema
  end

  defp clean(schema), do: schema

  defp schema_error(error), do: Exception.message(error)

  # `reason` mirrors the value: `properties` and `items` hold the reasons of
  # members, every other key a constraint that failed here. `value` is the
  # offending value and is never shown.
  defp errors(reason), do: reason |> walk([]) |> Enum.sort_by(& &1.path)

  defp walk(reason, path) when is_map(reason) do
    Enum.flat_map(reason, fn
      {:value, _value} ->
        []

      {:properties, members} when is_map(members) ->
        Enum.flat_map(members, fn {name, sub} -> walk(sub, path ++ [name]) end)

      {:items, members} when is_map(members) ->
        Enum.flat_map(members, fn {index, sub} -> walk(sub, path ++ [index]) end)

      {:items, members} when is_list(members) ->
        members
        |> Enum.with_index()
        |> Enum.flat_map(fn {sub, index} -> walk(sub, path ++ [index]) end)

      {key, expected} ->
        [%{path: path_text(path), message: constraint(key, expected)}]
    end)
  end

  defp walk(_reason, path), do: [%{path: path_text(path), message: "does not match the schema"}]

  defp path_text(path) do
    Enum.reduce(path, "$", fn
      index, acc when is_integer(index) -> acc <> "[#{index}]"
      name, acc -> acc <> "." <> path_name(to_string(name))
    end)
  end

  # A member reported under `patternProperties` or `additionalProperties`
  # is named by the body, not the schema: a long name, or one with a
  # control character, is shown as `*` so a body cannot write into the
  # error text.
  @max_path_name 64

  defp path_name(name) do
    if byte_size(name) <= @max_path_name and not String.match?(name, ~r/[[:cntrl:]]/u),
      do: name,
      else: "*"
  end

  defp constraint(:type, type), do: "type must be #{type_text(type)}"
  defp constraint(:required, names) when is_list(names), do: "missing #{Enum.join(names, ", ")}"
  defp constraint(:enum, _values), do: "is not one of the allowed values"
  defp constraint(:const, _value), do: "is not the required value"
  defp constraint(:pattern, pattern) when is_binary(pattern), do: "does not match #{pattern}"

  defp constraint(key, expected) when is_number(expected) or is_boolean(expected),
    do: "#{key} #{expected}"

  defp constraint(key, _expected), do: "fails #{key}"

  defp type_text(types) when is_list(types), do: Enum.map_join(types, " or ", &to_string/1)
  defp type_text(type), do: to_string(type)
end
