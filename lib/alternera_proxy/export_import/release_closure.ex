defmodule AlterneraProxy.ExportImport.ReleaseClosure do
  @moduledoc """
  The registry schemas and API definitions a release file carries beside
  its pipelines (`Exporter.export_release/2`), so that the file imports into
  a tenant that has none of them: without them each pipeline that refers to
  one is refused by its save check, and the release is not made.

  What is carried, and nothing else of the tenant's:

  * every schema a step or a declared parameter of the pipelines refers to
    (`registry:<name>`), and every schema those refer to in turn;
  * every API definition a step names (Validate API, Serve API), with its
    releases, and the schemas its document refers to;
  * for a reference with a version (`registry:orders/Order@^1.4`), the
    definition that holds its namespace, whose releases the range picks
    from.

  Each as the release pinned it (`PipelineRelease.pinned_schemas`,
  `pinned_definitions`), not as it is saved now. A release made before
  pinning carries the stored rows. A name the release did not pin, made
  after it, is not carried: the release does not read it either. The
  release's frozen tests (`pinned_tests`) add the schemas their
  `json_schema` expectations name (`Testing.AssertionSchemas`), so that
  they import with the release.

  `definition_names` names every definition the release pinned, so that
  the file can name the API versions the release recorded
  (`PipelineRelease.api_versions`, `Exporter.export_release/2`). A carried
  definition's document has no `active_version`: importing the file must
  not move the target's Active versions, which live traffic reads at once
  without release control; the imported release records its own.

  A definition's releases go with it as far as the release saw them: those
  made by its cutoff (`api_releases_as_of`, `Versions.cutoff/2`), so that a
  range picks on the target what it picked at the source. A release never
  changes, and the importer keeps one the tenant already has. A definition
  deleted since crosses from its kept versions but without releases: they
  are deleted with it, so a range resolves to none at the source either.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.ExportImport.ApiDefinitionImport
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitionRelease
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.ApiExamples
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Pipelines.SchemaRegistry.UsedBy
  alias AlterneraProxy.Pipelines.Semver
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.AssertionSchemas

  @definition_fields ~w(id name description labels namespace source document base_path
                        reverse_site_id hosts)a
  @schema_fields ~w(name description labels format source body)a

  @doc """
  The schema and definition documents `release`'s file carries for
  `pipelines` (stored records at the revisions it pinned): `{:ok,
  %{schemas: [map], api_definitions: [map]}}`, each sorted by name, or
  `{:error, reason}` (logged) when one, a definition's releases or the
  reverse sites it is served on cannot be read: a file short of one would
  release something else than was tested.
  """
  @spec of(map(), [map()]) ::
          {:ok,
           %{
             schemas: [map()],
             api_definitions: [map()],
             definition_names: %{String.t() => String.t()}
           }}
          | {:error, term()}
  def of(release, pipelines) do
    seed = %{
      refs:
        Enum.flat_map(pipelines, &pipeline_references/1) ++ test_references(release, pipelines),
      definitions: pipelines |> Enum.flat_map(&named_definitions/1) |> Enum.uniq()
    }

    with {:ok, heads} <- definition_heads(release),
         readers = %{
           heads: heads,
           by_name: Map.new(heads, &{&1.name, &1}),
           by_namespace: for(h <- heads, is_binary(h.namespace), into: %{}, do: {h.namespace, h}),
           schemas: schema_reader(release),
           definitions: definition_reader(release)
         },
         {:ok, schemas, definitions} <-
           walk(seed, %{schemas: %{}, definitions: %{}}, readers),
         {:ok, definition_docs} <- definition_docs(Map.values(definitions), release) do
      {:ok,
       %{
         schemas: schemas |> Map.values() |> Enum.sort_by(& &1.name) |> Enum.map(&schema_doc/1),
         api_definitions: definition_docs,
         definition_names: Map.new(heads, &{&1.id, &1.name})
       }}
    end
  end

  # ---- What the pipelines refer to ---------------------------------------------

  # The registry names the frozen tests of `pipelines` name, versions
  # kept, as `pipeline_references/1` keeps them.
  defp test_references(%{pinned_tests: %{} = pinned}, pipelines) do
    pipelines
    |> Enum.flat_map(&Map.get(pinned, to_string(&1.id), []))
    |> Enum.map(&Map.get(&1, "expectations"))
    |> AssertionSchemas.references()
  end

  defp test_references(_release, _pipelines), do: []

  # Every registry reference of a pipeline's steps and parameters, versions
  # kept: a versioned one brings its namespace's definition.
  defp pipeline_references(pipeline) do
    steps =
      for {_entry, module, settings} <- pipeline |> Flow.sections() |> UsedBy.schema_steps(),
          name <- SchemaRegistry.settings_references(module, settings),
          do: name

    parameters =
      for parameter <- List.wrap(Map.get(pipeline, :parameters)),
          is_map(parameter),
          schema = Declarations.schema_of(parameter),
          schema != nil,
          name <- Closure.references(schema),
          do: name

    steps ++ parameters
  end

  defp named_definitions(pipeline),
    do: pipeline |> Flow.sections() |> StepSettings.named_definitions()

  # ---- The walk ----------------------------------------------------------------

  # Breadth first: each round adds the definitions asked for and those
  # versioned references need, reads them and the schemas referred to (one
  # query each), then follows what those refer to.
  defp walk(%{refs: [], definitions: []}, carried, _readers),
    do: {:ok, carried.schemas, carried.definitions}

  defp walk(seed, carried, readers) do
    versioned =
      for ref <- seed.refs,
          {:ok, head} <- [namespace_definition(ref, readers.by_namespace)],
          do: head

    named = for name <- seed.definitions, {:ok, h} <- [Map.fetch(readers.by_name, name)], do: h

    new_heads =
      (named ++ versioned)
      |> Enum.uniq_by(& &1.id)
      |> Enum.reject(&Map.has_key?(carried.definitions, &1.id))

    with {:ok, new_definitions} <- readers.definitions.(new_heads) do
      definition_refs = Enum.flat_map(new_definitions, &Closure.references(&1.document || %{}))

      wanted =
        (seed.refs ++ definition_refs)
        |> Enum.map(&Closure.base_name/1)
        |> Enum.uniq()
        |> Enum.reject(&Map.has_key?(carried.schemas, &1))

      with {:ok, read} <- readers.schemas.(wanted) do
        carried = %{
          schemas: Map.merge(carried.schemas, read),
          definitions: Map.merge(carried.definitions, Map.new(new_definitions, &{&1.id, &1}))
        }

        # A versioned reference in a definition's document needs its
        # namespace too: the next round asks for it with the bodies'
        # references.
        next_refs =
          (Enum.flat_map(Map.values(read), &Closure.references(&1.body || %{})) ++
             Enum.filter(definition_refs, &needs_definition?(&1, carried, readers)))
          |> Enum.uniq()

        walk(%{refs: next_refs, definitions: []}, carried, readers)
      end
    end
  end

  # The definition holding a versioned reference's namespace, whose
  # releases its range picks from; none for a plain or a draft reference.
  defp namespace_definition(ref, by_namespace) do
    case Closure.split_version(ref) do
      {_plain, nil} ->
        :error

      {plain, version} ->
        if Semver.draft?(version),
          do: :error,
          else: Map.fetch(by_namespace, ApiDefinitions.namespace_of(plain) || "")
    end
  end

  # A versioned reference whose namespace's definition is not carried yet;
  # a carried one would only repeat a round.
  defp needs_definition?(ref, carried, readers) do
    case namespace_definition(ref, readers.by_namespace) do
      {:ok, head} -> not Map.has_key?(carried.definitions, head.id)
      :error -> false
    end
  end

  # ---- Reading as the release pinned -------------------------------------------

  # Every definition the release pinned, by its name and namespace then,
  # without its document: the walk reads whole only the ones it carries.
  defp definition_heads(%{tenant_id: tenant_id, pinned_definitions: %{} = pins}) do
    pairs = Enum.to_list(pins)

    with {:ok, heads} <-
           pinned_read(tenant_id, pairs, &ApiDefinitions.revision_heads/2) do
      {:ok,
       Enum.map(heads, fn {{id, revision}, head} ->
         %{id: id, revision: revision, name: head["name"], namespace: head["namespace"]}
       end)}
    end
  end

  defp definition_heads(%{tenant_id: tenant_id}) do
    with {:ok, definitions} <- stored_definitions(tenant_id) do
      {:ok, Enum.map(definitions, &Map.take(&1, [:id, :name, :namespace]))}
    end
  end

  # `fn heads -> {:ok, [definition]} | {:error, reason}`.
  defp definition_reader(%{tenant_id: tenant_id, pinned_definitions: %{} = _pins}) do
    fn
      [] ->
        {:ok, []}

      heads ->
        pairs = Enum.map(heads, &{&1.id, &1.revision})

        with {:ok, snapshots} <-
               pinned_read(tenant_id, pairs, &ApiDefinitions.revision_snapshots/2) do
          {:ok,
           Enum.map(snapshots, fn {{id, _revision}, snapshot} ->
             snapshot |> fields(@definition_fields) |> Map.put(:id, id)
           end)}
        end
    end
  end

  defp definition_reader(%{tenant_id: tenant_id}) do
    fn
      [] ->
        {:ok, []}

      heads ->
        ids = MapSet.new(heads, & &1.id)

        with {:ok, definitions} <- stored_definitions(tenant_id) do
          {:ok, for(d <- definitions, MapSet.member?(ids, d.id), do: d)}
        end
    end
  end

  # The pinned revisions `pairs` as `read` reads them, every one found or
  # `{:error, {:api_definitions_unreadable, ids}}` (logged).
  defp pinned_read(tenant_id, pairs, read) do
    case read.(tenant_id, pairs) do
      {:ok, found} when map_size(found) == length(pairs) ->
        {:ok, found}

      {:ok, found} ->
        missing = for {id, _revision} = pair <- pairs, not Map.has_key?(found, pair), do: id

        Logger.error(
          "A release of tenant #{tenant_id} pinned API definitions whose revisions cannot " <>
            "be read: #{Enum.join(missing, ", ")}"
        )

        {:error, {:api_definitions_unreadable, missing}}

      # Logged by the read.
      :error ->
        {:error, :api_definitions_unreadable}
    end
  end

  defp stored_definitions(tenant_id) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, definitions} ->
        {:ok, Enum.map(definitions, &Map.take(&1, @definition_fields))}

      {:error, error} ->
        Logger.error(
          "Failed to read the API definitions of tenant #{tenant_id} for a release file: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  # `fn names -> {:ok, %{name => schema}} | {:error, reason}`, a name the
  # release did not pin left out.
  defp schema_reader(%{tenant_id: tenant_id, pinned_schemas: %{} = pins} = release) do
    fn
      [] ->
        {:ok, %{}}

      names ->
        asked = Map.take(pins, names)
        unpinned(names -- Map.keys(asked), tenant_id)

        case SchemaRegistry.revision_snapshots(tenant_id, asked, Map.get(release, :inserted_at)) do
          {:ok, snapshots} when map_size(snapshots) == map_size(asked) ->
            {:ok, Map.new(snapshots, fn {name, s} -> {name, fields(s, @schema_fields)} end)}

          {:ok, snapshots} ->
            missing = Map.keys(asked) -- Map.keys(snapshots)

            Logger.error(
              "A release of tenant #{tenant_id} pinned schemas whose revisions cannot be " <>
                "read: #{Enum.join(missing, ", ")}"
            )

            {:error, {:schemas_unreadable, missing}}

          # Logged by `revision_snapshots/3`.
          :error ->
            {:error, :schemas_unreadable}
        end
    end
  end

  defp schema_reader(%{tenant_id: tenant_id}) do
    fn
      [] ->
        {:ok, %{}}

      names ->
        with {:ok, by_name} <- stored_schemas(tenant_id), do: {:ok, Map.take(by_name, names)}
    end
  end

  defp unpinned([], _tenant_id), do: :ok

  defp unpinned(names, tenant_id) do
    Logger.warning(
      "A release of tenant #{tenant_id} refers to schemas it did not pin, left out of " <>
        "its file: #{Enum.join(names, ", ")}"
    )
  end

  defp stored_schemas(tenant_id) do
    case Schema.list_for_tenant(tenant_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, schemas} ->
        {:ok, Map.new(schemas, &{&1.name, Map.take(&1, @schema_fields)})}

      {:error, error} ->
        Logger.error(
          "Failed to read the schemas of tenant #{tenant_id} for a release file: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  # A version snapshot's string keys as the fields a stored row has.
  defp fields(snapshot, keys),
    do: Map.new(keys, &{&1, Map.get(snapshot, Atom.to_string(&1))})

  # ---- Documents ----------------------------------------------------------------

  defp schema_doc(schema), do: Exporter.export_schema(schema)

  defp definition_docs([], _release), do: {:ok, []}

  # A reverse site is written by its name and a definition's releases go
  # with it, as in an archive (`Archive.create_archive/4`), without its
  # Active version (see the moduledoc).
  defp definition_docs(definitions, %{tenant_id: tenant_id} = release) do
    with {:ok, names} <- site_names(tenant_id),
         {:ok, releases} <- releases(definitions, release),
         {:ok, examples} <- examples(release) do
      {:ok,
       definitions
       |> Enum.sort_by(& &1.name)
       |> Enum.map(&Map.put(&1, :active_version, nil))
       |> Enum.map(
         &ApiDefinitionImport.document(
           &1,
           names,
           Map.get(releases, &1.id, []),
           Map.get(examples, &1.id, [])
         )
       )}
    end
  end

  # The examples as the release pinned them (`pinned_examples`), or as
  # stored for a release made before examples were pinned.
  defp examples(%{tenant_id: tenant_id} = release) do
    case ApiExamples.for_export(tenant_id, Map.get(release, :pinned_examples)) do
      {:ok, examples} -> {:ok, examples}
      # Logged by `for_export/2`.
      :error -> {:error, :api_examples_unreadable}
    end
  end

  # Logged by `site_names/1`.
  defp site_names(tenant_id) do
    case ApiDefinitionImport.site_names(tenant_id) do
      {:ok, names} -> {:ok, names}
      :error -> {:error, :reverse_sites_unreadable}
    end
  end

  # The releases of `definitions` the release saw: those made by its
  # cutoff, as live traffic under it reads them (`Versions.cutoff/2`).
  defp releases(definitions, %{tenant_id: tenant_id} = release) do
    ids = Enum.map(definitions, & &1.id)
    cutoff = Map.get(release, :api_releases_as_of) || Map.get(release, :inserted_at)

    ApiDefinitionRelease
    |> Ash.Query.filter(tenant_id == ^tenant_id and api_definition_id in ^ids)
    |> then(&if(cutoff, do: Ash.Query.filter(&1, inserted_at <= ^cutoff), else: &1))
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        {:ok, Enum.group_by(rows, & &1.api_definition_id)}

      {:error, error} ->
        Logger.error(
          "Failed to read the API definition releases of tenant #{tenant_id} for a release " <>
            "file: #{inspect(error)}"
        )

        {:error, :api_definition_releases_unreadable}
    end
  end
end
