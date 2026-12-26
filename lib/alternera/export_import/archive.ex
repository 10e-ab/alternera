defmodule Alternera.ExportImport.Archive do
  @moduledoc """
  Creates and extracts ZIP archives for bulk export/import.
  """

  import Bitwise, only: [band: 2]

  require Logger
  require Record

  alias Alternera.DataMasker
  alias Alternera.ExportImport.ApiDefinitionImport

  alias Alternera.ExportImport.{
    AlertRecords,
    ConversationRecords,
    Exporter,
    Format,
    IntakeRecords,
    ResourceRecords,
    SpecRecords,
    StepFiles,
    TenantResources,
    WorkRecords
  }

  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Testing.TestMasking
  alias Alternera.YamlValues

  Record.defrecordp(:zip_file, Record.extract(:zip_file, from_lib: "stdlib/include/zip.hrl"))
  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  # ZIP local file header and data descriptor signatures, the two
  # general-purpose flag bits read here, and the two compression methods
  # `:zip.create/3` writes.
  @local_header 0x04034B50
  @descriptor 0x08074B50
  @encrypted 0x0001
  @data_descriptor 0x0008
  @stored 0
  @deflated 8
  # A ZIP entry is a raw deflate stream, with no zlib header.
  @raw_deflate -15

  @doc """
  Creates a ZIP archive containing all exported resources.

  `include_settings: false` leaves `settings.yaml` out — the tests-only and
  pipelines-only exports use it, so importing one of those archives cannot touch
  the destination's tenant settings. `meta.yaml`'s `resource_counts` say what
  the archive actually carries, `settings` included (1 or 0).

  `recipes:` (default none) are the tenant's pipeline recipes
  (`Pipelines.Recipe`, format version 8), written to `recipes/<slug>.yaml`
  (`Exporter.export_recipe/1`); only Export All passes them. A recipe the
  exporter leaves out (it holds a masked value) is not counted.

  `schemas:` (default none) are the tenant's registry schemas
  (`Pipelines.Schema`, format version 13), written to
  `schemas/<name>.yaml` (`Exporter.export_schema/1`), a namespace's `/`
  written `__` in the entry name; the document keeps the real name. Export
  All passes every one, the Export page the ticked ones.

  `api_definitions:` (default none) are the tenant's API definitions
  (`Pipelines.ApiDefinition`, format version 14), written to
  `api_definitions/<name>.yaml` (`ApiDefinitionImport.document/5`, a
  reverse site by its name). Export All passes every one, the Export page
  the ticked ones. `clients: false` leaves out the names of the clients
  their scopes name (`ApiDefinitionImport.document/5`), for an actor who
  may not read clients; the default writes them.

  `settings_sections:` (default all) names the sections of `settings.yaml`
  to write (the keys `Exporter.export_settings/1` writes): the Export page's choice. A section
  left out is one the import leaves as it is.

  `variable_values: false` leaves the plain variables' values out of
  `meta.yaml`'s `requires`, which then names each variable with its kind
  and uses only, as it always names a secret.

  `tenant_resources:` (default none) is `%{group => [document]}` from
  `TenantResources.export/1` (format version 17): the tenant's
  environments, variables, reverse sites and clients, and its systems
  and dismissed hosts (format version 19), each written to
  `<group>/<name>.yaml` (`TenantResources.entry_name/2`). Export All passes
  them, the Export page the ticked groups, systems and people.

  `intake_records:` (default none) is `%{request_types: [document],
  requests: [document]}` from `IntakeRecords.export/2` (format version 22),
  each written to `request_types/<key>.yaml` and `requests/<id>.yaml`.
  Export All passes the types, and the requests when asked for them. With
  the requests it also passes `conversation_messages:` and
  `conversation_files:` from `ConversationRecords.export/1` (format
  version 23), written to `conversation_messages/<id>.yaml` and
  `conversation_files/<id>.yaml`, and `work_tasks:` from
  `WorkRecords.export/1` (format 24), written to `work_tasks/<id>.yaml`,
  and `alerts:` from `AlertRecords.export/2` (format 25), written to
  `alerts/<id>.yaml`, and with them `alert_entries:`, the Solved before
  entries, written to `alert_entries/<id>.yaml`. Export All passes
  `alert_rules:` from it in any case, written to `alert_rules/<rule>.yaml`.
  `specs:` from `SpecRecords.export/2` (format 29) travels in the same map,
  written to `specs/<name>.yaml`.
  The Export page passes of all these what is ticked: the requests,
  systems and people with what belongs to them, and the groups.

  `resource_records:` (default none) are the documents
  `ResourceRecords.export/1` writes (format version 18), one per hosted
  resource, each written as JSON to `resources/<package>.<resource>.json`.
  Export All passes them; `meta.yaml` then counts their records as
  `resource_records`.

  The files the pipelines' steps pin (a WebAssembly module step's
  module, format version 16) travel as `files/<plugin>/<digest>.<ext>`
  (`StepFiles`), whatever `scope` is.

  `scope` (a `t:Alternera.DataMasker.scope/0`, default `:unmasked`) is for
  an actor who may not see this tenant's recorded data unmasked
  (`Alternera.MaskingAccess`): every test is exported through
  `Alternera.Testing.TestMasking.mask/2`, its file-stored bodies (and any
  binary/oversized body a `bodies/` sidecar file carries) through
  `Exporter.export_test/2`'s own `scope` handling, and `meta.yaml` is marked
  `"masked" => true` with the mask token in use. Pipelines and tenant
  settings hold no recorded values, so `scope` never changes them. Under
  `:unmasked` the archive is byte for byte what it was before `scope` existed.

  Returns `{:ok, zip_binary}`, `{:error, {:too_large, message}}` when the
  import would refuse the archive (`read_files/1`), its message for the
  user, or `{:error, reason}`.
  """
  def create_archive(tests, pipelines, tenant, opts \\ []) do
    tenant_name = opts[:tenant_name] || tenant.name
    include_settings = Keyword.get(opts, :include_settings, true)
    scope = Keyword.get(opts, :scope, :unmasked)

    recipes =
      opts
      |> Keyword.get(:recipes, [])
      |> Enum.flat_map(fn recipe ->
        case Exporter.export_recipe(recipe) do
          {:ok, map} -> [map]
          # Logged by the exporter.
          :skip -> []
        end
      end)

    schemas = opts |> Keyword.get(:schemas, []) |> Enum.map(&Exporter.export_schema/1)

    api_definitions =
      api_definition_documents(
        Keyword.get(opts, :api_definitions, []),
        tenant.id,
        Keyword.get(opts, :clients, true)
      )

    tenant_resources = Keyword.get(opts, :tenant_resources, %{})
    resource_records = Keyword.get(opts, :resource_records, [])
    intake_records = Keyword.get(opts, :intake_records, %{})

    # Each pipeline as its file holds it, with its triggers: the
    # manifest in `meta.yaml` reads their variables too.
    names = Exporter.pipeline_names(pipelines)
    users = if pipelines == [], do: %{}, else: Exporter.client_names(tenant.id)

    exported =
      Enum.map(pipelines, fn pipeline ->
        {pipeline,
         Exporter.export_pipeline(pipeline, names, users, scope: scope, triggers: :read)}
      end)

    meta =
      %{
        "format_version" => Format.current_version(),
        "exported_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "source_tenant" => tenant_name,
        "resource_counts" =>
          %{
            "tests" => length(tests),
            "pipelines" => length(pipelines),
            "recipes" => length(recipes),
            "schemas" => length(schemas),
            "api_definitions" => length(api_definitions),
            "settings" => if(include_settings, do: 1, else: 0)
          }
          |> Map.merge(resource_counts(tenant_resources))
          |> Map.merge(record_counts(resource_records))
          |> Map.merge(intake_counts(intake_records))
      }
      |> mark_masked(scope)
      |> Exporter.with_requires(
        Exporter.with_triggers(pipelines, Enum.map(exported, &elem(&1, 1))),
        tenant.id
      )
      |> drop_variable_values(Keyword.get(opts, :variable_values, true))

    files = [{"meta.yaml", Exporter.to_yaml(meta)}]

    # Settings
    files =
      if include_settings do
        settings_yaml =
          tenant
          |> Exporter.export_settings()
          |> only_sections(Keyword.get(opts, :settings_sections))
          |> Exporter.to_yaml()

        [{"settings.yaml", settings_yaml} | files]
      else
        files
      end

    # Entry names are derived from resource names, which are neither unique
    # nor distinct once sanitised; a second resource landing on a taken name
    # gets a numbered suffix instead of overwriting the first.
    used = MapSet.new(["meta.yaml", "settings.yaml"])

    # Pipelines
    {files, used} =
      Enum.reduce(exported, {files, used}, fn {pipeline, pipeline_map}, {acc_files, used} ->
        filename = unique_filename("pipelines/#{sanitize_filename(pipeline.name)}.yaml", used)
        {[{filename, Exporter.to_yaml(pipeline_map)} | acc_files], MapSet.put(used, filename)}
      end)

    # Recipes
    {files, used} =
      Enum.reduce(recipes, {files, used}, fn recipe, {acc_files, used} ->
        filename = unique_filename("recipes/#{sanitize_filename(recipe["slug"])}.yaml", used)
        {[{filename, Exporter.to_yaml(recipe)} | acc_files], MapSet.put(used, filename)}
      end)

    # Schemas. A name's `/` is a namespace: written `__` so that the entry
    # stays one file under `schemas/`.
    {files, used} =
      Enum.reduce(schemas, {files, used}, fn schema, {acc_files, used} ->
        entry = schema["name"] |> to_string() |> String.replace("/", "__") |> sanitize_filename()
        filename = unique_filename("schemas/#{entry}.yaml", used)
        {[{filename, Exporter.to_yaml(schema)} | acc_files], MapSet.put(used, filename)}
      end)

    # API definitions, named as schemas are.
    {files, used} =
      Enum.reduce(api_definitions, {files, used}, fn definition, {acc_files, used} ->
        entry =
          definition["name"] |> to_string() |> String.replace("/", "__") |> sanitize_filename()

        filename = unique_filename("api_definitions/#{entry}.yaml", used)
        {[{filename, Exporter.to_yaml(definition)} | acc_files], MapSet.put(used, filename)}
      end)

    # Environments, variables, reverse sites and clients, named as
    # schemas are.
    {files, used} =
      for group <- TenantResources.groups(),
          doc <- Map.get(tenant_resources, group, []),
          reduce: {files, used} do
        {acc_files, used} ->
          entry =
            group
            |> TenantResources.entry_name(doc)
            |> String.replace("/", "__")
            |> sanitize_filename()

          filename = unique_filename("#{TenantResources.directory(group)}/#{entry}.yaml", used)
          {[{filename, Exporter.to_yaml(doc)} | acc_files], MapSet.put(used, filename)}
      end

    # The resource packages' records, a JSON file per resource.
    {files, used} =
      Enum.reduce(resource_records, {files, used}, fn doc, {acc_files, used} ->
        entry = doc |> ResourceRecords.entry_name() |> sanitize_filename()
        filename = unique_filename("#{ResourceRecords.directory()}/#{entry}.json", used)
        {[{filename, Jason.encode!(doc, pretty: true)} | acc_files], MapSet.put(used, filename)}
      end)

    # Intake types and requests (`IntakeRecords`).
    {files, used} = add_intake_files(intake_records, {files, used})

    # Tests (organized by type), the oldest first in every export alike:
    # tests of one name then get the same file names each time, and an
    # import that pairs by position (`Importer.match_tests/2`) the same
    # pairs.
    {files, bodies, _used} =
      tests
      |> Enum.sort_by(&{&1.inserted_at && DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})
      |> Enum.reduce({files, %{}, used}, &add_test_entry(&1, &2, scope))

    # Add body files
    files =
      Enum.reduce(bodies, files, fn {hash, data}, acc ->
        [{"bodies/#{hash}.bin", data} | acc]
      end)

    # The files the pipelines' steps pin (`StepFiles`), by digest.
    files = StepFiles.archive_entries(pipelines, tenant.id) ++ files

    with :ok <- check_export(files), do: zip(files)
  end

  # An archive the import would refuse is not written: the export says why
  # instead of handing over a file that cannot be read back.
  defp check_export(files) do
    case files
         |> Enum.map(fn {name, content} -> {name, byte_size(content)} end)
         |> check_sizes() do
      :ok ->
        :ok

      {:error, message} ->
        {:error, {:too_large, "This export could not be imported again. #{message}"}}
    end
  end

  defp zip(files) do
    zip_entries = Enum.map(files, fn {name, content} -> {String.to_charlist(name), content} end)

    case :zip.create(~c"export.zip", zip_entries, [:memory]) do
      {:ok, {_filename, zip_binary}} ->
        {:ok, zip_binary}

      {:error, reason} ->
        Logger.error("Failed to create ZIP archive: #{inspect(reason)}")
        {:error, "Failed to create archive: #{inspect(reason)}"}
    end
  end

  # Counted only in an archive that carries the groups (Export All), so a
  # tests or pipelines export reads as it did before format 17.
  defp resource_counts(resources) when map_size(resources) == 0, do: %{}

  defp resource_counts(resources) do
    Map.new(TenantResources.groups(), fn group ->
      {TenantResources.directory(group), length(Map.get(resources, group, []))}
    end)
  end

  # Counted only when the archive carries them (Export All with the
  # resources licence), so other archives read as before format 18.
  defp record_counts([]), do: %{}

  defp record_counts(docs),
    do: %{"resource_records" => docs |> Enum.map(&length(&1["records"] || [])) |> Enum.sum()}

  defp add_intake_files(intake_records, acc) do
    for {module, group} <- intake_groups(),
        doc <- Map.get(intake_records, group, []),
        reduce: acc do
      {files, used} ->
        entry = group |> module.entry_name(doc) |> sanitize_filename()
        filename = unique_filename("#{group}/#{entry}.yaml", used)
        {[{filename, Exporter.to_yaml(doc)} | files], MapSet.put(used, filename)}
    end
  end

  # Counted only when the archive carries any (Export All, format 22).
  defp intake_counts(records) do
    for {_module, group} <- intake_groups(),
        (docs = Map.get(records, group, [])) != [],
        into: %{},
        do: {to_string(group), length(docs)}
  end

  # Requests, their conversations (format 23), tasks (format 24) and
  # alerts and Solved before entries (format 25) travel together; the alert
  # rules' settings with them.
  defp intake_groups do
    Enum.map(IntakeRecords.groups(), &{IntakeRecords, &1}) ++
      Enum.map(ConversationRecords.groups(), &{ConversationRecords, &1}) ++
      Enum.map(WorkRecords.groups(), &{WorkRecords, &1}) ++
      Enum.map(AlertRecords.groups(), &{AlertRecords, &1}) ++
      Enum.map(SpecRecords.groups(), &{SpecRecords, &1})
  end

  defp only_sections(settings, nil), do: settings

  defp only_sections(settings, sections),
    do: Map.take(settings, ["format_version", "resource_type" | sections])

  defp drop_variable_values(meta, true), do: meta

  defp drop_variable_values(
         %{"requires" => %{"variables" => variables} = requires} = meta,
         false
       ),
       do: %{
         meta
         | "requires" => %{
             requires
             | "variables" => Enum.map(variables, &Map.delete(&1, "value"))
           }
       }

  defp drop_variable_values(meta, false), do: meta

  # A definition's reverse site is written by its name; without the names
  # (logged) it keeps the id, which an import then reports as unknown. Its
  # releases and examples go with it; without them (logged) it goes alone.
  @doc """
  The export documents of `definitions`, each with its reverse site's name,
  its releases and its examples; `clients?` false leaves out the names of
  the clients its scopes name (`ApiDefinitionImport.document/5`).
  """
  @spec api_definition_documents([map()], String.t(), boolean()) :: [map()]
  def api_definition_documents([], _tenant_id, _clients?), do: []

  def api_definition_documents(definitions, tenant_id, clients?) do
    names =
      case ApiDefinitionImport.site_names(tenant_id) do
        {:ok, names} -> names
        :error -> %{}
      end

    releases =
      case ApiDefinitionImport.releases_by_definition(tenant_id) do
        {:ok, releases} -> releases
        :error -> %{}
      end

    # Logged by `for_export/2`; without them each definition goes alone.
    examples =
      case ApiExamples.for_export(tenant_id, nil) do
        {:ok, examples} -> examples
        :error -> %{}
      end

    Enum.map(
      definitions,
      &ApiDefinitionImport.document(
        &1,
        names,
        Map.get(releases, &1.id, []),
        Map.get(examples, &1.id, []),
        clients: clients?
      )
    )
  end

  @doc """
  Extracts a ZIP archive and returns parsed contents.

  Returns `{:ok, contents}` or `{:error, reason}` where contents is:
  ```
  %{
    meta: map,
    settings: map | nil,
    pipelines: [map],
    tests: [map],
    recipes: [map],
    schemas: [map],
    api_definitions: [map],
    tenant_resources: %{group => [map]},   # format 17, `TenantResources`
    resource_records: [map | {:unreadable, filename, message}],
                               # format 18, `ResourceRecords`, one per resource file
    request_types: [map],       # format 22, `IntakeRecords`
    requests: [map],
    conversation_messages: [map], # format 23, `ConversationRecords`
    conversation_files: [map],
    work_tasks: [map], # format 24, `WorkRecords`
    alerts: [map],     # format 25, `AlertRecords`
    alert_rules: [map],
    alert_entries: [map],
    specs: [map],      # format 29, `SpecRecords`
    routing_rules?: boolean   # present when the archive has a pre-pipelines `rules/` entry
    proxy_users?: boolean     # present when the archive has a `proxy_users/` entry (before format 20)
    not_documents: [filename] # present when a listed entry reads as a scalar or a list; it is
                              # in no group
    bodies: %{hash => binary}
  }
  ```
  """
  # Maximum total decompressed size: 100MB
  @max_extract_size 100 * 1024 * 1024
  # Maximum number of entries in a ZIP archive
  @max_entry_count 10_000
  # Maximum size of one YAML entry. The YAML parser holds some forty times a
  # document's size in memory while it parses. The exporter keeps these
  # entries small (a text body over 64 KB and every binary body travel in
  # `bodies/`), so the limit costs a real archive nothing.
  @max_yaml_entry_size 1024 * 1024
  # Most bytes the `resources/*.json` entries of one archive may hold
  # together. They are decoded whole and every decoded file is held until
  # the import ends: a record list costs some five times its JSON in
  # memory, and a file of empty objects some thirteen times. The limit is
  # on the entries together because a cap on each would still let many of
  # them fill the 100 MB archive.
  @max_resource_records_size 32 * 1024 * 1024
  # Most bytes the YAML entries of one archive may hold together: each is
  # parsed whole and held until the import ends, at up to some ten times
  # its size, and the limit on each would still let a hundred of them fill
  # the archive.
  @max_yaml_total_size 50 * 1024 * 1024

  # The limits are checked against the archive's directory, which
  # `:zip.table/1` reads without inflating anything. The sizes in it are what
  # the archive claims, so each entry is then inflated here with its claimed
  # size as a ceiling: `:zip.unzip/2` inflates whatever the data expands to
  # and would only let the limits be checked afterwards.

  def extract_archive(zip_binary) when is_binary(zip_binary) do
    with {:ok, files} <- read_files(zip_binary), do: parse_files(files)
  end

  @doc """
  The files of a ZIP, in archive order, each path with its bytes, under
  the limits `extract_archive/1` reads an archive with: `{:ok, files}` or
  `{:error, message}` (logged).
  """
  @spec read_files(binary()) :: {:ok, [{String.t(), binary()}]} | {:error, String.t()}
  def read_files(zip_binary) when is_binary(zip_binary) do
    with {:ok, entries} <- list_entries(zip_binary),
         :ok <-
           entries
           |> Enum.map(&{to_string(zip_file(&1, :name)), declared_size(&1)})
           |> check_sizes(),
         {:ok, files} <- read_entries(zip_binary, entries) do
      {:ok, files |> Enum.reverse() |> Enum.map(fn {name, bytes} -> {to_string(name), bytes} end)}
    end
  end

  @doc "An archive's contents read from the files `read_files/1` gave."
  @spec parse_files([{String.t(), binary()}]) :: {:ok, map()}
  def parse_files(files), do: parse_entries(files)

  defp list_entries(zip_binary) do
    case :zip.table(zip_binary) do
      {:ok, table} ->
        {:ok, for(zip_file() = entry <- table, do: entry)}

      {:error, reason} ->
        Logger.error("Failed to extract ZIP archive: #{inspect(reason)}")
        {:error, "Failed to extract archive: #{inspect(reason)}"}
    end
  end

  # The limits on what an import reads, over each entry's name and size:
  # the sizes an archive declares on import (`read_files/1`), the bytes
  # about to be written on export (`create_archive/4`), so an export is
  # never one the import refuses.
  defp check_sizes(sizes) do
    with :ok <- check_declared(sizes),
         :ok <- check_yaml_entries(sizes),
         :ok <- check_yaml_total(sizes) do
      check_resource_entries(sizes)
    end
  end

  defp check_declared(sizes) do
    entry_count = length(sizes)
    total_size = sizes |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    cond do
      entry_count > @max_entry_count ->
        Logger.error(
          "ZIP archive exceeds maximum entry count: #{entry_count} entries (max #{@max_entry_count})"
        )

        {:error, "Archive has too many entries: #{entry_count} (max #{@max_entry_count})"}

      total_size > @max_extract_size ->
        Logger.error(
          "ZIP archive exceeds maximum size: #{total_size} bytes (max #{@max_extract_size})"
        )

        {:error,
         "Archive too large: decompressed size exceeds #{div(@max_extract_size, 1024 * 1024)}MB limit"}

      true ->
        :ok
    end
  end

  defp declared_size(zip_file(info: info)), do: file_info(info, :size)

  @doc "The most bytes one YAML entry may hold (`ReleaseDirectory.read/1` holds a release's files to it too)."
  @spec max_yaml_entry_size() :: pos_integer()
  def max_yaml_entry_size, do: @max_yaml_entry_size

  defp check_yaml_entries(sizes) do
    oversized =
      Enum.find(sizes, fn {name, size} -> parsed_yaml?(name) and size > @max_yaml_entry_size end)

    case oversized do
      nil ->
        :ok

      {name, size} ->
        Logger.error(
          "ZIP archive entry #{name} exceeds the YAML entry size: " <>
            "#{size} bytes (max #{@max_yaml_entry_size})"
        )

        {:error,
         "Archive entry #{name} is too large: a YAML entry may be at most " <>
           "#{div(@max_yaml_entry_size, 1024 * 1024)} MB"}
    end
  end

  @doc "The most bytes the YAML entries of one archive may hold together."
  @spec max_yaml_total_size() :: pos_integer()
  def max_yaml_total_size, do: @max_yaml_total_size

  defp check_yaml_total(sizes) do
    total = for {name, size} <- sizes, parsed_yaml?(name), reduce: 0, do: (sum -> sum + size)

    if total > @max_yaml_total_size do
      Logger.error(
        "ZIP archive YAML entries exceed their size: #{total} bytes (max #{@max_yaml_total_size})"
      )

      {:error,
       "Archive's YAML entries are too large: they may hold at most " <>
         "#{div(@max_yaml_total_size, 1024 * 1024)} MB together"}
    else
      :ok
    end
  end

  defp parsed_yaml?(name), do: yaml_entry?(name) or foldered_yaml_entry?(name)

  @doc "The most bytes the `resources/*.json` entries of one archive may hold together."
  @spec max_resource_records_size() :: pos_integer()
  def max_resource_records_size, do: @max_resource_records_size

  defp check_resource_entries(sizes) do
    total = for {name, size} <- sizes, resource_entry?(name), reduce: 0, do: (sum -> sum + size)

    if total > @max_resource_records_size do
      Logger.error(
        "ZIP archive resource records exceed their size: " <>
          "#{total} bytes (max #{@max_resource_records_size})"
      )

      {:error,
       "Archive's resource records are too large: the resources/*.json entries may hold " <>
         "at most #{div(@max_resource_records_size, 1024 * 1024)} MB together"}
    else
      :ok
    end
  end

  # The entries `classify_and_parse/3` decodes as resource records.
  defp resource_entry?("resources/" <> name), do: String.ends_with?(name, ".json")
  defp resource_entry?(_name), do: false

  # The directories whose `.yaml` entries `classify_and_parse/3` parses,
  # and the key each goes under. `yaml_entry?/1` size-checks exactly these,
  # so a directory added here is checked with no second list to keep in
  # step.
  @listed_dirs %{
    "pipelines" => :pipelines,
    "tests" => :tests,
    "recipes" => :recipes,
    "schemas" => :schemas,
    "api_definitions" => :api_definitions,
    "environments" => {:tenant_resources, :environments},
    "variables" => {:tenant_resources, :tenant_variables},
    "usage_plans" => {:tenant_resources, :usage_plans},
    "trusted_issuers" => {:tenant_resources, :trusted_issuers},
    "reverse_sites" => {:tenant_resources, :reverse_sites},
    "clients" => {:tenant_resources, :clients},
    "systems" => {:tenant_resources, :systems},
    "dismissed_hosts" => {:tenant_resources, :dismissed_hosts},
    "people" => {:tenant_resources, :people},
    "request_types" => :request_types,
    "requests" => :requests,
    # The same two before format 27.
    "intake_types" => :request_types,
    "intakes" => :requests,
    "conversation_messages" => :conversation_messages,
    "conversation_files" => :conversation_files,
    "work_tasks" => :work_tasks,
    "alerts" => :alerts,
    "alert_rules" => :alert_rules,
    "alert_entries" => :alert_entries,
    "specs" => :specs
  }

  # The entries `classify_and_parse/3` hands to the YAML parser.
  defp yaml_entry?("meta.yaml"), do: true
  defp yaml_entry?("settings.yaml"), do: true
  defp yaml_entry?("release.yaml"), do: true

  defp yaml_entry?(filename) do
    case String.split(filename, "/", parts: 2) do
      [dir, _rest] -> is_map_key(@listed_dirs, dir) and String.ends_with?(filename, ".yaml")
      [_top] -> false
    end
  end

  # A release directory zipped with its folder (`release-1.0.0/release.yaml`,
  # `ReleaseDirectory.read/1`) is parsed below that folder.
  defp foldered_yaml_entry?(name) do
    case String.split(name, "/", parts: 2) do
      [_folder, rest] -> yaml_entry?(rest)
      [_top] -> false
    end
  end

  defp read_entries(zip_binary, entries) do
    entries
    |> Enum.reject(fn zip_file(name: name) -> List.last(name) == ?/ end)
    |> Enum.reduce_while({:ok, []}, fn zip_file(name: name) = entry, {:ok, files} ->
      case read_entry(zip_binary, entry) do
        {:ok, content} ->
          {:cont, {:ok, [{name, content} | files]}}

        {:error, reason} ->
          Logger.error("Failed to extract ZIP archive: entry #{name} #{reason}")
          {:halt, {:error, "Failed to extract archive: entry #{name} #{reason}"}}
      end
    end)
  end

  # An entry is a local header, the file name and extra field that header
  # sizes, then `comp_size` bytes of data. The compressed size and the offset
  # come from the directory; a local header may carry zeros for the sizes and
  # the checksum (flag bit 3) and put them in a descriptor after the data.
  defp read_entry(zip_binary, zip_file(offset: offset, comp_size: comp_size) = entry) do
    case zip_binary do
      <<_::binary-size(^offset), @local_header::little-32, _version::16, flags::little-16,
        method::little-16, _time::16, _date::16, crc::little-32, _sizes::64, name_len::little-16,
        extra_len::little-16, _name::binary-size(name_len), _extra::binary-size(extra_len),
        data::binary-size(^comp_size), rest::binary>> ->
        with :ok <- check_readable(flags),
             {:ok, content} <- decompress(method, data, declared_size(entry)) do
          check_crc(content, entry_crc(flags, crc, rest))
        end

      _ ->
        {:error, "lies outside the archive"}
    end
  end

  defp check_readable(flags) when band(flags, @encrypted) != 0, do: {:error, "is encrypted"}
  defp check_readable(_flags), do: :ok

  defp decompress(@stored, data, limit) when byte_size(data) <= limit, do: {:ok, data}
  defp decompress(@stored, _data, _limit), do: {:error, "is larger than its declared size"}

  defp decompress(@deflated, data, limit) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, @raw_deflate)
      inflate(z, :zlib.safeInflate(z, data), limit, 0, [])
    rescue
      ErlangError -> {:error, "is not valid compressed data"}
    after
      :zlib.close(z)
    end
  end

  defp decompress(method, _data, _limit),
    do: {:error, "uses unsupported compression method #{method}"}

  # `:zlib.safeInflate/2` hands back a bounded piece at a time, so an entry
  # that expands past its declared size is dropped a piece after it does.
  defp inflate(z, {status, output}, limit, size, acc) do
    size = size + IO.iodata_length(output)

    cond do
      size > limit -> {:error, "is larger than its declared size"}
      status == :finished -> {:ok, IO.iodata_to_binary([acc, output])}
      true -> inflate(z, :zlib.safeInflate(z, []), limit, size, [acc, output])
    end
  end

  defp entry_crc(flags, crc, _rest) when band(flags, @data_descriptor) == 0, do: crc
  defp entry_crc(_flags, _crc, <<@descriptor::little-32, crc::little-32, _::binary>>), do: crc
  defp entry_crc(_flags, _crc, <<crc::little-32, _::binary>>), do: crc
  defp entry_crc(_flags, _crc, _rest), do: nil

  defp check_crc(content, crc) do
    if :erlang.crc32(content) == crc do
      {:ok, content}
    else
      {:error, "does not match its checksum"}
    end
  end

  defp parse_entries(entries) do
    result = %{
      meta: nil,
      settings: nil,
      pipelines: [],
      tests: [],
      recipes: [],
      schemas: [],
      api_definitions: [],
      tenant_resources: %{},
      resource_records: [],
      request_types: [],
      requests: [],
      conversation_messages: [],
      conversation_files: [],
      work_tasks: [],
      alerts: [],
      alert_rules: [],
      alert_entries: [],
      specs: [],
      bodies: %{},
      files: %{}
    }

    result =
      Enum.reduce(entries, result, fn {filename_charlist, content}, acc ->
        classify_and_parse(to_string(filename_charlist), content, acc)
      end)

    {:ok, result}
  end

  defp classify_and_parse("meta.yaml", content, acc),
    do: parse_yaml_into(content, acc, :meta)

  defp classify_and_parse("settings.yaml", content, acc),
    do: parse_yaml_into(content, acc, :settings)

  # A file a step pins (`StepFiles`), read back by its path under files/.
  defp classify_and_parse("files/" <> path, content, acc),
    do: %{acc | files: Map.put(acc.files, path, content)}

  defp classify_and_parse("bodies/" <> _ = filename, content, acc) do
    hash = filename |> Path.basename() |> Path.rootname()
    %{acc | bodies: Map.put(acc.bodies, hash, content)}
  end

  # A resource package's records (`ResourceRecords`), JSON, read whole:
  # `check_resource_entries/1` bounds the entries together.
  defp classify_and_parse("resources/" <> _ = filename, content, acc) do
    if resource_entry?(filename) do
      case Jason.decode(content) do
        {:ok, %{} = parsed} ->
          %{acc | resource_records: [parsed | acc.resource_records]}

        {:ok, _not_a_document} ->
          Logger.warning("Archive entry #{filename} is not a document; it is left out")
          not_document(acc, filename)

        # Kept as a refusal the importer reports with the file's name, so
        # a damaged file is not lost without a word.
        {:error, reason} ->
          message = Exception.message(reason)
          Logger.warning("Failed to parse JSON entry #{filename}: #{message}")
          %{acc | resource_records: [{:unreadable, filename, message} | acc.resource_records]}
      end
    else
      acc
    end
  end

  defp classify_and_parse(filename, content, acc) do
    case String.split(filename, "/", parts: 2) do
      # An archive written before pipelines replaced routing rules. The
      # importer refuses it; its entries are not read.
      ["rules", _rest] ->
        Map.put(acc, :routing_rules?, true)

      # An archive written before proxy users became clients (format 20).
      # The importer refuses it; its entries are not read.
      ["proxy_users", _rest] ->
        Map.put(acc, :proxy_users?, true)

      [dir, _rest] when is_map_key(@listed_dirs, dir) ->
        if String.ends_with?(filename, ".yaml"),
          do: parse_yaml_into_list(content, acc, Map.fetch!(@listed_dirs, dir), filename),
          else: acc

      _other ->
        acc
    end
  end

  defp parse_yaml_into(content, acc, key) do
    case YamlValues.parse(content) do
      {:ok, parsed} ->
        Map.put(acc, key, parsed)

      {:error, reason} ->
        Logger.warning("Failed to parse YAML for #{key}: #{inspect(reason)}")
        acc
    end
  end

  # A listed entry that reads as a scalar or a list is not a document
  # (a file edited by hand): it is dropped here, under `:not_documents`
  # with its file name, so that no group's importer is handed one and the
  # import can name the file it refuses.
  defp parse_yaml_into_list(content, acc, target, filename) do
    case YamlValues.parse(content) do
      {:ok, %{} = parsed} ->
        put_listed(acc, target, parsed)

      {:ok, _not_a_document} ->
        Logger.warning("Archive entry #{filename} is not a document; it is left out")
        not_document(acc, filename)

      {:error, reason} ->
        Logger.warning("Failed to parse YAML entry #{filename}: #{inspect(reason)}")
        acc
    end
  end

  defp put_listed(acc, {:tenant_resources, group}, parsed) do
    update_in(
      acc,
      [:tenant_resources],
      &Map.update(&1, group, [parsed], fn l -> [parsed | l] end)
    )
  end

  defp put_listed(acc, key, parsed), do: Map.update!(acc, key, &[parsed | &1])

  defp not_document(acc, filename),
    do: Map.update(acc, :not_documents, [filename], &[filename | &1])

  defp add_test_entry(test, {acc_files, acc_bodies, used}, scope) do
    # Header/query/body-attribute/condition/assertion/snapshot masking
    # (TestMasking) is independent of body-file masking
    # (Exporter.export_test/2's own `scope`); both are needed under a masked
    # scope, neither under `:unmasked`.
    masked_test = if scope == :unmasked, do: test, else: TestMasking.mask(test, scope)

    # The archive carries a bodies/ sidecar, so large and binary bodies
    # travel as references rather than inline
    test_map = Exporter.export_test(masked_test, bodies: :ref, scope: scope)
    type_dir = to_string(test.type) <> "s"

    filename =
      unique_filename("tests/#{type_dir}/#{sanitize_filename(test.name || test.id)}.yaml", used)

    acc_bodies = Map.merge(acc_bodies, collect_bodies(test, scope))

    {[{filename, Exporter.to_yaml(test_map)} | acc_files], acc_bodies, MapSet.put(used, filename)}
  end

  # Collect referenced bodies for both sides (file-stored bodies are read back
  # from disk; binary bodies are always referenced, never inlined). A body
  # `Exporter.effective_body/3` could not mask is left out here: the test's
  # own map already carries a `body_ref` for it (computed from the same
  # content, so the hash matches), and no sidecar entry for that hash is
  # exactly how the importer is told to leave it out.
  defp collect_bodies(test, scope) do
    Enum.reduce([:response, :request], %{}, fn side, acc ->
      case Exporter.effective_body(test, side, scope) do
        nil ->
          acc

        {:unavailable, _raw} ->
          acc

        {kind, body} ->
          body |> Exporter.extract_body(kind) |> elem(1) |> then(&Map.merge(acc, &1))
      end
    end)
  end

  # Only stamped when the archive is actually masked: an unmasked archive
  # must stay byte for byte what it was before this field existed.
  defp mark_masked(meta, :unmasked), do: meta

  defp mark_masked(meta, _scope) do
    Map.merge(meta, %{"masked" => true, "mask_token" => DataMasker.mask_value()})
  end

  defp unique_filename(filename, used) do
    if MapSet.member?(used, filename) do
      base = Path.rootname(filename)
      ext = Path.extname(filename)

      Enum.find_value(2..(MapSet.size(used) + 2), fn n ->
        candidate = "#{base}-#{n}#{ext}"
        if MapSet.member?(used, candidate), do: nil, else: candidate
      end)
    else
      filename
    end
  end

  defp sanitize_filename(nil), do: "unnamed"

  defp sanitize_filename(name) do
    name
    |> String.replace(~r/[^\w\s\-.]/, "_")
    |> String.replace(~r/\s+/, "_")
    |> String.downcase()
    |> String.trim("_")
    |> case do
      "" -> "unnamed"
      name -> name
    end
  end
end
