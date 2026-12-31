defmodule Alternera.ExportImport.Importer do
  @moduledoc """
  Validates and applies imports of Tests, Pipelines, and Tenant Settings from YAML/ZIP.

  A `pipeline_release` file (`Exporter.export_release/2`) writes its pipelines
  and lands them as one ready release (`Pipelines.Releases`): nothing goes
  live until someone activates it. The release records the API versions
  the file recorded (`api_versions`, by definition name), each one this
  tenant has a release of once the file's definitions are written; a file
  without them records the Active versions here.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Accounts.Tenant
  alias Alternera.ErrorMessage
  alias Alternera.ExportImport.ApiDefinitionImport
  alias Alternera.ExportImport.{Archive, Exporter, Format, Hooks, Refusals, StepFiles}

  alias Alternera.ExportImport.{
    AlertRecords,
    ConversationRecords,
    IntakeRecords,
    ReleaseDirectory,
    ResourceRecords,
    SpecRecords,
    TenantResources,
    WorkRecords
  }

  alias Alternera.HostPattern.Upgrade
  alias Alternera.MaskingAccess
  alias Alternera.Partition.Period
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.StepSettings
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.ChangeRevert
  alias Alternera.Pipelines.Changes.ValidateSections
  alias Alternera.Pipelines.ContextDeclarations
  alias Alternera.Pipelines.ContextRefs
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.RecipeIndex
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Pipelines.SchemaRegistry.Validate
  alias Alternera.Pipelines.Semver
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Pipelines.VariableManifest
  alias Alternera.Pipelines.YamlSource
  alias Alternera.Settings.Defaults
  alias Alternera.SettingsCache
  alias Alternera.Testing.AssertionSchemas
  alias Alternera.Testing.ManifestVariables
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.Test, as: TestResource
  alias Alternera.Testing.TestMasking
  alias Alternera.Testing.Validations.StatusCode
  alias Alternera.YamlValues

  @type import_mode :: :create_only | :update_existing | :overwrite_all

  # Kept on a document pipeline while what of a file to import is chosen,
  # never written: the fields a picked change puts back to nil
  # (`revert_pick/8`), which `pipeline_changeset/5` writes as nil rather
  # than as unstated; and an entry's place in the file (`pick_pipelines/5`).
  @kept_nil_key "__kept_nil"
  @place_key "__place"
  @unplaced_key "__unplaced"

  # Kept on a document pipeline while the preview and the pick check run,
  # never written: the file's schemas an import would write, by name, so
  # that the save check of a pipeline referring to one of them reads the
  # file's body rather than refusing a name the tenant does not have yet
  # (`ValidateSections.import_schemas_key/0`). Taken off before anything
  # is written (`return_schemas/1`): the schemas are stored by then, and one
  # that failed to import must fail the pipelines that refer to it.
  @file_schemas_key "__file_schemas"

  # The same for the files the file carries (`StepFiles`), in the preview
  # only: `{plugin_id, digest}` of each one its plugin's checks pass, lent
  # to the save check (`ValidateSections.import_files_key/0`) so a step
  # pinning one is not refused as unstored. Apply lends nothing: it
  # stores each file just before the pipeline that pins it.
  @file_digests_key "__file_digests"

  # Largest YAML file that is parsed. The YAML parser holds some forty times a
  # document's size in memory, and a single-file export inlines bodies of any
  # size; a larger one has to travel as an archive, whose bodies are files of
  # their own.
  @max_yaml_bytes 10 * 1024 * 1024

  @release_needs_control "This file is a release. Turn on release control on the Releases tab " <>
                           "of Pipelines first: without it these pipelines would go live at once."
  @routing_rules_refusal "Routing rules were replaced by pipelines; this export predates that change and cannot be imported."

  @modes %{
    "create_only" => :create_only,
    "update_existing" => :update_existing,
    "overwrite_all" => :overwrite_all
  }

  # Each has an `include_<group>` option of `validate/3` and
  # `apply_import/4`, which leaves it out when false.
  @groups ~w(tests pipelines settings recipes schemas api_definitions environments variables
             usage_plans trusted_issuers reverse_sites clients systems dismissed_hosts people
             request_types work alerts alert_rules specs resources)a

  @doc """
  The groups an import can leave out, each with an option named
  `include_<group>`: the one list the API's parameters, the MCP tools'
  `leave_out_groups` and the CLI's `--only` and `--skip` are made of.
  """
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc """
  The import mode a wire name stands for, `:error` for anything else.

  The API and the import page both receive the mode as a string from the
  client. Neither may turn it into an atom any other way: an unknown name
  either raised or became an atom no import clause handles.
  """
  @spec mode_from_string(term()) :: {:ok, import_mode()} | :error
  def mode_from_string(name), do: Map.fetch(@modes, name)

  @doc """
  Validates an import file (YAML string or ZIP binary) and returns a preview.

  Returns `{:ok, preview}` or `{:error, errors}` where preview contains:
  - `:format_version` - the format version of the import
  - `:valid` - boolean
  - `:errors` - list of validation errors
  - `:warnings` - list of warnings
  - `:mode` - the mode the preview was computed for
  - `:summary` - counts of creates/updates/skips per resource type
  - `:changes` - list of change details with diffs for updates

  Pass `:mode` (an `t:import_mode/0`, default `:create_only`) — the preview
  answers for THAT mode. A preview computed for one mode does not describe
  another: `:create_only` skips every record the tenant already has, and
  `:overwrite_all` resets what the document leaves unstated, so the same file
  produces three different sets of changes.

  Pass `:actor`. The diff of a test shows the values the tenant has stored,
  and they are masked under the actor's scope (`MaskingAccess.scope/2`)
  first, like any other read of a test: a caller who may not see the
  tenant's data unmasked gets the mask token where a stored value is
  masked. No actor reads masked.
  """
  def validate(data, tenant_id, opts \\ []) do
    with {:ok, parsed} <- parse_input(data),
         {:ok, version} <- validate_format_version(parsed),
         {:ok, parsed} <- migrate_format(parsed, version) do
      parsed = parsed |> to_flow(tenant_id) |> require_release_control(tenant_id)
      mode = release_mode(parsed, Keyword.get(opts, :mode, :create_only))
      opts = Keyword.put(opts, :mode, mode)
      {parsed, left_out} = leave_out_named(parsed, opts)

      parsed =
        parsed
        |> drop_groups_left_out(opts)
        |> refuse_missing_definitions(left_out, tenant_id, opts)
        |> Map.put(:left_out, left_out)
        |> lend_schemas_previewed(left_out, tenant_id, mode, opts)
        |> lend_files()
        |> preview_access(tenant_id, opts)
        |> preview_picks(tenant_id, mode, opts)
        |> then(&Map.put(&1, :all_settings, &1.settings))
        |> drop_settings(opts)

      with {:ok, preview} <- build_preview(parsed, tenant_id, opts) do
        {:ok,
         preview
         |> Map.put(:release, Map.get(parsed, :release))
         |> put_release_api_versions(parsed, tenant_id)}
      end
    end
  end

  # A group the import leaves out whole (`include_tests: false`, ...) is
  # neither checked nor counted, as Apply does not write it: one the tenant
  # would refuse must not make the rest invalid. Schemas and API
  # definitions are taken off by `leave_out_named/2`, which still lists
  # them; the environments, variables, sites, clients and resource
  # records by `build_preview/3`. The pipelines stay: the Import page lists
  # them unticked, and `build_preview/3` leaves their errors out instead.
  @group_includes [tests: :include_tests, recipes: :include_recipes]

  defp drop_groups_left_out(parsed, opts) do
    parsed =
      Enum.reduce(@group_includes, parsed, fn {group, option}, acc ->
        if Keyword.get(opts, option, true), do: acc, else: Map.put(acc, group, [])
      end)

    if Keyword.get(opts, :include_settings, true), do: parsed, else: %{parsed | settings: nil}
  end

  # `keep_access: true` as Apply writes it, so that the preview checks and
  # diffs the access a pipeline lands with. A failed read (logged by
  # `keep_access/3`) is one of the preview's errors, as it fails Apply.
  defp preview_access(parsed, tenant_id, opts) do
    case keep_access(parsed, tenant_id, Keyword.get(opts, :keep_access, false)) do
      {:ok, parsed} -> parsed
      {:error, message} -> %{parsed | errors: parsed.errors ++ [message]}
    end
  end

  # A release is its pipelines as they stand in the file, whatever the page's
  # mode says: Create only would skip the ones the tenant has and the release
  # would pin something else.
  defp release_mode(%{release: %{}}, _mode), do: :overwrite_all
  defp release_mode(_parsed, mode), do: mode

  # Without release control the pipelines would be live as they are written.
  defp require_release_control(%{release: %{}} = parsed, tenant_id) do
    if SettingsCache.get_setting(tenant_id, :release_control, false) == true,
      do: parsed,
      else: %{parsed | errors: parsed.errors ++ [@release_needs_control]}
  end

  defp require_release_control(parsed, _tenant_id), do: parsed

  # The pipelines at the revision they landed with, as one ready release.
  defp land_release(
         %{release: %{}},
         _tenant_id,
         _actor,
         %{pipelines: %{failed: failed}} = results,
         _git
       )
       when failed > 0 do
    message = "The release was not created: #{failed} of its pipelines failed to import."
    Logger.error(message)
    Map.put(results, :release_error, message)
  end

  defp land_release(%{release: %{} = release} = parsed, tenant_id, actor, results, git) do
    with {:ok, revisions, triggers} <- landed_revisions(parsed.pipelines, tenant_id),
         {:ok, api_versions} <- landed_api_versions(release, tenant_id),
         {:ok, created} <-
           Releases.create(tenant_id, actor,
             revisions: revisions,
             triggers: triggers,
             api_versions: api_versions,
             version: release_version(release),
             name: release["name"],
             note: release["note"],
             imported_from:
               release
               |> Map.take(["name", "number", "version", "source", "exported_at"])
               |> put_suggestions(parsed)
               |> put_git(git)
           ) do
      results
      |> Map.put(:release, created.number)
      |> Map.put(:release_version, created.version)
    else
      # Logged where it failed. A refusal says why in full (a draft link
      # names each pipeline and step); anything else stays generic.
      {:error, %Ash.Error.Invalid{} = error} ->
        Map.put(
          results,
          :release_error,
          "The pipelines landed, but the release was not created: " <>
            ErrorMessage.human(error)
        )

      {:error, _logged} ->
        Map.put(results, :release_error, "The pipelines landed, but the release was not created.")
    end
  end

  defp land_release(_parsed, _tenant_id, _actor, results, _git), do: results

  # The branch and commit a release read from git came from
  # (`EnvironmentGitPoll`): the release is then known as that branch's.
  defp put_git(imported_from, %{branch: branch, commit: commit}),
    do: Map.put(imported_from, "git", %{"branch" => branch, "commit" => commit})

  defp put_git(imported_from, nil), do: imported_from

  # ---- A release file's API versions -------------------------------------------

  # The API versions a release file recorded (`Exporter.export_release/2`),
  # as `[{definition name, version}]`: a list of `api_definition` and
  # `version`, or a map of name => version; nil for a file without them
  # (written before releases recorded them). An entry that does not read
  # is left out.
  defp file_api_versions(%{"api_versions" => entries}) when is_list(entries) do
    for %{"api_definition" => name, "version" => version} <- entries,
        is_binary(name) and is_binary(version),
        do: {name, String.trim(version)}
  end

  defp file_api_versions(%{"api_versions" => %{} = entries}) do
    for {name, version} <- entries,
        is_binary(name) and is_binary(version),
        do: {name, String.trim(version)}
  end

  defp file_api_versions(_release), do: nil

  # The file's API versions by this tenant's definition ids, each kept only
  # when the definition here has that release (written by then: the
  # file's definitions and their releases land first): `{:ok, versions}`,
  # `{:ok, nil}` for a file without them (the release then records the
  # Active versions here, as one made here does), or `{:error, reason}`
  # (logged). One left out is logged; a pipeline whose step names that
  # definition then refuses the release (`ApiDefinitions.DraftLinks`).
  defp landed_api_versions(release, tenant_id) do
    case file_api_versions(release) do
      nil ->
        {:ok, nil}

      entries ->
        with {:ok, by_name, released} <- api_versions_here(tenant_id) do
          {kept, dropped} =
            Enum.split_with(entries, fn {name, version} ->
              case Map.get(by_name, name) do
                nil -> false
                id -> MapSet.member?(released, {id, version})
              end
            end)

          if dropped != [],
            do:
              Logger.warning(
                "Import: the release file's API versions #{inspect(dropped)} are not " <>
                  "releases here; left out of the release"
              )

          {:ok, Map.new(kept, fn {name, version} -> {Map.fetch!(by_name, name), version} end)}
        end
    end
  end

  # This tenant's definitions' ids by name and its releases as `{id,
  # version}`.
  defp api_versions_here(tenant_id) do
    with {:ok, names} <- ApiVersions.names(tenant_id),
         {:ok, entries} <- Versions.index(tenant_id) do
      {:ok, Map.new(names, fn {id, name} -> {name, id} end),
       MapSet.new(entries, &{&1.api_definition_id, &1.version})}
    else
      # Logged by the reads.
      :error -> {:error, :api_versions_unread}
    end
  end

  # A release file's preview lists the API versions the release would use
  # (`:release_api_versions`, `%{api_definition:, version:, available:}`):
  # `available` when the definition here or the file's has that release.
  # One that is not is left out of the release, which a warning says.
  defp put_release_api_versions(preview, %{release: %{} = release} = parsed, tenant_id) do
    case file_api_versions(release) do
      nil ->
        preview

      entries ->
        in_file =
          for %{} = data <- Map.get(parsed, :api_definitions, []),
              %{"version" => version} <- List.wrap(data["releases"]),
              into: MapSet.new(),
              do: {data["name"], version}

        {here_by_name, here} =
          case api_versions_here(tenant_id) do
            {:ok, by_name, released} -> {by_name, released}
            {:error, _logged} -> {%{}, MapSet.new()}
          end

        rows =
          entries
          |> Enum.sort()
          |> Enum.map(fn {name, version} ->
            id = Map.get(here_by_name, name)

            %{
              api_definition: name,
              version: version,
              available:
                MapSet.member?(in_file, {name, version}) or
                  (id != nil and MapSet.member?(here, {id, version}))
            }
          end)

        missing =
          for %{available: false} = row <- rows,
              do:
                "The release uses API definition #{row.api_definition} at #{row.version}, " <>
                  "which neither this tenant nor the file has: it is left out, and a " <>
                  "pipeline that names #{row.api_definition} refuses the release"

        preview
        |> Map.put(:release_api_versions, rows)
        |> Map.update!(:warnings, &(&1 ++ missing))
    end
  end

  defp put_release_api_versions(preview, _parsed, _tenant_id), do: preview

  # The file's version, when it is one: one taken here gives way to the next
  # minor (`Changes.ApplyRelease`), and one that does not read is left out
  # rather than refusing the release.
  defp release_version(%{"version" => version}) when is_binary(version) do
    if Semver.valid?(version), do: String.trim(version)
  end

  defp release_version(_release), do: nil

  # The plain values the release's file suggests for its variables, kept on
  # the release for the forms Activate offers (`Releases.variable_check/2`).
  defp put_suggestions(imported_from, parsed) do
    case variable_suggestions(parsed) do
      empty when map_size(empty) == 0 -> imported_from
      suggestions -> Map.put(imported_from, "variable_suggestions", suggestions)
    end
  end

  defp landed_revisions(pipelines, tenant_id) do
    case Ash.read(Pipeline, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        by_id = Map.new(rows, &{&1.id, &1})
        by_name = Map.new(rows, &{&1.name, &1})

        landed = for data <- pipelines, row = find_existing(data, by_id, by_name), do: {data, row}

        # The file's triggers, under the pipeline each landed as: written
        # when the release is activated (`Changes.ApplyRelease`).
        {:ok, Map.new(landed, fn {_data, row} -> {to_string(row.id), row.revision} end),
         for {%{"triggers" => [_ | _] = docs}, row} <- landed, into: %{} do
           {to_string(row.id), docs}
         end}

      {:error, error} ->
        Logger.error("Failed to read the pipelines of an imported release: #{inspect(error)}")
        {:error, error}
    end
  end

  # ---- Choosing what of a file to import -------------------------------------

  @doc """
  A file's pipelines next to what they would be written over, for choosing
  what of it to import (`apply_import/4`'s `:leave_out` and `:picks`).

  A release file is compared with what is live: activating the release it
  lands puts it there. Any other file is compared with what is saved here,
  under `:mode` (default `:create_only`), since its import writes the saved
  pipelines; Create only skips the pipelines the tenant has, so those stay
  as they are on both sides and are not the file's to pick.

  `{:ok, sides}`: `:kind` (`:release` or `:pipelines`), `:mode` (always
  `:overwrite_all` for a release), `:base`, the pipelines served now
  (`Releases.served/2`, live or saved), and `:file`, those with the file's
  laid over them (one the file disables left out), both in evaluation
  order, as `PipelinesLive.ReleaseCompare.compare/2` takes them. A file
  pipeline stands as the record its import writes (matched by id, then
  name), with its Calls pointed where they land, under its key
  (`pick_key/2`): the id of the pipeline it writes over, else the file's.
  For a plain file `:base_all` and `:file_all` are the same with the
  disabled pipelines in, for the cards; for a release they are `:base` and
  `:file`. `:keys` lists the keys of the pipelines the import writes; `:names` holds
  each key's name; `:calls` each key with the keys of the file pipelines it
  calls; `:drafts` (a release only) each key with the revision saved here
  when that save is neither what is live nor what the file holds, which
  the import writes over.
  `{:error, errors}` for a file that does not read.

  `keep_access: true` shows the access a pipeline keeps here.
  """
  @spec pick_sides(binary(), String.t(), keyword()) :: {:ok, map()} | {:error, [String.t()]}
  def pick_sides(data, tenant_id, opts \\ []) do
    actor = opts[:actor]

    with {:ok, parsed} <- read_for_picks(data, tenant_id, Keyword.get(opts, :keep_access, false)),
         kind = pick_kind(parsed),
         mode = release_mode(parsed, Keyword.get(opts, :mode, :create_only)),
         {:ok, rows} <- tenant_pipelines(tenant_id),
         {:ok, base} <- base_pipelines(kind, tenant_id),
         keyed = keyed_pipelines(parsed.pipelines, rows),
         written = Enum.reject(keyed, &skipped?(&1, mode)),
         {:ok, records} <-
           file_records(written, pick_targets(keyed, rows), tenant_id, actor, mode) do
      keys = Enum.map(written, &elem(&1, 0))

      file = lay_over(base, records, &(&1.enabled != false))

      # A plain file writes saved pipelines, the disabled ones too: those
      # are compared as well, each with its card, while `:base` and `:file`
      # hold only what is served, for what runs on each host.
      {base_all, file_all} =
        if kind == :release,
          do: {base, file},
          else: {Enum.sort_by(rows, &{&1.priority, &1.name}), lay_over(rows, records, & &1)}

      {:ok,
       %{
         kind: kind,
         mode: mode,
         drafts: if(kind == :release, do: drafts(written, pick_targets(keyed, rows)), else: %{}),
         base: base,
         file: file,
         base_all: base_all,
         file_all: file_all,
         keys: keys,
         names: Map.new(keyed, fn {key, data, _existing} -> {key, data["name"]} end),
         calls:
           Map.new(records, fn {key, record} ->
             {key,
              record |> CallTargets.called_ids() |> Enum.filter(&(&1 in keys)) |> Enum.uniq()}
           end)
       }}
    end
  end

  # `pipelines` with the file's `records` (key => record) laid over them,
  # the records `keep?` refuses left out, in evaluation order.
  defp lay_over(pipelines, records, keep?) do
    over = Map.new(records)

    pipelines
    |> Enum.reject(&Map.has_key?(over, to_string(&1.id)))
    |> Kernel.++(for {_key, record} <- records, keep?.(record), do: record)
    |> Enum.sort_by(&{&1.priority, &1.name})
  end

  defp pick_kind(%{release: %{}}), do: :release
  defp pick_kind(_parsed), do: :pipelines

  # Create only leaves a pipeline the tenant has as it is.
  defp skipped?({_key, _data, existing}, :create_only), do: existing != nil
  defp skipped?(_keyed, _mode), do: false

  # A saved pipeline that is not what is live and that the file's version
  # differs from: one the file holds as it is saved loses nothing.
  defp drafts(keyed, targets) do
    for {key, data, %{} = existing} <- keyed,
        existing.revision != existing.released_revision,
        compute_pipeline_diff(remap_calls(data, targets), existing, :overwrite_all) != %{},
        into: %{},
        do: {key, existing.revision}
  end

  @doc """
  The key a file's pipeline or test goes by while what of the file to
  import is chosen: the id of the record here it writes over, else the
  file's id, else `"name:"` and its name.
  """
  @spec pick_key(map(), map() | nil) :: String.t()
  def pick_key(_data, %{id: id}), do: to_string(id)
  def pick_key(%{"id" => id}, nil) when is_binary(id) and id != "", do: id
  def pick_key(data, nil), do: "name:#{data["name"]}"

  defp read_for_picks(data, tenant_id, keep_access?) do
    with {:ok, parsed} <- parse_input(data),
         {:ok, version} <- validate_format_version(parsed),
         {:ok, parsed} <- migrate_format(parsed, version) do
      keep_access(to_flow(parsed, tenant_id), tenant_id, keep_access?)
    else
      {:error, errors} -> {:error, List.wrap(errors)}
    end
  end

  defp tenant_pipelines(tenant_id) do
    case Ash.read(Pipeline, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Failed to read the pipelines of tenant #{tenant_id}: #{inspect(error)}")
        {:error, ["The pipelines here could not be read."]}
    end
  end

  # `served/2` logs its own failure.
  defp base_pipelines(kind, tenant_id) do
    case Releases.served(tenant_id, if(kind == :release, do: :live, else: :saved)) do
      {:ok, pipelines, _unreadable} -> {:ok, pipelines}
      :error -> {:error, ["The #{base_word(kind)} pipelines could not be read."]}
    end
  end

  defp base_word(:release), do: "live"
  defp base_word(:pipelines), do: "saved"

  defp keyed_pipelines(pipelines, rows) do
    by_id = Map.new(rows, &{&1.id, &1})
    by_name = Map.new(rows, &{&1.name, &1})

    named =
      for %{"name" => name} = data <- pipelines, is_binary(name) do
        {data, find_existing(data, by_id, by_name)}
      end

    named
    |> Enum.map(fn {data, existing} -> pick_key(data, existing) end)
    |> unique_keys()
    |> Enum.zip_with(named, fn key, {data, existing} -> {key, data, existing} end)
  end

  # Two entries of a file can match the same record here (or share a name
  # and have no id): the second and later take `#2`, `#3`, so that one tick
  # never stands for two of them. The file's order decides, the same in the
  # preview and in Apply.
  defp unique_keys(keys) do
    keys
    |> Enum.map_reduce(%{}, fn key, seen ->
      n = Map.get(seen, key, 0) + 1
      {if(n == 1, do: key, else: "#{key}##{n}"), Map.put(seen, key, n)}
    end)
    |> elem(0)
  end

  # The record an import of `data` writes under `mode`, built and not
  # written. One that the save check refuses is built as well: the preview
  # says why.
  defp file_record(existing, data, tenant_id, actor, key, mode) do
    existing
    |> pipeline_changeset(data, tenant_id, actor, mode)
    |> Ash.Changeset.apply_attributes(force?: true)
    |> case do
      {:ok, record} ->
        {:ok, %{record | id: key, revision: nil}}

      {:error, error} ->
        Logger.error("Import: cannot build #{data["name"]} from the file: #{inspect(error)}")
        {:error, "#{data["name"]}: cannot be read from the file"}
    end
  end

  # Where a Call of the file lands: a file id or a name, to the key of
  # the pipeline it names.
  defp pick_targets(keyed, rows) do
    %{
      ids:
        keyed |> Map.new(fn {key, data, _existing} -> {data["id"], key} end) |> Map.delete(nil),
      names:
        Map.merge(
          Map.new(rows, &{&1.name, to_string(&1.id)}),
          Map.new(keyed, fn {key, data, _existing} -> {data["name"], key} end)
        )
    }
  end

  defp file_records(written, targets, tenant_id, actor, mode) do
    Enum.reduce_while(written, {:ok, []}, fn {key, data, existing}, {:ok, acc} ->
      case file_record(existing, remap_calls(data, targets), tenant_id, actor, key, mode) do
        {:ok, record} -> {:cont, {:ok, [{key, record} | acc]}}
        {:error, message} -> {:halt, {:error, [message]}}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      error -> error
    end
  end

  # `:leave_out` (keys) and `:picks` (key => changes) of a file's
  # pipelines: the file without the pipelines left out, each picked change
  # of the others put back as it is here (`ChangeRevert`; live for a
  # release, saved otherwise), then the save check on what is left, so
  # that nothing is written when one would be refused. The preview answers
  # for what is ticked: the pipelines left out are not previewed, the
  # picked changes are put back, and a refusal of those is one of the
  # preview's errors. Its own save check follows.
  defp preview_picks(parsed, tenant_id, mode, opts) do
    case pick_pipelines(parsed, tenant_id, opts[:actor], mode, Keyword.put(opts, :check?, false)) do
      {:ok, picked} -> picked
      {:error, errors} -> %{parsed | errors: parsed.errors ++ errors}
    end
  end

  defp pick_pipelines(%{pipelines: [_ | _]} = parsed, tenant_id, actor, mode, opts) do
    leave_out = MapSet.new(Keyword.get(opts, :leave_out, []))

    picks =
      opts |> Keyword.get(:picks, %{}) |> Map.reject(fn {_key, changes} -> changes == [] end)

    kind = pick_kind(parsed)

    if MapSet.size(leave_out) == 0 and picks == %{} do
      {:ok, parsed}
    else
      # Each entry carries its place in the file, so that what is kept
      # stays in the file's order; a pipeline without a name is not keyed
      # and stays where it is, for the preview to say what is wrong with it.
      placed = parsed.pipelines |> Enum.with_index() |> Enum.map(&place/1)
      unnamed = Enum.reject(placed, &match?(%{"name" => name} when is_binary(name), &1))

      with {:ok, rows} <- tenant_pipelines(tenant_id),
           {:ok, base} <- revert_base(kind, tenant_id),
           kept = Enum.reject(keyed_pipelines(placed, rows), &(elem(&1, 0) in leave_out)),
           :ok <- some_kept(kind, kept),
           {:ok, kept} <- revert_picks(kept, picks, {kind, base}, mode, tenant_id, actor),
           :ok <-
             if(Keyword.get(opts, :check?, true),
               do: check_kept(kept, tenant_id, mode, actor),
               else: :ok
             ) do
        pipelines =
          (Enum.map(kept, &elem(&1, 1)) ++ unnamed)
          |> Enum.sort_by(&Map.get(&1, @place_key))
          |> Enum.map(&unplace/1)

        {:ok, %{parsed | pipelines: pipelines}}
      end
    end
  end

  defp pick_pipelines(parsed, _tenant_id, _actor, _mode, _opts), do: {:ok, parsed}

  defp place({%{} = data, index}), do: Map.put(data, @place_key, index)
  defp place({other, index}), do: %{@place_key => index, @unplaced_key => other}

  defp unplace(%{@unplaced_key => other}), do: other
  defp unplace(data), do: Map.delete(data, @place_key)

  # A release's picks go back to what is live. A plain file's go back to
  # the record it writes over (`revert_picks/6`), so nothing is read.
  defp revert_base(:release, tenant_id), do: base_pipelines(:release, tenant_id)
  defp revert_base(:pipelines, _tenant_id), do: {:ok, []}

  # A release holds what is imported: one of nothing is no release. A
  # plain file may leave out every pipeline and import its tests.
  defp some_kept(:release, []),
    do: {:error, ["Nothing to import: every pipeline of the release is left out."]}

  defp some_kept(_kind, _kept), do: :ok

  defp revert_picks(kept, picks, {kind, base}, mode, tenant_id, actor) do
    base = Map.new(base, &{to_string(&1.id), &1})

    Enum.reduce_while(kept, {:ok, []}, fn {key, data, existing} = keyed, {:ok, acc} ->
      # A release's picks go back to what is live; a plain file's to the
      # saved record it writes over, served or disabled.
      old = if kind == :release, do: base[key], else: existing

      case revert_pick(
             data,
             picks_of(keyed, picks, mode),
             existing,
             old,
             kind,
             mode,
             tenant_id,
             actor
           ) do
        {:ok, data} -> {:cont, {:ok, [{key, data, existing} | acc]}}
        {:error, message} -> {:halt, {:error, [message]}}
      end
    end)
    |> case do
      {:ok, kept} -> {:ok, Enum.reverse(kept)}
      error -> error
    end
  end

  # Create only does not write a pipeline the tenant has: nothing of it to
  # keep.
  defp picks_of({key, _data, _existing} = keyed, picks, mode),
    do: if(skipped?(keyed, mode), do: [], else: Map.get(picks, key, []))

  defp revert_pick(data, [], _existing, _old, _kind, _mode, _tenant_id, _actor), do: {:ok, data}

  defp revert_pick(data, _picks, _existing, nil, kind, _mode, _tenant_id, _actor) do
    message =
      "#{data["name"]}: it is not #{base_word(kind)} here, so there is nothing of its own to keep"

    Logger.error("Import: #{message}")
    {:error, message}
  end

  # The file's record before its Calls are remapped: a step kept as it is
  # here holds this tenant's ids, which the import's remap leaves alone.
  defp revert_pick(data, picks, existing, old, _kind, mode, tenant_id, actor) do
    with {:ok, new} <- file_record(existing, data, tenant_id, actor, to_string(old.id), mode) do
      revert_into(data, picks, old, new)
    end
  end

  defp revert_into(data, picks, old, new) do
    case ChangeRevert.revert(old, new, picks) do
      {:ok, attrs} ->
        {:ok,
         Enum.reduce(attrs, data, fn
           {field, value}, acc when value == :erlang.map_get(field, new) ->
             acc

           # nil reads as "the file does not say": a default would fill it
           # on an overwrite, and a merge would drop it. Kept as stated.
           {field, nil}, acc ->
             acc
             |> Map.put(to_string(field), nil)
             |> Map.update(@kept_nil_key, [field], &[field | &1])

           {field, value}, acc ->
             Map.put(acc, to_string(field), value)
         end)}

      {:error, reason} ->
        Logger.error("Import: changes #{inspect(picks)} of #{data["name"]}: #{inspect(reason)}")
        {:error, "#{data["name"]}: #{revert_refusal(reason)}"}
    end
  end

  defp revert_refusal({:unknown_change, pick}), do: "#{pick} is no change of the file's"
  defp revert_refusal({:no_place, id}), do: "step #{id} has no place to go back to"

  defp check_kept(kept, tenant_id, mode, actor) do
    case Enum.flat_map(kept, fn {_key, data, existing} = keyed ->
           if skipped?(keyed, mode),
             do: [],
             else: save_check_errors(existing, data, tenant_id, mode, actor)
         end) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  # `:leave_out_schemas` and `:leave_out_api_definitions`: the names of the
  # file's schemas and API definitions not to import, taken off before the
  # schemas are lent to the pipelines, so that a pipeline or definition
  # referring to a schema left out reads only what the tenant has. Returns
  # the file without them and what was taken off, by group; the file as
  # it is when nothing is left out.
  #
  # A group left out whole (`include_schemas: false`,
  # `include_api_definitions: false`) is every name of it left out, so that
  # the preview checks what refers to them as it does for one left out.
  defp leave_out_named(parsed, opts) do
    if names_left_out(opts, :leave_out_schemas) == [] and
         names_left_out(opts, :leave_out_api_definitions) == [] and
         Keyword.get(opts, :include_schemas, true) and
         Keyword.get(opts, :include_api_definitions, true),
       do: {parsed, %{schemas: [], api_definitions: []}},
       else: take_off_named(parsed, opts)
  end

  # A definition the import does not write (left out by name, or the whole
  # group: `leave_out_named/2`) that a pipeline it writes
  # names needs the tenant to have one of that name. The pipeline's save
  # check skips the name on an import (`StepSettings.step_errors/3`: the
  # file's definitions are written first), so without this the pipeline
  # would land and its step fail at preparation. One error per definition,
  # on `parsed.errors`, which a preview lists and Apply refuses.
  defp refuse_missing_definitions(parsed, left_out, tenant_id, opts) do
    left_out_names = for %{"name" => name} <- left_out.api_definitions, do: name
    users = definition_users(parsed, left_out_names, tenant_id, opts)

    errors =
      for name <- StepSettings.unknown_names(tenant_id, users |> Map.keys() |> Enum.sort()) do
        "API definition #{name}: left out, but this tenant has none of that name and " <>
          naming(Map.fetch!(users, name))
      end

    if errors == [], do: parsed, else: %{parsed | errors: parsed.errors ++ errors}
  end

  # The file's pipelines without those `:leave_out` names, keyed as
  # `pick_pipelines/5` keys them. Every one when the tenant's pipelines
  # cannot be read (logged by `tenant_pipelines/1`): the pick step then
  # refuses the import anyway.
  defp kept_pipelines(parsed, tenant_id, opts) do
    pipelines = for %{} = pipeline <- Map.get(parsed, :pipelines) || [], do: pipeline

    case Keyword.get(opts, :leave_out, []) do
      [] ->
        pipelines

      keys ->
        leave_out = MapSet.new(keys)

        case tenant_pipelines(tenant_id) do
          {:ok, rows} ->
            for {key, data, _existing} <- keyed_pipelines(pipelines, rows),
                key not in leave_out,
                do: data

          {:error, _logged} ->
            pipelines
        end
    end
  end

  defp naming([pipeline]), do: "the pipeline #{pipeline} names it"
  defp naming(pipelines), do: "the pipelines #{Enum.join(pipelines, ", ")} name it"

  # `%{definition name => [pipeline name]}` for `names` the file's
  # pipelines name, unless the import leaves its pipelines out, all of them
  # or the one (`:leave_out`).
  defp definition_users(_parsed, [], _tenant_id, _opts), do: %{}

  defp definition_users(parsed, names, tenant_id, opts) do
    if Keyword.get(opts, :include_pipelines, true) do
      names = MapSet.new(names)

      for pipeline <- kept_pipelines(parsed, tenant_id, opts),
          name <- pipeline |> Flow.sections() |> StepSettings.named_definitions(),
          name in names,
          reduce: %{} do
        acc -> Map.update(acc, name, [pipeline["name"]], &(&1 ++ [pipeline["name"]]))
      end
    else
      %{}
    end
  end

  # nil (a caller passing the option through unset) leaves nothing out.
  defp names_left_out(opts, option), do: Keyword.get(opts, option) || []

  defp take_off_named(parsed, opts) do
    Enum.reduce(
      [
        {:schemas, :leave_out_schemas, :include_schemas},
        {:api_definitions, :leave_out_api_definitions, :include_api_definitions}
      ],
      {parsed, %{schemas: [], api_definitions: []}},
      fn {group, option, include}, {parsed, left_out} ->
        names = MapSet.new(names_left_out(opts, option))
        whole? = not Keyword.get(opts, include, true)

        {out, kept} =
          parsed
          |> Map.get(group, [])
          |> Enum.split_with(
            &(is_map(&1) and is_binary(&1["name"]) and (whole? or &1["name"] in names))
          )

        {Map.put(parsed, group, kept), Map.put(left_out, group, out)}
      end
    )
  end

  # `:leave_out_tests`: the keys (`pick_key/2`) of the file's tests not to
  # import. `{:ok, parsed}` without them; `{:error, errors}` when the tests
  # here, which the keys name, cannot be read.
  defp drop_tests(parsed, tenant_id, opts) do
    case Keyword.get(opts, :leave_out_tests, []) do
      [] ->
        {:ok, parsed}

      keys ->
        leave_out = MapSet.new(keys)

        with {:ok, existing} <- tenant_tests(tenant_id) do
          kept =
            parsed.tests
            |> Enum.zip(test_keys(parsed.tests, match_tests(parsed.tests, existing)))
            |> Enum.reject(fn {_data, key} -> key in leave_out end)
            |> Enum.map(&elem(&1, 0))

          {:ok, %{parsed | tests: kept}}
        end
    end
  end

  # Each test of the file with its key (`pick_key/2`), made unique as a
  # pipeline's is; an entry that is no mapping has none.
  defp test_keys(tests, matched) do
    keys =
      for {data, existing} <- Enum.zip(tests, matched), is_map(data), do: pick_key(data, existing)

    {keyed, []} =
      Enum.map_reduce(tests, unique_keys(keys), fn
        data, [key | rest] when is_map(data) -> {key, rest}
        _other, rest -> {nil, rest}
      end)

    keyed
  end

  defp tenant_tests(tenant_id) do
    case Ash.read(TestResource, authorize?: false, tenant: tenant_id) do
      {:ok, tests} ->
        {:ok, tests}

      {:error, error} ->
        Logger.error("Failed to read the tests of tenant #{tenant_id}: #{inspect(error)}")
        {:error, ["The tests here could not be read."]}
    end
  end

  # The tenant's test each test of the file is, in the file's order, nil
  # for one that is new here. Names are not unique (a recorded mock is
  # named by its URL), so each test of the tenant is given to one test of
  # the file at most; two tests of the file would otherwise land on the
  # same test here, the second written over the first, on every import.
  # A test of the file takes, in this order: the test of its exported id;
  # the test of its name created when it was (`created_at`, which a test
  # the import creates keeps), so a file that holds one of several tests
  # of a name finds that one; the oldest test of its name no test of the
  # file has taken (a file without `created_at`, or a test made here by
  # hand). One with none left is new.
  defp match_tests(tests, existing) do
    by_id = Map.new(existing, &{&1.id, &1})
    indexed = Enum.with_index(tests)

    # Two documents of one file with the same id are the same test stated
    # twice (a file edited by hand): both take that test, the last written
    # wins, as before.
    by_id_matches =
      for {%{"id" => id}, index} <- indexed, is_map_key(by_id, id), into: %{} do
        {index, Map.fetch!(by_id, id)}
      end

    claimed = MapSet.new(by_id_matches, fn {_index, row} -> row.id end)

    free =
      existing
      |> Enum.reject(&MapSet.member?(claimed, &1.id))
      |> Enum.sort_by(&{test_created(&1), &1.id})

    # By name and creation time, before any test is taken by position.
    {by_time, claimed} = match_tests_by_creation(indexed, free, by_id_matches, claimed)

    taken = Map.merge(by_id_matches, by_time)

    by_name =
      free
      |> Enum.reject(&MapSet.member?(claimed, &1.id))
      |> Enum.group_by(& &1.name)

    {matched, _left} =
      Enum.map_reduce(indexed, by_name, fn
        {_data, index}, left when is_map_key(taken, index) ->
          {Map.fetch!(taken, index), left}

        {%{"name" => name}, _index}, left ->
          case Map.get(left, name) do
            [row | rest] -> {row, Map.put(left, name, rest)}
            _none -> {nil, left}
          end

        _other, left ->
          {nil, left}
      end)

    matched
  end

  # The free tests of the tenant that documents of the file name by name and
  # creation time, by the document's index, with the ids claimed so far.
  # A document `already` matched by its id is left alone.
  defp match_tests_by_creation(indexed, free, already, claimed) do
    by_creation = Enum.group_by(free, &{&1.name, test_created(&1)})

    {found, claimed, _left} =
      Enum.reduce(indexed, {%{}, claimed, by_creation}, fn
        {%{"name" => name, "created_at" => created}, index}, {found, claimed, left} = acc
        when is_binary(created) and not is_map_key(already, index) ->
          # A time that does not parse names no test: it is left to the
          # pairing by name.
          at = file_time(created)
          key = {name, at}

          case at && Map.get(left, key) do
            [row | rest] ->
              {Map.put(found, index, row), MapSet.put(claimed, row.id), Map.put(left, key, rest)}

            _none ->
              acc
          end

        _other, acc ->
          acc
      end)

    {found, claimed}
  end

  defp test_created(%{inserted_at: %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)
  defp test_created(_test), do: nil

  # A time of the file in microseconds, or nil when it is none.
  defp file_time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> DateTime.to_unix(at, :microsecond)
      {:error, _reason} -> nil
    end
  end

  # The settings sections an import applies, in the order it applies them
  # (`do_import_settings/4`); a file's other keys are not read.
  @settings_sections ~w(recording protocol ssl rate_limits pool masking redaction retention
                        storage connection_quota monitor store testing tree_views reverse_proxy)

  # Not a Tenant group: the tenant's own texts for what the assistant reads
  # (`Assistant.ContextOverride`), by part, written through the hooks.
  @assistant_section "assistant"

  # Nor this: the items the tenant turned off in what the assistant reads
  # (`Assistant.ContextSwitch`), as `off`, the whole set, which an import
  # makes the tenant's (format version 10).
  @switches_section "assistant_switches"
  # Not a Tenant group either: the tenant's own guide topics
  # (`Assistant.GuideTopic`), by slug, written through the hooks.
  @assistant_guides_section "assistant_guides"
  # Nor this: the tenant's notes for the assistant per plugin
  # (`Assistant.PluginNote`), by plugin id, written through the hooks
  # (format version 12).
  @plugin_notes_section "assistant_plugin_notes"

  # `:leave_out_settings`: `"<section>"` leaves a section of the settings
  # block out, `"<section>.<field>"` one field of it, which then stays as
  # it is here (an update writes only the fields it is given).
  defp drop_settings(%{settings: %{} = settings} = parsed, opts) do
    case Keyword.get(opts, :leave_out_settings, []) do
      [] ->
        parsed

      leave_out ->
        settings = Enum.reduce(leave_out, settings, &drop_setting/2)

        kept? =
          Enum.any?(
            [
              @assistant_section,
              @switches_section,
              @assistant_guides_section,
              @plugin_notes_section | @settings_sections
            ],
            &section_kept?(Map.get(settings, &1))
          )

        %{parsed | settings: if(kept?, do: settings)}
    end
  end

  defp drop_settings(parsed, _opts), do: parsed

  # An item of the switches is not a key of its section: `off` is a list.
  # A left-out item is noted under `:kept` (an atom, which no file can
  # write), and the import keeps it on or off as it is here.
  defp drop_setting(@switches_section <> "." <> item, settings) do
    case settings do
      %{@switches_section => %{} = section} ->
        Map.put(settings, @switches_section, Map.update(section, :kept, [item], &[item | &1]))

      _other ->
        settings
    end
  end

  defp drop_setting(pick, settings) do
    case String.split(pick, ".", parts: 2) do
      [section] ->
        Map.delete(settings, section)

      [section, field] ->
        case settings do
          %{^section => %{} = fields} -> Map.put(settings, section, Map.delete(fields, field))
          _other -> settings
        end
    end
  end

  defp section_kept?(nil), do: false
  defp section_kept?(%{} = fields), do: map_size(fields) > 0
  defp section_kept?(_malformed), do: true

  # What a file's settings block would change here, per section, field by
  # field: `[%{section:, fields: [%{field:, from:, to:}]}]` in the order
  # they are applied, the fields that hold what the tenant has left out,
  # as are the fields this installation does not write (retired, or
  # licensed and not enabled). `nil` when the tenant cannot be read, and
  # for no block.
  defp settings_changes(nil, _tenant_id), do: nil

  defp settings_changes(settings, tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        for section <- @settings_sections, %{} = fields <- [Map.get(settings, section)] do
          fields = if section == "retention", do: retention_here(fields, tenant), else: fields
          %{section: section, fields: changed_settings(fields, tenant)}
        end ++
          assistant_changes(Map.get(settings, @assistant_section), tenant_id) ++
          switch_changes(Map.get(settings, @switches_section), tenant_id) ++
          assistant_guides_changes(Map.get(settings, @assistant_guides_section), tenant_id) ++
          plugin_notes_changes(Map.get(settings, @plugin_notes_section), tenant_id)

      {:error, error} ->
        Logger.error(
          "Import preview: cannot read tenant #{tenant_id}'s settings: #{inspect(error)}"
        )

        nil
    end
  end

  defp changed_settings(fields, tenant) do
    known = MapSet.new(Tenant.settings_fields(), &Atom.to_string/1)

    atoms =
      for {field, value} <- fields, field in known, into: %{} do
        {String.to_existing_atom(field), value}
      end

    {written, _stripped} = Tenant.strip_unlicensed_settings(atoms)

    written
    |> Enum.sort()
    |> Enum.flat_map(fn {field, value} ->
      from = comparable(current_setting(tenant, field))
      to = comparable(value)
      if from == to, do: [], else: [%{field: Atom.to_string(field), from: from, to: to}]
    end)
  end

  # Without a licence the stored retention can be in another unit than the
  # weeks the file's was converted to.
  defp current_setting(tenant, :http_exchanges_retention = field),
    do: Tenant.effective_retention(tenant, field)

  defp current_setting(tenant, field), do: Map.get(tenant, field)

  @retention_period_keys Enum.map(Tenant.retention_period_fields(), &Atom.to_string/1)

  # The file's retentions counted in the interval in force here. A file from
  # before the interval was exported does not say what its numbers count: they
  # are taken as they are, except by an hourly tenant, which no such file came
  # from. There they are read as weeks, the usual interval, for 4 of anything
  # else is not 4 hours.
  defp retention_here(%{} = retention, tenant) do
    {interval, retention} = Map.pop(retention, "partition_interval")
    here = Tenant.effective_partition_interval(tenant)

    case Enum.find(Period.intervals(), &(to_string(&1) == to_string(interval))) do
      nil when here != :hour -> retention
      from -> Map.new(retention, &retention_in(&1, from || :week, here))
    end
  end

  defp retention_here(none_or_malformed, _tenant), do: none_or_malformed

  defp retention_in({key, value}, from, to)
       when key in @retention_period_keys and is_integer(value) and value > 0,
       do: {key, Period.convert_retention(value, from, to)}

  defp retention_in(field, _from, _to), do: field

  # The file's `assistant` section (format version 9): the tenant's own
  # texts for what the assistant reads, by part, each against the text the
  # tenant has for that part here (nil: the shipped text). A part whose
  # text is the same is left out, as a setting that holds what the tenant
  # has is.
  defp assistant_changes(%{} = parts, tenant_id) do
    case Hooks.context_overrides(tenant_id) do
      {:ok, rows} ->
        here = Map.new(rows, &{&1.part, &1.text})

        fields =
          parts
          |> Enum.sort()
          |> Enum.flat_map(fn
            {part, %{"text" => text}} when is_binary(part) and is_binary(text) ->
              if Map.get(here, part) == text,
                do: [],
                else: [%{field: part, from: Map.get(here, part), to: text}]

            {part, _malformed} ->
              [%{field: to_string(part), from: nil, to: nil}]
          end)

        [%{section: @assistant_section, fields: fields}]

      {:error, _error} ->
        # Logged by the hook: the section is then shown with every part.
        [
          %{
            section: @assistant_section,
            fields:
              for({part, %{"text" => text}} <- parts, do: %{field: part, from: nil, to: text})
          }
        ]
    end
  end

  defp assistant_changes(_none, _tenant_id), do: []

  # The file's `assistant_switches` section (format version 10): one field
  # per item whose state differs here, `"on"` to `"off"` or back, since
  # the file's list is the whole set. A section that is no list of items
  # changes nothing here (its warning says why: `switch_warnings/1`).
  defp switch_changes(section, tenant_id) do
    case switches_off(section) do
      {:ok, off} ->
        here =
          case Hooks.context_switches(tenant_id) do
            {:ok, rows} -> MapSet.new(rows, & &1.item)
            # Logged by the hook: every item of the file is shown as on here.
            {:error, _error} -> MapSet.new()
          end

        [%{section: @switches_section, fields: switch_fields(here, MapSet.new(off))}]

      _none_or_refused ->
        []
    end
  end

  defp switch_fields(here, off) do
    here
    |> MapSet.union(off)
    |> Enum.sort()
    |> Enum.flat_map(fn item ->
      case {MapSet.member?(here, item), MapSet.member?(off, item)} do
        {same, same} -> []
        {true, false} -> [%{field: item, from: "off", to: "on"}]
        {false, true} -> [%{field: item, from: "on", to: "off"}]
      end
    end)
  end

  # The file's list of items turned off: `{:ok, items}`, `:none` for no
  # section (no statement: the tenant's switches stay as they are), or
  # `{:error, message}` for a section that is no list of items, naming the
  # first key that is no item.
  defp switches_off(nil), do: :none

  defp switches_off(%{"off" => off}) when is_list(off) do
    case Enum.reject(off, &Hooks.context_switch_item?/1) do
      [] ->
        {:ok, off}

      [bad | _] ->
        {:error, "#{@switches_section}: #{item_name(bad)} #{Hooks.context_switch_refusal()}"}
    end
  end

  # Left out item by item down to nothing but the notes of what is kept.
  defp switches_off(%{} = section) when map_size(section) == 0, do: :none

  defp switches_off(other) do
    {:error,
     "#{@switches_section}: expected off, a list of the items turned off, got #{describe(Map.delete(other, :kept))}"}
  end

  defp item_name(item) when is_binary(item), do: inspect(item)
  defp item_name(item), do: describe(item)

  # A switches section the import would refuse, said in the preview: the
  # rest of the file still imports, as with a settings group the actions
  # refuse.
  defp switch_warnings(%{@switches_section => section}) do
    case switches_off(section) do
      {:error, message} -> [message <> "; the section will not be imported"]
      _ok_or_none -> []
    end
  end

  defp switch_warnings(_settings), do: []

  # The file's `assistant_guides` section (format version 11): the
  # tenant's own guide topics by slug, each against the one of that slug
  # here (nil: none). A topic that reads the same is left out.
  defp assistant_guides_changes(%{} = topics, tenant_id) do
    here =
      case Hooks.guide_topics(tenant_id) do
        {:ok, rows} ->
          Map.new(rows, fn row ->
            {row.slug,
             guide_text(%{
               "title" => row.title,
               "source_platform" => row.source_platform,
               "text" => row.text,
               "enabled" => row.enabled
             })}
          end)

        # Logged by the hook: every topic is shown as new.
        {:error, _error} ->
          %{}
      end

    fields =
      topics
      |> Enum.sort()
      |> Enum.flat_map(fn
        {slug, %{"title" => _, "text" => _} = topic} when is_binary(slug) ->
          to = guide_text(topic)

          if Map.get(here, slug) == to,
            do: [],
            else: [%{field: slug, from: Map.get(here, slug), to: to}]

        {slug, _malformed} ->
          [%{field: to_string(slug), from: nil, to: nil}]
      end)

    [%{section: @assistant_guides_section, fields: fields}]
  end

  defp assistant_guides_changes(_none, _tenant_id), do: []

  # The file's `assistant_plugin_notes` section (format version 12): the
  # tenant's notes per plugin by plugin id, each against the one here (nil:
  # none), a field each, so each can be left out. A note that reads the
  # same is left out.
  defp plugin_notes_changes(%{} = notes, tenant_id) do
    here =
      case Hooks.plugin_notes(tenant_id) do
        {:ok, rows} -> Map.new(rows, &{&1.plugin_id, &1.text})
        # Logged by the hook: every note is shown as new.
        {:error, _error} -> %{}
      end

    fields =
      notes
      |> Enum.sort()
      |> Enum.flat_map(fn
        {plugin_id, %{"text" => text}} when is_binary(plugin_id) and is_binary(text) ->
          if Map.get(here, plugin_id) == text,
            do: [],
            else: [%{field: plugin_id, from: Map.get(here, plugin_id), to: text}]

        {plugin_id, _malformed} ->
          [%{field: to_string(plugin_id), from: nil, to: nil}]
      end)

    [%{section: @plugin_notes_section, fields: fields}]
  end

  defp plugin_notes_changes(_none, _tenant_id), do: []

  # A topic as the preview compares and shows it: one text. A topic with no
  # platform (which the import refuses for a migration guide) shows none,
  # not an empty `From:` line.
  defp guide_text(topic) do
    off = if topic["enabled"] == false, do: " (off)", else: ""

    from =
      case topic["source_platform"] do
        platform when is_binary(platform) and platform != "" -> "\nFrom: #{platform}"
        _none -> ""
      end

    "#{topic["title"]}#{off}#{from}\n\n#{topic["text"]}"
  end

  # One shape for a value as the tenant holds it and as the file states
  # it: string keys and strings for atoms, as the file reads.
  defp comparable(value) do
    value |> Jason.encode!() |> Jason.decode!()
  rescue
    _not_json -> value
  end

  @doc """
  Applies an import with the specified mode.

  Returns `{:ok, results}` or `{:error, reason}`. `results` counts what
  happened per group (`:tests`, `:pipelines`, `:settings`, `:recipes`,
  `:schemas`, `:api_definitions`), and each group's
  `:errors` lists one `"<name>: <reason>"` line per failed entry, in the
  order the file has them.

  `keep_access: true` writes the file's access blocks only for a pipeline
  the tenant does not have yet: one it has keeps its own (`keep_access/3`).

  What of the file to import (`pick_sides/3`): `:leave_out`, the keys
  (`pick_key/2`) of its pipelines not to import, and `:picks`, a key with
  the changes (`Pipelines.ChangeRevert`) of that pipeline to keep as they
  are here, live for a release (which then holds what is imported) and
  saved for any other file; under Create only a pipeline the tenant has is
  skipped whatever its picks. A picked change that cannot be put back, or
  a pipeline the save check would refuse after the picks, refuses the
  import before anything is written. `:leave_out_tests` holds the keys of
  the tests not to import, `:leave_out_settings` the settings sections
  (`"masking"`) and fields (`"masking.mask_headers"`) to leave as they are,
  and `:leave_out_schemas` and `:leave_out_api_definitions` the names of
  the schemas and API definitions not to import. A pipeline or definition
  referring to a schema left out then needs the tenant to have it, and a
  pipeline naming a definition left out (or all of them, with
  `include_api_definitions: false`) needs a definition of that name here.

  `:include_tests`, `:include_pipelines`, `:include_settings`,
  `:include_recipes`, `:include_schemas` and `:include_api_definitions`
  (each `true` by default) leave a whole group out.

  `:variables` fills in the tenant variables the pipelines need (the
  preview's `:variables`, `Pipelines.VariableManifest`): `%{name =>
  %{"value" => text, "update" => "true"}}`, read by
  `VariableManifest.writes/2` and written first, as the actor
  (`Testing.ManifestVariables`), with the pipelines. The results say what
  was written (`:variables`) and what is still missing after the import
  (`:variables_left`): an import can finish with items left, and a release
  is then not ready to activate.
  A recipe (format version 8) is matched by its slug: created when the
  tenant has none, skipped under Create only when it has one, and
  replaced otherwise (`import_recipes/5`). Its check runs again here and a
  recipe that fails it lands `stale` with the reason, listed under the
  group's `:landed_stale`; it is never refused for that.

  A registry schema (format version 13) is matched by its name and written
  before anything else, references first, since a pipeline's save refuses
  a reference to a schema the tenant does not have (`import_schemas/5`):
  created when the tenant has none, skipped under Create only when it has
  one, Unchanged when it holds the file's description and body, updated
  otherwise. Schemas that are all new here and refer to each other in a
  cycle are refused, each with that reason.

  An API definition (format version 14) is written after the schemas its
  document refers to (`ApiDefinitionImport.apply/5`), matched by its name
  as a schema is; one whose reverse site this tenant has not got is
  refused with that reason.

  Environments, variables, reverse sites and clients (format version
  17) are written before anything else, in that order
  (`TenantResources.apply/6`), each matched by its name (a variable by its
  environment and key, a client by its display name);
  `:include_environments`, `:include_variables`, `:include_reverse_sites`
  and `:include_clients` leave a group out. Systems and dismissed hosts
  (format version 19) are written after them, matched by key and by host;
  `:include_systems`, `:include_dismissed_hosts` and `:include_people` leave them out.
  Usage plans and trusted issuers (format version 28) are written before
  the reverse sites, a plan matched by its name and an issuer by its
  `issuer`; `:include_usage_plans` and `:include_trusted_issuers` leave
  them out. `:secrets` holds the
  values of the file's secret variables by name (`"KEY"`, or
  `"<environment>/KEY"`): one the tenant has keeps its stored value when
  none is given, and a new one without a value is refused. A client
  created here is then found by the name the file's pipelines give it.

  The resource packages' records (format version 18) are written after
  those, each resource's under `results.resources[name]`
  (`ResourceRecords.apply/5`); `:include_resources` (default `true`)
  leaves them out. A file of a resource this build does not host is
  skipped with its refusal.

  Intake types and requests (format version 22) are written last, after
  the pipelines and API definitions their links and answers name
  (`IntakeRecords.apply_written/6`), into `results.request_types` and
  `results.requests`; `:include_request_types` and `:include_work`
  (default `true`) leave them out. The alert rules, then the alerts and
  the Solved before entries (format version 25) follow
  (`AlertRecords.apply/6`): `:include_alert_rules` and `:include_alerts`
  (default `true`) leave them out, and the rules are written only for an
  actor who is a tenant admin (no actor is the proxy's own import).

  The specs (format version 29) are written last, after the systems, API
  definitions, pipelines and pipeline tests they name, into
  `results.specs` (`SpecRecords.apply/4`); `:include_specs` (default
  `true`) leaves them out, and they are written only for an actor who is
  a tenant admin or a developer. Around the pipelines' import the tests
  that prove the tenant's scenarios are noted and linked again
  (`SpecRecords.proofs/1`, `restore_proofs/2`), since a written
  pipeline's tests are replaced.

  `:git` (`%{branch: …, commit: …}`) is where a release read from a git
  branch came from: its release keeps it in `imported_from["git"]`.
  `:release_only` (default `false`) refuses, before anything is written,
  a document that is not a release (`pipeline_release`): the git poll
  imports as the system actor, and only a release waits for activation.
  """
  def apply_import(data, tenant_id, mode, opts \\ []) do
    actor = opts[:actor]

    with {:ok, parsed} <- parse_input(data),
         :ok <- require_release(parsed, opts),
         {:ok, version} <- validate_format_version(parsed),
         {:ok, parsed} <- migrate_format(parsed, version),
         parsed = parsed |> to_flow(tenant_id) |> require_release_control(tenant_id),
         :ok <- refuse_unrecognised(parsed),
         {:ok, parsed} <- keep_access(parsed, tenant_id, Keyword.get(opts, :keep_access, false)),
         mode = release_mode(parsed, mode),
         {parsed, left_out} = leave_out_named(parsed, opts),
         :ok <- refuse_unrecognised(refuse_missing_definitions(parsed, left_out, tenant_id, opts)),
         parsed = lend_schemas(parsed, tenant_id, mode),
         {:ok, parsed} <- pick_pipelines(parsed, tenant_id, actor, mode, opts),
         {:ok, parsed} <- drop_tests(parsed, tenant_id, opts) do
      parsed = parsed |> drop_settings(opts) |> return_schemas()

      results = %{
        tests: %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []},
        pipelines: %{
          created: 0,
          updated: 0,
          unchanged: 0,
          skipped: 0,
          failed: 0,
          errors: [],
          landed_disabled: []
        },
        settings: %{updated: 0, unchanged: 0, failed: 0, errors: []},
        recipes: %{
          created: 0,
          updated: 0,
          unchanged: 0,
          skipped: 0,
          failed: 0,
          errors: [],
          landed_stale: []
        },
        schemas: %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []},
        api_definitions: ApiDefinitionImport.empty_results(),
        files: StepFiles.empty_results(),
        resources: %{}
      }

      results = Map.merge(TenantResources.empty_results(), results)

      include_tests = Keyword.get(opts, :include_tests, true)
      include_pipelines = Keyword.get(opts, :include_pipelines, true)
      include_settings = Keyword.get(opts, :include_settings, true)
      include_recipes = Keyword.get(opts, :include_recipes, true)
      include_schemas = Keyword.get(opts, :include_schemas, true)
      include_api_definitions = Keyword.get(opts, :include_api_definitions, true)

      # The namespaces whose definition the file brings: their schemas do
      # not make a schema library of their own on the way in, the file's
      # definition holds them (`ApiDefinitions.ensure_for_namespace/2`
      # below catches one that did not land).
      following =
        if include_api_definitions,
          do: following_namespaces(parsed),
          else: MapSet.new()

      # First: the definitions refer to reverse sites, the pipelines to
      # sites, clients and variables (`TenantResources`).
      results =
        TenantResources.apply(
          results,
          included_resources(parsed, opts),
          tenant_id,
          mode,
          actor,
          Keyword.get(opts, :secrets)
        )

      parsed = remap_new_clients(parsed, results, tenant_id)

      # The resource packages' records: nothing else refers to them yet.
      results =
        if Keyword.get(opts, :include_resources, true),
          do:
            ResourceRecords.apply(
              results,
              Map.get(parsed, :resource_records, []),
              tenant_id,
              mode,
              actor
            ),
          else: results

      # Then: a pipeline's save refuses a reference to a schema the tenant
      # does not have, and a test's schema assertion reads them too.
      results =
        if include_schemas,
          do: import_schemas(parsed, tenant_id, mode, actor, results, following),
          else: results

      # After the schemas their documents refer to.
      results =
        if include_api_definitions,
          do:
            ApiDefinitionImport.apply(
              results,
              Map.get(parsed, :api_definitions, []),
              tenant_id,
              mode,
              actor
            ),
          else: results

      hold_followed_schemas(following, tenant_id)

      results =
        if include_pipelines,
          do: import_variables(results, parsed, tenant_id, actor, Keyword.get(opts, :variables)),
          else: results

      results =
        if include_tests, do: import_tests(parsed, tenant_id, mode, actor, results), else: results

      # A written pipeline's tests are replaced, and a scenario's link to
      # a test goes with the test: which test proves which scenario is
      # read first and linked again by name afterwards.
      proofs = proofs_at_stake(parsed, tenant_id, include_pipelines)

      results =
        if include_pipelines,
          do:
            parsed
            |> import_pipelines(tenant_id, mode, actor, results)
            |> then(&land_release(parsed, tenant_id, actor, &1, opts[:git]))
            |> variables_left(parsed, tenant_id),
          else: results

      SpecRecords.restore_proofs(proofs, tenant_id)

      results =
        if include_settings, do: import_settings(parsed, tenant_id, actor, results), else: results

      # Last: a recipe's check runs among the pipelines and under the
      # settings the import has just written.
      results =
        if include_recipes,
          do: import_recipes(parsed, tenant_id, mode, actor, results),
          else: results

      # After everything an intake's answers and links may name.
      {results, written_requests} =
        IntakeRecords.apply_written(
          results,
          included(parsed, :request_types, opts),
          work(parsed, :requests, opts),
          tenant_id,
          mode,
          work(parsed, :conversation_messages, opts),
          actor
        )

      # Last: a conversation is on a request, a system or a person.
      # A message, file or task names its request by the file's id: the
      # request it is here, created or matched.
      work_opts = [
        mode: mode,
        actor: actor,
        requests:
          IntakeRecords.request_ids(
            work(parsed, :requests, opts),
            included(parsed, :request_types, opts),
            tenant_id
          )
      ]

      results =
        ConversationRecords.apply(
          results,
          work(parsed, :conversation_messages, opts),
          work(parsed, :conversation_files, opts),
          tenant_id,
          work_opts
        )

      # The messages are written: the answers and revisions of a request
      # this import created or updated that were taken from one name the
      # message here.
      results =
        IntakeRecords.link_messages(
          results,
          work(parsed, :requests, opts),
          work_opts[:requests],
          ConversationRecords.message_ids(
            work(parsed, :conversation_messages, opts),
            tenant_id,
            work_opts
          ),
          tenant_id,
          written_requests
        )

      # Alerts (format 25) are on a system; the rules come before them,
      # since an alert names the own rule that raised it, and the Solved
      # before entries, which travel with the alerts, after them, since an
      # entry names alerts.
      results =
        AlertRecords.apply(
          results,
          alert_docs(parsed, :alerts, opts),
          alert_docs(parsed, :alert_rules, opts),
          alert_docs(parsed, :alert_entries, opts),
          tenant_id,
          alert_opts(parsed, mode, opts)
        )

      # Tasks (format 24) come from a request or a system, and after the
      # alerts: a task names the alert it is about.
      results = WorkRecords.apply(results, work(parsed, :work_tasks, opts), tenant_id, work_opts)

      # Specs (format 29) last: a spec names systems, API definitions,
      # pipelines and their tests.
      results =
        SpecRecords.apply(results, included(parsed, :specs, opts), tenant_id,
          mode: mode,
          actor: actor
        )

      # The specs are written: a request that changes one names it here.
      results =
        IntakeRecords.link_specs(
          results,
          work(parsed, :requests, opts),
          work_opts[:requests],
          tenant_id,
          written_requests
        )

      Logger.info("Import completed for tenant #{tenant_id}: #{inspect(results)}")

      {:ok, results}
    end
  end

  # The file's requests (format 22) with what travels with them, their
  # conversations (23) and tasks (24): none when `:include_work` is false.
  defp work(parsed, group, opts),
    do: if(Keyword.get(opts, :include_work, true), do: Map.get(parsed, group, []), else: [])

  # What the import is about to create that an alert, a rule or an entry
  # may name: the systems by their documents, the rest by name.
  defp alert_file(parsed, written_resources, opts) do
    names = fn include, docs, key ->
      if Keyword.get(opts, include, true),
        do: docs |> List.wrap() |> Enum.map(& &1[key]) |> Enum.filter(&is_binary/1),
        else: []
    end

    %{
      systems: Map.get(written_resources, :systems, []),
      environments:
        names.(:include_environments, Map.get(written_resources, :environments), "name"),
      people: names.(:include_people, Map.get(written_resources, :people), "name"),
      clients: names.(:include_clients, Map.get(written_resources, :clients), "display_name"),
      pipelines: names.(:include_pipelines, Map.get(parsed, :pipelines), "name"),
      api_definitions: names.(:include_api_definitions, Map.get(parsed, :api_definitions), "name")
    }
  end

  # The file's alerts and Solved before entries, none when
  # `:include_alerts` is false; its alert rules, none when
  # `:include_alert_rules` is.
  defp alert_docs(parsed, :alert_rules, opts), do: included(parsed, :alert_rules, opts)

  defp alert_docs(parsed, group, opts),
    do: if(Keyword.get(opts, :include_alerts, true), do: Map.get(parsed, group, []), else: [])

  # Who imports (the rules need a tenant admin), and every rule of the
  # file: an alert finds the own rule that raised it through them, also
  # when the rules are left out.
  defp alert_opts(parsed, mode, opts) do
    [mode: mode, actor: opts[:actor], file_rules: Map.get(parsed, :alert_rules, [])]
  end

  # The tests that prove the tenant's scenarios, read only when the
  # import writes pipelines.
  defp proofs_at_stake(parsed, tenant_id, true) do
    if Map.get(parsed, :pipelines, []) == [], do: [], else: SpecRecords.proofs(tenant_id)
  end

  defp proofs_at_stake(_parsed, _tenant_id, false), do: []

  # What the import writes before the specs that a spec may name: the
  # systems and the pipelines by their documents (a pipeline's carry its
  # tests), the API definitions by name, each only when it is written.
  # A release, and Update existing, keep a pipeline's tests the file does
  # not list (`import_pipeline_tests/7`).
  defp spec_file(parsed, written_resources, mode, opts) do
    on? = fn include -> Keyword.get(opts, include, true) end

    %{
      systems: Map.get(written_resources, :systems, []),
      pipelines: if(on?.(:include_pipelines), do: Map.get(parsed, :pipelines, []), else: []),
      api_definitions:
        if(on?.(:include_api_definitions),
          do: for(%{"name" => name} <- Map.get(parsed, :api_definitions, []), do: name),
          else: []
        ),
      keep_tests: Map.has_key?(parsed, :release) or mode == :update_existing
    }
  end

  # The file's request types, none when `:include_request_types` is
  # false; its specs, none when `:include_specs` is.
  defp included(parsed, group, opts) do
    if Keyword.get(opts, :"include_#{group}", true), do: Map.get(parsed, group, []), else: []
  end

  # The groups `:include_request_types`, `:include_work`,
  # `:include_alerts`, `:include_alert_rules` and `:include_specs` govern.
  @work_groups [
    :specs,
    :request_types,
    :requests,
    :conversation_messages,
    :conversation_files,
    :work_tasks,
    :alert_rules,
    :alerts,
    :alert_entries
  ]

  # Those of `@work_groups` the file has entries of, whatever is ticked.
  defp work_groups(parsed) do
    for group <- @work_groups, Map.get(parsed, group, []) != [], do: group
  end

  @resource_includes [
    environments: :include_environments,
    tenant_variables: :include_variables,
    usage_plans: :include_usage_plans,
    trusted_issuers: :include_trusted_issuers,
    reverse_sites: :include_reverse_sites,
    clients: :include_clients,
    systems: :include_systems,
    dismissed_hosts: :include_dismissed_hosts,
    people: :include_people
  ]

  # The groups of `@resource_includes` the file has entries of, in that
  # order.
  defp tenant_resource_groups(parsed) do
    resources = Map.get(parsed, :tenant_resources) || %{}
    for {group, _option} <- @resource_includes, Map.get(resources, group, []) != [], do: group
  end

  # The file's environments, variables, reverse sites and clients, each
  # group dropped whose `:include_*` option is false.
  defp included_resources(parsed, opts) do
    resources = Map.get(parsed, :tenant_resources) || %{}

    Enum.reduce(@resource_includes, resources, fn {group, option}, acc ->
      if Keyword.get(opts, option, true), do: acc, else: Map.delete(acc, group)
    end)
  end

  # A client the import has just created is found by the name a
  # pipeline's step or access block gives it, as one the tenant had is
  # (`to_flow/2`).
  defp remap_new_clients(parsed, %{clients: %{created: created}}, tenant_id)
       when created > 0 do
    users = clients_by_name(parsed.pipelines, tenant_id)
    %{parsed | pipelines: Enum.map(parsed.pipelines, &remap_clients(&1, users))}
  end

  defp remap_new_clients(parsed, _results, _tenant_id), do: parsed

  # `keep_access: true`: a pipeline this tenant has keeps the groups,
  # clients and scopes it has here, whatever the file says. A new one takes
  # the file's: an empty block lets anyone run a pipeline, so landing with
  # none would open one the file restricts. Moving a release between
  # environments then leaves each environment's own users and their access
  # alone.
  @access_keys ~w(access_groups access_clients access_scopes)

  defp keep_access(parsed, _tenant_id, false), do: {:ok, parsed}

  defp keep_access(%{pipelines: [_ | _] = pipelines} = parsed, tenant_id, true) do
    case Ash.read(Pipeline, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        by_id = Map.new(rows, &{to_string(&1.id), &1})
        by_name = Map.new(rows, &{&1.name, &1})

        kept =
          Enum.map(pipelines, fn
            %{} = data ->
              case find_existing(data, by_id, by_name) do
                # New here: the file's access, not none, which would let
                # anyone run it.
                nil ->
                  data

                existing ->
                  data
                  |> Map.delete("access_client_names")
                  |> Map.merge(
                    Map.new(@access_keys, fn key ->
                      {key, Map.get(existing, String.to_existing_atom(key)) || []}
                    end)
                  )
              end

            other ->
              other
          end)

        {:ok, %{parsed | pipelines: kept}}

      {:error, error} ->
        Logger.error(
          "Import: could not read the pipelines of tenant #{tenant_id} to keep their access: " <>
            inspect(error)
        )

        {:error, "could not read this tenant's pipelines to keep their access"}
    end
  end

  defp keep_access(parsed, _tenant_id, true), do: {:ok, parsed}

  # The sections

  # A document pipeline in the shape before the sections (`on_receive`,
  # `on_send`, `continue`: an export older than format 5, or one written by
  # hand) is converted with the migration's rule (`Flow.from_legacy/3`),
  # its host matched against this tenant's reverse sites
  # (`Pipelines.SiteUpstream`). The row it took is kept beside it for the
  # preview's warning (`flow_warnings/1`) and never written.
  @conversion_key "__flow_conversion"

  # The ids of a document pipeline's steps that carried both `settings` and
  # `configuration`, for the preview's warning; never written either.
  @both_keys_key "__settings_and_configuration"

  defp to_flow(%{pipelines: pipelines} = parsed, tenant_id) when is_list(pipelines) do
    pipelines = Enum.map(pipelines, &read_configuration/1)

    # The tenant's sites are read once for the document, and only when a
    # pipeline needs converting.
    sites =
      if Enum.any?(pipelines, &(is_map(&1) and Flow.legacy?(&1))),
        do: tenant_sites(tenant_id),
        else: []

    users = clients_by_name(pipelines, tenant_id)

    %{
      parsed
      | pipelines: Enum.map(pipelines, &(&1 |> pipeline_to_flow(sites) |> remap_clients(users)))
    }
  end

  defp to_flow(parsed, _tenant_id), do: parsed

  # As `SiteUpstream.for_host/3` reads them: none for no tenant, and none
  # when they cannot be read (logged there), which counts as an upstream.
  defp tenant_sites(nil), do: []

  defp tenant_sites(tenant_id) do
    case SiteUpstream.hostnames(tenant_id) do
      {:ok, rows} -> rows
      :error -> []
    end
  end

  defp pipeline_to_flow(%{} = pipeline, sites) do
    if Flow.legacy?(pipeline) do
      upstream? = SiteUpstream.decide(sites, pipeline["host_pattern"])
      converted = Flow.from_legacy(pipeline, upstream?)

      pipeline
      |> Map.drop(["on_receive", "on_send", "continue"])
      |> Map.merge(converted)
      |> Map.put(@conversion_key, conversion_row(converted["implementation"]))
    else
      pipeline
    end
  end

  defp pipeline_to_flow(other, _sites), do: other

  # A step's `configuration` (format version 6) read as the `settings` it is
  # stored as; a document may carry either, whatever version it claims. A
  # step that carries both keeps `configuration`, the current word, and
  # the preview says so (`both_keys_warnings/1`).
  defp read_configuration(%{} = pipeline) do
    both =
      for %{"configuration" => _, "settings" => _} = step <- document_steps(pipeline),
          do: step["id"]

    pipeline
    |> each_flow(fn
      # A step's, a For each's or an around's.
      %{"configuration" => configuration} = node ->
        node |> Map.delete("configuration") |> Map.put("settings", configuration)

      node ->
        node
    end)
    |> then(fn pipeline ->
      if both == [], do: pipeline, else: Map.put(pipeline, @both_keys_key, both)
    end)
  end

  defp read_configuration(other), do: other

  defp each_flow(pipeline, fun) do
    Enum.reduce(Flow.names(), pipeline, fn name, acc ->
      case Map.get(acc, name) do
        nodes when is_list(nodes) ->
          Map.put(acc, name, Node.map_tree(nodes, name, fn node, _path -> fun.(node) end))

        _ ->
          acc
      end
    end)
  end

  # What a Request step's `as_client_name` and an access block's
  # `access_client_names` are looked up in: the ids of all the tenant's
  # clients, all of them by display name (`named`, for an access block)
  # and its clients that pipelines may act as by display name (`granted`, for
  # a Request step). Read only when a pipeline names a user.
  defp clients_by_name(pipelines, tenant_id) do
    if is_binary(tenant_id) and Enum.any?(pipelines, &names_client?/1) do
      users = tenant_clients(tenant_id)

      %{
        ids: MapSet.new(users, &to_string(&1.id)),
        named: Enum.group_by(users, & &1.display_name, &to_string(&1.id)),
        granted:
          tenant_id
          |> Client.granted_clients()
          |> Enum.group_by(& &1.display_name, &to_string(&1.id))
      }
    else
      nil
    end
  end

  defp tenant_client_ids(tenant_id),
    do: tenant_id |> tenant_clients() |> MapSet.new(&to_string(&1.id))

  defp tenant_clients(tenant_id) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :display_name])
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, users} ->
        users

      {:error, error} ->
        Logger.error(
          "Import: could not read the clients of tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  # A Call that lands on nothing: its pipeline is neither in the file nor
  # here under the id or name the file gives it (`remap_call/2`'s two
  # lookups), so it fails when it runs.
  defp unresolved_call_warnings(pipelines, tenant_id) when is_binary(tenant_id) do
    case called_elsewhere(pipelines) do
      [] -> []
      calls -> unresolved_calls(calls, pipelines, tenant_id)
    end
  end

  defp unresolved_call_warnings(_pipelines, _tenant_id), do: []

  defp called_elsewhere(pipelines) do
    in_file = MapSet.new(pipelines, & &1["id"])

    for pipeline <- pipelines,
        %{"settings" => %{"pipeline_id" => id} = settings} = step <- document_steps(pipeline),
        Node.pipeline_step?(step),
        not MapSet.member?(in_file, id) do
      {pipeline["name"], id, settings["pipeline_name"]}
    end
  end

  defp unresolved_calls(calls, pipelines, tenant_id) do
    names = MapSet.new(pipelines, & &1["name"])
    here = tenant_pipeline_refs(tenant_id)

    for {caller, id, name} <- Enum.uniq(calls),
        not (MapSet.member?(here, id) or MapSet.member?(here, name) or
               MapSet.member?(names, name)) do
      "Pipeline #{inspect(caller)} calls #{inspect(name || id)}, which is neither in this " <>
        "file nor here: the call fails until that pipeline is imported"
    end
  end

  defp tenant_pipeline_refs(tenant_id) do
    Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        pipelines |> Enum.flat_map(&[to_string(&1.id), &1.name]) |> MapSet.new()

      {:error, error} ->
        Logger.error("Import: could not read the pipelines of #{tenant_id}: #{inspect(error)}")
        MapSet.new()
    end
  end

  # A step that calls as a client (Request, Anypoint MQ:
  # `PluginRegistry.as_client_plugin_ids/0`, or an Async step) still
  # holding a client id that is not this tenant's: `remap_clients/2`
  # found no single user by the file's name.
  defp unresolved_client_warnings(pipelines, tenant_id) when is_binary(tenant_id) do
    plugins = PluginRegistry.as_client_plugin_ids()

    steps =
      for pipeline <- pipelines,
          %{"settings" => %{"as_client_id" => id} = settings} = step <- document_steps(pipeline),
          user_step?(step, plugins),
          trimmed(id) not in [nil, ""],
          do: {pipeline["name"], trimmed(id), settings["as_client_name"]}

    if steps == [] do
      []
    else
      ids = tenant_client_ids(tenant_id)

      for {pipeline, id, name} <- Enum.uniq(steps), not MapSet.member?(ids, id) do
        "Pipeline #{inspect(pipeline)} acts as client #{inspect(name || id)}, who is not " <>
          "found here: the step fails until it is edited"
      end
    end
  end

  defp unresolved_client_warnings(_pipelines, _tenant_id), do: []

  # An access block still naming a client id that is not this tenant's:
  # `remap_access_users/2` found no single user by the file's name. The
  # block lets no one in by that entry.
  defp unresolved_access_user_warnings(pipelines, tenant_id) when is_binary(tenant_id) do
    entries =
      for %{"access_clients" => [_ | _] = ids} = pipeline <- pipelines,
          id <- ids,
          is_binary(id),
          do: {pipeline["name"], id, get_in(pipeline, ["access_client_names", id])}

    if entries == [] do
      []
    else
      ids = tenant_client_ids(tenant_id)

      for {pipeline, id, name} <- Enum.uniq(entries), not MapSet.member?(ids, id) do
        "Pipeline #{inspect(pipeline)} lets in client #{inspect(name || id)}, who is not " <>
          "found here: the access block refuses that caller until it is edited"
      end
    end
  end

  defp unresolved_access_user_warnings(_pipelines, _tenant_id), do: []

  defp names_client?(%{"access_client_names" => %{} = names}) when map_size(names) > 0,
    do: true

  defp names_client?(%{} = pipeline) do
    pipeline
    |> document_steps()
    |> Enum.any?(&match?(%{"settings" => %{"as_client_name" => _}}, &1))
  end

  defp names_client?(_other), do: false

  # A Request (or other client plugin's) or Async step's `as_client_id`
  # that is none of this tenant's clients re-pointed at its one user that
  # pipelines may act as with the
  # name the export gave (`as_client_name`), so a pipeline moved between
  # tenants acts as the user of the same name. An id the tenant has, granted
  # or not, is kept, as is one no single user's name finds: the step fails
  # `not_found` until it is edited (`ValidateSections` lets an import's
  # users through).
  defp remap_clients(%{} = pipeline, %{ids: ids, granted: granted} = users) do
    plugins = PluginRegistry.as_client_plugin_ids()

    pipeline
    |> remap_access_users(users)
    |> each_flow(fn
      %{"settings" => %{"as_client_name" => name} = settings} = step ->
        case {user_step?(step, plugins), MapSet.member?(ids, trimmed(settings["as_client_id"])),
              Map.get(granted, name)} do
          {true, false, [id]} -> %{step | "settings" => Map.put(settings, "as_client_id", id)}
          _ -> step
        end

      node ->
        node
    end)
  end

  defp remap_clients(pipeline, nil), do: pipeline

  # The steps that name the client they act as: a client plugin's
  # (`PluginRegistry.as_client_plugin_ids/0`) and an Async step.
  defp user_step?(step, plugins) do
    kind = Node.step_kind(step)
    kind == "async" or kind in plugins
  end

  # An access block's client id that is none of this tenant's re-pointed
  # at the one client with the name the export gave it, so a block moved
  # between environments lets in the user of the same name (a system user
  # usually has one name everywhere and a different id in each). An id the
  # tenant has is kept, as is one no single name finds: it lets no one in
  # and the preview says so (`unresolved_access_user_warnings/2`).
  defp remap_access_users(
         %{"access_clients" => [_ | _] = ids, "access_client_names" => %{} = names} =
           pipeline,
         %{ids: known, named: named}
       ) do
    remapped =
      Enum.map(ids, fn id ->
        with false <- MapSet.member?(known, id),
             [new_id] <- Map.get(named, Map.get(names, id)) do
          new_id
        else
          _ -> id
        end
      end)

    %{pipeline | "access_clients" => Enum.uniq(remapped)}
  end

  defp remap_access_users(pipeline, _users), do: pipeline

  defp trimmed(id) when is_binary(id), do: String.trim(id)
  defp trimmed(other), do: other

  # The preview's words for the row `Flow.from_legacy/3` took, read from
  # what it produced, so the two cannot drift apart.
  defp conversion_row([%{"type" => "continue"}]),
    do: "on_receive in Before, a Continue as Implementation, on_send in After"

  defp conversion_row([%{"type" => "upstream"}]),
    do: "on_receive in Before, an Upstream as Implementation, on_send in After"

  defp conversion_row(_own_steps),
    do:
      "on_receive as Implementation (its host reaches a site with no upstream), on_send in After"

  defp flow_warnings(pipelines) do
    for %{@conversion_key => row} = pipeline <- pipelines do
      "Pipeline #{inspect(pipeline["name"])} was exported before pipelines had sections: " <>
        "it imports with #{row}, as the upgrade converts stored pipelines"
    end
  end

  defp both_keys_warnings(pipelines) do
    for %{@both_keys_key => ids} = pipeline <- pipelines, id <- ids do
      "Pipeline #{inspect(pipeline["name"])}: step #{inspect(id)} has both configuration " <>
        "and settings; it imports with its configuration"
    end
  end

  # Parsing

  # A ZIP starts with a local file header, or with the end-of-directory record
  # when it holds no entries. Either signature carries control bytes no YAML
  # document has, so input that starts with one is an archive and nothing
  # else: a refused archive is reported as such and never handed, megabytes
  # of it, to the YAML parser.
  defp parse_input(<<"PK", 3, 4, _::binary>> = data), do: parse_archive(data)
  defp parse_input(<<"PK", 5, 6, _::binary>> = data), do: parse_archive(data)

  # A single file's `files` section (`StepFiles.split_yaml/1`) is read
  # apart, so the module bytes it carries do not count against the YAML
  # limit.
  defp parse_input(data) when is_binary(data) do
    case StepFiles.split_yaml(data) do
      {:error, message} -> {:error, [message]}
      {yaml, files} -> parse_yaml(yaml, files)
    end
  end

  defp parse_input(_), do: {:error, ["Invalid input: expected binary data"]}

  defp parse_yaml(data, _files) when byte_size(data) > @max_yaml_bytes do
    Logger.warning("Import: YAML file refused, #{byte_size(data)} bytes (max #{@max_yaml_bytes})")

    {:error,
     [
       "YAML file too large: at most #{div(@max_yaml_bytes, 1024 * 1024)} MB. " <>
         "Export as a ZIP archive instead, which carries large bodies as separate files."
     ]}
  end

  defp parse_yaml(data, files) do
    case YamlValues.parse(data) do
      {:ok, parsed} ->
        {:ok,
         parsed
         |> with_files(files)
         |> normalize_single()
         |> renamed_schedules()
         |> check_documents()}

      {:error, reason} ->
        Logger.warning("Import: could not parse the uploaded file: #{inspect(reason)}")
        {:error, [yaml_error(reason)]}
    end
  end

  defp with_files(%{} = parsed, [_ | _] = files), do: Map.put(parsed, "files", files)
  defp with_files(parsed, _files), do: parsed

  defp yaml_error(%YamlElixir.ParsingError{line: line, column: column, message: message})
       when is_integer(line) and is_binary(message),
       do: "The file is not valid YAML: line #{line}, column #{column}: #{message}"

  defp yaml_error(_reason), do: "The file is not valid YAML."

  # `Archive.read_files/1` logs its own refusals. A ZIP holding
  # `release.yaml` is a release directory (`ReleaseDirectory`), read back
  # into the single file it was made from.
  defp parse_archive(data) do
    with {:ok, files} <- read_archive(data) do
      if ReleaseDirectory.release?(files) do
        with {:ok, release} <- ReleaseDirectory.read(files) do
          {:ok, release |> normalize_single() |> renamed_schedules() |> check_documents()}
        end
      else
        {:ok, contents} = Archive.parse_files(files)
        {:ok, contents |> normalize_archive() |> renamed_schedules() |> check_documents()}
      end
    end
  end

  defp read_archive(data) do
    case Archive.read_files(data) do
      {:ok, files} -> {:ok, files}
      {:error, reason} -> {:error, [reason]}
    end
  end

  defp normalize_archive(
         %{meta: meta, settings: settings, pipelines: pipelines, tests: tests} = archive
       ) do
    bodies = Map.get(archive, :bodies, %{})

    {tests, test_errors} = documents(tests, "test")
    {pipelines, pipeline_errors} = documents(pipelines, "pipeline")
    {recipes, recipe_errors} = archive |> Map.get(:recipes, []) |> documents("recipe")
    {schemas, schema_errors} = archive |> Map.get(:schemas, []) |> documents("schema")
    schemas = Enum.map(schemas, &read_source(&1, "body"))

    {api_definitions, definition_errors} =
      archive |> Map.get(:api_definitions, []) |> documents("API definition")

    api_definitions = Enum.map(api_definitions, &read_source(&1, "document"))

    {tenant_resources, resource_errors} = tenant_resource_documents(archive)

    {unreadable, resource_records} =
      archive
      |> Map.get(:resource_records, [])
      |> Enum.reverse()
      |> Enum.split_with(&match?({:unreadable, _, _}, &1))

    {resource_records, record_errors} = documents(resource_records, "resource records")

    {request_types, intake_type_errors} =
      archive |> Map.get(:request_types, []) |> Enum.reverse() |> documents("request type")

    {requests, intake_errors} =
      archive |> Map.get(:requests, []) |> Enum.reverse() |> documents("request")

    {conversation_messages, message_errors} =
      archive |> Map.get(:conversation_messages, []) |> Enum.reverse() |> documents("message")

    {conversation_files, file_errors} =
      archive |> Map.get(:conversation_files, []) |> Enum.reverse() |> documents("file")

    {work_tasks, task_errors} =
      archive |> Map.get(:work_tasks, []) |> Enum.reverse() |> documents("task")

    {alerts, alert_errors} =
      archive |> Map.get(:alerts, []) |> Enum.reverse() |> documents("alert")

    {alert_rules, alert_rule_errors} =
      archive |> Map.get(:alert_rules, []) |> Enum.reverse() |> documents("alert rule")

    {alert_entries, alert_entry_errors} =
      archive |> Map.get(:alert_entries, []) |> Enum.reverse() |> documents("alert entry")

    {specs, spec_errors} = archive |> Map.get(:specs, []) |> Enum.reverse() |> documents("spec")

    record_errors =
      Enum.map(unreadable, fn {:unreadable, file, message} ->
        "#{file} is not valid JSON (#{message}); its records were not imported"
      end) ++ record_errors

    old_rule_errors =
      if Map.get(archive, :routing_rules?, false), do: [@routing_rules_refusal], else: []

    old_client_errors =
      if Map.get(archive, :proxy_users?, false),
        do: [Format.pre_client_names_refusal()],
        else: []

    {settings, settings_errors} = settings_document(settings)

    # The entries `Archive` dropped because they are not documents, each
    # by its file.
    not_document_errors =
      archive
      |> Map.get(:not_documents, [])
      |> Enum.sort()
      |> Enum.map(&"#{&1}: it is not a document")

    # Resolve body_ref references in tests using the bodies map from the archive
    resolved_tests =
      Enum.map(tests, fn test -> test |> resolve_body_refs(bodies) |> decode_inline_bodies() end)

    %{
      format_version: format_version(meta),
      settings: settings,
      pipelines: pipelines,
      tests: resolved_tests,
      recipes: recipes,
      schemas: schemas,
      api_definitions: api_definitions,
      tenant_resources: tenant_resources,
      resource_records: resource_records,
      request_types: request_types,
      requests: requests,
      conversation_messages: conversation_messages,
      conversation_files: conversation_files,
      work_tasks: work_tasks,
      alerts: alerts,
      alert_rules: alert_rules,
      alert_entries: alert_entries,
      specs: specs,
      requires: if(is_map(meta), do: meta["requires"]),
      errors:
        old_rule_errors ++
          old_client_errors ++
          test_errors ++
          pipeline_errors ++
          recipe_errors ++
          schema_errors ++
          definition_errors ++
          resource_errors ++
          record_errors ++
          intake_type_errors ++
          intake_errors ++
          message_errors ++
          file_errors ++
          task_errors ++
          alert_errors ++
          alert_rule_errors ++
          alert_entry_errors ++
          spec_errors ++
          not_document_errors ++
          settings_errors
    }
    |> carry_files(StepFiles.from_entries(Map.get(archive, :files, %{})))
  end

  # Each group's entries (`TenantResources`, format 17), checked as the
  # other groups' are.
  defp tenant_resource_documents(archive) do
    resources = Map.get(archive, :tenant_resources, %{})

    Enum.reduce(TenantResources.groups(), {%{}, []}, fn group, {docs, errors} ->
      kind =
        group
        |> TenantResources.directory()
        |> String.replace("_", " ")
        |> String.trim_trailing("s")

      {kept, group_errors} = resources |> Map.get(group, []) |> Enum.reverse() |> documents(kind)
      {Map.put(docs, group, kept), errors ++ group_errors}
    end)
  end

  # YAML carries whatever the author wrote. An archive entry that parses to a
  # scalar or a list is not a document, and indexing it with a string key
  # raised straight out of the preview — a 500 on the API, a dead LiveView on
  # the page, for a file the user could have been told about. The same goes
  # for a `meta.yaml` or `settings.yaml` that is not an object.
  defp documents(nil, _kind), do: {[], []}

  defp documents(entries, kind) when is_list(entries) do
    {kept, errors} =
      Enum.reduce(entries, {[], []}, fn entry, {kept, errors} ->
        if is_map(entry) do
          {[entry | kept], errors}
        else
          {kept, [malformed_error(kind, entry) | errors]}
        end
      end)

    {Enum.reverse(kept), Enum.reverse(errors)}
  end

  defp documents(entries, kind), do: {[], [malformed_error("#{kind} list", entries)]}

  # A schema's or definition's text (`source`, format 14) read into the map
  # beside it (`body`, `document`), which the checks and the lent schemas
  # read; a text that does not read leaves `source_error` for them.
  defp read_source(%{"source" => source} = data, field) when is_binary(source) do
    case YamlSource.read(source) do
      {:ok, value, yaml} -> data |> Map.put(field, value) |> Map.put("source", yaml)
      {:error, message} -> data |> Map.delete(field) |> Map.put("source_error", message)
    end
  end

  defp read_source(data, _field), do: data

  defp settings_document(nil), do: {nil, []}
  defp settings_document(settings) when is_map(settings), do: {settings, []}
  defp settings_document(other), do: {nil, [malformed_error("tenant settings", other)]}

  defp format_version(meta) when is_map(meta), do: meta["format_version"] || 1
  defp format_version(_meta), do: 1

  defp malformed_error(kind, entry),
    do: "Malformed #{kind} entry: expected an object, got #{describe(entry)}"

  defp describe(value), do: inspect(value, limit: 3, printable_limit: 60)

  # A field the resource reads as an atom must arrive as a string:
  # `type: 1` reached `String.to_existing_atom/1`, which has no clause for it,
  # and raised rather than answering. Both parse paths end here.
  # A file exported while triggers were called schedules: a pipeline's
  # `schedules` are its `triggers`, a `consume` mode is `source`, and the
  # settings' `schedules` group with its `max_scheduled_runs` is `triggers`
  # with `max_trigger_runs`. A file that has the new keys is left as it is.
  defp renamed_schedules(%{pipelines: pipelines} = parsed) do
    %{
      parsed
      | pipelines: Enum.map(pipelines, &renamed_pipeline_schedules/1),
        settings: renamed_settings_schedules(parsed.settings)
    }
  end

  defp renamed_pipeline_schedules(%{"schedules" => docs} = pipeline)
       when not is_map_key(pipeline, "triggers") do
    pipeline
    |> Map.delete("schedules")
    |> Map.put("triggers", Enum.map(List.wrap(docs), &renamed_mode/1))
  end

  defp renamed_pipeline_schedules(pipeline), do: pipeline

  defp renamed_mode(%{"mode" => "consume"} = doc), do: %{doc | "mode" => "source"}
  defp renamed_mode(doc), do: doc

  defp renamed_settings_schedules(%{"schedules" => group} = settings)
       when not is_map_key(settings, "triggers") do
    group =
      case group do
        %{"max_scheduled_runs" => runs} = old ->
          old |> Map.delete("max_scheduled_runs") |> Map.put("max_trigger_runs", runs)

        other ->
          other
      end

    settings |> Map.delete("schedules") |> Map.put("triggers", group)
  end

  defp renamed_settings_schedules(settings), do: settings

  defp check_documents(%{tests: tests} = parsed) do
    %{parsed | errors: parsed.errors ++ Enum.flat_map(tests, &test_document_errors/1)}
  end

  defp test_document_errors(%{"type" => type} = data)
       when not is_nil(type) and not is_binary(type) do
    ["Test #{inspect(data["name"])}: type must be a string, got #{describe(type)}"]
  end

  defp test_document_errors(_data), do: []

  defp resolve_body_refs(test, bodies) when is_map(test) and map_size(bodies) > 0 do
    test
    |> resolve_body_ref("response", bodies)
    |> resolve_body_ref("request", bodies)
  end

  defp resolve_body_refs(test, _bodies), do: test

  defp resolve_body_ref(test, section, bodies) do
    case test do
      %{^section => %{"body" => %{"body_ref" => "sha256:" <> hash}} = section_map} ->
        case Map.get(bodies, hash) do
          nil ->
            Logger.warning(
              "Body reference sha256:#{hash} not found in archive for test #{inspect(test["name"])} (#{section})"
            )

            test

          body_data ->
            Map.put(test, section, Map.put(section_map, "body", body_data))
        end

      _ ->
        test
    end
  end

  # A single-file export inlines a binary body base64-encoded (there is no
  # sidecar to reference). Decode it here so every later step — the preview's
  # body comparison, the param builders — sees the same raw bytes an archive
  # delivers, marked "binary". A body that is not valid base64 is replaced by
  # an unresolved marker: the preview reports it and the import leaves the
  # record's body alone, like an archive whose bodies/ entry is missing.
  defp decode_inline_bodies(test) when is_map(test) do
    Enum.reduce(["response", "request"], test, fn section, acc ->
      case acc do
        %{^section => %{"body_encoding" => "base64", "body" => encoded} = section_map}
        when is_binary(encoded) ->
          case Base.decode64(encoded, ignore: :whitespace) do
            {:ok, body} ->
              Map.put(acc, section, %{section_map | "body" => body, "body_encoding" => "binary"})

            :error ->
              Logger.warning(
                "Invalid base64 #{section} body for test #{inspect(test["name"])} — importing without it"
              )

              Map.put(acc, section, %{section_map | "body" => %{"body_ref" => "invalid base64"}})
          end

        _ ->
          acc
      end
    end)
  end

  defp decode_inline_bodies(test), do: test

  defp normalize_single(%{"resource_type" => "test"} = data) do
    %{
      format_version: data["format_version"] || 1,
      settings: nil,
      pipelines: [],
      tests: [decode_inline_bodies(data)],
      recipes: [],
      schemas: [],
      errors: []
    }
  end

  defp normalize_single(%{"resource_type" => "pipeline"} = data) do
    %{
      format_version: data["format_version"] || 1,
      settings: nil,
      pipelines: [Map.drop(data, ["requires", "files"])],
      tests: [],
      recipes: [],
      schemas: [],
      requires: data["requires"],
      errors: []
    }
    |> carry_files(StepFiles.from_doc(data["files"]))
  end

  # A release carries the schemas and API definitions its pipelines refer
  # to (`ReleaseClosure`), read as an archive's are.
  defp normalize_single(%{"resource_type" => "pipeline_release"} = data) do
    {schemas, schema_errors} = documents(data["schemas"], "schema")
    {definitions, definition_errors} = documents(data["api_definitions"], "API definition")

    %{
      format_version: data["format_version"] || 1,
      settings: nil,
      pipelines: List.wrap(data["pipelines"]),
      tests: [],
      recipes: [],
      schemas: Enum.map(schemas, &read_source(&1, "body")),
      api_definitions: Enum.map(definitions, &read_source(&1, "document")),
      release:
        Map.take(data, [
          "name",
          "note",
          "number",
          "version",
          "source",
          "exported_at",
          "api_versions"
        ]),
      requires: data["requires"],
      errors: schema_errors ++ definition_errors
    }
    |> carry_files(StepFiles.from_doc(data["files"]))
  end

  # One recipe, schema or API definition as a file of its own (an
  # archive's `recipes/`, `schemas/` or `api_definitions/` entry taken out
  # of it): read as the archive's entry is.
  defp normalize_single(%{"resource_type" => "recipe"} = data),
    do: single_document(data, :recipes, data)

  defp normalize_single(%{"resource_type" => "schema"} = data),
    do: single_document(data, :schemas, read_source(data, "body"))

  defp normalize_single(%{"resource_type" => "api_definition"} = data),
    do: single_document(data, :api_definitions, read_source(data, "document"))

  # A spec (`SpecRecords.document/1`), as an archive's `specs/` entry.
  defp normalize_single(%{"resource_type" => "spec"} = data),
    do: single_document(data, :specs, Map.drop(data, ["format_version", "resource_type"]))

  # Routing rules were replaced by pipelines without a compatibility layer.
  # An export written before that is named as such rather than reported as
  # an unknown document.
  defp normalize_single(%{"resource_type" => "routing_rule"} = data) do
    Logger.warning("Import: refused a routing_rule document written before pipelines")

    %{
      format_version: data["format_version"] || 1,
      settings: nil,
      pipelines: [],
      tests: [],
      recipes: [],
      schemas: [],
      errors: [@routing_rules_refusal]
    }
  end

  # One resource's records (`ResourceRecords`), as a file of its own.
  defp normalize_single(%{"resource_type" => "resource_records"} = data) do
    %{
      format_version: data["format_version"] || 1,
      settings: nil,
      pipelines: [],
      tests: [],
      recipes: [],
      schemas: [],
      resource_records: [data],
      errors: []
    }
  end

  defp normalize_single(%{"resource_type" => "tenant_settings"} = data) do
    %{
      format_version: data["format_version"] || 1,
      settings: data,
      pipelines: [],
      tests: [],
      recipes: [],
      schemas: [],
      errors: []
    }
  end

  # A single-file import with no recognised resource_type used to import as
  # nothing at all and preview as "everything is up to date"; it is an error
  # the preview shows and apply refuses.
  defp normalize_single(data) when is_map(data) do
    %{
      format_version: data["format_version"] || 1,
      settings: nil,
      pipelines: [],
      tests: [],
      recipes: [],
      schemas: [],
      errors: [unrecognised_error(data["resource_type"])]
    }
  end

  defp normalize_single(_data) do
    %{
      format_version: 1,
      settings: nil,
      pipelines: [],
      tests: [],
      recipes: [],
      schemas: [],
      errors: [unrecognised_error(nil)]
    }
  end

  defp single_document(data, group, document) do
    Map.put(
      %{
        format_version: data["format_version"] || 1,
        settings: nil,
        pipelines: [],
        tests: [],
        recipes: [],
        schemas: [],
        errors: []
      },
      group,
      [document]
    )
  end

  # The files the document carries (`StepFiles`), and the errors of
  # reading them.
  defp carry_files(parsed, {carried, errors}),
    do: parsed |> Map.put(:carried_files, carried) |> Map.update!(:errors, &(&1 ++ errors))

  defp unrecognised_error(nil),
    do:
      "Unrecognised file: expected a test, pipeline, pipeline_release, recipe, schema, " <>
        "api_definition, spec, resource_records or tenant_settings export"

  defp unrecognised_error(type),
    do:
      "Unknown resource_type #{inspect(type)}: expected test, pipeline, pipeline_release, " <>
        "recipe, schema, api_definition, spec, resource_records or tenant_settings"

  defp require_release(parsed, opts) do
    cond do
      not Keyword.get(opts, :release_only, false) -> :ok
      is_map(parsed[:release]) -> :ok
      true -> refuse_not_release()
    end
  end

  defp refuse_not_release do
    Logger.warning(
      "Import: refused a document that is not a release where only a release may land"
    )

    {:error, ["Only a release (resource_type pipeline_release) can be imported here."]}
  end

  defp refuse_unrecognised(%{errors: []}), do: :ok
  defp refuse_unrecognised(%{errors: errors}), do: {:error, errors}

  # Validation

  # An older document upgraded to the current format (`Format.migrate/2`).
  defp migrate_format(parsed, version) do
    case Format.migrate(parsed, version) do
      {:ok, migrated} -> {:ok, migrated}
      {:error, message} -> {:error, [message]}
    end
  end

  defp validate_format_version(%{format_version: version}) do
    case Format.validate_version(%{"format_version" => version}) do
      {:ok, v} -> {:ok, v}
      {:error, msg} -> {:error, [msg]}
    end
  end

  defp build_preview(parsed, tenant_id, opts) do
    mode = Keyword.get(opts, :mode, :create_only)
    errors = []
    warnings = []

    # Check tests
    scope = MaskingAccess.scope(opts[:actor], tenant_id)

    {test_summary, test_changes, test_errors} =
      preview_tests(parsed.tests, tenant_id, mode, scope, Keyword.put(opts, :lent, lent(parsed)))

    refused = context_refusals(parsed.pipelines, tenant_id)

    {pipeline_summary, pipeline_changes, pipeline_errors} =
      preview_pipelines(parsed.pipelines, tenant_id, mode, opts[:actor], refused)

    # The files the pipelines pin: stored here, carried by the file
    # (checked as an upload is, without compiling), or missing.
    {step_files, file_errors} =
      StepFiles.preview(parsed.pipelines, Map.get(parsed, :carried_files, %{}), tenant_id)

    settings_summary =
      if parsed.settings, do: %{update: 1}, else: %{update: 0}

    {recipe_summary, recipe_changes, recipe_errors, recipe_warnings} =
      preview_recipes(Map.get(parsed, :recipes, []), tenant_id, mode)

    {schema_summary, schema_changes, schema_errors, schema_warnings} =
      preview_schemas(Map.get(parsed, :schemas, []), tenant_id, mode)

    file_schema_names = parsed |> Map.get(:schemas, []) |> Enum.map(&schema_name/1)

    # The clients the import writes before the definitions: a scope
    # holder of one of their names is found by apply. An actor who may not
    # read clients is told neither which holders are found nor, since
    # `TenantResources` writes none of the file's clients for them, that
    # the file's count as here.
    reads_clients? = TenantResources.reads_clients?(opts[:actor], tenant_id)

    definition_opts = [
      reads_clients: reads_clients?,
      file_clients:
        if(reads_clients?,
          do:
            for(
              %{"display_name" => name} <- Map.get(included_resources(parsed, opts), :clients, []),
              is_binary(name),
              do: name
            ),
          else: []
        )
    ]

    {definition_summary, definition_changes, definition_errors, definition_warnings} =
      ApiDefinitionImport.preview(
        Map.get(parsed, :api_definitions, []),
        file_schema_names,
        tenant_id,
        mode,
        definition_opts
      )

    # Environments, variables, reverse sites and clients (format 17).
    {resource_summary, resource_changes, resource_errors, resource_warnings, secrets} =
      parsed
      |> included_resources(opts)
      |> TenantResources.preview(tenant_id, mode,
        secrets: Keyword.get(opts, :secrets) || %{},
        actor: opts[:actor]
      )

    # The resource packages' records (format 18): a count per resource, and
    # a refused entry for each file this build cannot take.
    {record_summary, record_changes, record_warnings} =
      if Keyword.get(opts, :include_resources, true),
        do: ResourceRecords.preview(Map.get(parsed, :resource_records, []), tenant_id, mode),
        else: {%{}, [], []}

    # Intake types and requests (format 22).
    {intake_summary, intake_changes, intake_errors, intake_warnings} =
      IntakeRecords.preview(
        included(parsed, :request_types, opts),
        work(parsed, :requests, opts),
        tenant_id,
        mode,
        work(parsed, :conversation_messages, opts),
        opts[:actor]
      )

    # The requests of the file the tenant already has, by the file's id:
    # what is on them is compared with what the tenant holds.
    work_opts = [
      mode: mode,
      actor: opts[:actor],
      requests:
        IntakeRecords.request_ids(
          work(parsed, :requests, opts),
          included(parsed, :request_types, opts),
          tenant_id
        )
    ]

    # The systems and people the import writes: one the file carries but
    # the page leaves out is not there for a message, task or alert to
    # land on, so it does not count as found.
    written_resources = included_resources(parsed, opts)

    # Conversations (format 22): a message or file that cannot be placed
    # is a warning, since the rest of the import stands without it.
    {conversation_summary, conversation_changes, conversation_warnings} =
      ConversationRecords.preview(
        work(parsed, :conversation_messages, opts),
        work(parsed, :conversation_files, opts),
        tenant_id,
        %{
          requests: work(parsed, :requests, opts),
          systems: Map.get(written_resources, :systems, []),
          people: Map.get(written_resources, :people, [])
        },
        work_opts
      )

    # Tasks (format 23): one that cannot be placed is a warning, likewise.
    {task_summary, task_changes, task_warnings} =
      WorkRecords.preview(
        work(parsed, :work_tasks, opts),
        tenant_id,
        %{
          requests: work(parsed, :requests, opts),
          systems: Map.get(written_resources, :systems, []),
          alerts: alert_docs(parsed, :alerts, opts)
        },
        work_opts
      )

    # Alerts, the rules' settings and the Solved before entries (format
    # 24): one that cannot be placed is a warning, likewise.
    {alert_summary, alert_changes, alert_warnings} =
      AlertRecords.preview(
        alert_docs(parsed, :alerts, opts),
        alert_docs(parsed, :alert_rules, opts),
        alert_docs(parsed, :alert_entries, opts),
        tenant_id,
        alert_file(parsed, written_resources, opts),
        alert_opts(parsed, mode, opts)
      )

    # Specs (format 29): a link or a test that cannot be placed is a
    # warning, likewise, and the spec is written without it.
    {spec_summary, spec_changes, spec_warnings} =
      SpecRecords.preview(
        included(parsed, :specs, opts),
        tenant_id,
        spec_file(parsed, written_resources, mode, opts),
        mode: mode,
        actor: opts[:actor]
      )

    # What the page left out is still listed, marked `left_out: true`, so
    # that it can be ticked back in; it is not counted and none of its
    # errors stand in the way.
    left_out = Map.get(parsed, :left_out, %{schemas: [], api_definitions: []})

    schema_changes =
      listed(schema_changes, left_out.schemas, &preview_schemas(&1, tenant_id, mode))

    definition_changes =
      listed(
        definition_changes,
        left_out.api_definitions,
        &ApiDefinitionImport.preview(&1, file_schema_names, tenant_id, mode, definition_opts)
      )

    errors =
      errors ++
        parsed.errors ++
        resource_errors ++
        schema_errors ++
        definition_errors ++
        test_errors ++
        written_pipeline_errors(pipeline_errors ++ file_errors, opts) ++
        recipe_errors ++ intake_errors ++ context_read_errors(refused)

    changes =
      resource_changes ++
        record_changes ++
        schema_changes ++
        definition_changes ++
        test_changes ++
        pipeline_changes ++
        recipe_changes ++
        intake_changes ++
        conversation_changes ++ task_changes ++ alert_changes ++ spec_changes

    warnings =
      warnings ++
        probe_skip_warnings(parsed.tests) ++
        environment_warnings(
          parsed.tests,
          Map.get(written_resources, :environments, []),
          tenant_id
        ) ++
        flow_warnings(parsed.pipelines) ++
        both_keys_warnings(parsed.pipelines) ++
        unknown_plugin_warnings(parsed.pipelines) ++
        unresolved_call_warnings(parsed.pipelines, tenant_id) ++
        unresolved_client_warnings(parsed.pipelines, tenant_id) ++
        unresolved_access_user_warnings(parsed.pipelines, tenant_id) ++
        landing_warnings(pipeline_changes) ++
        removal_warnings(parsed, tenant_id, mode, opts) ++
        recipe_warnings ++
        resource_warnings ++
        record_warnings ++
        schema_warnings ++
        definition_warnings ++
        intake_warnings ++
        conversation_warnings ++
        task_warnings ++
        alert_warnings ++
        spec_warnings ++
        switch_warnings(parsed.settings)

    preview = %{
      format_version: parsed.format_version,
      valid: errors == [],
      errors: errors,
      warnings: warnings,
      mode: mode,
      summary:
        resource_summary
        |> Map.merge(intake_summary)
        |> Map.merge(conversation_summary)
        |> Map.merge(task_summary)
        |> Map.merge(alert_summary)
        |> Map.merge(spec_summary)
        |> Map.merge(%{
          tests: test_summary,
          pipelines: pipeline_summary,
          recipes: recipe_summary,
          schemas: schema_summary,
          api_definitions: definition_summary,
          settings: settings_summary,
          resources: record_summary
        }),
      changes: changes,
      # The environments, variables, reverse sites and clients the file
      # carries, whatever is ticked: the page's Include box for each.
      tenant_resource_groups: tenant_resource_groups(parsed),
      # Likewise the request types and what travels with the requests
      # (conversations, tasks, alerts, Solved before entries): the page's
      # Request types and Requests and tasks boxes.
      work_groups: work_groups(parsed),
      # The secret variables the file names (`TenantResources.preview/4`):
      # whether each has a value here or among `:secrets`.
      secrets: secrets,
      # The files the pipelines' steps pin (`StepFiles.preview/3`):
      # `new?` for one the import stores.
      files: step_files,
      # What the pipelines need of the tenant's variables, against it now:
      # the wizard's forms (`VariableManifest.check/3`).
      variables: variable_items(parsed, tenant_id),
      unseen_variables: variable_manifest(parsed).unseen,
      # The whole block, what is left out included: the page ticks it
      # there and must be able to untick it.
      settings_changes:
        settings_changes(Map.get(parsed, :all_settings, parsed.settings), tenant_id)
    }

    {:ok, preview}
  end

  # The pipelines' errors, none when the import leaves them out: they are
  # still previewed (`drop_groups_left_out/2`), but not written.
  defp written_pipeline_errors(errors, opts),
    do: if(Keyword.get(opts, :include_pipelines, true), do: errors, else: [])

  # The kept entries' changes, then the left-out entries' (read by
  # `preview`, which answers as `preview_schemas/3` does), each marked and
  # keyed by its name.
  defp listed(changes, left_out, preview) do
    {_summary, out_changes, _errors, _warnings} = preview.(left_out)
    mark_left_out(changes, false) ++ mark_left_out(out_changes, true)
  end

  defp mark_left_out(changes, left_out?),
    do: Enum.map(changes, &Map.merge(&1, %{key: &1.name, left_out: left_out?}))

  # A test the page leaves out (`:leave_out_tests`) is still listed, marked
  # `left_out: true`, so that it can be ticked back in; it is not counted
  # and none of its errors stand in the way.
  defp preview_tests(tests, tenant_id, mode, scope, opts) do
    tests = local_environments(tests, tenant_id)
    leave_out = MapSet.new(Keyword.get(opts, :leave_out_tests, []))
    lent = Keyword.get(opts, :lent, %{})

    existing =
      case tenant_tests(tenant_id) do
        {:ok, existing} -> existing
        # Logged by `tenant_tests/1`.
        {:error, _logged} -> []
      end

    matched = match_tests(tests, existing)
    keys = test_keys(tests, matched)

    {summary, changes, errors} =
      [tests, keys, matched]
      |> Enum.zip()
      |> Enum.reduce({%{create: 0, update: 0, skip: 0}, [], []}, fn {test_data, key, existing},
                                                                    {sum, ch, errs} ->
        {count, change, own_errors} = preview_test(test_data, existing, mode, scope)
        own_errors = assertion_schema_errors(test_data, count, tenant_id, lent) ++ own_errors

        if test_data["name"] != nil and key in leave_out do
          change = change && Map.merge(change, %{key: key, left_out: true})
          {sum, List.wrap(change) ++ ch, errs}
        else
          sum = if count, do: Map.update!(sum, count, &(&1 + 1)), else: sum
          change = change && Map.merge(change, %{key: key, left_out: false})
          {sum, List.wrap(change) ++ ch, own_errors ++ errs}
        end
      end)

    {summary, Enum.reverse(changes), Enum.reverse(errors)}
  end

  # One test of the file: what it counts as (`:create`, `:update`, `:skip`
  # or nil), its change for the list (or nil) and its errors, last first.
  defp preview_test(test_data, existing, mode, scope) do
    name = test_data["name"]

    errs =
      []
      |> then(&unresolved_body_errors(test_data, &1))
      |> then(&masked_create_errors(test_data, existing, &1))
      |> then(&status_code_errors(test_data, existing, mode, &1))

    cond do
      name == nil ->
        {nil, nil, ["Test missing required field: name" | errs]}

      # Probes are unfinished and flagged off: the import skips them.
      probe_refused?(test_data) ->
        {:skip, nil, errs}

      # `:create_only` leaves a record the tenant already has exactly as
      # it is, so there is nothing to show a diff of.
      existing != nil and mode == :create_only ->
        {:skip, nil, errs}

      existing != nil ->
        # The diff shows what is stored, so it is taken against the test
        # as this caller may read it. A file exported masked then
        # compares equal where its mask tokens stand for stored values.
        diff = compute_test_diff(test_data, TestMasking.mask(existing, scope), mode, scope)

        if map_size(diff) == 0,
          do: {:skip, nil, errs},
          else: {:update, %{resource_type: "test", name: name, action: :update, diff: diff}, errs}

      true ->
        {:create, %{resource_type: "test", name: name, action: :create, diff: %{}}, errs}
    end
  end

  # A test the import would write whose json_schema assertions name a
  # schema neither the tenant nor the file holds: its save would be refused
  # (`Testing.Validations.AssertionSchemas`), so the preview says so first.
  # The file's schemas are lent, as to its pipelines (`lent/1`).
  defp assertion_schema_errors(test_data, count, tenant_id, lent)
       when count in [:create, :update] do
    test_data
    |> Map.get("assertions")
    |> AssertionSchemas.save_errors(tenant_id, lent)
    |> Enum.map(&"Test #{inspect(test_data["name"])}: #{&1}")
  end

  defp assertion_schema_errors(_test_data, _count, _tenant_id, _lent), do: []

  # The file's schemas by name, as the import would have them (those left
  # out are already off the file), for a save check that runs before any
  # is written. A schema whose text did not read lends nothing: its own
  # refusal says why.
  defp lent(parsed) do
    for %{"name" => name, "body" => body} <- Map.get(parsed, :schemas, []),
        is_binary(name) and is_map(body),
        into: %{},
        do: {name, body}
  end

  # A body that is still a reference map after resolution cannot be imported:
  # the archive's bodies/ entry is missing, a single-file export carries a
  # body_ref it has no sidecar for, or the base64 did not decode. Say so in
  # the preview instead of landing the test without its body.
  defp unresolved_body_errors(test_data, errs) do
    Enum.reduce(["response", "request"], errs, fn section, acc ->
      case get_in(test_data, [section, "body"]) do
        %{"body_ref" => ref} ->
          [
            "Test #{inspect(test_data["name"])}: #{section} body #{inspect(ref)} cannot be resolved " <>
              "(use the ZIP export for bodies stored outside the file)"
            | acc
          ]

        _ ->
          acc
      end
    end)
  end

  @mask_value Defaults.mask_value()

  # A masked document (`"masked" => true`, see `Alternera.ExportImport.Exporter`)
  # creating a brand new test — no existing test to restore a mask token's
  # stored value from — is refused at apply time by
  # `Alternera.Testing.TestMasking.restore/5`, the same way it is for any
  # other caller writing a masked value with nothing stored. Say so in the
  # preview too, before the user applies the import and finds out from a
  # `failed` count.
  #
  # An update (`existing != nil`) is not checked here: whether a mask token
  # would be refused there depends on whether it matches the CURRENT stored
  # value's masked form, which needs the tenant's real mask lists to answer —
  # exactly what `TestMasking.restore/5` already computes at apply time. This
  # only catches the unconditional case: creating from a masked document
  # never has a stored value to fall back on, whatever the tenant's lists say.
  defp masked_create_errors(%{"masked" => true} = test_data, nil, errs) do
    case masked_field_names(test_data) do
      [] ->
        errs

      fields ->
        [
          "Test #{inspect(test_data["name"])}: masked and there is no existing test to " <>
            "restore its stored value from (#{Enum.join(fields, ", ")}) — creating it will fail"
          | errs
        ]
    end
  end

  defp masked_create_errors(_test_data, _existing, errs), do: errs

  @masked_scan_sections [
    {["response", "headers"], "response headers"},
    {["response", "body"], "response body"},
    {["request", "headers"], "request headers"},
    {["request", "body"], "request body"},
    {["request", "query_params"], "query params"},
    {["probe", "target_url"], "target URL"}
  ]

  defp masked_field_names(test_data) do
    section_hits =
      for {path, label} <- @masked_scan_sections,
          contains_mask_token?(get_in(test_data, path)),
          do: label

    extra_hits =
      for key <- ["conditions", "assertions"],
          contains_mask_token?(Map.get(test_data, key)),
          do: key

    section_hits ++ extra_hits
  end

  defp contains_mask_token?(text) when is_binary(text), do: String.contains?(text, @mask_value)

  defp contains_mask_token?(%{} = map) when not is_struct(map),
    do: Enum.any?(map, fn {_key, value} -> contains_mask_token?(value) end)

  defp contains_mask_token?(list) when is_list(list), do: Enum.any?(list, &contains_mask_token?/1)
  defp contains_mask_token?(_other), do: false

  defp preview_pipelines(pipelines, tenant_id, mode, actor, refused) do
    summary = %{create: 0, update: 0, skip: 0}
    changes = []
    errors = []

    existing_pipelines =
      case Ash.read(Pipeline, authorize?: false, tenant: tenant_id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Failed to read existing pipelines for preview: #{inspect(error)}")
          []
      end

    existing_by_id = Map.new(existing_pipelines, fn r -> {r.id, r} end)

    existing_by_name =
      Map.new(existing_pipelines, fn r -> {r.name, r} end)

    {summary, changes, errors} =
      Enum.reduce(pipelines, {summary, changes, errors}, fn pipeline_data, {sum, ch, errs} ->
        name = pipeline_data["name"]
        existing = find_existing(pipeline_data, existing_by_id, existing_by_name)

        cond do
          name == nil ->
            {sum, ch, ["Pipeline missing required field: name" | errs]}

          existing != nil and mode == :create_only ->
            {%{sum | skip: sum.skip + 1}, ch, errs}

          # Refused for its context reads: `context_read_errors/1` says why.
          is_map_key(refused, name) ->
            {sum, ch, errs}

          true ->
            case save_check(existing, pipeline_data, tenant_id, mode, actor) do
              {:ok, landing} ->
                existing
                |> preview_pipeline_change(pipeline_data, mode, {sum, ch, errs})
                |> with_landing(landing)

              {:error, messages} ->
                {sum, ch, Enum.reverse(messages, errs)}
            end
        end
      end)

    {summary, Enum.reverse(changes), Enum.reverse(errors)}
  end

  defp preview_pipeline_change(nil, pipeline_data, _mode, {sum, ch, errs}) do
    change = %{resource_type: "pipeline", name: pipeline_data["name"], action: :create, diff: %{}}
    {%{sum | create: sum.create + 1}, [change | ch], errs}
  end

  defp preview_pipeline_change(existing, pipeline_data, mode, {sum, ch, errs}) do
    diff = compute_pipeline_diff(pipeline_data, existing, mode)

    if map_size(diff) == 0 do
      {%{sum | skip: sum.skip + 1}, ch, errs}
    else
      change = %{
        resource_type: "pipeline",
        name: pipeline_data["name"],
        action: :update,
        diff: diff
      }

      {%{sum | update: sum.update + 1}, [change | ch], errs}
    end
  end

  # The save check runs while the changeset is built (`ValidateSections`
  # and its siblings are changes, not hooks). The preview builds the
  # changeset Apply would write and reads its errors without submitting
  # it, so it learns whether Apply would refuse the pipeline and writes
  # nothing. Calls are not remapped here: under the import context the
  # save check does not read the callee (`pipeline_import_opts/1`).
  #
  # A pipeline that breaks one of the tenant's refusing conventions is not
  # refused under the import's context: it lands disabled, and the change
  # carries what the convention caught (`ValidateSections.landing_key/0`)
  # for the preview's warnings (`landing_warnings/1`).
  defp save_check(existing, pipeline_data, tenant_id, mode, actor) do
    case pipeline_changeset(existing, pipeline_data, tenant_id, actor, mode) do
      %Ash.Changeset{valid?: true} = changeset ->
        {:ok, Map.get(changeset.context, ValidateSections.landing_key(), [])}

      changeset ->
        Logger.warning(
          "Import preview: pipeline #{inspect(pipeline_data["name"])} would be refused: " <>
            inspect(changeset.errors)
        )

        {:error, ["Pipeline #{inspect(pipeline_data["name"])}: #{one_line(changeset)}"]}
    end
  end

  # A convention only catches what the write sets, so a pipeline it lands
  # disabled is always a create or a change, never a skip.
  defp with_landing(acc, []), do: acc

  defp with_landing({sum, [change | ch], errs}, landing),
    do: {sum, [Map.put(change, :landing, landing) | ch], errs}

  defp save_check_errors(existing, pipeline_data, tenant_id, mode, actor) do
    case save_check(existing, pipeline_data, tenant_id, mode, actor) do
      {:ok, _landing} -> []
      {:error, messages} -> messages
    end
  end

  defp landing_warnings(changes) do
    for %{resource_type: "pipeline", landing: [_ | _] = caught, name: name} <- changes do
      landing_message(name, caught)
    end
  end

  @doc false
  def landing_message(name, caught) do
    "Pipeline #{inspect(name)} breaks this tenant's conventions and lands disabled: " <>
      Enum.join(caught, "; ")
  end

  # `test_params/1` and `pipeline_params/1` read the document as stated: nil for
  # every field it does not mention. What happens to those nils is the mode's
  # decision. A create and an overwrite (`:overwrite_all`) fill them from the
  # defaults below, so the record becomes the document; a merge
  # (`:update_existing`) drops them, so the record keeps its own value for
  # anything the document is silent about. The defaults mirror the resource's
  # attribute defaults (which Ash applies on create only) plus the importer's
  # own 200 for a missing status code.
  #
  # The preview reads the same two maps, so that what it shows and what Apply
  # writes come from one place.

  @test_defaults %{
    type: :mock,
    priority: 100,
    enabled: true,
    conditions: %{},
    assertions: %{},
    labels: %{},
    similarity_config: %{},
    url_pattern_config: %{},
    ignored_diff_patterns: %{},
    status_code: 200,
    response_delay_ms: 0,
    concurrency_limit: nil,
    queue_size: nil,
    queue_timeout_ms: nil,
    over_limit_status: nil,
    answer_over_pipeline: false,
    response_headers: %{},
    request_headers: %{},
    query_params: %{},
    target_method: "GET",
    timeout_ms: 30_000,
    schedule_enabled: false,
    use_host_auth: true
  }

  # A mock answering a 1xx or an out-of-range status is refused at apply time
  # (`Testing.Validations.StatusCode`), which checks a create, a write that
  # changes the status or the type, and a write that enables the row. Said in
  # the preview for the same writes, read as the mode writes them: a merge
  # keeps what the document leaves out, an overwrite fills it from
  # `@test_defaults`, and Create only skips an existing test. An existing
  # mock that already carries one can still be imported over unchanged.
  defp status_code_errors(_test_data, existing, :create_only, errs) when existing != nil,
    do: errs

  defp status_code_errors(test_data, existing, mode, errs) do
    {type, status, enabled} = written_status_fields(test_data, existing, mode)

    if type == :mock and is_integer(status) and not StatusCode.final?(status) and
         status_write_checked?(existing, type, status, enabled) do
      [
        "Test #{inspect(test_data["name"])}: status #{status} is not a final status " <>
          "(200..599); a mock cannot answer with it"
        | errs
      ]
    else
      errs
    end
  end

  defp written_status_fields(test_data, existing, mode) do
    stated = %{
      type: test_data["type"],
      status: get_in(test_data, ["response", "status_code"]),
      enabled: test_data["enabled"]
    }

    fallback =
      if existing != nil and mode == :update_existing,
        do: %{type: existing.type, status: existing.status_code, enabled: existing.enabled},
        else:
          Map.take(@test_defaults, [:type, :enabled])
          |> Map.put(:status, @test_defaults.status_code)

    type =
      case stated.type do
        nil -> fallback.type
        name when is_binary(name) -> if name == "mock", do: :mock, else: :other
        _ -> :other
      end

    {type, stated.status || fallback.status,
     if(is_nil(stated.enabled), do: fallback.enabled, else: stated.enabled)}
  end

  defp status_write_checked?(nil, _type, _status, _enabled), do: true

  defp status_write_checked?(existing, type, status, enabled) do
    existing.status_code != status or existing.type != type or
      (enabled == true and existing.enabled != true)
  end

  @pipeline_defaults %{
    host_pattern: "*",
    priority: 100,
    enabled: true,
    private: false,
    conditions: [],
    before: [],
    implementation: [],
    after: [],
    on_error: [],
    parameters: [],
    context: [],
    deadline_ms: 10_000,
    body_max_bytes: nil,
    over_limit: "refuse",
    failure_log_level: "debug",
    request_body_index: "auto",
    response_body_index: "auto",
    access_groups: [],
    access_clients: [],
    access_scopes: [],
    labels: %{}
  }

  defp compute_test_diff(imported_data, existing, mode, scope) do
    # "name" matters for id-matched records: they can carry a rename,
    # which update mode will apply — the preview must show it
    field_mappings = [
      {"name", :name},
      {"priority", :priority},
      {"host_pattern", :host_pattern},
      {"enabled", :enabled},
      {"private", :private},
      {"description", :description},
      {"conditions", :conditions},
      {"assertions", :assertions},
      {"labels", :labels},
      {"similarity_config", :similarity_config},
      {"url_pattern_config", :url_pattern_config},
      {"ignored_diff_patterns", :ignored_diff_patterns}
    ]

    probe_mappings = [
      {["probe", "target_url"], :target_url},
      {["probe", "target_method"], :target_method},
      {["probe", "timeout_ms"], :timeout_ms},
      {["probe", "cron_schedule"], :cron_schedule},
      {["probe", "schedule_enabled"], :schedule_enabled},
      {["probe", "use_host_auth"], :use_host_auth},
      {["probe", "environment_id"], :environment_id}
    ]

    response_mappings = [
      {["response", "status_code"], :status_code},
      {["response", "delay_ms"], :response_delay_ms},
      {["response", "concurrency_limit"], :concurrency_limit},
      {["response", "queue_size"], :queue_size},
      {["response", "queue_timeout_ms"], :queue_timeout_ms},
      {["response", "over_limit_status"], :over_limit_status},
      {["response", "answer_over_pipeline"], :answer_over_pipeline},
      {["response", "content_type"], :response_content_type},
      {["response", "content_encoding"], :response_content_encoding},
      {["response", "script"], :response_script},
      {["response", "headers"], :response_headers}
    ]

    unstated = unstated_for(mode, @test_defaults)

    diff =
      Enum.reduce(field_mappings, %{}, fn {import_key, existing_key}, acc ->
        compare_field(
          acc,
          import_key,
          imported_data[import_key],
          Map.get(existing, existing_key),
          unstated.(existing_key)
        )
      end)

    # Distinct keys from the response side ("content_type" vs "request_content_type")
    request_mappings = [
      {"request_content_type", ["request", "content_type"], :request_content_type},
      {"request_headers", ["request", "headers"], :request_headers},
      {"query_params", ["request", "query_params"], :query_params}
    ]

    diff =
      Enum.reduce(response_mappings ++ probe_mappings, diff, fn {import_path, existing_key},
                                                                acc ->
        imported_val = get_in(imported_data, import_path)

        compare_field(
          acc,
          List.last(import_path),
          imported_val,
          Map.get(existing, existing_key),
          unstated.(existing_key)
        )
      end)

    diff =
      Enum.reduce(request_mappings, diff, fn {key, import_path, existing_key}, acc ->
        compare_field(
          acc,
          key,
          get_in(imported_data, import_path),
          Map.get(existing, existing_key),
          unstated.(existing_key)
        )
      end)

    diff
    |> compare_body_field(imported_data, existing, "response", mode, scope)
    |> compare_body_field(imported_data, existing, "request", mode, scope)
  end

  # Bodies need the storage-aware read (file-stored content lives on disk, not
  # in the *_text_body attribute). Text bodies get a content diff; binary
  # bodies are only compared for equality and summarized (size + hash) —
  # rendering raw bytes as a diff is useless.
  defp compare_body_field(diff, imported_data, existing, section, mode, scope) do
    key = if section == "response", do: "body", else: "request_body"
    side = if section == "response", do: :response, else: :request

    case get_in(imported_data, [section, "body"]) do
      # An overwrite clears a body the document does not carry, and deletes
      # the file behind it. Saying "unchanged" here was the preview's worst
      # lie: the row it marked green was the one about to lose its body.
      nil ->
        compare_field(diff, key, nil, existing_body(existing, side, scope), unstated_body(mode))

      imported_body ->
        existing_body = existing_body(existing, side, scope)

        if binary_body?(imported_data, section, imported_body, existing_body) do
          if imported_body == existing_body do
            diff
          else
            Map.put(diff, key, %{
              from: describe_binary(existing_body),
              to: describe_binary(imported_body)
            })
          end
        else
          compare_field(diff, key, imported_body, existing_body, :keep)
        end
    end
  end

  # `scope` reaches a body stored in a file, which `TestMasking.mask/2`
  # cannot: it is masked as a body download is.
  defp existing_body(existing, side, scope) do
    case Exporter.effective_body(existing, side, scope) do
      {_kind, body} -> body
      nil -> nil
    end
  end

  # What an unstated field means, per mode: kept as it is, or reset to the
  # value `with_defaults/2` will write when Apply runs. Bodies have no entry
  # in the defaults maps — an overwrite clears them outright.
  defp unstated_for(:overwrite_all, defaults),
    do: fn existing_key -> {:reset_to, Map.get(defaults, existing_key)} end

  defp unstated_for(_mode, _defaults), do: fn _existing_key -> :keep end

  defp unstated_body(:overwrite_all), do: {:reset_to, nil}
  defp unstated_body(_mode), do: :keep

  defp binary_body?(imported_data, section, imported_body, existing_body) do
    get_in(imported_data, [section, "body_encoding"]) == "binary" or
      (is_binary(imported_body) and not String.valid?(imported_body)) or
      (is_binary(existing_body) and not String.valid?(existing_body))
  end

  defp describe_binary(nil), do: "(no body)"
  defp describe_binary(body) when is_map(body), do: "(unresolved body reference)"

  defp describe_binary(body) do
    hash = body |> Exporter.body_hash() |> binary_part(0, 12)
    "binary body (#{byte_size(body)} bytes, sha256:#{hash}…)"
  end

  defp compute_pipeline_diff(imported_data, existing, mode) do
    field_mappings = [
      {"name", :name},
      {"host_pattern", :host_pattern},
      {"priority", :priority},
      {"enabled", :enabled},
      {"description", :description},
      {"conditions", :conditions},
      {"before", :before},
      {"implementation", :implementation},
      {"after", :after},
      {"on_error", :on_error},
      {"parameters", :parameters},
      {"context", :context},
      {"deadline_ms", :deadline_ms},
      {"body_max_bytes", :body_max_bytes},
      {"over_limit", :over_limit},
      {"failure_log_level", :failure_log_level},
      {"request_body_index", :request_body_index},
      {"response_body_index", :response_body_index},
      {"access_groups", :access_groups},
      {"access_clients", :access_clients},
      {"access_scopes", :access_scopes},
      {"labels", :labels}
    ]

    unstated = unstated_for(mode, pipeline_defaults(imported_data, Map.get(existing, :tenant_id)))
    imported_data = imported_data |> with_step_ids(existing) |> with_clean_steps()

    Enum.reduce(field_mappings, %{}, fn {import_key, existing_key}, acc ->
      compare_field(
        acc,
        import_key,
        imported_data[import_key],
        Map.get(existing, existing_key),
        unstated.(existing_key)
      )
    end)
  end

  # The imported flow and On error with the ids the write would give their
  # nodes (`Pipelines.Step.assign_flow_ids/2`): an export made before steps
  # had ids does not read as a change to steps that are otherwise the same.
  defp with_step_ids(data, existing) do
    given = Map.take(data, Flow.names())

    if given != %{} and Enum.all?(given, fn {_name, nodes} -> is_list(nodes) end) do
      previous =
        Map.new(Flow.keys(), &{Atom.to_string(&1), Flow.get(existing || %{}, &1)})

      Map.merge(data, Step.assign_flow_ids(given, previous))
    else
      data
    end
  end

  # The flow and On error as Apply writes them (`import_section/2`): a
  # step's settings without the names the export gave beside its ids
  # (`pipeline_name`, `as_client_name`) and without a `direction`, so a
  # pipeline exported and imported again does not read as changed.
  defp with_clean_steps(data) do
    Enum.reduce(Flow.names(), data, fn name, acc ->
      case Map.get(acc, name) do
        nodes when is_list(nodes) ->
          Map.put(acc, name, Node.map_tree(nodes, name, fn node, _path -> clean_step(node) end))

        _ ->
          acc
      end
    end)
  end

  # Match an imported entry to an existing record: by exported id when present
  # (names are not unique — auto-created mocks/probes are named by URL), falling
  # back to name for exports that predate the id field.
  defp find_existing(data, existing_by_id, existing_by_name) do
    case Map.fetch(existing_by_id, data["id"]) do
      {:ok, existing} -> existing
      :error -> Map.get(existing_by_name, data["name"])
    end
  end

  defp compare_field(acc, _key, nil, _existing, :keep), do: acc

  defp compare_field(acc, key, nil, existing, {:reset_to, value}),
    do: put_change(acc, key, value, existing)

  defp compare_field(acc, key, imported, existing, _unstated),
    do: put_change(acc, key, imported, existing)

  defp put_change(acc, key, imported, existing) do
    if normalize_value(imported) == normalize_value(existing) do
      acc
    else
      Map.put(acc, key, %{from: existing, to: imported})
    end
  end

  defp normalize_value(val) when is_atom(val), do: to_string(val)
  defp normalize_value(val), do: val

  # ---- Recipes (format 8) ----------------------------------------------------

  # The fields of a recipe the file states and an import writes; `stale`
  # and `stale_reason` are the source's, and the check decides them here.
  @recipe_fields ~w(title slug description category labels pipeline_text tests_text)

  # The tenant's recipes by slug, stale ones included.
  defp tenant_recipes(tenant_id) do
    case Ash.read(Recipe, authorize?: false, tenant: tenant_id) do
      {:ok, recipes} ->
        {:ok, Map.new(recipes, &{&1.slug, &1})}

      {:error, error} ->
        Logger.error("Failed to read the recipes of tenant #{tenant_id}: #{inspect(error)}")
        {:error, "The recipes here could not be read."}
    end
  end

  # A recipe of the file as the action takes it: the stated fields, the
  # slug made from the title when the file has none.
  defp recipe_attrs(data) do
    attrs =
      for key <- @recipe_fields, Map.has_key?(data, key), into: %{} do
        {String.to_existing_atom(key), data[key]}
      end

    # A hand-edited file may write no labels as `labels:` or `labels: []`;
    # the recipe stores them as `%{}`, so they compare and save as that.
    attrs =
      case attrs do
        %{labels: empty} when empty in [nil, []] -> %{attrs | labels: %{}}
        _ -> attrs
      end

    case attrs do
      %{slug: slug} when is_binary(slug) and slug != "" -> attrs
      %{title: title} when is_binary(title) -> Map.put(attrs, :slug, RecipeIndex.slug(title))
      _ -> attrs
    end
  end

  defp recipe_name(data), do: data["title"] || data["slug"]

  # What a replace would change, field by field (`%{from:, to:}`); empty
  # when the recipe here holds what the file does.
  defp recipe_diff(attrs, existing) do
    Enum.reduce(attrs, %{}, fn {key, value}, acc ->
      put_change(acc, Atom.to_string(key), value, Map.get(existing, key))
    end)
  end

  # The file's recipes against the tenant's, matched by slug: created when
  # it has none, skipped under Create only or when it holds the same,
  # replaced otherwise. `{summary, changes, errors, warnings}`.
  defp preview_recipes([], _tenant_id, _mode), do: {%{create: 0, replace: 0, skip: 0}, [], [], []}

  defp preview_recipes(recipes, tenant_id, mode) do
    empty = %{create: 0, replace: 0, skip: 0}

    case tenant_recipes(tenant_id) do
      {:ok, by_slug} ->
        {summary, changes, errors} =
          Enum.reduce(recipes, {empty, [], []}, fn data, {sum, ch, errs} ->
            case preview_recipe(data, by_slug, mode) do
              {:error, message} -> {sum, ch, [message | errs]}
              {count, nil} -> {Map.update!(sum, count, &(&1 + 1)), ch, errs}
              {count, change} -> {Map.update!(sum, count, &(&1 + 1)), [change | ch], errs}
            end
          end)

        {summary, Enum.reverse(changes), Enum.reverse(errors),
         recipe_cap_warnings(summary, map_size(by_slug)) ++ duplicate_slug_warnings(recipes)}

      {:error, message} ->
        {empty, [], [message], []}
    end
  end

  defp preview_recipe(data, by_slug, mode) do
    attrs = recipe_attrs(data)
    existing = Map.get(by_slug, attrs[:slug])

    cond do
      not is_binary(data["title"]) ->
        {:error, "Recipe #{inspect(data["slug"])}: missing required field: title"}

      is_nil(existing) ->
        {:create, recipe_change(data, :create, %{})}

      mode == :create_only ->
        {:skip, nil}

      true ->
        case recipe_diff(attrs, existing) do
          diff when map_size(diff) == 0 -> {:skip, nil}
          diff -> {:replace, recipe_change(data, :replace, diff)}
        end
    end
  end

  defp recipe_change(data, action, diff),
    do: %{resource_type: "recipe", name: recipe_name(data), action: action, diff: diff}

  defp recipe_cap_warnings(%{create: creates}, existing) do
    max = Recipe.max_per_tenant()
    over = existing + creates - max

    if over > 0 do
      [
        "#{over} of the file's new recipes would pass the #{max} a tenant may have: " <>
          "the last #{over} will fail to import"
      ]
    else
      []
    end
  end

  # Only a hand-edited file holds two recipes of one slug (an export
  # writes one per slug); the first imports and the rest fail on it.
  defp duplicate_slug_warnings(recipes) do
    recipes
    |> Enum.map(&recipe_attrs(&1)[:slug])
    |> Enum.frequencies()
    |> Enum.filter(fn {slug, count} -> is_binary(slug) and count > 1 end)
    |> Enum.map(fn {slug, count} ->
      "The file holds #{count} recipes with the slug #{slug}: the first is imported and " <>
        "the others fail, since a tenant's recipe slugs are unique"
    end)
  end

  # The recipes are written through `ExportImport.Hooks` (`Mcp.RecipeCheck`),
  # which checks each one first and lands a failing one `stale`.
  defp import_recipes(parsed, tenant_id, mode, actor, results) do
    case Map.get(parsed, :recipes, []) do
      [] ->
        results

      recipes ->
        case tenant_recipes(tenant_id) do
          {:ok, by_slug} ->
            Enum.reduce(recipes, results, fn data, acc ->
              attrs = recipe_attrs(data)
              existing = Map.get(by_slug, attrs[:slug])
              import_recipe(existing, mode, {data, attrs}, tenant_id, actor, acc)
            end)

          # Logged by `tenant_recipes/1`.
          {:error, message} ->
            Enum.reduce(recipes, results, &count_failure(&2, :recipes, recipe_name(&1), message))
        end
    end
  end

  defp import_recipe(nil, _mode, {data, attrs}, tenant_id, actor, acc) do
    attrs
    |> Hooks.import_recipe_create(tenant_id, actor)
    |> count_recipe_write(:created, data, acc)
  end

  defp import_recipe(_existing, :create_only, _file, _tenant_id, _actor, acc),
    do: update_in(acc, [:recipes, :skipped], &(&1 + 1))

  defp import_recipe(existing, _mode, {data, attrs}, _tenant_id, actor, acc) do
    if recipe_diff(attrs, existing) == %{} do
      update_in(acc, [:recipes, :unchanged], &(&1 + 1))
    else
      existing
      |> Hooks.import_recipe_replace(attrs, actor)
      |> count_recipe_write(:updated, data, acc)
    end
  end

  defp count_recipe_write({:ok, recipe}, count, _data, acc) do
    acc = update_in(acc, [:recipes, count], &(&1 + 1))

    if recipe.stale do
      line = "#{recipe.title}: #{recipe.stale_reason}"
      update_in(acc, [:recipes, :landed_stale], &(&1 ++ [line]))
    else
      acc
    end
  end

  defp count_recipe_write({:error, error}, _count, data, acc) do
    name = recipe_name(data)
    Logger.warning("Failed to import recipe #{inspect(name)}: #{inspect(error)}")
    count_failure(acc, :recipes, name, one_line(error))
  end

  # ---- Registry schemas (format 13) ------------------------------------------

  # A schema of the file is matched by name: created when the tenant has
  # none, skipped under Create only when it has one, left as it is when it
  # holds the file's description and body (Unchanged), and updated
  # otherwise, which counts a revision when the body changes. The file's
  # revision is never read: it is the source tenant's count.
  #
  # A create checks that every `registry:` reference names a schema the
  # tenant has, so the schemas are written references first
  # (`schema_order/2`). A schema of the file that the tenant has already
  # satisfies a reference by its stored body, and an update of it then
  # follows in the same order. Schemas that are all new here and refer to
  # each other in a cycle cannot be created in any order: each is refused
  # with that reason, in the preview and by Apply, rather than created
  # with its references cut out, which would leave a revision of a body
  # nobody wrote.

  # The schema fields a file states and an import writes; `labels` only
  # when the file has them, so a file without keeps the labels here.
  defp schema_attrs(data) do
    attrs = %{name: data["name"], description: data["description"], body: data["body"]}
    attrs = if is_binary(data["source"]), do: Map.put(attrs, :source, data["source"]), else: attrs
    if is_map(data["labels"]), do: Map.put(attrs, :labels, data["labels"]), else: attrs
  end

  defp schema_name(data), do: data["name"]

  defp tenant_schemas(tenant_id) do
    case Schema.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok, Map.new(rows, &{&1.name, &1})}

      {:error, error} ->
        Logger.error("Failed to read the schemas of tenant #{tenant_id}: #{inspect(error)}")
        {:error, "The schemas here could not be read."}
    end
  end

  # What a file's schema is refused for before anything is compared, or
  # nil.
  defp schema_document_error(data) do
    cond do
      not Closure.valid_name?(data["name"]) ->
        "the name must be letters, digits, _, . and -, with / between a namespace and a name"

      data["format"] not in [nil, "json_schema"] ->
        "unknown format #{inspect(data["format"])}"

      is_binary(data["source_error"]) ->
        "the source #{data["source_error"]}"

      not is_map(data["body"]) ->
        "the source must be a JSON Schema as YAML"

      data["labels"] != nil and not is_map(data["labels"]) ->
        "the labels must be an object of key to value"

      true ->
        nil
    end
  end

  # A schema's refusal, `{name, reason}`, as the preview and the results
  # write it.
  defp schema_error_line({name, reason}) do
    shown = if Closure.valid_name?(name), do: name, else: inspect(name)
    "Schema #{shown}: #{reason}"
  end

  # What an update would change, field by field (`%{from:, to:}`); empty
  # when the schema here holds what the file does.
  defp schema_diff(data, existing) do
    %{}
    |> put_change("description", data["description"], existing.description)
    |> then(fn acc ->
      labels = data["labels"]

      if is_map(labels) and labels != (existing.labels || %{}),
        do: Map.put(acc, "labels", %{from: existing.labels, to: labels}),
        else: acc
    end)
    |> then(fn acc ->
      if comparable(data["body"]) == comparable(existing.body),
        do: acc,
        else: Map.put(acc, "body", %{from: existing.body, to: data["body"]})
    end)
    |> then(fn acc ->
      if is_binary(data["source"]) and data["source"] != existing.source,
        do: Map.put(acc, "source", %{from: existing.source, to: data["source"]}),
        else: acc
    end)
  end

  # The file's schemas, one per name (the first: only a hand-edited file
  # holds two), sorted into what an import does with each under `mode`:
  # `{written, unchanged, skipped, errors}`, `written` as
  # `{data, existing | nil}` in the order they are written, `errors` as
  # `{name, reason}` (`schema_error_line/1`), and the cycle among new
  # schemas refused (see above).
  defp plan_schemas(schemas, by_name, mode) do
    {valid, errors} =
      schemas
      |> Enum.uniq_by(&schema_name/1)
      |> Enum.reduce({[], []}, fn data, {valid, errors} ->
        case schema_document_error(data) do
          nil -> {[data | valid], errors}
          reason -> {valid, [{data["name"], reason} | errors]}
        end
      end)

    {written, unchanged, skipped} =
      valid
      |> Enum.reverse()
      |> Enum.reduce({[], [], []}, fn data, {written, unchanged, skipped} ->
        case Map.get(by_name, data["name"]) do
          nil ->
            {[{data, nil} | written], unchanged, skipped}

          _existing when mode == :create_only ->
            {written, unchanged, [data | skipped]}

          existing ->
            if schema_diff(data, existing) == %{},
              do: {written, [data | unchanged], skipped},
              else: {[{data, existing} | written], unchanged, skipped}
        end
      end)

    {ordered, cyclic} = schema_order(Enum.reverse(written))

    cycle_errors =
      Enum.map(cyclic, fn {data, _existing} ->
        {data["name"],
         "it and the schemas it refers to are new here and refer to each other in a cycle, " <>
           "so an import cannot create them in any order. Create one of them here first, " <>
           "then import again"}
      end)

    {ordered, Enum.reverse(unchanged), Enum.reverse(skipped),
     Enum.reverse(errors) ++ cycle_errors}
  end

  # The written schemas, references first: a schema waits for the new
  # schemas of the file it refers to (a stored one is there already).
  # `{ordered, cyclic}`, `cyclic` the ones no order can create.
  defp schema_order(written) do
    new = for {data, nil} <- written, into: MapSet.new(), do: data["name"]

    waits =
      Map.new(written, fn {data, _existing} = entry ->
        refs =
          data["body"]
          |> Closure.references()
          |> Enum.filter(&(MapSet.member?(new, &1) and &1 != data["name"]))

        {data["name"], {entry, refs}}
      end)

    order_schemas(written, waits, MapSet.new(), [])
  end

  defp order_schemas([], _waits, _placed, acc), do: {Enum.reverse(acc), []}

  defp order_schemas(pending, waits, placed, acc) do
    {ready, waiting} =
      Enum.split_with(pending, fn {data, _existing} ->
        {_entry, refs} = Map.fetch!(waits, data["name"])
        Enum.all?(refs, &MapSet.member?(placed, &1))
      end)

    case ready do
      [] ->
        {Enum.reverse(acc), waiting}

      _ ->
        placed =
          Enum.reduce(ready, placed, fn {data, _}, acc -> MapSet.put(acc, data["name"]) end)

        order_schemas(waiting, waits, placed, Enum.reverse(ready, acc))
    end
  end

  # What each name stands for once the file's schemas are written: the
  # file's body for a written one, else the stored body.
  defp schema_lookup(written, by_name) do
    file = Map.new(written, fn {data, _existing} -> {data["name"], data["body"]} end)

    fn name ->
      case Map.fetch(file, name) do
        {:ok, body} ->
          {:ok, body}

        :error ->
          case Map.get(by_name, name) do
            %{body: body} -> {:ok, body}
            nil -> :error
          end
      end
    end
  end

  defp preview_schemas([], _tenant_id, _mode),
    do: {%{create: 0, update: 0, skip: 0}, [], [], []}

  defp preview_schemas(schemas, tenant_id, mode) do
    case tenant_schemas(tenant_id) do
      {:ok, by_name} ->
        {written, unchanged, skipped, errors} = plan_schemas(schemas, by_name, mode)
        lookup = schema_lookup(written, by_name)

        check_errors =
          for {data, _existing} <- written,
              {:error, reason} <- [Validate.check_body(data["name"], data["body"], lookup)],
              do: {data["name"], reason}

        errors = errors ++ check_errors

        changes =
          Enum.map(written, fn
            {data, nil} ->
              %{resource_type: "schema", name: data["name"], action: :create, diff: %{}}

            {data, existing} ->
              %{
                resource_type: "schema",
                name: data["name"],
                action: :update,
                diff: schema_diff(data, existing)
              }
          end)
          |> Refusals.attach(errors, "schema")

        summary = %{
          create: Enum.count(written, &match?({_, nil}, &1)),
          update: Enum.count(written, &match?({_, %{}}, &1)),
          skip: length(unchanged) + length(skipped)
        }

        {summary, changes, Enum.map(errors, &schema_error_line/1),
         duplicate_name_warnings(schemas)}

      {:error, message} ->
        {%{create: 0, update: 0, skip: 0}, [], [message], []}
    end
  end

  defp duplicate_name_warnings(schemas) do
    schemas
    |> Enum.frequencies_by(&schema_name/1)
    |> Enum.filter(fn {_name, count} -> count > 1 end)
    |> Enum.map(fn {name, count} ->
      "The file holds #{count} schemas named #{name}: the first is imported, the others are not"
    end)
  end

  # The file's schemas an import would write, lent to its pipelines for
  # the save check of the preview and of the picks (`@file_schemas_key`).
  # Without schemas in the file, or when they cannot be read here, nothing
  # is lent and the save check reads the stored schemas alone.
  defp lend_schemas(%{schemas: [_ | _] = schemas, pipelines: [_ | _]} = parsed, tenant_id, mode) do
    case tenant_schemas(tenant_id) do
      {:ok, by_name} ->
        {written, _unchanged, _skipped, _errors} = plan_schemas(schemas, by_name, mode)
        bodies = Map.new(written, fn {data, _existing} -> {data["name"], data["body"]} end)

        if bodies == %{},
          do: parsed,
          else: %{parsed | pipelines: Enum.map(parsed.pipelines, &lend_to(&1, bodies))}

      # Logged by `tenant_schemas/1`.
      {:error, _message} ->
        parsed
    end
  end

  defp lend_schemas(parsed, _tenant_id, _mode), do: parsed

  # The preview's lend: with the pipelines left out (`include_pipelines:
  # false`, the import of a member below developer) the schemas left out
  # are lent too, since a pipeline that is not written cannot miss one;
  # only what is written is
  # checked against what the import leaves out.
  defp lend_schemas_previewed(parsed, left_out, tenant_id, mode, opts) do
    if Keyword.get(opts, :include_pipelines, true) or left_out.schemas == [] do
      lend_schemas(parsed, tenant_id, mode)
    else
      %{parsed | schemas: parsed.schemas ++ left_out.schemas}
      |> lend_schemas(tenant_id, mode)
      |> Map.put(:schemas, parsed.schemas)
    end
  end

  # The preview's: Apply stores each file just before the pipeline that
  # pins it, so its save finds it stored and nothing is lent.
  defp lend_files(%{carried_files: carried, pipelines: [_ | _] = pipelines} = parsed)
       when map_size(carried) > 0 do
    digests = StepFiles.lendable(pipelines, carried)

    %{
      parsed
      | pipelines:
          Enum.map(pipelines, fn
            %{} = data -> Map.put(data, @file_digests_key, digests)
            other -> other
          end)
    }
  end

  defp lend_files(parsed), do: parsed

  defp lend_to(%{} = data, bodies), do: Map.put(data, @file_schemas_key, bodies)
  defp lend_to(other, _bodies), do: other

  # Before anything is written: the stored schemas answer from here on.
  defp return_schemas(%{pipelines: pipelines} = parsed),
    do: %{parsed | pipelines: Enum.map(pipelines, &return_from/1)}

  defp return_from(%{} = data), do: Map.drop(data, [@file_schemas_key, @file_digests_key])
  defp return_from(other), do: other

  defp following_namespaces(parsed) do
    for %{} = data <- Map.get(parsed, :api_definitions, []),
        is_binary(data["namespace"]),
        into: MapSet.new(),
        do: data["namespace"]
  end

  # A namespace the file's definition was to hold but that did not land
  # (refused, or skipped and absent): its schemas get a schema library, so
  # none is left without a definition.
  defp hold_followed_schemas(following, tenant_id) do
    for namespace <- following,
        ApiDefinitions.schema_names(tenant_id, namespace) != [] do
      # Logged by `ensure_for_namespace/2`.
      ApiDefinitions.ensure_for_namespace(tenant_id, namespace)
    end

    :ok
  end

  defp import_schemas(parsed, tenant_id, mode, actor, results, following) do
    case Map.get(parsed, :schemas, []) do
      [] ->
        results

      schemas ->
        case tenant_schemas(tenant_id) do
          {:ok, by_name} ->
            {written, unchanged, skipped, errors} = plan_schemas(schemas, by_name, mode)
            errors = Enum.map(errors, &schema_error_line/1)

            results =
              results
              |> update_in([:schemas, :unchanged], &(&1 + length(unchanged)))
              |> update_in([:schemas, :skipped], &(&1 + length(skipped)))
              |> update_in([:schemas, :failed], &(&1 + length(errors)))
              |> update_in([:schemas, :errors], &(&1 ++ errors))

            if errors != [],
              do: Logger.warning("Import: schemas refused: #{Enum.join(errors, "; ")}")

            Enum.reduce(written, results, fn entry, acc ->
              import_schema(entry, tenant_id, actor, acc, following)
            end)

          # Logged by `tenant_schemas/1`.
          {:error, message} ->
            Enum.reduce(schemas, results, &count_failure(&2, :schemas, schema_name(&1), message))
        end
    end
  end

  defp import_schema({data, nil}, tenant_id, actor, acc, following) do
    namespace = ApiDefinitions.namespace_of(schema_name(data) || "")

    opts =
      if MapSet.member?(following, namespace),
        do: Keyword.put(build_ash_opts(tenant_id, actor), :context, %{definition_follows: true}),
        else: build_ash_opts(tenant_id, actor)

    data
    |> schema_attrs()
    |> Map.merge(%{tenant_id: tenant_id, format: :json_schema})
    |> Schema.create(opts)
    |> count_schema_write(:created, data, acc)
  end

  defp import_schema({data, existing}, tenant_id, actor, acc, _following) do
    existing
    |> Schema.update(
      Map.take(schema_attrs(data), [:description, :source, :body, :labels]),
      build_ash_opts(tenant_id, actor)
    )
    |> count_schema_write(:updated, data, acc)
  end

  defp count_schema_write({:ok, _schema}, count, _data, acc),
    do: update_in(acc, [:schemas, count], &(&1 + 1))

  defp count_schema_write({:error, error}, _count, data, acc) do
    name = schema_name(data)
    Logger.warning("Failed to import schema #{inspect(name)}: #{inspect(error)}")
    count_failure(acc, :schemas, name, one_line(error))
  end

  # Import execution

  defp import_tests(%{tests: tests}, tenant_id, mode, actor, results) do
    tests = local_environments(tests, tenant_id)

    existing_tests =
      case Ash.read(TestResource, authorize?: false, tenant: tenant_id) do
        {:ok, tests} ->
          tests

        {:error, error} ->
          Logger.error("Failed to read existing tests for import: #{inspect(error)}")
          []
      end

    tests
    |> Enum.zip(match_tests(tests, existing_tests))
    |> Enum.reduce(results, fn {test_data, existing}, acc ->
      if probe_refused?(test_data) do
        Logger.warning(
          "Import: skipping probe test #{inspect(test_data["name"])} — probes are not enabled"
        )

        update_in(acc, [:tests, :skipped], &(&1 + 1))
      else
        import_test(existing, mode, test_data, tenant_id, actor, acc)
      end
    end)
  end

  # A probe names the environment whose variables it runs with by name
  # (`probe.environment`): its id here goes in beside it as
  # `environment_id`, which is what is written. A name this tenant has no
  # environment of leaves it unset (`environment_warnings/3` says so in
  # the preview); an id the file itself carries means nothing here and is
  # dropped. The environments are read only when a test names one.
  defp local_environments(tests, tenant_id) do
    if Enum.any?(tests, &probe_environment/1) do
      ids = environment_ids(tenant_id)

      Enum.map(tests, fn
        %{"probe" => %{} = probe} = test ->
          probe = Map.delete(probe, "environment_id")

          case Map.get(ids, probe_environment(test)) do
            nil -> %{test | "probe" => probe}
            id -> %{test | "probe" => Map.put(probe, "environment_id", id)}
          end

        test ->
          test
      end)
    else
      tests
    end
  end

  defp probe_environment(%{"probe" => %{"environment" => name}}) when is_binary(name), do: name
  defp probe_environment(_test), do: nil

  # The tenant's environments, name to id.
  defp environment_ids(tenant_id) do
    Alternera.Testing.Environment
    |> Ash.Query.select([:id, :name])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, environments} ->
        Map.new(environments, &{&1.name, to_string(&1.id)})

      {:error, error} ->
        Logger.error(
          "Import: could not read the environments of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  # A probe whose environment is neither here nor among the environments
  # the import writes (`in_file`): it lands with none.
  defp environment_warnings(tests, in_file, tenant_id) do
    case tests |> Enum.filter(&probe_environment/1) |> Enum.reject(&probe_refused?/1) do
      [] ->
        []

      named ->
        known =
          tenant_id
          |> environment_ids()
          |> Map.keys()
          |> Enum.concat(for %{"name" => name} <- in_file, do: name)
          |> MapSet.new()

        for test <- named, name = probe_environment(test), not MapSet.member?(known, name) do
          "Test #{inspect(test["name"])} runs with the environment #{inspect(name)}, which is " <>
            "neither here nor in the file: it imports with no environment"
        end
    end
  end

  # Probes are an unfinished feature behind `Features.probes_enabled?/0`. With
  # the flag off an imported probe is skipped (and counted as skipped), never
  # created or written over an existing test: the import runs with
  # `authorize?: false` when there is no actor, so the Test resource's probe
  # policy cannot be relied on here.
  defp probe_refused?(%{"type" => "probe"}), do: not Alternera.Features.probes_enabled?()
  defp probe_refused?(_test_data), do: false

  defp probe_skip_warnings(tests) do
    case Enum.count(tests, &probe_refused?/1) do
      0 -> []
      n -> ["#{n} probe test(s) will be skipped: probes are not enabled"]
    end
  end

  defp import_test(existing, mode, test_data, tenant_id, actor, acc) do
    name = test_data["name"]

    case {existing, mode} do
      {nil, _} ->
        case create_test_from_import(test_data, tenant_id, actor) do
          {:ok, _} ->
            update_in(acc, [:tests, :created], &(&1 + 1))

          {:error, error} ->
            Logger.error("Failed to import test '#{name}': #{inspect(error)}")
            count_failure(acc, :tests, name, one_line(error))
        end

      {_existing, :create_only} ->
        update_in(acc, [:tests, :skipped], &(&1 + 1))

      {existing, :update_existing} ->
        existing
        |> update_test_from_import(test_data, tenant_id, actor)
        |> count_write(existing, acc, :tests, name)

      {existing, :overwrite_all} ->
        existing
        |> overwrite_test_from_import(test_data, tenant_id, actor)
        |> count_write(existing, acc, :tests, name)
    end
  end

  defp import_pipelines(%{pipelines: pipelines} = parsed, tenant_id, mode, actor, results) do
    existing_pipelines =
      case Ash.read(Pipeline, authorize?: false, tenant: tenant_id) do
        {:ok, existing} ->
          existing

        {:error, error} ->
          Logger.error("Failed to read existing pipelines for import: #{inspect(error)}")
          []
      end

    existing_by_id = Map.new(existing_pipelines, fn r -> {r.id, r} end)
    existing_by_name = Map.new(existing_pipelines, fn r -> {r.name, r} end)

    # Where each document pipeline lands (exported id or name → the id it
    # has here), filled as the pipelines are written; call steps are
    # remapped with it.
    targets = %{
      ids:
        Map.new(pipelines, &{&1["id"], find_existing(&1, existing_by_id, existing_by_name)})
        |> landed_ids(),
      names: Map.new(existing_pipelines, &{&1.name, to_string(&1.id)})
    }

    refused = context_refusals(pipelines, tenant_id)
    store_files = step_files_storer(parsed, tenant_id, actor)

    {results, written, targets} =
      Enum.reduce(pipelines, {results, [], targets}, fn pipeline_data, {acc, written, targets} ->
        name = pipeline_data["name"]
        existing = find_existing(pipeline_data, existing_by_id, existing_by_name)
        data = remap_calls(pipeline_data, targets)

        acc = store_files.(pipeline_data, acc, written?(refused, name, existing, mode))

        case {existing, mode} do
          _refused when is_map_key(refused, name) ->
            message = Enum.join(refused[name], "; ")
            Logger.error("Failed to import pipeline '#{name}': #{message}")
            {count_failure(acc, :pipelines, name, message), written, targets}

          {nil, _} ->
            case create_pipeline_from_import(data, tenant_id, actor) do
              {:ok, created} ->
                acc =
                  acc |> update_in([:pipelines, :created], &(&1 + 1)) |> landed_disabled(created)

                {acc, [{created, pipeline_data} | written],
                 landed(targets, pipeline_data, created)}

              {:error, error} ->
                Logger.error("Failed to import pipeline '#{name}': #{inspect(error)}")
                {count_failure(acc, :pipelines, name, one_line(error)), written, targets}
            end

          {_existing, :create_only} ->
            {update_in(acc, [:pipelines, :skipped], &(&1 + 1)), written, targets}

          {existing, mode} ->
            result = import_pipeline(existing, data, tenant_id, actor, mode)

            acc =
              result
              |> count_write(existing, acc, :pipelines, name)
              |> landed_disabled(result)

            {acc, written_after(written, result, pipeline_data), targets}
        end
      end)

    results = Map.update!(results, :files, &StepFiles.finish/1)

    fix_late_calls(Enum.reverse(written), targets, tenant_id, actor)
    fix_earlier_imports(existing_pipelines, written, targets, tenant_id, actor)
    release? = Map.has_key?(parsed, :release)
    results = import_pipeline_tests(written, targets, tenant_id, actor, mode, release?, results)

    # A release's triggers wait for its activation, as its pipelines do
    # (`land_release/4`).
    if release?,
      do: results,
      else: import_triggers(written, tenant_id, actor, results, {mode, file_triggers(pipelines)})
  end

  # Stores a pipeline's carried files into the results' `:files`
  # (`StepFiles.store/5`), as the import's actor, when it is written.
  # Storing a carried file hands it to its plugin (a WASM module is checked,
  # compiled and counted against the tenant's quota), before the pipeline's
  # own write is authorized. An actor who may not write pipelines stores
  # none: its pipeline writes are refused anyway, and the files would only
  # cost the node a compile and the tenant its quota. No actor (an import
  # the proxy runs itself) stores as before.
  defp step_files_storer(parsed, tenant_id, actor) do
    carried = Map.get(parsed, :carried_files, %{})
    user_id = if is_map(actor), do: Map.get(actor, :id)
    user_id = user_id && to_string(user_id)

    if writes_pipelines?(actor, tenant_id) do
      fn
        pipeline_data, acc, true ->
          Map.update!(
            acc,
            :files,
            &StepFiles.store(pipeline_data, carried, tenant_id, user_id, &1)
          )

        _pipeline_data, acc, false ->
          acc
      end
    else
      fn _pipeline_data, acc, _written? -> acc end
    end
  end

  defp writes_pipelines?(nil, _tenant_id), do: true

  defp writes_pipelines?(actor, tenant_id) do
    if Ash.can?({Pipeline, :create}, actor, tenant: tenant_id, maybe_is: false) do
      true
    else
      Logger.warning(
        "Import: the actor may not write pipelines in tenant #{tenant_id}; " <>
          "the files the file's pipelines carry are not stored"
      )

      false
    end
  end

  # Whether `import_pipelines/5` goes on to write the pipeline: the files
  # its steps pin are stored just before it is written, since a save
  # refuses a step whose file the tenant has not stored
  # (`Pipelines.StoredFileRefs`), and a pipeline the import skips or
  # refuses stores none.
  defp written?(refused, name, _existing, _mode) when is_map_key(refused, name), do: false
  defp written?(_refused, _name, existing, :create_only) when existing != nil, do: false
  defp written?(_refused, _name, _existing, _mode), do: true

  # A written pipeline's `triggers`, matched by name: a new one arrives
  # disabled, one that exists keeps whether it is on
  # (`Pipelines.Triggers.Transfer`). Under Overwrite all the pipeline
  # becomes the file: a trigger it has here that the file's list does not
  # name is removed (`Transfer.remove_unlisted/4`), an empty list removing
  # them all. Update existing removes none, and a document without the key
  # (an older file, one written by hand) says nothing about the triggers
  # and removes none in any mode.
  #
  # A trigger is matched by its name in the whole tenant, so one the file
  # lists under another pipeline than it has here moves there. Every
  # pipeline's triggers are therefore written before any is removed, and
  # a trigger the file names under any pipeline (`file_triggers/1`) is
  # never removed: it has moved, or its write failed and it stays where
  # it was. `removal_lines/2` warns of the same set.
  defp import_triggers(written, tenant_id, actor, results, {mode, file_triggers}) do
    listed =
      for {pipeline, %{"triggers" => docs}} when is_list(docs) <- written, do: {pipeline, docs}

    results =
      for {pipeline, [_ | _] = docs} <- listed,
          outcome <- Transfer.write(to_string(pipeline.id), docs, tenant_id, actor),
          reduce: results do
        acc -> count_trigger(acc, outcome)
      end

    for {pipeline, _docs} <- listed,
        mode == :overwrite_all,
        outcome <-
          Transfer.remove_unlisted(to_string(pipeline.id), file_triggers, tenant_id, actor),
        reduce: results do
      acc -> count_trigger(acc, outcome)
    end
  end

  # Every trigger document of the file's pipelines.
  defp file_triggers(pipelines) do
    for %{"triggers" => docs} <- pipelines, is_list(docs), %{} = doc <- docs, do: doc
  end

  # What Overwrite all removes from the pipelines the tenant has, said
  # before it is applied: each trigger and each pipeline test the file's
  # list does not name. A release is left out: its triggers wait for its
  # activation and its tests are the ones it froze. So is a pipeline the
  # import does not write (`:include_pipelines`, `:leave_out`).
  defp removal_warnings(%{release: %{}}, _tenant_id, _mode, _opts), do: []

  defp removal_warnings(%{pipelines: [_ | _]} = parsed, tenant_id, :overwrite_all, opts) do
    if Keyword.get(opts, :include_pipelines, true),
      do: removal_lines(kept_pipelines(parsed, tenant_id, opts), tenant_id),
      else: []
  end

  defp removal_warnings(_parsed, _tenant_id, _mode, _opts), do: []

  defp removal_lines(pipelines, tenant_id) do
    case Ash.read(Pipeline, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        by_id = Map.new(rows, &{&1.id, &1})
        by_name = Map.new(rows, &{&1.name, &1})
        # A trigger the file lists under another pipeline moves there
        # (`import_triggers/5`): it is not removed.
        file_triggers = file_triggers(pipelines)

        for %{} = data <- pipelines,
            existing = find_existing(data, by_id, by_name),
            line <-
              removed_triggers(data, existing, tenant_id, file_triggers) ++
                removed_tests(data, existing),
            do: line

      {:error, error} ->
        Logger.error(
          "Import: could not read the pipelines of tenant #{tenant_id} to say what " <>
            "Overwrite all removes: #{inspect(error)}"
        )

        []
    end
  end

  defp removed_triggers(%{"triggers" => docs} = data, existing, tenant_id, file_triggers)
       when is_list(docs) do
    for name <- Transfer.unlisted(to_string(existing.id), file_triggers, tenant_id) do
      "Pipeline #{inspect(data["name"])}: Overwrite all removes its trigger #{inspect(name)}, " <>
        "which the file does not list"
    end
  end

  defp removed_triggers(_data, _existing, _tenant_id, _file_triggers), do: []

  defp removed_tests(%{"tests" => tests} = data, existing) when is_list(tests) do
    listed = MapSet.new(tests, &(is_map(&1) && &1["name"]))

    case PipelineTest.list_for_pipeline(existing.id,
           tenant: existing.tenant_id,
           authorize?: false
         ) do
      {:ok, stored} ->
        for %{name: name} <- stored, not MapSet.member?(listed, name) do
          "Pipeline #{inspect(data["name"])}: Overwrite all removes its test #{inspect(name)}, " <>
            "which the file does not list"
        end

      {:error, error} ->
        Logger.error(
          "Import: could not read the tests of pipeline #{existing.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp removed_tests(_data, _existing), do: []

  @doc false
  # The results' `:triggers` counts, started when the first one is written.
  def count_trigger(results, outcome) do
    counts =
      Map.get(results, :triggers, %{
        created: 0,
        updated: 0,
        unchanged: 0,
        removed: 0,
        failed: 0,
        errors: []
      })

    counts =
      case outcome do
        {:failed, name, message} ->
          %{counts | failed: counts.failed + 1, errors: counts.errors ++ ["#{name}: #{message}"]}

        {done, _name} ->
          Map.update!(counts, done, &(&1 + 1))
      end

    Map.put(results, :triggers, counts)
  end

  # A written pipeline whose document carries `tests` (format 7, spec 067)
  # gets those tests in place of the ones it had; a document without the
  # key leaves its tests alone. Under Update existing only the tests the
  # document names are replaced: one the pipeline has that the document
  # does not list is kept, as its triggers are (`import_triggers/5`). So
  # it is for a release, which always imports as Overwrite all
  # (`release_mode/2`), unattended from git too, and warns of no removal
  # (`removal_warnings/4`): it replaces the tests it froze and removes
  # none, so a release that froze no test of a pipeline costs the target
  # the ones it saved under no reading of the file. A stub of a call to
  # another pipeline of the document is re-pointed where that pipeline
  # landed, as its Call steps are. Tests that were refused
  # (`PipelineTests.import_tests/6`: all of a pipeline's or none) are a
  # failure of the pipelines' results that names the pipeline.
  defp import_pipeline_tests(written, targets, tenant_id, actor, mode, release?, results) do
    keep_unlisted = [keep_unlisted: release? or mode == :update_existing]

    for {pipeline, %{"tests" => tests}} when is_list(tests) <- written, reduce: results do
      acc ->
        case PipelineTests.import_tests(
               pipeline,
               tests,
               actor,
               tenant_id,
               targets.ids,
               keep_unlisted
             ) do
          :ok ->
            acc

          # Logged where it is refused. The pipeline itself is written;
          # its tests are as they were.
          {:error, reasons} ->
            count_failure(
              acc,
              :pipelines,
              pipeline.name,
              "its tests were not imported and the ones it had are kept: " <>
                Enum.join(reasons, "; ")
            )
        end
    end
  end

  defp landed_ids(by_exported_id) do
    by_exported_id
    |> Enum.reject(fn {exported, existing} -> is_nil(exported) or is_nil(existing) end)
    |> Map.new(fn {exported, existing} -> {exported, to_string(existing.id)} end)
  end

  defp landed(targets, data, record) do
    targets
    |> put_in([:ids, data["id"]], to_string(record.id))
    |> put_in([:names, record.name], to_string(record.id))
  end

  # A pipeline a refusing convention landed disabled, named in the result
  # with what the convention caught (`ValidateSections.landing_key/0`).
  defp landed_disabled(acc, {:ok, record}), do: landed_disabled(acc, record)

  defp landed_disabled(acc, %Pipeline{} = record) do
    case record.__metadata__[ValidateSections.landing_key()] do
      [_ | _] = caught ->
        update_in(
          acc,
          [:pipelines, :landed_disabled],
          &(&1 ++ [landing_message(record.name, caught)])
        )

      _none ->
        acc
    end
  end

  defp landed_disabled(acc, _error), do: acc

  defp written_after(written, {:ok, record}, data), do: [{record, data} | written]
  defp written_after(written, _error, _data), do: written

  @doc false
  # A call step's `pipeline_id` remapped to the pipeline it means here: the
  # one the document pipeline with that id landed as (matched or created),
  # else the tenant's pipeline named as the export named it
  # (`pipeline_name`). An id neither finds is kept: the call fails with
  # `not_found` when it runs, until a later import brings the pipeline it
  # means (`fix_earlier_imports/5`). A pipeline made by hand under that
  # name does not fix it; the call is re-pointed in the editor.
  def remap_calls(data, targets), do: each_flow(data, &remap_call(&1, targets))

  defp remap_call(%{"settings" => %{"pipeline_id" => id} = settings} = step, targets) do
    if Node.pipeline_step?(step),
      do: remap_call_to(step, id, settings, targets),
      else: step
  end

  defp remap_call(node, _targets), do: node

  defp remap_call_to(step, id, settings, targets) do
    target =
      Map.get(targets.ids, id) ||
        (settings["pipeline_name"] && Map.get(targets.names, settings["pipeline_name"])) || id

    %{step | "settings" => Map.put(settings, "pipeline_id", target)}
  end

  # A pipeline written before the pipeline it calls landed holds the
  # exported id: written again, remapped, now that every pipeline has.
  defp fix_late_calls(written, targets, tenant_id, actor) do
    Enum.each(written, fn {record, data} ->
      remapped = data |> remap_calls(targets) |> Map.take(Flow.names()) |> clean_sections()
      stored = Map.new(Flow.names(), &{&1, Map.get(record, String.to_existing_atom(&1))})

      if call_ids(remapped) != call_ids(stored) do
        params = Map.new(remapped, fn {name, nodes} -> {String.to_existing_atom(name), nodes} end)

        case write_pipeline(record, params, tenant_id, actor) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.error(
              "Failed to remap the calls of imported pipeline '#{record.name}': #{inspect(error)}"
            )
        end
      end
    end)
  end

  # A pipeline an earlier import wrote holds the exported id of a callee
  # that file did not bring: the id of a pipeline in another tenant. When a
  # later import lands that callee under an id of its own, those calls are
  # remapped to it. An exported id that differs from the id it landed as is
  # not a pipeline of this tenant (a match by id keeps the id), so a call
  # naming it can mean nothing else.
  defp fix_earlier_imports(existing_pipelines, written, targets, tenant_id, actor) do
    arrived = Map.reject(targets.ids, fn {exported, landed} -> exported == landed end)
    written_ids = MapSet.new(written, fn {record, _data} -> record.id end)

    if map_size(arrived) > 0 do
      existing_pipelines
      |> Enum.reject(&MapSet.member?(written_ids, &1.id))
      |> Enum.each(&remap_earlier_import(&1, arrived, tenant_id, actor))
    end
  end

  defp remap_earlier_import(record, arrived, tenant_id, actor) do
    stored = Map.new(Flow.names(), &{&1, Map.get(record, String.to_existing_atom(&1)) || []})

    if Enum.any?(call_ids(stored), &Map.has_key?(arrived, &1)) do
      remapped = remap_calls(stored, %{ids: arrived, names: %{}})
      params = Map.new(remapped, fn {name, nodes} -> {String.to_existing_atom(name), nodes} end)

      case write_pipeline(record, params, tenant_id, actor) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Failed to remap the calls of pipeline '#{record.name}' to an imported pipeline: " <>
              inspect(error)
          )
      end
    end
  end

  defp clean_sections(sections),
    do:
      Map.new(sections, fn {name, nodes} ->
        {name, Node.map_tree(nodes || [], name, fn node, _ -> clean_step(node) end)}
      end)

  defp call_ids(sections) do
    sections
    |> Map.values()
    |> Enum.flat_map(&Node.steps_in(List.wrap(&1)))
    |> Enum.flat_map(fn
      %{"settings" => %{"pipeline_id" => id}} = step ->
        if Node.pipeline_step?(step), do: [id], else: []

      _ ->
        []
    end)
  end

  # A write that changed nothing leaves `updated_at` as it was (Ash writes
  # no row then), and counts as unchanged, as the preview said it would.
  defp count_write({:ok, %{updated_at: same}}, %{updated_at: same}, acc, group, _name),
    do: update_in(acc, [group, :unchanged], &(&1 + 1))

  defp count_write({:ok, _}, _existing, acc, group, _name),
    do: update_in(acc, [group, :updated], &(&1 + 1))

  defp count_write({:error, error}, _existing, acc, group, name) do
    Logger.error("Failed to update #{group} entry '#{name}': #{inspect(error)}")
    count_failure(acc, group, name, one_line(error))
  end

  # Results lists each failed entry by name with its reason, as it lists a
  # refused settings group.
  defp count_failure(acc, group, name, message) do
    acc
    |> update_in([group, :failed], &(&1 + 1))
    |> update_in([group, :errors], &(&1 ++ ["#{name || "(unnamed)"}: #{message}"]))
  end

  defp import_settings(%{settings: nil}, _tenant_id, _actor, results), do: results

  defp import_settings(%{settings: settings}, tenant_id, actor, results) do
    case Ash.get(Alternera.Accounts.Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        do_import_settings(settings, tenant, actor, results)

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id} for settings import: #{inspect(error)}")

        # Returning the accumulator untouched reported `updated: 0, failed: 0,
        # errors: []` — "there was nothing to do" — for a settings block the
        # import never even attempted. Every other failure here is counted.
        results
        |> put_in([:settings, :failed], 1)
        |> put_in([:settings, :errors], ["settings: #{one_line(error)}"])
    end
  end

  # Every group goes through the action the tenant page uses. A group the
  # action refuses (a value out of range, a licensed field on a free
  # installation, an importer without the role) is reported by name in the
  # results instead of being logged and counted as updated; the other groups
  # still land.
  defp do_import_settings(settings, tenant, actor, results) do
    # The export's "storage" section mixes the cleanup settings
    # (cleanup_interval_hours, compiled_versions_to_keep — accepted only by
    # :update_retention) with the body-buffer tuning that
    # :update_storage_settings accepts. Sent as one block, Ash rejects the
    # whole thing with NoSuchInput and every storage setting is lost on
    # import; split it by the action that owns each key.
    {storage_caps, storage_tuning} = split_storage_settings(settings["storage"])

    groups = [
      {:update_recording, settings["recording"]},
      # The export splits the protocol action's fields into "protocol" and
      # "ssl" blocks for readability; both are owned by :update_protocol.
      {:update_protocol, merge_settings(settings["protocol"], settings["ssl"] || %{})},
      {:update_rate_limits, settings["rate_limits"]},
      {:update_pool_settings, settings["pool"]},
      # Same split for masking: the "redaction" block carries the permanent
      # redaction rules, which the resource keeps in the masking group. An
      # export written before the block existed has no "redaction" key and
      # imports the mask lists alone, exactly as before.
      {:update_masking, merge_settings(settings["masking"], settings["redaction"] || %{})},
      {:update_retention,
       merge_settings(retention_here(settings["retention"], tenant), storage_caps)},
      {:update_storage_settings, storage_tuning},
      {:update_connection_quota, settings["connection_quota"]},
      {:update_monitor, settings["monitor"]},
      {:update_store, settings["store"]},
      {:update_triggers, settings["triggers"]},
      {:update_async, settings["async"]},
      {:update_testing, settings["testing"]},
      {:update_tree_views, settings["tree_views"]},
      {:update_reverse_proxy, settings["reverse_proxy"]}
    ]

    {_tenant, updated, unchanged, errors} =
      Enum.reduce(groups, {tenant, 0, 0, []}, fn
        {_action, nil}, acc ->
          acc

        {action, params}, {tenant, updated, unchanged, errors} when not is_map(params) ->
          {tenant, updated, unchanged,
           ["#{group_name(action)}: expected an object, got #{describe(params)}" | errors]}

        {action, params}, {tenant, updated, unchanged, errors} ->
          # A group whose every setting holds what the tenant has changes
          # nothing: it is not written, as the preview shows it
          # (`settings_changes/2`), and is counted as unchanged.
          if changed_settings(params, tenant) == [] do
            {tenant, updated, unchanged + 1, errors}
          else
            case apply_settings_update(tenant, action, params, actor) do
              {:ok, tenant} ->
                {tenant, updated + 1, unchanged, errors}

              {:error, error} ->
                Logger.error("Failed to apply #{action} settings: #{inspect(error)}")

                {tenant, updated, unchanged,
                 ["#{group_name(action)}: #{one_line(error)}" | errors]}
            end
          end
      end)

    {updated, unchanged, errors} =
      import_assistant_section(
        Map.get(settings, @assistant_section),
        tenant.id,
        actor,
        {updated, unchanged, errors}
      )

    {updated, unchanged, errors} =
      import_switches_section(
        Map.get(settings, @switches_section),
        tenant.id,
        actor,
        {updated, unchanged, errors}
      )

    {updated, unchanged, errors} =
      import_assistant_guides_section(
        Map.get(settings, @assistant_guides_section),
        tenant.id,
        actor,
        {updated, unchanged, errors}
      )

    {updated, unchanged, errors} =
      import_plugin_notes_section(
        Map.get(settings, @plugin_notes_section),
        tenant.id,
        actor,
        {updated, unchanged, errors}
      )

    errors = Enum.reverse(errors)

    results
    |> put_in([:settings, :updated], updated)
    |> put_in([:settings, :unchanged], unchanged)
    |> put_in([:settings, :failed], length(errors))
    |> put_in([:settings, :errors], errors)
  end

  # The `assistant` section, one group: its parts whose text differs from
  # the tenant's are written through the hooks (`ContextOverrides.import/3`,
  # with the hash each travelled with, so a part whose shipped text differs
  # here shows as stale), as the preview showed them.
  defp import_assistant_section(nil, _tenant_id, _actor, acc), do: acc

  defp import_assistant_section(%{} = parts, tenant_id, actor, {updated, unchanged, errors}) do
    # An entry without its text or hash is reported, not skipped: the
    # preview listed the part.
    {overrides, malformed} =
      Enum.reduce(parts, {[], []}, fn
        {part, %{"text" => text, "shipped_hash" => hash}}, {ok, bad}
        when is_binary(text) and is_binary(hash) ->
          {[%{"part" => part, "text" => text, "shipped_hash" => hash} | ok], bad}

        {part, _entry}, {ok, bad} ->
          {ok, ["assistant #{part}: an override is a text and a shipped_hash" | bad]}
      end)

    overrides = Enum.reverse(overrides)
    errors = Enum.reverse(malformed) ++ errors

    changed =
      case assistant_changes(parts, tenant_id) do
        [%{fields: fields}] -> MapSet.new(fields, & &1.field)
        _none -> MapSet.new()
      end

    case Enum.filter(overrides, &MapSet.member?(changed, &1["part"])) do
      [] ->
        {updated, unchanged + 1, errors}

      to_write ->
        case Hooks.import_context_overrides(to_write, tenant_id, actor) do
          {:ok, _count} ->
            {updated + 1, unchanged, errors}

          # One transaction: a refusal writes none of the section's parts.
          {:error, part, error} ->
            Logger.error(
              "Failed to import the assistant context override #{part}: #{inspect(error)}"
            )

            {updated, unchanged,
             ["assistant #{part}: #{one_line(error)} (none of the section was written)" | errors]}
        end
    end
  end

  defp import_assistant_section(other, _tenant_id, _actor, {updated, unchanged, errors}),
    do: {updated, unchanged, ["assistant: expected an object, got #{describe(other)}" | errors]}

  # The `assistant_switches` section, one group: the file's list becomes
  # the tenant's set of items turned off (`ContextOverrides.import_switches/3`,
  # one transaction), except the items left out (`:kept`), which stay as
  # they are here. A key that is no item refuses the whole section.
  defp import_switches_section(section, tenant_id, actor, {updated, unchanged, errors} = acc) do
    case switches_off(section) do
      :none ->
        acc

      {:error, message} ->
        Logger.error("Import into tenant #{tenant_id}: #{message}")
        {updated, unchanged, [message <> " (none of the section was written)" | errors]}

      {:ok, off} ->
        kept = MapSet.new(Map.get(section, :kept, []))
        write_switches(off, kept, tenant_id, actor, acc)
    end
  end

  defp write_switches(off, kept, tenant_id, actor, {updated, unchanged, errors}) do
    with {:ok, rows} <- Hooks.context_switches(tenant_id),
         here = MapSet.new(rows, & &1.item),
         target =
           off
           |> MapSet.new()
           |> MapSet.difference(kept)
           |> MapSet.union(MapSet.intersection(here, kept)),
         false <- MapSet.equal?(target, here),
         {:ok, _counts} <-
           Hooks.import_context_switches(Enum.sort(target), tenant_id, actor) do
      {updated + 1, unchanged, errors}
    else
      true ->
        {updated, unchanged + 1, errors}

      # Logged by the hook.
      {:error, error} ->
        {updated, unchanged,
         [
           "#{@switches_section}: the switches here could not be read: #{one_line(error)}"
           | errors
         ]}

      # Logged by `ContextOverrides.import_switches/3`; one transaction.
      {:error, item, error} ->
        {updated, unchanged,
         [
           "#{@switches_section} #{item}: #{one_line(error)} (none of the section was written)"
           | errors
         ]}
    end
  end

  # The `assistant_guides` section, one group: its topics that differ from
  # the tenant's of the same slug are written through the hooks
  # (`MigrationGuides.import/3`, one transaction). The tenant's topics the
  # file does not name stay.
  defp import_assistant_guides_section(nil, _tenant_id, _actor, acc), do: acc

  defp import_assistant_guides_section(
         %{} = topics,
         tenant_id,
         actor,
         {updated, unchanged, errors}
       ) do
    {valid, malformed} =
      Enum.reduce(topics, {[], []}, fn
        {slug, %{"title" => title, "text" => text} = topic}, {ok, bad}
        when is_binary(slug) and is_binary(title) and is_binary(text) ->
          {[Map.put(topic, "slug", slug) | ok], bad}

        {slug, _entry}, {ok, bad} ->
          {ok, ["assistant_guides #{slug}: a guide topic is a title and a text" | bad]}
      end)

    errors = Enum.reverse(malformed) ++ errors

    changed =
      case assistant_guides_changes(topics, tenant_id) do
        [%{fields: fields}] -> MapSet.new(fields, & &1.field)
        _none -> MapSet.new()
      end

    case Enum.filter(Enum.reverse(valid), &MapSet.member?(changed, &1["slug"])) do
      [] ->
        {updated, unchanged + 1, errors}

      to_write ->
        case Hooks.import_guide_topics(to_write, tenant_id, actor) do
          {:ok, _count} ->
            {updated + 1, unchanged, errors}

          {:error, slug, error} ->
            Logger.error("Failed to import the assistant guide topic #{slug}: #{inspect(error)}")

            {updated, unchanged,
             [
               "assistant_guides #{slug}: #{one_line(error)} (none of the section was written)"
               | errors
             ]}
        end
    end
  end

  defp import_assistant_guides_section(other, _tenant_id, _actor, {updated, unchanged, errors}),
    do:
      {updated, unchanged,
       ["assistant_guides: expected an object, got #{describe(other)}" | errors]}

  # The `assistant_plugin_notes` section, one group: its notes that differ
  # from the tenant's for the same plugin are written through the hooks
  # (`PluginNotes.import/4`, one transaction). The tenant's notes for the
  # plugins the file does not name stay.
  defp import_plugin_notes_section(nil, _tenant_id, _actor, acc), do: acc

  defp import_plugin_notes_section(%{} = notes, tenant_id, actor, {updated, unchanged, errors}) do
    {valid, malformed} =
      Enum.reduce(notes, {[], []}, fn
        {plugin_id, %{"text" => text}}, {ok, bad} when is_binary(plugin_id) and is_binary(text) ->
          {[%{"plugin_id" => plugin_id, "text" => text} | ok], bad}

        {plugin_id, _entry}, {ok, bad} ->
          {ok, ["#{@plugin_notes_section} #{plugin_id}: a plugin note is a text" | bad]}
      end)

    errors = Enum.reverse(malformed) ++ errors

    changed =
      case plugin_notes_changes(notes, tenant_id) do
        [%{fields: fields}] -> MapSet.new(fields, & &1.field)
        _none -> MapSet.new()
      end

    case Enum.filter(Enum.reverse(valid), &MapSet.member?(changed, &1["plugin_id"])) do
      [] ->
        {updated, unchanged + 1, errors}

      to_write ->
        case Hooks.import_plugin_notes(to_write, tenant_id, actor) do
          {:ok, _count} ->
            {updated + 1, unchanged, errors}

          # Logged by `PluginNotes.import/4`; one transaction.
          {:error, plugin_id, error} ->
            {updated, unchanged,
             [
               "#{@plugin_notes_section} #{plugin_id}: #{one_line(error)} " <>
                 "(none of the section was written)"
               | errors
             ]}
        end
    end
  end

  defp import_plugin_notes_section(other, _tenant_id, _actor, {updated, unchanged, errors}),
    do:
      {updated, unchanged,
       ["#{@plugin_notes_section}: expected an object, got #{describe(other)}" | errors]}

  # The human rendering of an Ash error spans several lines ("Value: 0" on
  # its own); the results list one line per group.
  defp one_line(error) do
    error |> ErrorMessage.human() |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  defp group_name(action) do
    action
    |> Atom.to_string()
    |> String.replace_prefix("update_", "")
    |> String.replace("_", " ")
  end

  defp apply_settings_update(tenant, action, params, actor) when is_map(params) do
    # Convert string keys to atoms for Ash, skipping unknown keys. A key that
    # is an atom but no longer a settings field — an export from a build that
    # still carried the retired pool knobs — is skipped the same way rather
    # than failing the whole section as an unaccepted argument.
    settings_fields = Tenant.settings_fields()

    atom_params =
      Enum.reduce(params, %{}, fn {k, v}, acc ->
        try do
          key = String.to_existing_atom(k)

          if key in settings_fields do
            Map.put(acc, key, v)
          else
            Logger.warning("Skipping retired settings key #{inspect(k)} for #{action}")
            acc
          end
        rescue
          ArgumentError ->
            Logger.warning("Skipping unknown settings key #{inspect(k)} for #{action}")
            acc
        end
      end)

    # An export always carries the licensed knobs (staleness tuning, per-table
    # retention, bridging, rate limits) at whatever the source had them. The
    # resource policies refuse a WHOLE update when any of them moves to a
    # non-default value unlicensed — which used to drop every free-tier field
    # in the same block on import — and do not run at all without an actor,
    # which used to write the licensed knobs onto a Free tenant. Strip them
    # first, from the same table the policies use; the rest of the block lands.
    {atom_params, stripped} = Tenant.strip_unlicensed_settings(atom_params)

    Enum.each(stripped, fn {feature, fields} ->
      Logger.warning(
        "Import: skipping #{inspect(fields)} for #{action} — #{inspect(feature)} is not enabled"
      )
    end)

    opts = if actor, do: [actor: actor], else: [authorize?: false]

    tenant
    |> Ash.Changeset.for_update(action, atom_params, opts)
    |> Ash.update()
  end

  defp split_storage_settings(storage) when is_map(storage) do
    retention_keys = Enum.map(Tenant.retention_fields(), &Atom.to_string/1)
    Map.split(storage, retention_keys)
  end

  defp split_storage_settings(nil), do: {%{}, nil}

  # Anything else is handed on whole as the storage group's params, so the
  # group loop names it ("storage settings: expected an object") like every
  # other malformed section. Returning `nil` for it reported nothing at all.
  defp split_storage_settings(storage), do: {%{}, storage}

  # A section the file states as something other than an object (`ssl: foo`)
  # used to reach `Map.merge/2` and raise. A malformed base is passed through
  # unchanged, so the group loop above names it in the results; a malformed
  # merge partner has no group of its own to be named under, so it is logged
  # and dropped rather than taking the section it belongs to down with it.
  defp merge_settings(base, extra) when is_map(base) and is_map(extra),
    do: Map.merge(base, extra)

  defp merge_settings(nil, extra) when is_map(extra) and map_size(extra) > 0, do: extra
  defp merge_settings(nil, nil), do: nil

  defp merge_settings(base, extra) do
    unless is_map(extra) or is_nil(extra) do
      Logger.warning(
        "Import: ignoring a settings block that is not an object: #{describe(extra)}"
      )
    end

    base
  end

  # Resource creation from import data

  defp create_test_from_import(data, tenant_id, actor) do
    params =
      data
      |> test_params()
      |> with_defaults(@test_defaults)
      |> Map.merge(test_body_params(data, :replace))
      |> Map.put(:tenant_id, tenant_id)

    opts = masked_ash_opts(data, tenant_id, actor)

    TestResource
    |> Ash.Changeset.for_create(:create, params, opts)
    |> keep_created_at(data)
    |> Ash.create(Keyword.take(opts, [:tenant]))
  end

  # A test the import creates keeps the time the file's was created at:
  # the next import finds it by that (`match_tests/2`), and mocks of one
  # priority are tried in the order they were created in.
  defp keep_created_at(changeset, %{"created_at" => created}) when is_binary(created) do
    case DateTime.from_iso8601(created) do
      {:ok, at, _offset} -> Ash.Changeset.force_change_attribute(changeset, :inserted_at, at)
      {:error, _reason} -> changeset
    end
  end

  defp keep_created_at(changeset, _data), do: changeset

  # Merge: only the fields the document states are written. A missing
  # "request" section, a missing body, a missing priority all leave the
  # record's current value in place.
  defp update_test_from_import(existing, data, tenant_id, actor) do
    params =
      data
      |> test_params()
      |> Map.merge(test_body_params(data, :merge))
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    write_test(existing, params, data, tenant_id, actor)
  end

  # Replace: the record becomes the document. A field the document does not
  # state goes back to its default (or nil), and a body the document does not
  # carry is cleared on both sides — the file-backed one included, whose file
  # the resource's after-transaction hook then reclaims.
  defp overwrite_test_from_import(existing, data, tenant_id, actor) do
    params =
      data
      |> test_params()
      |> with_defaults(@test_defaults)
      |> Map.merge(test_body_params(data, :replace))

    write_test(existing, params, data, tenant_id, actor)
  end

  defp write_test(existing, params, data, tenant_id, actor) do
    opts = masked_ash_opts(data, tenant_id, actor)

    existing
    |> Ash.Changeset.for_update(:update, params, opts)
    |> Ash.update(Keyword.take(opts, [:tenant]))
  end

  # `build_ash_opts/2` plus, for a test document the exporter marked
  # `"masked" => true`, a changeset context no API input can set
  # (`Alternera.Testing.Changes.RestoreMaskedWrites` reads it) that makes
  # a mask token in the document mean "keep the stored value" for THIS write,
  # whatever the importer's own masking scope is — the file never held the
  # values in the first place, so nobody importing it may write its tokens
  # back as literals.
  #
  # Either way the write carries the import's context, so a test name that
  # breaks one of the tenant's conventions does not stop the import
  # (`Pipelines.Validations.Convention`), as for a pipeline.
  defp masked_ash_opts(data, tenant_id, actor) do
    context =
      if data["masked"] == true,
        do: Map.put(ValidateSections.import_context(), :import_masked_source, true),
        else: ValidateSections.import_context()

    tenant_id
    |> build_ash_opts(actor)
    |> Keyword.put(:context, context)
  end

  defp create_pipeline_from_import(data, tenant_id, actor) do
    nil
    |> pipeline_changeset(data, tenant_id, actor, :create_only)
    |> Ash.create(tenant: tenant_id)
  end

  defp import_pipeline(existing, data, tenant_id, actor, mode) do
    existing
    |> pipeline_changeset(data, tenant_id, actor, mode)
    |> Ash.update(tenant: tenant_id)
  end

  defp write_pipeline(existing, params, tenant_id, actor) do
    opts = build_ash_opts(tenant_id, actor)

    existing
    |> Ash.Changeset.for_update(:update, params, pipeline_import_opts(opts))
    |> Ash.update(Keyword.take(opts, [:tenant]))
  end

  # The one changeset Apply writes and the preview checks
  # (`save_check_errors/5`): a create for a pipeline the tenant does not
  # have, else a merge (`:update_existing`) or an overwrite.
  defp pipeline_changeset(nil, data, tenant_id, actor, _mode) do
    params =
      data
      |> pipeline_params()
      |> with_defaults(pipeline_defaults(data, tenant_id))
      |> Map.put(:tenant_id, tenant_id)

    opts = build_ash_opts(tenant_id, actor)
    Ash.Changeset.for_create(Pipeline, :create, params, pipeline_import_opts(opts, data))
  end

  defp pipeline_changeset(existing, data, tenant_id, actor, mode) do
    params =
      case mode do
        :update_existing ->
          data |> pipeline_params() |> Map.reject(fn {_k, v} -> is_nil(v) end)

        :overwrite_all ->
          data |> pipeline_params() |> with_defaults(pipeline_defaults(data, tenant_id))
      end
      |> Map.merge(Map.new(Map.get(data, @kept_nil_key, []), &{&1, nil}))

    opts = build_ash_opts(tenant_id, actor)
    Ash.Changeset.for_update(existing, :update, params, pipeline_import_opts(opts, data))
  end

  # An imported step naming a plugin this installation does not have is
  # kept, not refused (`ValidateSections.import_context/0`): the pipeline
  # lands whole, the step is shown unavailable and never runs. The preview
  # warns about each one (`unknown_plugin_warnings/1`). Calls are not
  # checked for a callee there either: the importer remaps them once every
  # pipeline of the document has landed (`remap_calls/2`).
  defp pipeline_import_opts(opts),
    do: Keyword.put(opts, :context, ValidateSections.import_context())

  # The file's schemas and carried files lent to the save check
  # (`@file_schemas_key`, `@file_digests_key`).
  defp pipeline_import_opts(opts, %{} = data) do
    context =
      [
        {@file_schemas_key, ValidateSections.import_schemas_key()},
        {@file_digests_key, ValidateSections.import_files_key()}
      ]
      |> Enum.reduce(ValidateSections.import_context(), fn {key, context_key}, acc ->
        case data do
          %{^key => lent} -> Map.put(acc, context_key, lent)
          _none -> acc
        end
      end)

    Keyword.put(opts, :context, context)
  end

  # nil means "the document does not say"; a default fills it where there is
  # one, and a stated value (false and %{} included) wins over the default.
  # A nil with no default stays nil — that is what clears the field.
  # A document pipeline that states no steps means what a pipeline without
  # steps and without Continue Processing meant: it forwards. Its
  # Implementation is the migration's rule for that (`Flow.from_legacy/3`):
  # an Upstream where its host reaches a site with an upstream, nothing on
  # a site with none.
  defp pipeline_defaults(data, tenant_id) do
    # A stated Implementation wins over the default (`with_defaults/2`), so
    # the sites are read only for a document that states none.
    upstream? =
      is_list(data["implementation"]) or SiteUpstream.for_host(tenant_id, data["host_pattern"])

    Map.put(
      @pipeline_defaults,
      :implementation,
      Flow.from_legacy(%{}, upstream?)["implementation"]
    )
  end

  defp with_defaults(params, defaults) do
    Map.merge(params, defaults, fn _key, stated, default ->
      if is_nil(stated), do: default, else: stated
    end)
  end

  # Param builders

  defp test_params(data) do
    data
    |> test_fields()
    |> upgrade_host(nil, %{})
  end

  # A document from before the Host field was restricted can carry a port, a
  # regex spelling one host or a `host` condition: `HostPattern.Upgrade`
  # rewrites them as the migration rewrote the stored rows. One it cannot
  # rewrite goes in as written, and the resource refuses it, saying why.
  # A field the document does not state stays nil (the default fills it).
  defp upgrade_host(%{host_pattern: nil, conditions: nil} = params, _any, _empty), do: params

  defp upgrade_host(params, any_host, empty_conditions) do
    case Upgrade.upgrade(params.host_pattern, params.conditions || empty_conditions) do
      {:ok, host, conditions} ->
        %{
          params
          | host_pattern: upgraded_host(host, params.host_pattern, any_host),
            conditions:
              if(params.conditions == nil and conditions == empty_conditions,
                do: nil,
                else: conditions
              )
        }

      {:unconvertible, reason} ->
        Logger.warning("Imported host #{inspect(params.host_pattern)} kept as written: #{reason}")
        params
    end
  end

  defp upgraded_host(:any, nil, _any_host), do: nil
  defp upgraded_host(:any, _stated, any_host), do: any_host
  defp upgraded_host(host, _stated, _any_host), do: host

  defp test_fields(data) do
    %{
      name: data["name"],
      type: test_type(data["type"]),
      description: data["description"],
      priority: data["priority"],
      # Absent from exports made before tests had a host: nil, any host.
      host_pattern: data["host_pattern"],
      enabled: data["enabled"],
      conditions: data["conditions"],
      assertions: data["assertions"],
      labels: data["labels"],
      similarity_config: data["similarity_config"],
      url_pattern_config: data["url_pattern_config"],
      ignored_diff_patterns: data["ignored_diff_patterns"],
      status_code: get_in(data, ["response", "status_code"]),
      response_delay_ms: get_in(data, ["response", "delay_ms"]),
      concurrency_limit: get_in(data, ["response", "concurrency_limit"]),
      queue_size: get_in(data, ["response", "queue_size"]),
      queue_timeout_ms: get_in(data, ["response", "queue_timeout_ms"]),
      over_limit_status: get_in(data, ["response", "over_limit_status"]),
      answer_over_pipeline: get_in(data, ["response", "answer_over_pipeline"]),
      response_content_type: get_in(data, ["response", "content_type"]),
      response_content_encoding: get_in(data, ["response", "content_encoding"]),
      response_script: get_in(data, ["response", "script"]),
      response_headers: get_in(data, ["response", "headers"]),
      request_content_type: get_in(data, ["request", "content_type"]),
      request_headers: get_in(data, ["request", "headers"]),
      query_params: get_in(data, ["request", "query_params"]),
      # The probe block: what a probe runs against and when. Without these a
      # probe imports as a record the resource refuses to run (no target).
      target_url: get_in(data, ["probe", "target_url"]),
      target_method: get_in(data, ["probe", "target_method"]),
      timeout_ms: get_in(data, ["probe", "timeout_ms"]),
      cron_schedule: get_in(data, ["probe", "cron_schedule"]),
      schedule_enabled: get_in(data, ["probe", "schedule_enabled"]),
      use_host_auth: get_in(data, ["probe", "use_host_auth"]),
      # Set by `local_environments/2` from the probe's `environment` name.
      environment_id: get_in(data, ["probe", "environment_id"])
    }
  end

  defp test_type(nil), do: nil
  defp test_type(type), do: safe_to_existing_atom(type, :mock)

  # The resource's create/update hooks derive response_storage_type from
  # whichever response body attribute changes, so a present response body
  # carries no storage type. No hook does that for the request side, so it
  # is stamped explicitly — otherwise an update onto a previously file-stored
  # request body would leave readers pointed at the stale file.
  @response_body_keys %{
    text: :response_text_body,
    binary: :response_binary_body,
    file: :response_body_file_path,
    storage: :response_storage_type,
    stamp: false
  }

  @request_body_keys %{
    text: :request_text_body,
    binary: :request_binary_body,
    file: :request_body_file_path,
    storage: :request_storage_type,
    stamp: true
  }

  defp test_body_params(data, mode) do
    Map.merge(
      body_params(data, "response", mode, @response_body_keys),
      body_params(data, "request", mode, @request_body_keys)
    )
  end

  # A merge states only the body the document carries; a replace also clears
  # the body it does not (all three storage attributes and the storage type),
  # so an overwrite drops a body the document lost. An unresolved body_ref map
  # — the archive's bodies/ entry was missing — is never cast into a body
  # attribute and never clears one either: the document claims a body it
  # cannot deliver, so the record keeps whatever it has. Bodies marked
  # "body_encoding": "binary" target the binary attribute; everything else is
  # text.
  defp body_params(data, section, mode, keys) do
    case get_in(data, [section, "body"]) do
      nil ->
        absent_body_params(mode, keys)

      %{"body_ref" => ref} ->
        Logger.warning(
          "Unresolved body reference #{inspect(ref)} for test #{inspect(data["name"])} — importing without #{section} body"
        )

        %{}

      body ->
        {attribute, storage} =
          if get_in(data, [section, "body_encoding"]) == "binary",
            do: {keys.binary, :inline_binary},
            else: {keys.text, :inline_text}

        present = %{attribute => body}

        case mode do
          # The response hook derives the storage type from the changing body
          # attribute and drops a stale file path with it; the request side
          # has no hook, so it is stamped here.
          :merge ->
            if keys.stamp, do: Map.put(present, keys.storage, storage), else: present

          # Every storage attribute is stated, the type included — the hook
          # sees the type being set and skips its derivation, so an unstamped
          # replace would land the body with a nil type. Stamp both sides; a
          # response body over the inline threshold still spills to a file,
          # which re-stamps :file.
          :replace ->
            absent_body_params(:replace, keys)
            |> Map.merge(present)
            |> Map.put(keys.storage, storage)
        end
    end
  end

  defp absent_body_params(:merge, _keys), do: %{}

  defp absent_body_params(:replace, keys),
    do: %{keys.text => nil, keys.binary => nil, keys.file => nil, keys.storage => nil}

  defp pipeline_params(data) do
    data
    |> pipeline_fields()
    |> private_host()
    |> upgrade_host("*", [])
  end

  # A document from before the Private switch named a private pipeline by
  # the host `[private]`; it is the switch now (`Pipelines.Private`), with
  # any host, as the migration that brought the switch made it.
  defp private_host(%{host_pattern: host} = params) when is_binary(host) do
    if String.trim(host) == "[private]",
      do: %{params | host_pattern: "*", private: true},
      else: params
  end

  defp private_host(params), do: params

  defp pipeline_fields(data) do
    %{
      name: data["name"],
      description: data["description"],
      host_pattern: data["host_pattern"],
      priority: data["priority"],
      enabled: data["enabled"],
      private: data["private"] == true,
      conditions: data["conditions"],
      before: import_section(data, "before"),
      implementation: import_section(data, "implementation"),
      after: import_section(data, "after"),
      on_error: import_section(data, "on_error"),
      parameters: data["parameters"],
      context: data["context"],
      deadline_ms: data["deadline_ms"],
      body_max_bytes: data["body_max_bytes"],
      over_limit: data["over_limit"],
      failure_log_level: data["failure_log_level"],
      request_body_index: data["request_body_index"],
      response_body_index: data["response_body_index"],
      access_groups: data["access_groups"],
      access_clients: data["access_clients"],
      access_scopes: data["access_scopes"],
      labels: data["labels"]
    }
  end

  # A step's settings lose a `direction` an older or hand-written document
  # gave it (the section is its phase), and a call step its `pipeline_name`
  # (`remap_calls/2` has used it by then), at any depth of the tree.
  defp import_section(data, name) do
    case Map.get(data, name) do
      nodes when is_list(nodes) ->
        Node.map_tree(nodes, name, fn node, _path -> clean_step(node) end)

      # No key: the document makes no statement about the section.
      _ ->
        nil
    end
  end

  defp clean_step(%{"settings" => %{} = settings} = step) do
    %{step | "settings" => Map.drop(settings, ["direction", "pipeline_name", "as_client_name"])}
  end

  defp clean_step(node), do: node

  # Every plugin step of a document pipeline, at any depth of its sections or On error.
  defp document_steps(pipeline) do
    Flow.names()
    |> Enum.flat_map(fn name ->
      case Map.get(pipeline, name) do
        list when is_list(list) -> list
        _ -> []
      end
    end)
    |> Node.steps_in()
  end

  # The variables an imported pipeline references that the tenant does not
  # define: imported all the same (variables are not exported), each step
  # fails with `unresolved_variable` until the variable exists.
  # The file's pipelines as the import writes them (those left out gone),
  # the disabled ones needing nothing.
  defp variable_manifest(parsed),
    do: parsed.pipelines |> Enum.filter(&is_map/1) |> VariableManifest.of()

  defp variable_suggestions(parsed),
    do: parsed |> Map.get(:requires) |> VariableManifest.suggestions()

  defp variable_items(parsed, tenant_id) when is_binary(tenant_id),
    do: VariableManifest.check(variable_manifest(parsed), tenant_id, variable_suggestions(parsed))

  defp variable_items(_parsed, _tenant_id), do: []

  # The variables the wizard's forms ask for (`:variables`, read by
  # `VariableManifest.writes/2` against the tenant now), written before the
  # pipelines so that they land with what they reference.
  defp import_variables(results, parsed, tenant_id, actor, %{} = params)
       when map_size(params) > 0 and is_binary(tenant_id) do
    writes = parsed |> variable_items(tenant_id) |> VariableManifest.writes(params)
    Map.put(results, :variables, ManifestVariables.apply(tenant_id, actor, writes))
  end

  defp import_variables(results, _parsed, _tenant_id, _actor, _params),
    do: Map.put(results, :variables, %{created: [], updated: [], failed: []})

  defp variables_left(results, parsed, tenant_id) do
    left = parsed |> variable_items(tenant_id) |> VariableManifest.missing()
    Map.put(results, :variables_left, left)
  end

  # A context read of a name no pipeline declares, of the import or of the
  # tenant's (spec 063 C30): the save skips its checks against the tenant on
  # an import, the pipelines landing together, so the import checks them
  # all at once.
  defp context_read_errors(refused) do
    for {name, messages} <- refused,
        message <- messages,
        do: "Pipeline #{inspect(name)}: #{message}"
  end

  # The pipelines refused for it, by name, with their messages.
  defp context_refusals(pipelines, tenant_id) do
    pipelines = Enum.filter(pipelines, &is_map/1)

    case Enum.flat_map(pipelines, &ContextRefs.reads/1) do
      [] ->
        %{}

      _reads ->
        declared =
          Enum.flat_map(pipelines, &ContextDeclarations.names(&1["context"])) ++
            stored_context_names(tenant_id)

        for pipeline <- pipelines,
            name <- ContextRefs.reads(pipeline),
            name not in declared,
            reduce: %{} do
          acc ->
            message =
              "reads context #{name}, which no pipeline of the import or of this tenant declares"

            Map.update(acc, pipeline["name"], [message], &(&1 ++ [message]))
        end
    end
  end

  defp stored_context_names(tenant_id) do
    Pipeline
    |> Ash.Query.select([:id, :context])
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, stored} ->
        Enum.flat_map(stored, &ContextDeclarations.names(&1.context))

      {:error, error} ->
        Logger.error(
          "Failed to read the tenant's context for the import check: #{inspect(error)}"
        )

        []
    end
  end

  defp unknown_plugin_warnings(pipelines) do
    for pipeline <- pipelines,
        %{"plugin" => id} <- document_steps(pipeline),
        StepKinds.fetch(id) == :error do
      "Pipeline #{inspect(pipeline["name"])}: its #{id} step names a plugin that is not " <>
        "installed here; the step will be imported but will not run"
    end
  end

  defp build_ash_opts(tenant_id, actor) do
    if actor,
      do: [tenant: tenant_id, actor: actor],
      else: [tenant: tenant_id, authorize?: false]
  end

  defp safe_to_existing_atom(value, fallback) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError ->
      Logger.warning("Unknown type #{inspect(value)}, falling back to #{inspect(fallback)}")
      fallback
  end
end
