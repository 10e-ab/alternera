defmodule Alternera.ExportImport.ApiDefinitionImport do
  @moduledoc """
  API definitions (`Pipelines.ApiDefinition`, format version 14) in an
  export: the document written for one (`document/2`) and what an import
  does with the file's (`preview/4`, `apply/5`), for `ExportImport.Importer`.

  A definition's document holds its name, description, labels, namespace,
  OpenAPI document (its schemas as `registry:` references, so the
  archive's `schemas/` carries them) and either its hosts or its reverse
  site, by the site's name: a site's id means nothing in another tenant.
  Not its revision, nor the schema revisions it recorded, which are the
  source tenant's. Its examples (`Pipelines.ApiExample`) go with it under
  `examples`: each one's operation, key, labels and source; an import
  creates each, updates one whose source or labels differ, and keeps one
  the tenant has that the file does not (as a re-import does), in one
  transaction with the definition, and keeps an example detached where it
  came from as it is. An older
  file's document that still holds named examples has them taken out
  (`ApiDefinitions.Examples.extract/1`) and imported as examples. Its releases (`Pipelines.ApiDefinitionRelease`) go
  with it under `releases`, each whole: document, schemas with their
  bodies, the dependencies it took. Its Active version
  (`ApiDefinition.active_version`) goes with it as `active_version`; an
  import makes that release active here once the file's releases are
  written (`make_active`), and leaves the Active version as it is, with a
  warning, when this tenant's definition has no release of it.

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

  Who may call what travels too: `access_check`, and `scope_holders` with
  the display names of the clients it names beside their ids
  (`scope_holder_client_names`). An import keeps a client id this tenant
  has, re-points one it has not at the one client here of that name, and
  leaves out one neither finds, with a warning in the preview; groups
  travel as their names.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.ExportImport.Format
  alias Alternera.ExportImport.Refusals
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitionRelease
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.BasePath
  alias Alternera.Pipelines.ApiDefinitions.Examples
  alias Alternera.Pipelines.ApiDefinitions.SourceText
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.ApiExample
  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.Semver
  alias Alternera.Pipelines.YamlSource
  alias Alternera.Repo
  alias Alternera.SystemActor

  @empty_results %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}

  @doc "The results group an apply starts from."
  @spec empty_results() :: map()
  def empty_results, do: @empty_results

  # Who may call what (`ApiDefinitions.Access`): written only when set. A
  # client is named by its id, which another tenant does not have, so the
  # display names of the clients the scopes name go beside them
  # (`scope_holder_client_names`, id to name, as a pipeline's
  # `access_client_names`): an import finds the client of that name
  # (`local_clients/3`). The names are those of the definition's own
  # tenant's clients (`Client` is not a tenant's resource, so the read
  # says which tenant), and are left out with `clients: false`, for an
  # actor who may not read clients: the ids alone say nothing of who.
  defp put_access(base, definition, names?) do
    base =
      if Map.get(definition, :access_check) == true,
        do: Map.put(base, "access_check", true),
        else: base

    case Map.get(definition, :scope_holders) do
      holders when is_map(holders) and map_size(holders) > 0 ->
        base = Map.put(base, "scope_holders", holders)
        if names?, do: put_client_names(base, holders, definition.tenant_id), else: base

      _none ->
        base
    end
  end

  # Only the names found: a client deleted since keeps just its id.
  defp put_client_names(base, holders, tenant_id) do
    ids =
      for {_scope, %{"clients" => clients}} <- holders,
          is_list(clients),
          id <- clients,
          match?({:ok, _uuid}, Ecto.UUID.cast(id)),
          uniq: true,
          do: id

    case client_names(ids, tenant_id) do
      names when map_size(names) == 0 -> base
      names -> Map.put(base, "scope_holder_client_names", names)
    end
  end

  defp client_names([], _tenant_id), do: %{}

  defp client_names(ids, tenant_id) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant_id and id in ^ids)
    |> Ash.Query.select([:id, :display_name])
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, clients} ->
        Map.new(clients, &{to_string(&1.id), &1.display_name})

      {:error, error} ->
        Logger.error(
          "Export: could not read the names of the clients an API definition's scopes " <>
            "name (#{inspect(ids)}): #{inspect(error)}"
        )

        %{}
    end
  end

  @doc """
  The export document of `definition`; `site_names` is `%{site id =>
  name}` of its tenant (`site_names/1`). `clients: false` (in `opts`)
  leaves out the names of the clients its scopes name, for an actor who
  may not read clients.
  """
  @spec document(map(), %{String.t() => String.t()}, [map()], [map()], keyword()) :: map()
  def document(definition, site_names, releases \\ [], examples \\ [], opts \\ []) do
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

    base = put_access(base, definition, Keyword.get(opts, :clients, true))

    base = if examples == [], do: base, else: Map.put(base, "examples", examples)

    base =
      case Map.get(definition, :active_version) do
        version when is_binary(version) -> Map.put(base, "active_version", version)
        _none -> base
      end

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
      "examples" => release.examples || [],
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
  import writes first. `opts`: `file_clients`, the display names of the
  clients the same import writes before the definitions (a scope holder
  of that name is kept, as apply keeps it once the client is here), and
  `reads_clients: false` for an actor who may not read clients, who is
  told how the holders are matched and not which of them are found.
  """
  @spec preview([map()], [String.t()], String.t(), atom(), keyword()) ::
          {map(), [map()], [String.t()], [String.t()]}
  def preview(definitions, file_schemas, tenant_id, mode, opts \\ [])

  def preview([], _file_schemas, _tenant_id, _mode, _opts),
    do: {%{create: 0, update: 0, skip: 0}, [], [], []}

  def preview(definitions, file_schemas, tenant_id, mode, opts) do
    in_file = MapSet.new(Keyword.get(opts, :file_clients, []))
    reads_clients? = Keyword.get(opts, :reads_clients, true)
    as_written = definitions
    {definitions, client_lines} = local_clients(definitions, tenant_id, in_file)
    client_lines = if reads_clients?, do: client_lines, else: unconfirmed_lines(as_written)

    with {:ok, by_name} <- stored(tenant_id),
         {:ok, sites} <- sites_by_name(tenant_id),
         {:ok, here} <- stored_examples(tenant_id),
         {:ok, schema_names} <- stored_schema_names(tenant_id) do
      known = MapSet.union(schema_names, MapSet.new(file_schemas))
      {written, unchanged, skipped, errors} = plan(definitions, by_name, sites, here, mode)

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
              diff: diff(attrs, existing, Map.get(here, existing.id, %{}))
            }
        end)
        |> Refusals.attach(errors, "api_definition")
        |> then(&if(reads_clients?, do: &1, else: holders_as_written(&1, as_written)))

      summary = %{
        create: Enum.count(written, &match?({_, _, nil}, &1)),
        update: Enum.count(written, &match?({_, _, %{}}, &1)),
        skip: length(unchanged) + length(skipped)
      }

      refused = Enum.map(errors, &elem(&1, 0))
      release_lines = release_warnings(definitions, by_name, refused, mode, tenant_id)
      active_lines = active_warnings(definitions, by_name, refused, mode, tenant_id)

      {summary, changes, Enum.map(errors, &refusal_line/1),
       duplicate_warnings(definitions) ++ client_lines ++ release_lines ++ active_lines}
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
    {definitions, client_lines} = local_clients(definitions, tenant_id, MapSet.new())

    if client_lines != [],
      do: Logger.warning("Import: API definitions: #{Enum.join(client_lines, "; ")}")

    with {:ok, by_name} <- stored(tenant_id),
         {:ok, sites} <- sites_by_name(tenant_id),
         {:ok, here} <- stored_examples(tenant_id) do
      {written, unchanged, skipped, refusals} = plan(definitions, by_name, sites, here, mode)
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
          case write(entry, tenant_id, opts, here, acc) do
            {:ok, acc} -> {acc, failed}
            {:error, acc} -> {acc, [data["name"] | failed]}
          end
        end)

      # A definition skipped, refused or not written brings no releases.
      blocked =
        MapSet.new(Enum.map(skipped, & &1["name"]) ++ Enum.map(refusals, &elem(&1, 0)) ++ failed)

      results
      |> write_releases(definitions, blocked, tenant_id, actor)
      |> make_active(definitions, blocked, tenant_id, opts)
    else
      {:error, message} ->
        Enum.reduce(definitions, results, &failure(&2, &1["name"], message))
    end
  end

  # ---- Who holds a scope --------------------------------------------------------

  # Each definition with the clients its scopes name (`scope_holders`) as
  # this tenant's: an id the tenant has is kept; one it has not is the one
  # client here with the name the export gave it
  # (`scope_holder_client_names`); one neither finds is dropped, with a
  # line for the preview's warnings, since here it would name nobody.
  # `{definitions, lines}`. The clients are read only when a definition
  # names one. `in_file` (a preview's) are the names of the clients the
  # import writes first: a holder of such a name that is not here yet
  # keeps the file's id, with no line, since apply finds it.
  defp local_clients(definitions, tenant_id, in_file) do
    with true <- Enum.any?(definitions, &(holder_clients(&1) != [])),
         # Unread (logged): the definitions keep the clients the file names.
         {:ok, clients} <- tenant_clients(tenant_id) do
      known = MapSet.new(clients, &to_string(&1.id))
      named = Enum.group_by(clients, & &1.display_name, &to_string(&1.id))

      {definitions, lines} =
        Enum.map_reduce(definitions, [], fn data, lines ->
          {data, dropped} = local_holders(data, known, named, in_file)
          {data, lines ++ Enum.map(dropped, &dropped_line(data, &1))}
        end)

      {definitions, Enum.uniq(lines)}
    else
      _none_or_unread -> {definitions, []}
    end
  end

  defp holder_clients(%{"scope_holders" => %{} = holders}) do
    for {_scope, %{"clients" => clients}} <- holders, is_list(clients), id <- clients, do: id
  end

  defp holder_clients(_data), do: []

  # `{data, [{scope, id, name | nil}]}`, the second the clients dropped.
  defp local_holders(%{"scope_holders" => %{} = holders} = data, known, named, in_file) do
    names =
      case data["scope_holder_client_names"] do
        %{} = names -> names
        _none -> %{}
      end

    {holders, dropped} =
      Enum.reduce(holders, {%{}, []}, fn
        {scope, %{"clients" => clients} = entry}, {acc, dropped} when is_list(clients) ->
          {kept, gone} =
            Enum.reduce(clients, {[], []}, fn id, {kept, gone} ->
              case local_client(id, Map.get(names, id), {known, named, in_file}) do
                nil -> {kept, [{scope, id, Map.get(names, id)} | gone]}
                here -> {[here | kept], gone}
              end
            end)

          entry = Map.put(entry, "clients", kept |> Enum.reverse() |> Enum.uniq())
          {Map.put(acc, scope, entry), dropped ++ Enum.reverse(gone)}

        {scope, entry}, {acc, dropped} ->
          {Map.put(acc, scope, entry), dropped}
      end)

    {data |> Map.put("scope_holders", holders) |> Map.delete("scope_holder_client_names"),
     dropped}
  end

  defp local_holders(data, _known, _named, _in_file), do: {data, []}

  defp local_client(id, name, {known, named, in_file}) do
    cond do
      MapSet.member?(known, id) -> id
      match?([_one], Map.get(named, name)) -> hd(Map.fetch!(named, name))
      not is_map_key(named, name) and MapSet.member?(in_file, name) -> id
      true -> nil
    end
  end

  # For an actor who may not read clients: one line for each definition
  # whose scopes name a client, whichever of them are found, so that
  # neither a line nor its absence says which clients the tenant has.
  # And each change's `scope_holders` as the file states them, not as
  # they were found here.
  defp holders_as_written(changes, definitions) do
    written = Map.new(definitions, &{&1["name"], &1["scope_holders"]})

    Enum.map(changes, fn
      %{diff: %{"scope_holders" => %{} = holders} = diff, name: name} = change ->
        holders = %{holders | to: Map.get(written, name)}
        %{change | diff: Map.put(diff, "scope_holders", holders)}

      change ->
        change
    end)
  end

  defp unconfirmed_lines(definitions) do
    for %{"scope_holders" => %{}} = data <- definitions,
        holder_clients(data) != [],
        uniq: true do
      "API definition #{data["name"]}: the clients that hold its scopes are matched by id " <>
        "and name here, and one that is not found is left out"
    end
  end

  defp dropped_line(data, {scope, id, name}) do
    "API definition #{data["name"]}: the client #{inspect(name || id)} that holds the scope " <>
      "#{scope} is not found here and is left out"
  end

  defp tenant_clients(tenant_id) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :display_name])
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, clients} ->
        {:ok, clients}

      {:error, error} ->
        Logger.error(
          "Import: could not read the clients of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # ---- Active versions ---------------------------------------------------------

  # The file's Active version of each definition written or unchanged, made
  # active here once its releases are written; one this tenant's
  # definition has no release of is left as it is, with a warning.
  defp make_active(results, definitions, blocked, tenant_id, opts) do
    with {:ok, by_name} <- stored(tenant_id),
         {:ok, existing} <- stored_versions(tenant_id) do
      definitions
      |> Enum.uniq_by(& &1["name"])
      |> Enum.reject(&MapSet.member?(blocked, &1["name"]))
      |> Enum.reduce(results, fn data, acc ->
        with version when is_binary(version) <- data["active_version"],
             %ApiDefinition{} = definition <- Map.get(by_name, data["name"]),
             false <- definition.active_version == version do
          make_one_active(acc, definition, version, Map.get(existing, definition.id, %{}), opts)
        else
          _nothing_to_do -> acc
        end
      end)
    else
      _failed ->
        failure(results, "(Active versions)", "the stored definitions could not be read")
    end
  end

  defp make_one_active(results, definition, version, here, opts) do
    if Map.has_key?(here, version) do
      case ApiDefinition.make_active(definition, version, opts) do
        {:ok, _definition} ->
          results

        {:error, error} ->
          Logger.warning(
            "Failed to make release #{version} of API definition #{definition.name} " <>
              "active on import: #{inspect(error)}"
          )

          failure(results, definition.name, "Active version #{version}: #{error_line(error)}")
      end
    else
      Logger.warning(
        "Import: API definition #{definition.name} has no release #{version} here; its " <>
          "Active version is left as it is"
      )

      results
    end
  end

  # What the preview says of the file's Active versions: one that changes
  # here, and one this tenant's definition would have no release of.
  defp active_warnings(definitions, by_name, refused, mode, tenant_id) do
    existing =
      case stored_versions(tenant_id) do
        {:ok, existing} -> existing
        :error -> %{}
      end

    # A binding in a comprehension's filters is a filter too, and a new
    # definition's stored nil would drop it: `stored` is read in the body.
    for data <- Enum.uniq_by(definitions, & &1["name"]),
        data["name"] not in refused,
        version = data["active_version"],
        is_binary(version),
        line = active_line(data, version, Map.get(by_name, data["name"]), existing, mode),
        do: line
  end

  defp active_line(_data, _version, %{} = _stored, _existing, :create_only), do: nil
  defp active_line(_data, version, %{active_version: version}, _existing, _mode), do: nil

  defp active_line(data, version, stored, existing, _mode) do
    here = if stored, do: Map.get(existing, stored.id, %{}), else: %{}
    in_file? = Enum.any?(file_releases(data), &(&1["version"] == version))

    if in_file? or Map.has_key?(here, version),
      do: "API definition #{data["name"]}: release #{version} becomes its Active version",
      else:
        "API definition #{data["name"]}: the file makes release #{version} active, which " <>
          "neither the file nor this tenant has; its Active version is left as it is"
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
          examples: release_examples(data),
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
        bodies(release.schemas) == bodies(data["schemas"]) and
        example_bodies(release.examples) == example_bodies(release_examples(data))

  # A release's examples as the file holds them; one a step could not
  # write (no operation, key or valid body) is left out, and logged.
  defp release_examples(%{"examples" => examples} = data) when is_list(examples) do
    kept = Enum.filter(examples, &(ApiExamples.from_release([&1]) != []))

    if length(kept) != length(examples),
      do:
        Logger.warning(
          "Import: release #{inspect(data["version"])} of an API definition holds " <>
            "#{length(examples) - length(kept)} example(s) without an operation, a key or " <>
            "a valid body; left out"
        )

    kept
  end

  defp release_examples(_data), do: []

  defp example_bodies(examples),
    do: Map.new(examples || [], &{{&1["operation"], &1["key"]}, &1["body"]})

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

    # A binding among a comprehension's filters filters too: a new
    # definition's stored nil would drop it, so `stored` is read in a
    # generator of one.
    for data <- Enum.uniq_by(definitions, & &1["name"]),
        data["name"] not in refused,
        releases = file_releases(data),
        releases != [],
        stored <- [Map.get(by_name, data["name"])],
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

  defp write({data, attrs, nil}, tenant_id, opts, _here, results) do
    {examples, attrs} = Map.pop(attrs, :examples, [])

    fn ->
      attrs
      |> Map.put(:tenant_id, tenant_id)
      |> ApiDefinition.create(opts)
      |> with_examples(examples, %{}, tenant_id, opts)
    end
    |> atomically()
    |> count(:created, data, results)
  end

  defp write({data, attrs, existing}, tenant_id, opts, here, results) do
    {examples, attrs} = Map.pop(attrs, :examples, [])

    fn ->
      existing
      |> ApiDefinition.update(Map.delete(attrs, :name), opts)
      |> with_examples(examples, Map.get(here, existing.id, %{}), tenant_id, opts)
    end
    |> atomically()
    |> count(:updated, data, results)
  end

  # The definition and its examples in one transaction: an example refused
  # leaves the definition as it was.
  defp atomically(write) do
    Repo.transaction(fn ->
      case write.() do
        {:ok, definition} -> definition
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  # The file's examples of a definition written: each created, or updated
  # when its source or labels differ. One the definition has that the file
  # does not is kept: an import never deletes, as `ApiDefinitions.Import`.
  defp with_examples({:ok, definition}, examples, here, tenant_id, opts) do
    # An example comes as the other tenant had it, detached or not.
    context = %{keep_detached: true}
    # A new example is placed here, after the operation's stored ones in
    # the file's order: `ApiExamples.LandLast` then reads nothing.
    next = ApiExamples.next_positions(Map.values(here))

    examples
    |> Enum.reduce_while({:ok, next}, fn example, {:ok, next} ->
      row = Map.get(here, {example.operation, example.key})

      {context, next} =
        if row do
          {context, next}
        else
          {position, next} = ApiExamples.place(next, example.operation)
          {Map.put(context, :example_position, position), next}
        end

      opts = Keyword.put(opts, :context, context)

      case write_example(definition, example, row, tenant_id, opts) do
        :ok -> {:cont, {:ok, next}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, _next} -> {:ok, definition}
      error -> error
    end
  end

  defp with_examples(error, _examples, _here, _tenant_id, _opts), do: error

  defp write_example(definition, example, nil, tenant_id, opts) do
    %{
      tenant_id: tenant_id,
      api_definition_id: definition.id,
      operation: example.operation,
      key: example.key,
      labels: example.labels,
      source: example.source
    }
    |> ApiExample.create(opts)
    |> example_written(example)
  end

  defp write_example(_definition, example, row, _tenant_id, opts) do
    if same_example?(row, example),
      do: :ok,
      else:
        row
        |> ApiExample.update(%{source: example.source, labels: example.labels}, opts)
        |> example_written(example)
  end

  defp example_written({:ok, _row}, _example), do: :ok

  defp example_written({:error, error}, example) do
    Logger.warning(
      "Failed to import example #{example.operation} #{example.key}: #{inspect(error)}"
    )

    {:error, error}
  end

  defp same_example?(row, example),
    do: row.source == example.source and (row.labels || %{}) == example.labels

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
  defp plan(definitions, by_name, sites, here, mode) do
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
              if diff(attrs, existing, Map.get(here, existing.id, %{})) == %{},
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
           "the base path must be text"},
          {data["access_check"] != nil and not is_boolean(data["access_check"]),
           "access_check must be true or false"},
          {data["scope_holders"] != nil and not is_map(data["scope_holders"]),
           "scope_holders must be an object of scope to its groups and clients"}
        ],
        fn {failed?, message} -> if failed?, do: message end
      )
    end
  end

  defp valid_attrs(data, name, sites) do
    with {:ok, place} <- place(data, sites),
         {:ok, data, examples} <- examples(data) do
      attrs =
        %{
          name: name,
          description: data["description"],
          namespace: data["namespace"],
          examples: examples,
          document: data["document"],
          # A file without one stands for a definition without one.
          base_path: BasePath.normalize(data["base_path"]),
          # Likewise: no check, nobody holding a scope.
          access_check: data["access_check"] == true,
          scope_holders: data["scope_holders"] || %{}
        }
        |> Map.merge(place)
        |> then(
          &if(is_binary(data["source"]), do: Map.put(&1, :source, data["source"]), else: &1)
        )

      {:ok, if(is_map(data["labels"]), do: Map.put(attrs, :labels, data["labels"]), else: attrs)}
    end
  end

  # The file's examples, each read from its source, and those an older
  # file's document still holds as named examples, taken out of it as
  # `ApiDefinitions.Import` takes them (the document and its source
  # without them); an example the file lists wins over one of the same
  # operation and key from the document.
  defp examples(data) do
    {data, from_document} = document_examples(data)

    data
    |> Map.get("examples", [])
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case file_example(entry) do
        {:ok, example} -> {:cont, {:ok, acc ++ [example]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, listed} ->
        listed_keys = MapSet.new(listed, &{&1.operation, &1.key})
        extra = Enum.reject(from_document, &MapSet.member?(listed_keys, {&1.operation, &1.key}))
        {:ok, data, listed ++ extra}

      error ->
        error
    end
  end

  defp document_examples(%{"document" => %{} = document} = data) do
    if Examples.named_examples?(document) do
      {stripped, examples, _notes} = Examples.extract(document)

      source =
        case data["source"] do
          text when is_binary(text) -> text |> SourceText.drop_examples(stripped) |> elem(0)
          other -> other
        end

      examples =
        for example <- examples,
            do: %{
              operation: example.operation,
              key: example.key,
              labels: %{},
              source: YamlSource.write(example.body)
            }

      {data |> Map.put("document", stripped) |> Map.put("source", source), examples}
    else
      {data, []}
    end
  end

  defp document_examples(data), do: {data, []}

  defp file_example(%{"operation" => operation, "key" => key, "source" => source} = entry)
       when is_binary(operation) and is_binary(key) and is_binary(source) do
    case entry["labels"] do
      labels when is_map(labels) or is_nil(labels) ->
        {:ok, %{operation: operation, key: key, labels: labels || %{}, source: source}}

      _other ->
        {:error, "example #{operation} #{key}: the labels must be an object of key to value"}
    end
  end

  defp file_example(_entry),
    do: {:error, "an example in the file needs an operation, a key and a source"}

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

  # What an update changes, field by field (`%{from:, to:}`); `examples`
  # names the file's examples that are new here or differ.
  defp diff(attrs, existing, here) do
    changed =
      for example <- Map.get(attrs, :examples, []),
          row = Map.get(here, {example.operation, example.key}),
          row == nil or not same_example?(row, example),
          do: "#{example.operation} #{example.key}"

    attrs
    |> Map.delete(:examples)
    |> field_diff(existing)
    |> then(&if(changed == [], do: &1, else: Map.put(&1, "examples", %{from: nil, to: changed})))
  end

  defp field_diff(attrs, existing) do
    [
      :description,
      :namespace,
      :source,
      :document,
      :hosts,
      :reverse_site_id,
      :base_path,
      :labels,
      :access_check,
      :scope_holders
    ]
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

  # `{:ok, %{definition id => %{{operation, key} => example}}}`.
  defp stored_examples(tenant_id) do
    case Ash.read(ApiExample, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok,
         rows
         |> Enum.group_by(& &1.api_definition_id)
         |> Map.new(fn {id, rows} -> {id, Map.new(rows, &{{&1.operation, &1.key}, &1})} end)}

      {:error, error} ->
        Logger.error("Failed to read the API examples of tenant #{tenant_id}: #{inspect(error)}")
        {:error, "The API examples here could not be read."}
    end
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
