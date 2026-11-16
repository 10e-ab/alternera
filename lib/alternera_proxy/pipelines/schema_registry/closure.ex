defmodule AlterneraProxy.Pipelines.SchemaRegistry.Closure do
  @moduledoc """
  Resolves a schema's `{"$ref": "registry:<name>"}` references to one
  self-contained schema, with no lookup left for the validator to make.

  Every schema the references reach, directly or through each other, is
  embedded under the root's `$defs` (`definitions` in a draft 7 root) with
  `"$id": "registry:<name>"`, so the `$ref` resolves to that embedded
  resource by its id. The references themselves are left as written, which
  keeps cycles (`Order.parent` → `Order`) working without unrolling them.

  Pure: the caller hands in a `lookup` from a name to the stored body, so
  the same function serves a pipeline's preparation (the revisions a release
  pins, or the newest) and a schema's own save (the bodies it is saved
  with).

  A schema with no `registry:` reference comes back unchanged. A root in
  draft 4 or 6 cannot hold one: those are read by `JsonXema`, which resolves
  no `$id` of this form.
  """

  alias AlterneraProxy.Pipelines.Semver
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @prefix "registry:"
  @max_schemas 100

  @name ~r/\A[A-Za-z0-9_.-]{1,100}(\/[A-Za-z0-9_.-]{1,100}){0,7}\z/

  @draft_07 "http://json-schema.org/draft-07/schema#"
  @xema_dialects [
    "http://json-schema.org/draft-04/schema",
    "http://json-schema.org/draft-06/schema"
  ]

  @type lookup :: (String.t() -> {:ok, map()} | :error | {:error, String.t()})

  @doc "The `$ref` prefix of a registry reference."
  def prefix, do: @prefix

  @doc "The most schemas one closure may embed."
  def max_schemas, do: @max_schemas

  @doc """
  True when `name` is a valid registry name: segments of letters, digits,
  `_`, `.` and `-`, joined by `/` (a namespace), at most eight.
  """
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name) when is_binary(name), do: Regex.match?(@name, name)
  def valid_name?(_), do: false

  @doc """
  A reference's name and version: `registry:orders/Order@^1.4` names
  `orders/Order` in the release of `orders` that `^1.4` picks
  (`ApiDefinitions.Versions`). `{"orders/Order", "^1.4"}`, the version nil
  for a reference without one, which reads the stored schema.
  """
  @spec split_version(String.t()) :: {String.t(), String.t() | nil}
  def split_version(reference) when is_binary(reference) do
    case String.split(reference, "@", parts: 2) do
      [name, version] -> {name, version}
      [name] -> {name, nil}
    end
  end

  @doc "A reference's name without its version (`split_version/1`)."
  @spec base_name(String.t()) :: String.t()
  def base_name(reference), do: reference |> split_version() |> elem(0)

  @doc """
  True when `reference` is a valid name (`valid_name?/1`), alone or with a
  version: `draft` or a range (`Pipelines.Semver.parse_range/1`).
  """
  @spec valid_reference?(term()) :: boolean()
  def valid_reference?(reference) when is_binary(reference) do
    case split_version(reference) do
      {name, nil} ->
        valid_name?(name)

      {name, version} ->
        valid_name?(name) and
          (Semver.draft?(version) or Semver.valid_range?(version))
    end
  end

  def valid_reference?(_reference), do: false

  @doc "The `$ref` value naming `name`."
  @spec ref(String.t()) :: String.t()
  def ref(name), do: @prefix <> name

  @doc """
  The registry names `schema` refers to directly, sorted, without the
  `registry:` prefix.
  """
  @spec references(term()) :: [String.t()]
  defdelegate references(schema), to: JsonSchema, as: :registry_references

  @doc """
  True when `schema` refers to the registry anywhere.
  """
  @spec references?(term()) :: boolean()
  def references?(schema), do: references(schema) != []

  @doc """
  The closure of `schema`: `{:ok, schema}` with every reached registry
  schema embedded, or `{:error, reason}` naming a missing schema, a root
  dialect that cannot hold a reference, or a closure over #{@max_schemas}
  schemas.
  """
  @spec resolve(map(), lookup()) :: {:ok, map()} | {:error, String.t()}
  def resolve(schema, lookup) when is_map(schema) and is_function(lookup, 1) do
    case references(schema) do
      [] ->
        {:ok, schema}

      names ->
        with :ok <- dialect(schema),
             {:ok, bodies} <- reach(names, lookup, %{}) do
          {:ok, embed(schema, bodies)}
        end
    end
  end

  defp dialect(%{"$schema" => uri}) when is_binary(uri) do
    if bare(uri) in @xema_dialects,
      do: {:error, "a schema in draft 4 or 6 cannot refer to the registry"},
      else: :ok
  end

  defp dialect(_schema), do: :ok

  defp reach([], _lookup, found), do: {:ok, found}

  defp reach([name | rest], lookup, found) when is_map_key(found, name),
    do: reach(rest, lookup, found)

  defp reach(_names, _lookup, found) when map_size(found) >= @max_schemas,
    do: {:error, "the schema reaches more than #{@max_schemas} registry schemas"}

  defp reach([name | rest], lookup, found) do
    case lookup.(name) do
      {:ok, body} when is_map(body) ->
        reach(references(body) ++ rest, lookup, Map.put(found, name, body))

      {:error, reason} when is_binary(reason) ->
        {:error, "#{name}: #{reason}"}

      _missing ->
        {:error, "no schema named #{name} in the registry"}
    end
  end

  defp embed(schema, bodies) do
    key = if draft_07?(schema), do: "definitions", else: "$defs"

    embedded =
      Map.new(bodies, fn {name, body} -> {ref(name), Map.put(body, "$id", ref(name))} end)

    Map.update(schema, key, embedded, fn
      existing when is_map(existing) -> Map.merge(existing, embedded)
      _other -> embedded
    end)
  end

  defp draft_07?(%{"$schema" => uri}) when is_binary(uri), do: bare(uri) == bare(@draft_07)

  defp draft_07?(_schema), do: true

  # A `$schema` URI without its scheme's `s`, trailing `#` or `/`.
  defp bare(uri) do
    uri
    |> String.replace_prefix("https://", "http://")
    |> String.trim_trailing("#")
    |> String.trim_trailing("/")
  end
end
