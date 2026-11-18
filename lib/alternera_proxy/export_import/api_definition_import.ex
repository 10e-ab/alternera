defmodule AlterneraProxy.ExportImport.ApiDefinitionImport do
  @moduledoc """
  API definitions (`Pipelines.ApiDefinition`, format version 14) in an
  export: the document written for one (`document/2`) and what an import
  does with the file's (`preview/4`, `apply/5`), for `ExportImport.Importer`.

  A definition's document holds its name, description, labels, namespace,
  OpenAPI document (its schemas as `registry:` references, so the
  archive's `schemas/` carries them) and either its hosts or its reverse
  site, by the site's name: a site's id means nothing in another tenant.
  Not its revision, nor the schema revisions it recorded, which are the
  source tenant's. Its releases (`Pipelines.ApiDefinitionRelease`) go
  with it under `releases`, each whole: document, schemas with their
  bodies, the dependencies it took.

  On import a definition is matched by its name: created when the tenant
  has none, skipped under Create only when it has one, left as it is when
  it holds what the file does (Unchanged), and updated otherwise. A
  reverse site is found by its name here, and a definition whose site this
  tenant has not got (or has two of) is refused with that reason. The
  definitions are written after the file's schemas, since a save refuses
  a reference to a schema the tenant does not have; the preview checks
  every reference against the stored schemas and the file's.

  A release the file brings is written, marked imported, when the
  definition here has no release of that version; one it has is kept, and
  a file's that differs from it is reported (a release never changes). A
  definition skipped (Create only) or refused brings none. The preview
  says how many are new for each definition.
  """

  require Logger

  alias AlterneraProxy.ExportImport.Format
  alias AlterneraProxy.ExportImport.Refusals
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitionRelease
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.Semver
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemActor

  @empty_results %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}

  @doc "The results group an apply starts from."
  @spec empty_results() :: map()
  def empty_results, do: @empty_results

  @doc """
  The export document of `definition`; `site_names` is `%{site id =>
  name}` of its tenant (`site_names/1`).
  """
  @spec document(map(), %{String.t() => String.t()}, [map()]) :: map()
  def document(definition, site_names, releases \\ []) do
    base = %{
      "format_version" => Format.current_version(),
      "resource_type" => "api_definition",
      "name" => definition.name,
      "description" => definition.description,
      "labels" => definition.labels || %{},
      "namespace" => definition.namespace,
      "source" => definition.source
    }

    base =
      if definition.base_path, do: Map.put(base, "base_path", definition.base_path), else: base

    base =
      if releases == [],
        do: base,
        else: Map.put(base, "releases", Enum.map(sort_releases(releases), &release_document/1))

    case definition.reverse_site_id do
      nil -> Map.put(base, "hosts", definition.hosts || [])
      site_id -> Map.put(base, "reverse_site", Map.get(site_names, site_id, site_id))
    end
  end

  defp sort_releases(releases), do: Enum.sort_by(releases, &Semver.sort_key(&1.version))

  defp release_document(release) do
    %{
      "version" => release.version,
      "revision" => release.revision,
      "base_path" => release.base_path,
      "document" => release.document,
      "schemas" => release.schemas,
      "dependencies" => release.dependencies,
      "notes" => release.notes
    }
  end

  @doc """
  `{:ok, %{definition id => [release]}}` of `tenant_id`, for `document/3`,
  or `:error` (logged).
  """
  @spec releases_by_definition(String.t()) :: {:ok, %{String.t() => [map()]}} | :error
  def releases_by_definition(tenant_id) do
    case ApiDefinitionRelease.list_for_tenant(tenant_id,
           actor: SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, releases} ->
        {:ok, Enum.group_by(releases, & &1.api_definition_id)}

      {:error, error} ->
        Logger.error(
          "Could not read the API definition releases of tenant #{tenant_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  @doc "`{:ok, %{site id => name}}` of `tenant_id`'s reverse sites, or `:error` (logged)."
  @spec site_names(String.t()) :: {:ok, %{String.t() => String.t()}} | :error
  def site_names(tenant_id) do
    case sites(tenant_id) do
      {:ok, rows} -> {:ok, Map.new(rows, fn {id, name} -> {id, name} end)}
      :error -> :error
    end
  end

  defp sites(tenant_id) do
    sql = "SELECT id, name FROM reverse_sites WHERE tenant_id = $1"

    case Repo.query(sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [id, name] -> {Ecto.UUID.load!(id), name} end)}

      {:error, error} ->
        Logger.error("Could not read the reverse sites of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  @doc """
  The preview of the file's `definitions` under `mode`: `{summary,
  changes, errors, warnings}` as the importer's other groups give them.
  `file_schemas` are the names of the schemas the file carries, which an
  import writes first.
  """
  @spec preview([map()], [String.t()], String.t(), atom()) ::
          {map(), [map()], [String.t()], [String.t()]}
  def preview([], _file_schemas, _tenant_id, _mode),
    do: {%{create: 0, update: 0, skip: 0}, [], [], []}

  def preview(definitions, file_schemas, tenant_id, mode) do
    with {:ok, by_name} <- stored(tenant_id),
         {:ok, sites} <- sites_by_name(tenant_id),
         {:ok, schema_names} <- stored_schema_names(tenant_id) do
      known = MapSet.union(schema_names, MapSet.new(file_schemas))
      {written, unchanged, skipped, errors} = plan(definitions, by_name, sites, mode)

      reference_errors =
        for {data, _attrs, _existing} <- written,
            name <- ApiDefinitions.document_references(data["document"]),
            not MapSet.member?(known, name),
            do:
              {data["name"],
               "it refers to the schema #{name}, which neither this tenant nor the file has"}

      errors = errors ++ reference_errors

      changes =
        Enum.map(written, fn
          {data, _attrs, nil} ->
            %{resource_type: "api_definition", name: data["name"], action: :create, diff: %{}}

          {data, attrs, existing} ->
            %{
              resource_type: "api_definition",
              name: data["name"],
              action: :update,
              diff: diff(attrs, existing)
            }
        end)
        |> Refusals.attach(errors, "api_definition")

      summary = %{
        create: Enum.count(written, &match?({_, _, nil}, &1)),
        update: Enum.count(written, &match?({_, _, %{}}, &1)),
        skip: length(unchanged) + length(skipped)
      }

      release_lines =
        release_warnings(definitions, by_name, Enum.map(errors, &elem(&1, 0)), mode, tenant_id)

      {summary, changes, Enum.map(errors, &refusal_line/1),
       duplicate_warnings(definitions) ++ release_lines}
    else
      {:error, message} -> {%{create: 0, update: 0, skip: 0}, [], [message], []}
    end
  end

  @doc """
  Writes the file's `definitions` under `mode` as `actor`, counting into
  `results.api_definitions`.
  """
  @spec apply(map(), [map()], String.t(), atom(), term()) :: map()
  def apply(results, [], _tenant_id, _mode, _actor), do: results

  def apply(results, definitions, tenant_id, mode, actor) do
    with {:ok, by_name} <- stored(tenant_id),
         {:ok, sites} <- sites_by_name(tenant_id) do
      {written, unchanged, skipped, refusals} = plan(definitions, by_name, sites, mode)
      errors = Enum.map(refusals, &refusal_line/1)

      if errors != [],
        do: Logger.warning("Import: API definitions refused: #{Enum.join(errors, "; ")}")

      results =
        update_in(results, [:api_definitions], fn group ->
          %{
            group
            | unchanged: group.unchanged + length(unchanged),
              skipped: group.skipped + length(skipped),
              failed: group.failed + length(errors),
              errors: group.errors ++ errors
          }
        end)

      opts =
        if actor,
          do: [tenant: tenant_id, actor: actor],
          else: [tenant: tenant_id, authorize?: false]

      {results, failed} =
        Enum.reduce(written, {results, []}, fn {data, _attrs, _existing} = entry, {acc, failed} ->
          case write(entry, tenant_id, opts, acc) do
            {:ok, acc} -> {acc, failed}
            {:error, acc} -> {acc, [data["name"] | failed]}
          end
        end)

      # A definition skipped, refused or not written brings no releases.
      blocked =
        MapSet.new(Enum.map(skipped, & &1["name"]) ++ Enum.map(refusals, &elem(&1, 0)) ++ failed)

      write_releases(results, definitions, blocked, tenant_id, actor)
    else
      {:error, message} ->
        Enum.reduce(definitions, results, &failure(&2, &1["name"], message))
    end
  end

  # ---- Releases ----------------------------------------------------------------

  # A release the file brings is written when this tenant's definition of
  # that name has no release of its version; one it has is left when it
  # holds the same document and schemas, and reported when it differs (a
  # release never changes). A definition skipped or refused brings none.
  defp write_releases(results, definitions, blocked, tenant_id, actor) do
    with {:ok, by_name} <- stored(tenant_id),
         {:ok, existing} <- stored_versions(tenant_id) do
      definitions
      |> Enum.uniq_by(& &1["name"])
      |> Enum.reject(&MapSet.member?(blocked, &1["name"]))
      |> Enum.reduce(results, fn data, acc ->
        case Map.get(by_name, data["name"]) do
          nil ->
            acc

          definition ->
            here = Map.get(existing, definition.id, %{})

            data
            |> file_releases()
            |> Enum.reduce(acc, &write_release(&1, definition, here, tenant_id, actor, &2))
        end
      end)
    else
      _failed ->
        failure(results, "(releases)", "the stored releases could not be read")
    end
  end

  # `{:ok, %{definition id => %{version => release id}}}`: which versions
  # are taken, without reading the releases whole; one is read only when
  # the file brings the same version (`same_as_here?/3`).
  defp stored_versions(tenant_id) do
    case Versions.index(tenant_id) do
      {:ok, entries} ->
        {:ok,
         entries
         |> Enum.group_by(& &1.api_definition_id)
         |> Map.new(fn {id, rows} -> {id, Map.new(rows, &{&1.version, &1.id})} end)}

      # Logged by `index/1`.
      :error ->
        :error
    end
  end

  defp same_as_here?(tenant_id, release_id, data) do
    case Versions.fetch(tenant_id, release_id) do
      {:ok, release} -> same_release?(release, data)
      # Logged by `fetch/2`; reported as differing, so nothing is written.
      {:error, _message} -> false
    end
  end

  defp write_release(data, definition, here, tenant_id, actor, results) do
    case Map.get(here, data["version"]) do
      nil ->
        %{
          tenant_id: tenant_id,
          api_definition_id: definition.id,
          name: definition.name,
          namespace: definition.namespace,
          version: data["version"],
          revision: data["revision"],
          base_path: data["base_path"],
          document: data["document"],
          schemas: data["schemas"],
          dependencies: data["dependencies"] || %{},
          notes: data["notes"],
          imported: true
        }
        |> then(
          &Ash.Changeset.for_create(ApiDefinitionRelease, :create, &1,
            actor: actor || SystemActor.new()
          )
        )
        |> Ash.create(tenant: tenant_id)
        |> case do
          {:ok, _release} ->
            results

          {:error, error} ->
            Logger.warning(
              "Failed to import release #{data["version"]} of API definition " <>
                "#{definition.name}: #{inspect(error)}"
            )

            failure(results, definition.name, "release #{data["version"]}: #{error_line(error)}")
        end

      release_id ->
        if same_as_here?(tenant_id, release_id, data) do
          results
        else
          Logger.warning(
            "Import: release #{data["version"]} of API definition #{definition.name} " <>
              "differs from the one here; not imported"
          )

          failure(
            results,
            definition.name,
            "release #{data["version"]} differs from the one here, which is kept"
          )
        end
    end
  end

  defp same_release?(release, data),
    do:
      release.document == data["document"] and
        bodies(release.schemas) == bodies(data["schemas"])

  defp bodies(schemas) when is_map(schemas),
    do: Map.new(schemas, fn {name, entry} -> {name, entry["body"]} end)

  defp bodies(_schemas), do: %{}

  # The file's releases that read: a version, a document and its schemas.
  defp file_releases(%{"releases" => releases}) when is_list(releases) do
    Enum.filter(releases, fn release ->
      is_map(release) and Semver.valid?(release["version"]) and is_map(release["document"]) and
        is_map(release["schemas"]) and is_integer(release["revision"])
    end)
  end

  defp file_releases(_data), do: []

  defp release_warnings(definitions, by_name, refused, mode, tenant_id) do
    existing =
      case stored_versions(tenant_id) do
        {:ok, existing} -> existing
        :error -> %{}
      end

    for data <- Enum.uniq_by(definitions, & &1["name"]),
        data["name"] not in refused,
        releases = file_releases(data),
        releases != [],
        stored = Map.get(by_name, data["name"]),
        not (stored != nil and mode == :create_only),
        line <- release_lines(data, releases, stored, existing, tenant_id),
        do: line
  end

  defp release_lines(data, releases, stored, existing, tenant_id) do
    here = if stored, do: Map.get(existing, stored.id, %{}), else: %{}

    {new, kept} = Enum.split_with(releases, &(not Map.has_key?(here, &1["version"])))

    differing =
      for release <- kept,
          not same_as_here?(tenant_id, Map.fetch!(here, release["version"]), release),
          do: release["version"]

    versions = releases |> Enum.map(& &1["version"]) |> Semver.sort_desc() |> Enum.join(", ")

    [
      "API definition #{data["name"]}: the file holds releases #{versions}; " <>
        "#{length(new)} new here"
    ] ++
      for version <- differing,
          do:
            "API definition #{data["name"]}: release #{version} differs from the one here, " <>
              "which is kept"
  end

  defp write({data, attrs, nil}, tenant_id, opts, results) do
    attrs
    |> Map.put(:tenant_id, tenant_id)
    |> ApiDefinition.create(opts)
    |> count(:created, data, results)
  end

  defp write({data, attrs, existing}, _tenant_id, opts, results) do
    existing
    |> ApiDefinition.update(Map.delete(attrs, :name), opts)
    |> count(:updated, data, results)
  end

  defp count({:ok, _definition}, key, _data, results),
    do: {:ok, update_in(results, [:api_definitions, key], &(&1 + 1))}

  defp count({:error, error}, _key, data, results) do
    Logger.warning("Failed to import API definition #{inspect(data["name"])}: #{inspect(error)}")
    {:error, failure(results, data["name"], error_line(error))}
  end

  defp failure(results, name, message) do
    results
    |> update_in([:api_definitions, :failed], &(&1 + 1))
    |> update_in([:api_definitions, :errors], &(&1 ++ ["#{name || "(unnamed)"}: #{message}"]))
  end

  # A refusal, `{name, reason}`, as the preview and the results write it.
  defp refusal_line({name, reason}) when is_binary(name) and name != "",
    do: "API definition #{name}: #{reason}"

  defp refusal_line({_no_name, _reason}), do: "An API definition in the file has no name"

  defp error_line(%{errors: [_ | _] = errors}),
    do: Enum.map_join(errors, "; ", &error_line/1)

  defp error_line(error) when is_exception(error),
    do: error |> Exception.message() |> String.replace(~r/\s+/, " ")

  defp error_line(error), do: inspect(error)

  # `{written, unchanged, skipped, errors}`; written as `{data, attrs,
  # existing | nil}`, one per name (the file's first), and errors as
  # `{name, reason}` (`refusal_line/1`).
  defp plan(definitions, by_name, sites, mode) do
    definitions
    |> Enum.uniq_by(& &1["name"])
    |> Enum.reduce({[], [], [], []}, fn data, {written, unchanged, skipped, errors} ->
      case attrs(data, sites) do
        {:error, reason} ->
          {written, unchanged, skipped, [{data["name"], reason} | errors]}

        {:ok, attrs} ->
          case Map.get(by_name, data["name"]) do
            nil ->
              {[{data, attrs, nil} | written], unchanged, skipped, errors}

            _existing when mode == :create_only ->
              {written, unchanged, [data | skipped], errors}

            existing ->
              if diff(attrs, existing) == %{},
                do: {written, [data | unchanged], skipped, errors},
                else: {[{data, attrs, existing} | written], unchanged, skipped, errors}
          end
      end
    end)
    |> then(fn {w, u, s, e} ->
      {Enum.reverse(w), Enum.reverse(u), Enum.reverse(s), Enum.reverse(e)}
    end)
  end

  defp attrs(data, sites) do
    name = data["name"]

    case invalid(data, name) do
      nil -> valid_attrs(data, name, sites)
      message -> {:error, message}
    end
  end

  # What is wrong with an archived definition, or nil: the first check
  # that fails.
  defp invalid(data, name) do
    if not is_binary(name) or name == "" do
      "no name"
    else
      Enum.find_value(
        [
          {is_binary(data["source_error"]), "the source #{data["source_error"]}"},
          {not is_map(data["document"]), "the source must be an OpenAPI document as YAML"},
          {not is_binary(data["namespace"]), "it has no namespace"},
          {data["labels"] != nil and not is_map(data["labels"]),
           "the labels must be an object of key to value"},
          {data["base_path"] != nil and not is_binary(data["base_path"]),
           "the base path must be text"}
        ],
        fn {failed?, message} -> if failed?, do: message end
      )
    end
  end

  defp valid_attrs(data, name, sites) do
    with {:ok, place} <- place(data, sites) do
      attrs =
        %{
          name: name,
          description: data["description"],
          namespace: data["namespace"],
          document: data["document"],
          # A file without one stands for a definition without one.
          base_path: BasePath.normalize(data["base_path"])
        }
        |> Map.merge(place)
        |> then(
          &if(is_binary(data["source"]), do: Map.put(&1, :source, data["source"]), else: &1)
        )

      {:ok, if(is_map(data["labels"]), do: Map.put(attrs, :labels, data["labels"]), else: attrs)}
    end
  end

  defp place(%{"reverse_site" => site}, sites) when is_binary(site) do
    case Map.get(sites, site, []) do
      [id] ->
        {:ok, %{reverse_site_id: id, hosts: []}}

      [] ->
        {:error,
         "this tenant has no reverse site named #{site}; create it first, then import again"}

      _several ->
        {:error, "this tenant has more than one reverse site named #{site}"}
    end
  end

  defp place(%{"hosts" => hosts}, _sites) when is_list(hosts),
    do: {:ok, %{hosts: hosts, reverse_site_id: nil}}

  defp place(_data, _sites),
    do: {:error, "it names neither hosts nor a reverse site"}

  # What an update changes, field by field (`%{from:, to:}`).
  defp diff(attrs, existing) do
    [:description, :namespace, :source, :document, :hosts, :reverse_site_id, :base_path, :labels]
    |> Enum.filter(&Map.has_key?(attrs, &1))
    |> Enum.reduce(%{}, fn key, acc ->
      from = Map.get(existing, key)
      to = Map.get(attrs, key)

      if same?(key, from, to),
        do: acc,
        else: Map.put(acc, to_string(key), %{from: from, to: to})
    end)
  end

  defp same?(:labels, from, to), do: (from || %{}) == (to || %{})
  defp same?(:hosts, from, to), do: (from || []) == (to || [])
  defp same?(_key, from, to), do: from == to

  defp duplicate_warnings(definitions) do
    definitions
    |> Enum.frequencies_by(& &1["name"])
    |> Enum.filter(fn {_name, count} -> count > 1 end)
    |> Enum.map(fn {name, count} ->
      "The file holds #{count} API definitions named #{name}: the first is imported, the others are not"
    end)
  end

  defp stored(tenant_id) do
    case ApiDefinition.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok, Map.new(rows, &{&1.name, &1})}

      {:error, error} ->
        Logger.error(
          "Failed to read the API definitions of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "The API definitions here could not be read."}
    end
  end

  defp sites_by_name(tenant_id) do
    case sites(tenant_id) do
      {:ok, rows} ->
        {:ok, Enum.group_by(rows, &elem(&1, 1), &elem(&1, 0))}

      :error ->
        {:error, "The reverse sites here could not be read."}
    end
  end

  defp stored_schema_names(tenant_id) do
    case Schema.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok, MapSet.new(rows, & &1.name)}

      {:error, error} ->
        Logger.error("Failed to read the schemas of tenant #{tenant_id}: #{inspect(error)}")
        {:error, "The schemas here could not be read."}
    end
  end
end
