defmodule Alternera.Testing.AssertionSchemas do
  @moduledoc """
  The registry schemas a `json_schema` assertion names
  (`{"$ref": "registry:<name>"}`), read for the assertions, which sit below
  `Pipelines` and cannot read them (`Testing.Assertions`).

  `resolve/3` embeds them in each such assertion's schema
  (`SchemaRegistry.Closure.resolve/2`) before the assertions run; one that
  does not resolve gets a `"schema_error"`, and the assertion fails with it
  (`Assertions.SchemaReadiness`). The schemas are read for `source`: a
  pipeline test, the editors' previews and a re-check read the newest
  (`:newest`); a mock, a spy and a probe check live traffic and read what
  it reads (`:live`, the active release's under release control). A tree
  that names no registry schema is handed back as it is, with no read.

  `save_errors/2` is the save check of every writer of a test or a
  pipeline test: a registry name that does not exist is refused, while a
  schema written in keeps the leniency it has always had. `references/1`
  lists the names, for a release file, and `test_uses/1` the tests
  that name each, for `SchemaRegistry.UsedBy`.

  Assertions are found wherever they sit in a tree (groups, legacy lists,
  a pipeline test's expectations): a map whose `"operator"` is
  `"json_schema"` with a map `"schema"`. A schema's own maps are never
  walked as assertions.
  """

  require Ash.Query

  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Plugin.Provisional.JsonSchema
  alias Alternera.SystemActor
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.Test

  require Logger

  @cache_table :pipelines_cache
  @cache_ttl_ms 60_000
  @cache_max_entries 256

  @doc "The registry names the tree's `json_schema` assertions refer to, sorted."
  @spec references(term()) :: [String.t()]
  def references(tree) do
    tree
    |> schemas([])
    |> Enum.flat_map(&JsonSchema.registry_references/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  `tree` with the registry schemas its `json_schema` assertions name
  embedded, read for `tenant_id` and `source` (`SchemaRegistry.lookup/2`),
  or with a `"schema_error"` on an assertion whose schema does not resolve
  (logged). `tenant_id` nil reads nothing: every name is missing.
  """
  @spec resolve(term(), String.t() | nil, SchemaRegistry.source()) :: term()
  def resolve(tree, tenant_id, source) do
    case referring(tree) do
      [] ->
        tree

      referring ->
        results = closures(referring, tenant_id, source)
        walk(tree, &resolve_assertion(&1, Map.fetch!(results, &1["schema"])))
    end
  end

  @doc """
  The save check: a message for each registry name an assertion's schema
  refers to that does not resolve for `tenant_id`, empty when all do or
  none is named. `lent` (`%{name => body}`) answers first, as an import
  brings schemas with its tests (`SchemaRegistry.lent_lookup/2`).
  """
  @spec save_errors(term(), String.t() | nil, %{String.t() => map()}) :: [String.t()]
  def save_errors(tree, tenant_id, lent \\ %{}) do
    case schemas(tree, []) |> Enum.filter(&(JsonSchema.registry_references(&1) != [])) do
      [] ->
        []

      referring ->
        lookup = SchemaRegistry.lent_lookup(tenant_id, lent)

        referring
        |> Enum.flat_map(fn schema ->
          case Closure.resolve(schema, lookup) do
            {:ok, _resolved} -> []
            {:error, reason} -> ["a json_schema assertion's schema: #{reason}"]
          end
        end)
        |> Enum.uniq()
    end
  end

  @doc """
  `{name, use}` for each registry name (its base name, without a version)
  the tenant's tests' assertions and pipeline tests' expectations name,
  for `SchemaRegistry.UsedBy` (`Pipelines.Hooks.schema_test_uses/1`):
  `%{kind: :test, test_id:, test_name:}` or
  `%{kind: :pipeline_test, test_id:, test_name:, pipeline_id:}`.
  `{:error, error}` (logged) when a read fails.
  """
  @spec test_uses(String.t()) :: {:ok, [{String.t(), map()}]} | {:error, term()}
  def test_uses(tenant_id) do
    with {:ok, tests} <- read(Test, :assertions, [:id, :name], tenant_id),
         {:ok, pipeline_tests} <-
           read(PipelineTest, :expectations, [:id, :name, :pipeline_id], tenant_id) do
      test_uses =
        for test <- tests,
            name <- base_names(test.assertions),
            do: {name, %{kind: :test, test_id: test.id, test_name: test.name}}

      pipeline_test_uses =
        for test <- pipeline_tests,
            name <- base_names(test.expectations),
            do:
              {name,
               %{
                 kind: :pipeline_test,
                 test_id: test.id,
                 test_name: test.name,
                 pipeline_id: test.pipeline_id
               }}

      {:ok, test_uses ++ pipeline_test_uses}
    end
  end

  # A schema that only a request's test names is in use too.
  defp with_requests(PipelineTest), do: Ash.Query.for_read(PipelineTest, :any)
  defp with_requests(resource), do: resource

  defp naming_registry(query, :assertions),
    do: Ash.Query.filter(query, fragment("?::text LIKE ?", assertions, "%registry:%"))

  defp naming_registry(query, :expectations),
    do: Ash.Query.filter(query, fragment("?::text LIKE ?", expectations, "%registry:%"))

  defp base_names(tree), do: tree |> references() |> Enum.map(&Closure.base_name/1) |> Enum.uniq()

  # The rows whose `field` holds a registry reference, by a text match in
  # the database: a mock's `equals` assertions carry whole recorded bodies,
  # and every listing of a schema's uses would read them all otherwise. The
  # match only narrows; `references/1` decides.
  defp read(resource, field, fields, tenant_id) do
    resource
    |> with_requests()
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> naming_registry(field)
    |> Ash.Query.select([field | fields])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "[AssertionSchemas] Could not read #{inspect(resource)} rows of tenant " <>
            "#{tenant_id} for schema uses: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp resolve_assertion(assertion, result) do
    case result do
      {:ok, resolved} ->
        assertion |> Map.put("schema", resolved) |> Map.delete("schema_error")

      {:error, reason} ->
        Logger.warning(
          "[AssertionSchemas] A json_schema assertion's schema did not resolve: #{reason}"
        )

        Map.put(assertion, "schema_error", reason)
    end
  end

  # Each referring schema's `Closure.resolve/2` result, from the cache when
  # it holds one; the lookup is built only for those it does not.
  #
  # A mock and a spy resolve on every request they judge, and the editor's
  # chip on every render: each resolved schema is kept in `:pipelines_cache`
  # under `{tenant_id, :assertion_schemas}`, by source and schema as written.
  # `Pipelines.Cache.clear/2` drops the entry on every node after whatever
  # changes what a name reads (a schema saved or deleted, a definition
  # released, a release applied or activated: `ClearCacheAfterChange`), so a
  # hit is what a read would give. A read that raced such a clear could
  # store the old body; an entry lasts a minute (`@cache_ttl_ms`), which bounds
  # that. A failure is not kept: a schema made since, or a database that
  # recovered, answers the next request. A tenant nil is never cached.
  defp closures(referring, nil, source) do
    lookup = SchemaRegistry.lookup(nil, source)
    Map.new(referring, &{&1, Closure.resolve(&1, lookup)})
  end

  defp closures(referring, tenant_id, source) do
    now = System.monotonic_time(:millisecond)
    cache = read_cache(tenant_id)

    {hits, misses} =
      Enum.reduce(referring, {%{}, []}, fn schema, {hits, misses} ->
        case Map.fetch(cache, {source, schema}) do
          {:ok, {resolved, stored_at}} when now - stored_at < @cache_ttl_ms ->
            {Map.put(hits, schema, {:ok, resolved}), misses}

          _miss ->
            {hits, [schema | misses]}
        end
      end)

    if misses == [] do
      hits
    else
      lookup = SchemaRegistry.lookup(tenant_id, source)
      read = Map.new(misses, &{&1, Closure.resolve(&1, lookup)})

      fresh =
        for {schema, {:ok, resolved}} <- read,
            into: %{},
            do: {{source, schema}, {resolved, now}}

      if fresh != %{}, do: write_cache(tenant_id, cache, fresh)
      Map.merge(hits, read)
    end
  end

  defp read_cache(tenant_id) do
    case :ets.lookup(@cache_table, {tenant_id, :assertion_schemas}) do
      [{_key, %{} = cache}] -> cache
      [] -> %{}
    end
  rescue
    # The table is not there (a test that never started it): no cache.
    ArgumentError -> %{}
  end

  # A full cache starts over rather than grow: a tenant's assertions name
  # few schemas, so a full one means something churns.
  defp write_cache(tenant_id, cache, fresh) do
    cache = if map_size(cache) >= @cache_max_entries, do: %{}, else: cache
    :ets.insert(@cache_table, {{tenant_id, :assertion_schemas}, Map.merge(cache, fresh)})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The distinct schemas of the tree's `json_schema` assertions that name
  # the registry.
  defp referring(tree) do
    tree
    |> schemas([])
    |> Enum.filter(&(JsonSchema.registry_references(&1) != []))
    |> Enum.uniq()
  end

  # Each `json_schema` assertion of the tree replaced by `fun` of it.
  defp walk(%{"operator" => "json_schema", "schema" => schema} = assertion, fun)
       when is_map(schema) do
    if JsonSchema.registry_references(schema) == [], do: assertion, else: fun.(assertion)
  end

  defp walk(%{} = map, fun) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, walk(value, fun)} end)

  defp walk(list, fun) when is_list(list), do: Enum.map(list, &walk(&1, fun))
  defp walk(other, _fun), do: other

  defp schemas(%{"operator" => "json_schema", "schema" => schema}, acc) when is_map(schema),
    do: [schema | acc]

  defp schemas(%{} = map, acc) when not is_struct(map),
    do: map |> Map.values() |> Enum.reduce(acc, &schemas/2)

  defp schemas(list, acc) when is_list(list), do: Enum.reduce(list, acc, &schemas/2)
  defp schemas(_other, acc), do: acc
end
