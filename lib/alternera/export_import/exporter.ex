defmodule Alternera.ExportImport.Exporter do
  @moduledoc """
  Serializes Tests, Pipelines, Recipes and Tenant Settings to YAML format.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.BodyEgress
  alias Alternera.BodyStorage
  alias Alternera.DataMasker
  alias Alternera.ExportImport.Format
  alias Alternera.ExportImport.Hooks
  alias Alternera.ExportImport.ReleaseClosure
  alias Alternera.ExportImport.StepFiles
  alias Alternera.OrderedMap
  alias Alternera.Pipelines
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Pipelines.VariableManifest
  alias Alternera.Testing.PipelineTests

  @inline_threshold 64 * 1024

  @doc """
  Export a Test resource to a YAML-ready map.

  `bodies:` decides how a body that cannot sit in YAML as plain text travels:

  - `:inline` (the default, for a single-file export) — text bodies of any
    size stay inline, a binary body is inlined base64-encoded and marked
    `"body_encoding" => "base64"`. The file is self-contained.
  - `:ref` (the archive) — a text body over #{div(@inline_threshold, 1024)} KB
    and every binary body become a `body_ref` to a `bodies/<sha256>.bin`
    sidecar the archive carries (see `extract_body/2`).

  A single-file export must never carry a `body_ref` for an ordinary body:
  there is no sidecar to resolve it against, and the importer would land the
  test without its body. The one deliberate exception is `scope` (see below):
  a body that cannot be masked also lands as an (unresolvable) `body_ref` here,
  on purpose — the importer already treats a `body_ref` with nothing to
  resolve it against as "leave this body out", which is exactly what an
  unmaskable body must do.

  `scope` (a `t:Alternera.DataMasker.scope/0`, default `:unmasked`) is for
  a caller exporting for an actor who may not see this tenant's recorded data
  unmasked (`Alternera.MaskingAccess`). The caller is expected to have
  already run `test` through `Alternera.Testing.TestMasking.mask/2`, which
  masks headers, query params, `conditions`/`assertions`, the
  `source_exchange_snapshot`, and the `response_text_body` /
  `request_text_body` attributes; passing `scope` here additionally:

    * marks the export `"masked" => true` with the `"mask_token"` in use, so
      an importer can tell a masked file from one where a literal mask token
      was really stored;
    * masks a FILE-STORED body, which `TestMasking.mask/2` cannot reach since
      it never touches disk: the file is read, decompressed if needed and
      masked exactly like a body download
      (`Alternera.BodyEgress.decompress/3` then `mask_text/3`) — see
      `effective_body/3`. A binary body is never masked and passes as stored.

  Under `:unmasked` nothing here changes: the export is byte for byte what it
  was before `scope` existed.
  """
  def export_test(%{} = test, opts \\ []) do
    bodies = Keyword.get(opts, :bodies, :inline)
    scope = Keyword.get(opts, :scope, :unmasked)

    base = %{
      "format_version" => Format.current_version(),
      "resource_type" => "test",
      "id" => test.id,
      "name" => test.name,
      "type" => to_string(test.type),
      # When it was created, which an import keeps: what tells tests of
      # one name apart on the next import (`Importer.match_tests/2`), and
      # the order mocks of one priority are tried in.
      "created_at" => created_at(test),
      "description" => test.description,
      "priority" => test.priority,
      "host_pattern" => Map.get(test, :host_pattern),
      "enabled" => test.enabled,
      "labels" => export_map(test.labels),
      "conditions" => export_map(test.conditions),
      "assertions" => export_map(test.assertions),
      "similarity_config" => export_map(test.similarity_config),
      "url_pattern_config" => export_map(test.url_pattern_config),
      "ignored_diff_patterns" => export_map(test.ignored_diff_patterns)
    }

    base
    |> mark_masked(scope)
    |> maybe_add_request(test, bodies, scope)
    |> maybe_add_response(test, bodies, scope)
    |> maybe_add_probe_fields(test)
  end

  defp created_at(%{inserted_at: %DateTime{} = at}), do: DateTime.to_iso8601(at)
  defp created_at(_test), do: nil

  # Only stamped when the export is actually masked: an unmasked export must
  # stay byte for byte what it was before this field existed.
  defp mark_masked(map, :unmasked), do: map

  defp mark_masked(map, _scope) do
    Map.merge(map, %{"masked" => true, "mask_token" => DataMasker.mask_value()})
  end

  @doc """
  Export a Pipeline resource to a YAML-ready map: its flow and On error,
  deadline and match. A step's settings are written `configuration`, the
  editor's word for them (format version 6). A call step carries the called
  pipeline's name (`pipeline_name`) next to its id, a Request or Anypoint MQ step its
  client's display name (`as_client_name`) next to `as_client_id`, and
  an access block the names of its clients (`access_client_names`, id
  to name) next to `access_clients`, so an import into another tenant can
  find the pipeline or user it means (`Importer`). `names` maps pipeline ids to names and `users` client
  ids to display names (an archive passes the tenant's, `pipeline_names/1`
  and `client_names/1`); without them the names are read. `opts`:
  `:scope` (a `t:Alternera.DataMasker.scope/0`, default `:unmasked`),
  which masks the recorded values of the pipeline's tests
  (`Testing.PipelineTests.export_tests/3`); `:triggers`, `:read` to write
  the pipeline's triggers (`Pipelines.Triggers.Transfer`) or the
  documents to write, none by default. A stored pipeline's document always
  has `tests`, and `triggers` when they are asked for, each an empty list
  when the pipeline has none; a release's pipeline (`:tests` a list) has
  `tests` only when the release froze some for it.
  """
  def export_pipeline(%{} = rule, names \\ nil, users \\ nil, opts \\ []) do
    names = export_names(rule, names, users)

    %{
      "format_version" => Format.current_version(),
      "resource_type" => "pipeline",
      "id" => rule.id,
      "name" => rule.name,
      "description" => rule.description,
      "host_pattern" => rule.host_pattern,
      "priority" => rule.priority,
      "enabled" => rule.enabled,
      "conditions" => rule.conditions || [],
      "before" => export_flow(Map.get(rule, :before) || [], names),
      "implementation" => export_flow(Map.get(rule, :implementation) || [], names),
      "after" => export_flow(Map.get(rule, :after) || [], names),
      "on_error" => export_flow(Map.get(rule, :on_error) || [], names),
      "deadline_ms" => Map.get(rule, :deadline_ms) || Pipelines.Runner.default_timeout_ms(),
      "body_max_bytes" => Map.get(rule, :body_max_bytes),
      "over_limit" => Map.get(rule, :over_limit) || "refuse",
      "failure_log_level" => Map.get(rule, :failure_log_level) || "debug",
      "request_body_index" => body_index(rule, :request_body_index),
      "response_body_index" => body_index(rule, :response_body_index),
      "labels" => export_map(rule.labels)
    }
    # Only a private pipeline says so (`Pipelines.Private`): the export
    # of any other stays as it was.
    |> then(&if Map.get(rule, :private) == true, do: Map.put(&1, "private", true), else: &1)
    # Only a pipeline with an access block writes it (`Pipelines.Access`).
    |> put_access(rule, names.users)
    |> Map.merge(declarations(rule))
    |> with_tests(rule, Keyword.get(opts, :scope, :unmasked), Keyword.get(opts, :tests))
    |> with_triggers(rule, users, Keyword.get(opts, :triggers))
  end

  # A pipeline's `request_body_index` or `response_body_index`, `"auto"`
  # when it has none.
  defp body_index(%{} = map, key), do: Map.get(map, key) || "auto"

  # The pipeline's triggers (`Pipelines.Triggers.Transfer`), only when
  # asked for (`triggers: :read`, or the documents a release froze): a
  # version, a diff and the text view have none. Asked for, the key is
  # always written, an empty list for a pipeline without triggers: that
  # is what tells an Overwrite all import that the pipeline has none
  # (`Importer`), where a file without the key says nothing about them.
  # Triggers that could not be read (logged) leave the key out.
  defp with_triggers(exported, _rule, _users, nil), do: exported

  defp with_triggers(exported, _rule, _users, frozen) when is_list(frozen),
    do: Map.put(exported, "triggers", frozen)

  defp with_triggers(exported, %{id: id, tenant_id: tenant_id}, users, :read)
       when not is_nil(id) do
    case Transfer.read_documents([to_string(id)], tenant_id, users) do
      {:ok, docs} -> Map.put(exported, "triggers", Map.get(docs, to_string(id), []))
      :error -> exported
    end
  end

  defp with_triggers(exported, _rule, _users, :read), do: exported

  # The pipeline's tests (spec 067, format 7), an empty list for a stored
  # pipeline without tests, as its triggers are written: an import
  # replaces the pipeline's tests with the list, and a file without the
  # key leaves them alone. Tests that could not be read (logged) leave the
  # key out. They hold recorded values, so they are masked under `scope`
  # as a mock's export is. A release's pipeline with no frozen tests
  # (`frozen_tests/3`) keeps the key out: a release froze what its tests
  # were, and its import must not read "none frozen" as "remove the tests
  # the target saved".
  defp with_tests(exported, _rule, _scope, []), do: exported

  defp with_tests(exported, _rule, _scope, [_ | _] = frozen),
    do: Map.put(exported, "tests", frozen)

  defp with_tests(exported, %{id: id, tenant_id: tenant_id}, scope, nil) when not is_nil(id) do
    case PipelineTests.read_export_tests(id, tenant_id, scope) do
      {:ok, tests} -> Map.put(exported, "tests", tests)
      :error -> exported
    end
  end

  defp with_tests(exported, _rule, _scope, nil), do: exported

  # What the pipeline declares (spec 059): its parameters, call and
  # wrapper ones, and the context it owns (spec 063).
  defp put_access(doc, rule, users) do
    [:access_groups, :access_clients, :access_scopes]
    |> Enum.reduce(doc, fn key, doc ->
      case Map.get(rule, key) do
        [_ | _] = list -> Map.put(doc, Atom.to_string(key), list)
        _ -> doc
      end
    end)
    |> put_access_user_names(users)
  end

  # The clients' names, only those found: a user deleted since keeps
  # just its id.
  defp put_access_user_names(%{"access_clients" => ids} = doc, users) do
    case Map.new(for id <- ids, name = Map.get(users, to_string(id)), do: {to_string(id), name}) do
      names when map_size(names) == 0 -> doc
      names -> Map.put(doc, "access_client_names", names)
    end
  end

  defp put_access_user_names(doc, _users), do: doc

  defp declarations(rule),
    do: %{
      "parameters" => Map.get(rule, :parameters) || [],
      "context" => Map.get(rule, :context) || []
    }

  @doc """
  A release as one document: its name and note, and each pipeline at the
  revision the release pinned with the tests it froze, not as they are saved
  now (a release made before it froze tests has the ones saved), and the
  registry schemas and API definitions they refer to as the release pinned
  them (`ReleaseClosure`), and the API versions it recorded by definition
  name (`api_versions`). The importer lands it as a ready release
  (`Pipelines.Releases`) that records those versions. `{:ok, map}`, or `{:error, reason}` (logged) when
  a pinned revision cannot be read: a file short of a pipeline or of what
  it refers to would release something else than was tested.
  """
  @spec export_release(map(), DataMasker.scope()) :: {:ok, map()} | {:error, term()}
  def export_release(%{tenant_id: tenant_id, selection: selection} = release, scope) do
    with {:ok, pipelines} <- pinned_pipelines(tenant_id, selection),
         {:ok, contracts} <- ReleaseClosure.of(release, pipelines) do
      names = Map.merge(called_names(pipelines, tenant_id), pipeline_names(pipelines))
      users = if pipelines == [], do: %{}, else: client_names(tenant_id)

      exported =
        Enum.map(pipelines, fn pipeline ->
          tests = frozen_tests(release, pipeline, scope)
          triggers = frozen_triggers(release, pipeline)

          export_pipeline(pipeline, names, users,
            scope: scope,
            tests: tests,
            triggers: triggers
          )
        end)

      {:ok,
       %{
         "format_version" => Format.current_version(),
         "resource_type" => "pipeline_release",
         "name" => release.name,
         "note" => release.note,
         "number" => release.number,
         "version" => release.version,
         "exported_at" => DateTime.to_iso8601(DateTime.utc_now()),
         "pipelines" => exported
       }
       |> put_contracts(contracts)
       |> put_api_versions(release, contracts)
       |> with_requires(with_triggers(pipelines, exported), tenant_id)
       |> StepFiles.put_files(pipelines, tenant_id)}
    end
  end

  # The schemas and API definitions the pipelines refer to
  # (`ReleaseClosure`), each list left out when empty.
  defp put_contracts(doc, %{schemas: schemas, api_definitions: definitions}) do
    for {key, [_ | _] = list} <- [{"schemas", schemas}, {"api_definitions", definitions}],
        into: doc,
        do: {key, list}
  end

  # The API versions the release recorded (`PipelineRelease.api_versions`)
  # by definition name, as the release pinned it: an id means nothing in
  # another tenant. A definition the release did not pin (deleted before
  # it) has no name to go by and is left out, logged. Left out when none.
  defp put_api_versions(doc, release, contracts) do
    names = Map.get(contracts, :definition_names, %{})

    {named, unnamed} =
      (Map.get(release, :api_versions) || %{})
      |> Enum.split_with(fn {id, _version} -> Map.has_key?(names, id) end)

    if unnamed != [],
      do:
        Logger.warning(
          "A release file of tenant #{release.tenant_id} leaves out the API versions of " <>
            "definitions the release did not pin: #{inspect(unnamed)}"
        )

    case named do
      [] ->
        doc

      named ->
        Map.put(
          doc,
          "api_versions",
          named
          |> Enum.map(fn {id, version} ->
            %{"api_definition" => Map.fetch!(names, id), "version" => version}
          end)
          |> Enum.sort_by(& &1["api_definition"])
        )
    end
  end

  @doc """
  `doc` with `requires`, what `pipelines` need from the environment
  (`Pipelines.VariableManifest`; their triggers too when they carry them,
  `with_triggers/2`): every tenant variable they reference, a
  plain one with its value in `tenant_id` as the importer's suggestion, a
  secret by name and kind only. Left out when they need nothing. A masking
  scope does not change it: a plain value is configuration, not traffic.
  """
  @spec with_requires(map(), [map()], String.t() | nil) :: map()
  def with_requires(doc, pipelines, tenant_id) do
    manifest = VariableManifest.of(pipelines)

    if VariableManifest.empty?(manifest),
      do: doc,
      else: Map.put(doc, "requires", VariableManifest.to_file(manifest, tenant_id))
  end

  @doc """
  Each of `pipelines` (stored records) with the trigger documents its
  export in `exported` (`export_pipeline/4`'s maps, in the same order)
  carries, under `:triggers`, for `with_requires/3` to read their
  variables. The manifest reads a pipeline's steps from the record: an
  export writes them in its own shape.
  """
  @spec with_triggers([map()], [map()]) :: [map()]
  def with_triggers(pipelines, exported) do
    Enum.zip_with(pipelines, exported, fn pipeline, doc ->
      Map.put(pipeline, :triggers, Map.get(doc, "triggers") || [])
    end)
  end

  defp frozen_tests(%{pinned_tests: %{} = pinned, tenant_id: tenant_id}, pipeline, scope) do
    pinned |> Map.get(to_string(pipeline.id), []) |> PipelineTests.shown_frozen(tenant_id, scope)
  end

  defp frozen_tests(_release, _pipeline, _scope), do: nil

  # A release made before it froze triggers carries none.
  defp frozen_triggers(%{pinned_triggers: %{} = pinned}, pipeline),
    do: Map.get(pinned, to_string(pipeline.id), [])

  defp frozen_triggers(_release, _pipeline), do: nil

  # A Call to a pipeline the file does not hold keeps its name, the only way
  # the target tenant can find the pipeline it means.
  defp called_names(pipelines, tenant_id) do
    ids = pipelines |> Enum.flat_map(&CallTargets.called_ids/1) |> Enum.uniq()

    Pipelines.Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(authorize?: false, tenant: tenant_id)
    |> case do
      {:ok, called} ->
        pipeline_names(called)

      {:error, error} ->
        Logger.error("Failed to read the pipelines a release calls: #{inspect(error)}")
        %{}
    end
  end

  defp pinned_pipelines(tenant_id, selection) do
    selection
    |> Enum.reduce_while({:ok, []}, fn {id, revision}, {:ok, acc} ->
      case Pipelines.Revisions.fetch_whole(tenant_id, id, revision) do
        {:ok, pipeline, _saved_at} ->
          {:cont, {:ok, [pipeline | acc]}}

        {:error, error} ->
          Logger.error("Failed to read pipeline #{id} at revision #{revision}: #{inspect(error)}")
          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, pipelines} -> {:ok, Enum.sort_by(pipelines, & &1.name)}
      {:error, error} -> {:error, error}
    end
  end

  @doc "The names of pipelines by id, for `export_pipeline/2`."
  @spec pipeline_names([map()]) :: %{String.t() => String.t()}
  def pipeline_names(pipelines), do: Map.new(pipelines, &{to_string(&1.id), &1.name})

  # Every node's settings (a step's, a For each's, an around's) are its
  # `configuration`.
  defp export_flow(nodes, names) do
    Pipelines.Node.map_tree(nodes, "", fn node, _path ->
      case node do
        %{"settings" => settings} ->
          node
          |> Map.delete("settings")
          |> Map.put(
            "configuration",
            with_names(Pipelines.Node.step_kind(node), settings, names)
          )

        node ->
          node
      end
    end)
  end

  defp export_names(rule, names, users) do
    %{
      pipelines: names || call_names(rule),
      users: users || step_user_names(rule),
      user_plugins: PluginRegistry.as_client_plugin_ids()
    }
  end

  defp with_names(plugin, %{"pipeline_id" => id} = settings, names)
       when plugin in ["call", "for_each"],
       do: put_name(settings, "pipeline_name", Map.get(names.pipelines, id))

  # An Async step names the pipeline it starts and may name the client
  # its run is made as.
  defp with_names("async", settings, names) do
    settings
    |> put_name("pipeline_name", Map.get(names.pipelines, settings["pipeline_id"]))
    |> put_name("as_client_name", Map.get(names.users, settings["as_client_id"]))
  end

  defp with_names(plugin, %{"as_client_id" => id} = settings, names) do
    if plugin in names.user_plugins,
      do: put_name(settings, "as_client_name", Map.get(names.users, id)),
      else: settings
  end

  defp with_names(_plugin, settings, _names), do: settings

  defp put_name(settings, _key, nil), do: settings
  defp put_name(settings, key, name), do: Map.put(settings, key, name)

  # The steps of a pipeline's sections and On error, at any depth.
  defp flow_steps(rule) do
    Pipelines.Flow.keys()
    |> Enum.flat_map(&Pipelines.Flow.get(rule, &1))
    |> Pipelines.Node.steps_in()
  end

  @doc "The display names of a tenant's clients by id, for `export_pipeline/3`."
  @spec client_names(String.t()) :: %{String.t() => String.t()}
  def client_names(tenant_id) when is_binary(tenant_id) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> read_user_names("the clients of tenant #{tenant_id}")
  end

  defp step_user_names(rule), do: client_names_of([rule])

  @doc """
  The display names, by id, of the clients the pipelines' steps act as
  (a Request step, an Async step, another client plugin's) and their
  access blocks name, read from the tenant of the first that has one: the
  `users` of `export_pipeline/4` for several versions of one pipeline
  (`PipelinesLive.FlowHistory.text_diff/2`). No read when none names one.
  """
  @spec client_names_of([map()]) :: %{String.t() => String.t()}
  def client_names_of(rules) when is_list(rules) do
    tenant_id = Enum.find_value(rules, &Map.get(&1, :tenant_id))
    read_named_users(client_ids_of(rules), tenant_id)
  end

  @doc """
  The ids of the clients the pipelines' steps act as and their access
  blocks name, as `client_names_of/1` reads them, without a read: for
  a caller that keeps the names and reads again only for an id it has not
  seen (`PipelinesLive.Editor.TextMode`).
  """
  @spec client_ids_of([map()]) :: [String.t()]
  def client_ids_of(rules) when is_list(rules) do
    plugins = PluginRegistry.as_client_plugin_ids()
    rules |> Enum.flat_map(&named_user_ids(&1, plugins)) |> Enum.uniq()
  end

  defp named_user_ids(rule, plugins) do
    step_ids =
      rule
      |> flow_steps()
      |> Enum.flat_map(fn
        %{"plugin" => plugin, "settings" => %{"as_client_id" => id}} when is_binary(id) ->
          if plugin in plugins, do: [id], else: []

        %{"type" => "async", "settings" => %{"as_client_id" => id}} when is_binary(id) ->
          [id]

        _ ->
          []
      end)

    step_ids ++ Enum.map(Map.get(rule, :access_clients) || [], &to_string/1)
  end

  defp read_named_users(ids, tenant_id) do
    ids =
      ids
      |> Enum.uniq()
      |> Enum.flat_map(fn id ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> [uuid]
          :error -> []
        end
      end)

    case {ids, tenant_id} do
      {[], _tenant_id} ->
        %{}

      {_ids, nil} ->
        %{}

      {ids, tenant_id} ->
        Client
        |> Ash.Query.filter(id in ^ids and tenant_id == ^tenant_id)
        |> read_user_names("the clients #{inspect(ids)} act as")
    end
  end

  defp read_user_names(query, what) do
    case Ash.read(query, authorize?: false) do
      {:ok, users} ->
        Map.new(users, &{to_string(&1.id), &1.display_name})

      {:error, error} ->
        # Not "Export:": the Text layout, the assistant's pipeline text and
        # the History diff read these names too.
        Logger.error(
          "ExportImport.Exporter: could not read the names of #{what}: #{inspect(error)}"
        )

        %{}
    end
  end

  # The names of the pipelines a pipeline calls, read from its tenant.
  defp call_names(rule) do
    ids = CallTargets.called_ids(rule)

    case ids do
      [] ->
        %{}

      ids ->
        Pipelines.Pipeline
        |> Ash.Query.filter(id in ^ids)
        |> Ash.read(tenant: rule.tenant_id, authorize?: false)
        |> case do
          {:ok, pipelines} ->
            pipeline_names(pipelines)

          {:error, error} ->
            Logger.error(
              "Export: could not read the pipelines #{inspect(ids)} calls name: #{inspect(error)}"
            )

            %{}
        end
    end
  end

  @doc """
  Export Tenant settings to a YAML-ready map grouped by category.

  Every field in `Alternera.Accounts.Tenant.settings_field_groups/0` lands
  in exactly one section, except the identity pair `name` and `disabled`:
  importing those would rename or disable the destination tenant, which is not
  a setting an operator carries between instances. A guard test
  (`settings_coverage_test.exs`) walks the Tenant's field groups and fails on
  any field no section carries, so a setting added to the resource cannot be
  dropped from the export silently.

  Sections are additive and each one is optional on import: the importer treats
  a missing block as "no statement about those fields", so an export written
  before a section existed still imports unchanged. The section-to-action
  pairing lives in `Alternera.ExportImport.Importer`; note that `ssl` is
  imported through the protocol action and `redaction` through the masking
  action, and that `storage` mixes retention-owned caps with buffer tuning
  (the importer splits it by owning action).
  """
  def export_settings(%{} = tenant) do
    %{
      "format_version" => Format.current_version(),
      "resource_type" => "tenant_settings",
      "recording" => recording_section(tenant),
      "protocol" => %{
        "outbound_protocol_preference" => atom_to_string(tenant.outbound_protocol_preference),
        "inbound_protocol_preference" => atom_to_string(tenant.inbound_protocol_preference),
        "websocket_enabled" => tenant.websocket_enabled,
        # nil means "not set, use the default" for the allow-lists; it must
        # not be flattened to [] — an empty allow-list refuses every protocol.
        "allowed_inbound_protocols" => atoms_to_strings(tenant.allowed_inbound_protocols),
        "allowed_outbound_protocols" => atoms_to_strings(tenant.allowed_outbound_protocols),
        "protocol_bridging" => atom_to_string(tenant.protocol_bridging),
        "allowed_protocol_bridges" => atoms_to_strings(tenant.allowed_protocol_bridges),
        "retry_policy" => atom_to_string(tenant.retry_policy),
        "enable_response_decompression" => tenant.enable_response_decompression,
        "body_inspect_max_bytes" => tenant.body_inspect_max_bytes,
        "body_matching_enabled" => tenant.body_matching_enabled,
        "body_transformations_enabled" => tenant.body_transformations_enabled,
        "body_match_max_bytes" => tenant.body_match_max_bytes,
        "spool_threshold_bytes" => tenant.spool_threshold_bytes,
        "script_cache_max_entries" => tenant.script_cache_max_entries,
        "pipeline_error_detail" => atom_to_string(tenant.pipeline_error_detail),
        "streaming_bridge_h2_to_h1" => atom_to_string(tenant.streaming_bridge_h2_to_h1),
        "streaming_bridge_h1_to_h2" => atom_to_string(tenant.streaming_bridge_h1_to_h2),
        "bridge_refusal_action" => atom_to_string(tenant.bridge_refusal_action)
      },
      "ssl" => ssl_section(tenant),
      "rate_limits" => %{
        "rate_limit_enabled" => tenant.rate_limit_enabled,
        "rate_limit_http_per_second" => tenant.rate_limit_http_per_second,
        "rate_limit_http_per_minute" => tenant.rate_limit_http_per_minute,
        "rate_limit_http_per_hour" => tenant.rate_limit_http_per_hour,
        "rate_limit_http_per_day" => tenant.rate_limit_http_per_day,
        "rate_limit_http_per_week" => tenant.rate_limit_http_per_week,
        "rate_limit_http_per_month" => tenant.rate_limit_http_per_month,
        "rate_limit_websocket_per_second" => tenant.rate_limit_websocket_per_second,
        "rate_limit_websocket_per_minute" => tenant.rate_limit_websocket_per_minute,
        "rate_limit_websocket_per_hour" => tenant.rate_limit_websocket_per_hour,
        "rate_limit_websocket_per_day" => tenant.rate_limit_websocket_per_day,
        "rate_limit_websocket_per_week" => tenant.rate_limit_websocket_per_week,
        "rate_limit_websocket_per_month" => tenant.rate_limit_websocket_per_month,
        "rate_limit_persist_second" => tenant.rate_limit_persist_second,
        "rate_limit_persist_minute" => tenant.rate_limit_persist_minute,
        "rate_limit_persist_hour" => tenant.rate_limit_persist_hour,
        "rate_limit_persist_day" => tenant.rate_limit_persist_day,
        "rate_limit_persist_week" => tenant.rate_limit_persist_week,
        "rate_limit_persist_month" => tenant.rate_limit_persist_month
      },
      "pool" => %{
        "http1_pool_timeout_ms" => tenant.http1_pool_timeout_ms,
        "http1_idle_timeout_ms" => tenant.http1_idle_timeout_ms,
        "http2_max_connections_per_host" => tenant.http2_max_connections_per_host,
        "http2_busy_threshold" => tenant.http2_busy_threshold,
        "http2_fallback_to_http1" => tenant.http2_fallback_to_http1,
        "http2_idle_timeout_ms" => tenant.http2_idle_timeout_ms,
        "read_timeout_ms" => tenant.read_timeout_ms,
        "inbound_body_min_rate_bytes_per_sec" => tenant.inbound_body_min_rate_bytes_per_sec,
        "inbound_http2_max_concurrent_streams" => tenant.inbound_http2_max_concurrent_streams,
        "streaming_h1_pool_size" => tenant.streaming_h1_pool_size,
        "upstream_connect_timeout_ms" => tenant.upstream_connect_timeout_ms
      },
      "masking" => masking_section(tenant),
      # Not Tenant fields: the tenant's own texts for what the assistant
      # reads (`Assistant.ContextOverride`, format version 9), by part.
      "assistant" => assistant_section(tenant),
      # Nor these: the items the tenant turned off in what the assistant
      # reads (`Assistant.ContextSwitch`, format version 10). The list is
      # the whole set: an import makes it the target's.
      "assistant_switches" => assistant_switches_section(tenant),
      # The tenant's own guide topics (`Assistant.GuideTopic`, format
      # version 11), by slug.
      "assistant_guides" => assistant_guides_section(tenant),
      # The tenant's notes for the assistant per plugin
      # (`Assistant.PluginNote`, format version 12), by plugin id. A
      # release does not carry them: they are the tenant's, not a
      # pipeline's.
      "assistant_plugin_notes" => assistant_plugin_notes_section(tenant),
      # Redaction is destructive at record time: the source destroyed these
      # values before storing anything. Its own block keeps that visible to an
      # operator reading the file; the importer feeds it to the same masking
      # action as the block above.
      "redaction" => redaction_section(tenant),
      # The interval says what the numbers count; the importer converts them
      # to the destination's and never sets it there.
      "retention" => %{
        "partition_interval" => to_string(tenant.partition_interval || :week),
        "http_exchanges_retention" => tenant.http_exchanges_retention,
        "websocket_sessions_retention" => tenant.websocket_sessions_retention,
        "pipeline_executions_retention" => tenant.pipeline_executions_retention,
        "test_executions_retention" => tenant.test_executions_retention,
        "passthrough_stats_retention" => tenant.passthrough_stats_retention,
        "certificate_errors_retention" => tenant.certificate_errors_retention,
        "performance_metrics_retention" => tenant.performance_metrics_retention,
        "inbound_connections_retention" => tenant.inbound_connections_retention,
        "outbound_connections_retention" => tenant.outbound_connections_retention
      },
      "storage" => %{
        "cleanup_interval_hours" => tenant.cleanup_interval_hours,
        "compiled_versions_to_keep" => tenant.compiled_versions_to_keep,
        "body_max_size_bytes" => tenant.body_max_size_bytes,
        "websocket_max_body_size_bytes" => tenant.websocket_max_body_size_bytes
      },
      "monitor" => %{
        "monitor_max_scan_rows" => tenant.monitor_max_scan_rows,
        "search_sort_row_threshold" => tenant.search_sort_row_threshold
      },
      "store" => %{
        "store_default_ttl_seconds" => tenant.store_default_ttl_seconds,
        "store_max_entries" => tenant.store_max_entries,
        "store_max_value_bytes" => tenant.store_max_value_bytes,
        "store_tenant_max_bytes" => tenant.store_tenant_max_bytes,
        "store_tenant_max_entries" => tenant.store_tenant_max_entries,
        "cache_max_body_bytes" => tenant.cache_max_body_bytes,
        "cache_spill_threshold_bytes" => tenant.cache_spill_threshold_bytes,
        "cache_wait_ms" => tenant.cache_wait_ms
      },
      "triggers" => %{"max_trigger_runs" => tenant.max_trigger_runs},
      "async" => %{"max_async_runs" => tenant.max_async_runs},
      "connection_quota" => %{
        "max_concurrent_connections" => tenant.max_concurrent_connections
      },
      "testing" => testing_section(tenant),
      "tree_views" => %{
        "default_pipeline_organize_by" => tenant.default_pipeline_organize_by || [],
        "default_search_organize_by" => tenant.default_search_organize_by || []
      },
      "reverse_proxy" => %{
        "reverse_proxy_enabled" => tenant.reverse_proxy_enabled,
        "max_reverse_sites" => tenant.max_reverse_sites,
        "access_token_lifetime_s" => tenant.access_token_lifetime_s
      }
    }
    # A switches read that failed leaves its section out (see below).
    |> Map.reject(&match?({"assistant_switches", nil}, &1))
  end

  @doc """
  Export a tenant's pipeline recipe (`Pipelines.Recipe`, format version 8)
  to a YAML-ready map: its title, slug, description, category, labels,
  pipeline and tests texts, and whether it is stale with the reason. Not
  its id, its source pipeline nor its check time: an import matches it by
  slug and checks it again where it lands.

  A recipe holds no recorded value, so the reader's masking scope does not
  change it: the resource refuses a tests text with a masked value
  (`Recipe.masked_value_error/1`). That is checked again here, on both
  texts; a recipe that holds one anyway is logged and left out
  (`:skip`) rather than exported.
  """
  @spec export_recipe(map()) :: {:ok, map()} | :skip
  def export_recipe(%{} = recipe) do
    case Recipe.masked_value_error(recipe.tests_text) ||
           Recipe.masked_value_error(recipe.pipeline_text) do
      nil ->
        {:ok,
         %{
           "format_version" => Format.current_version(),
           "resource_type" => "recipe",
           "title" => recipe.title,
           "slug" => recipe.slug,
           "description" => recipe.description,
           "category" => atom_to_string(recipe.category),
           "labels" => Map.new(recipe.labels || %{}, fn {k, v} -> {to_string(k), v} end),
           "pipeline_text" => recipe.pipeline_text,
           "tests_text" => recipe.tests_text,
           "stale" => recipe.stale == true,
           "stale_reason" => recipe.stale_reason
         }}

      message ->
        Logger.error(
          "Export: recipe #{inspect(recipe.slug)} of tenant #{recipe.tenant_id} left out: " <>
            message
        )

        :skip
    end
  end

  @doc """
  Export a tenant's registry schema (`Pipelines.Schema`, format version 13)
  to a YAML-ready map: its name, description, format and body. Not its id
  nor its revision: an import matches it by name, and the revision is the
  importing tenant's own count of the saves that changed the body.

  A schema holds no recorded value, so the reader's masking scope does
  not change it.
  """
  @spec export_schema(map()) :: map()
  def export_schema(%{} = schema) do
    %{
      "format_version" => Format.current_version(),
      "resource_type" => "schema",
      "name" => schema.name,
      "description" => schema.description,
      "labels" => Map.get(schema, :labels) || %{},
      "format" => atom_to_string(schema.format),
      "source" => schema.source
    }
  end

  # The order a pipeline document's keys are written in (`OrderedMap`),
  # following the editor at every level: what it is (id, description,
  # type), when it runs (match conditions, a branch's or catch's `when`),
  # its configuration, the steps it holds, and last a pipeline's tests. A
  # key not named here is configuration (a cache's `key`, `ttl`, …) and sits
  # alphabetically between the two lists. What a step's `configuration` and
  # the labels hold is data, written alphabetically throughout.
  @pipeline_key_rank %{
    head: ~w(format_version resource_type id name description enabled private type plugin
             host_pattern conditions errors when
             priority deadline_ms body_max_bytes over_limit failure_log_level
             request_body_index response_body_index access_groups access_clients access_scopes labels parameters context configuration timeout_ms then
             output path operator value digest),
    tail:
      ~w(branches steps otherwise catches before implementation after on_error tests requires),
    plain: ~w(configuration labels)
  }

  # A release file: its header, then its pipelines, each ranked as above.
  @release_key_rank %{
    @pipeline_key_rank
    | head:
        Enum.uniq(
          ~w(format_version resource_type name note number version source exported_at
             requires api_versions) ++
            @pipeline_key_rank.head
        ),
      tail: (@pipeline_key_rank.tail -- ~w(requires)) ++ ~w(pipelines schemas api_definitions)
  }

  @doc """
  Convert a map to a YAML string. A pipeline (`export_pipeline/2`) is
  written with its keys in reading order rather than alphabetically, and so
  is a release and each pipeline it holds.
  """
  # The files a single file carries (`StepFiles`) go last, written by
  # `StepFiles.yaml_section/1` in a shape the importer reads without the
  # YAML parser, so their bytes do not count against its size limit.
  def to_yaml(%{"files" => [_ | _] = files} = map),
    do: to_yaml(Map.delete(map, "files")) <> StepFiles.yaml_section(files)

  def to_yaml(%{"resource_type" => "pipeline"} = map), do: pipeline_yaml(map)

  def to_yaml(%{"resource_type" => "pipeline_release"} = map) do
    map |> OrderedMap.order(@release_key_rank) |> encode_yaml()
  end

  def to_yaml(map) when is_map(map), do: encode_yaml(map)

  @doc """
  A pipeline's map as YAML with its keys in reading order, whatever
  keys it holds: `to_yaml/1`'s order for a map that is not a whole export
  (the flow's Text layout writes one without the export's header).
  """
  @spec pipeline_yaml(map()) :: String.t()
  def pipeline_yaml(map) when is_map(map) do
    map |> OrderedMap.order(@pipeline_key_rank) |> encode_yaml()
  end

  defp encode_yaml(map) do
    case Ymlr.document(map) do
      {:ok, yaml} ->
        yaml

      {:error, reason} ->
        Logger.error("Failed to generate YAML: #{inspect(reason)}")
        raise "Failed to generate YAML: #{inspect(reason)}"
    end
  end

  @doc """
  Returns `{body_data, bodies_map}` where body_data is either the inline body
  or a body_ref string, and bodies_map contains any referenced binary bodies.
  """
  def extract_body(nil, _type), do: {nil, %{}}
  def extract_body("", _type), do: {nil, %{}}

  def extract_body(body, :text) when is_binary(body) do
    if byte_size(body) > @inline_threshold do
      hash = body_hash(body)
      {%{"body_ref" => "sha256:#{hash}"}, %{hash => body}}
    else
      {body, %{}}
    end
  end

  def extract_body(body, :binary) when is_binary(body) do
    hash = body_hash(body)
    {%{"body_ref" => "sha256:#{hash}"}, %{hash => body}}
  end

  def body_hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @doc """
  Returns a test's effective body for one side (`:response` | `:request`) as
  `{kind, body}` with kind `:text` or `:binary`, `{:unavailable, raw}` (see
  below), or nil when there is none.

  Handles all storage variants: inline text, inline binary, and file-stored
  (read back from disk; file content that is not valid UTF-8 is treated as
  binary so it is never inlined into YAML).

  `scope` (a `t:Alternera.DataMasker.scope/0`, default `:unmasked`) matters
  only for a FILE-STORED body: an inline attribute is never re-read from disk,
  so masking it is the caller's job
  (`Alternera.Testing.TestMasking.mask/2`) before the test ever reaches
  here, and an inline binary body is never masked (it passes as stored,
  whatever `scope` is). Under any other scope, a file's bytes are decompressed
  and masked exactly like a body download does
  (`Alternera.BodyEgress.decompress/3` then `mask_text/3`) — the
  UTF-8-validity check this function otherwise uses to tell text from binary
  is not enough on its own: a compressed text body is not valid UTF-8 either,
  and would otherwise leave here, and the tenant's data, unmasked. When the
  bytes are compressed and cannot be decompressed while the tenant has body
  patterns, the raw bytes are refused rather than leaked compressed:
  `{:unavailable, raw}` — the caller drops the body rather than exporting it.
  """
  def effective_body(test, side, scope \\ :unmasked)

  def effective_body(test, :response, scope) do
    effective_body_from(
      test.response_storage_type,
      test.response_text_body,
      test.response_binary_body,
      test.response_body_file_path,
      test,
      :response,
      scope
    )
  end

  def effective_body(test, :request, scope) do
    effective_body_from(
      test.request_storage_type,
      test.request_text_body,
      test.request_binary_body,
      test.request_body_file_path,
      test,
      :request,
      scope
    )
  end

  @doc "The effective response body content only, regardless of kind."
  def effective_response_body(test) do
    case effective_body(test, :response) do
      {_kind, body} -> body
      nil -> nil
    end
  end

  @doc "The effective request body content only, regardless of kind."
  def effective_request_body(test) do
    case effective_body(test, :request) do
      {_kind, body} -> body
      nil -> nil
    end
  end

  # Prefer the stamped storage type — it is what TestExecutor serves, and the
  # update hooks never clear the other body attributes, so a record can carry
  # e.g. stale inline text alongside storage_type :file. Fall back to
  # presence-based detection for unstamped/legacy records.
  defp effective_body_from(storage_type, text, binary, path, test, side, scope) do
    stamped_body(storage_type, text, binary, path, test, side, scope) ||
      fallback_body(text, binary, path, test, side, scope)
  end

  defp stamped_body(:inline_text, text, _binary, _path, _test, _side, _scope)
       when is_binary(text) and text != "",
       do: {:text, text}

  defp stamped_body(:inline_binary, _text, binary, _path, _test, _side, _scope)
       when is_binary(binary) and binary != "",
       do: {:binary, binary}

  defp stamped_body(:file, _text, _binary, path, test, side, scope) when is_binary(path),
    do: read_stored_body_kind(path, test, side, scope)

  defp stamped_body(_storage_type, _text, _binary, _path, _test, _side, _scope), do: nil

  defp fallback_body(text, binary, path, test, side, scope) do
    cond do
      is_binary(text) and text != "" ->
        {:text, text}

      is_binary(binary) and binary != "" ->
        {:binary, binary}

      is_binary(path) ->
        read_stored_body_kind(path, test, side, scope)

      true ->
        nil
    end
  end

  defp read_stored_body_kind(path, test, side, scope) do
    case read_stored_body(path, test) do
      nil -> nil
      body -> classify_stored_body(body, test, side, scope)
    end
  end

  # `:unmasked` (including every existing caller, which only ever passes the
  # default 2-arity `effective_body/2`): the plain UTF-8-validity check this
  # always used.
  defp classify_stored_body(body, _test, _side, :unmasked),
    do: {if(String.valid?(body), do: :text, else: :binary), body}

  # Any other scope: decompress first — a compressed body is never valid
  # UTF-8, so the check above would call it binary and skip masking it
  # entirely, exporting the tenant's data compressed but otherwise unmasked.
  # `mask_text/3` itself tells real binary content (an image, say) from text
  # once decompressed, via the content type; real binary content still passes
  # through unmasked, same as `:unmasked` above.
  defp classify_stored_body(body, test, side, scope) do
    fields = body_egress_fields(test, side)

    case BodyEgress.decompress(body, fields, scope) do
      {:ok, content, _decompressed?} ->
        {masked, _changed?} = BodyEgress.mask_text(content, fields, scope)

        kind =
          if BodyStorage.is_binary_content?(content, fields.content_type || ""),
            do: :binary,
            else: :text

        {kind, masked}

      {:error, reason} ->
        Logger.warning(
          "Cannot mask file-stored #{side} body of test #{inspect(test.name)} for export " <>
            "(#{inspect(reason)}); leaving it out of the export"
        )

        {:unavailable, body}
    end
  end

  # A test does not record whether its file-stored body was decompressed
  # before it was stored (see `AlterneraWeb.TestBodyController`, which
  # applies this exact same treatment to a body download); its content-type
  # and headers, which creation drops the content-encoding of for a
  # decompressed body, say how the bytes are stored.
  defp body_egress_fields(test, :response) do
    %{
      content_type: test.response_content_type,
      headers: test.response_headers || %{},
      decompressed: false
    }
  end

  defp body_egress_fields(test, :request) do
    %{
      content_type: test.request_content_type,
      headers: test.request_headers || %{},
      decompressed: false
    }
  end

  defp read_stored_body(path, test) do
    case Alternera.BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
      {:ok, body} ->
        body

      {:error, reason} ->
        Logger.error(
          "Failed to read file-stored body for test #{inspect(test.name)} at #{path}: #{inspect(reason)}"
        )

        nil
    end
  end

  # Private helpers

  defp export_map(nil), do: %{}
  defp export_map(map) when is_map(map), do: map
  defp export_map(other), do: other

  defp recording_section(tenant) do
    %{
      "recording_mode" => atom_to_string(tenant.recording_mode),
      "database_outage_policy" => atom_to_string(tenant.database_outage_policy || :hold),
      "spool_full_policy" => atom_to_string(tenant.spool_full_policy || :hold),
      "recorded_hosts" => tenant.recorded_hosts || [],
      "ignored_hosts" => tenant.ignored_hosts || [],
      "save_large_payload_to_file_domains" => tenant.save_large_payload_to_file_domains || [],
      "websocket_close_on_recording_stop" => tenant.websocket_close_on_recording_stop,
      "pipeline_calls_send_traceparent" => tenant.pipeline_calls_send_traceparent,
      "correlation_header" => tenant.correlation_header
    }
  end

  defp ssl_section(tenant) do
    %{
      "ssl_verification_mode" => atom_to_string(tenant.ssl_verification_mode),
      "ssl_skip_verification_hostnames" => tenant.ssl_skip_verification_hostnames || [],
      "trusted_roots_dropped_policy" => atom_to_string(tenant.trusted_roots_dropped_policy),
      "key_exchange_upstream" => atom_to_string(tenant.key_exchange_upstream),
      "key_exchange_upstream_report_only" => tenant.key_exchange_upstream_report_only,
      "key_exchange_client" => atom_to_string(tenant.key_exchange_client),
      "key_exchange_client_report_only" => tenant.key_exchange_client_report_only,
      "minimum_tls_version" => atom_to_string(tenant.minimum_tls_version),
      "key_exchange_exceptions" => tenant.key_exchange_exceptions || []
    }
  end

  # The tenant's own texts for what the assistant reads, by part: each its
  # text and the hash of the shipped text it was written against, so the
  # importing side can tell whether its shipped text is the same. A read
  # that fails is logged by the hook; the section is then empty, as for a
  # tenant that edited nothing.
  defp assistant_section(tenant) do
    case Hooks.context_overrides(tenant.id) do
      {:ok, rows} ->
        Map.new(rows, &{&1.part, %{"text" => &1.text, "shipped_hash" => &1.shipped_hash}})

      {:error, _error} ->
        %{}
    end
  end

  # The items the tenant turned off, sorted. A read that fails is logged by
  # the hook; the section is then left out (no statement), never written as
  # an empty list, which an import would read as "every item on".
  defp assistant_switches_section(tenant) do
    case Hooks.context_switches(tenant.id) do
      {:ok, rows} -> %{"off" => rows |> Enum.map(& &1.item) |> Enum.sort()}
      {:error, _error} -> nil
    end
  end

  # A read that fails is logged by the hook; the section is then empty, as
  # for a tenant with no guide topics of its own.
  defp assistant_guides_section(tenant) do
    case Hooks.guide_topics(tenant.id) do
      {:ok, rows} ->
        Map.new(rows, fn row ->
          {row.slug,
           %{
             "kind" => Atom.to_string(row.kind),
             "title" => row.title,
             "source_platform" => row.source_platform,
             "text" => row.text,
             "enabled" => row.enabled
           }}
        end)

      {:error, _error} ->
        %{}
    end
  end

  # A read that fails is logged by the hook; the section is then empty, as
  # for a tenant with no notes.
  defp assistant_plugin_notes_section(tenant) do
    case Hooks.plugin_notes(tenant.id) do
      {:ok, rows} -> Map.new(rows, &{&1.plugin_id, %{"text" => &1.text}})
      {:error, _error} -> %{}
    end
  end

  defp masking_section(tenant) do
    %{
      "mask_headers" => tenant.mask_headers || [],
      "mask_query_params" => tenant.mask_query_params || [],
      "mask_body_patterns" => tenant.mask_body_patterns || [],
      "allow_filter_on_masked_data" => tenant.allow_filter_on_masked_data,
      "assistant_data_access" => atom_to_string(tenant.assistant_data_access)
    }
  end

  defp redaction_section(tenant) do
    %{
      "redaction_enabled" => tenant.redaction_enabled,
      "redact_headers" => tenant.redact_headers || [],
      "redact_query_params" => tenant.redact_query_params || [],
      "redact_body_patterns" => tenant.redact_body_patterns || []
    }
  end

  defp testing_section(tenant) do
    %{
      "strip_mock_response_headers" => tenant.strip_mock_response_headers || [],
      "default_test_organize_by" => tenant.default_test_organize_by || [],
      "auto_mock_create_enabled" => tenant.auto_mock_create_enabled,
      "auto_mock_update_enabled" => tenant.auto_mock_update_enabled,
      "auto_mock_delete_enabled" => tenant.auto_mock_delete_enabled,
      "mock_staleness_enabled" => tenant.mock_staleness_enabled,
      "pipeline_test_staleness_enabled" => tenant.pipeline_test_staleness_enabled,
      "ignored_diff_patterns" => export_map(tenant.ignored_diff_patterns),
      "assertion_ignored_field_patterns" => tenant.assertion_ignored_field_patterns || [],
      "staleness_sample_size" => tenant.staleness_sample_size,
      "staleness_similarity_threshold" => tenant.staleness_similarity_threshold,
      "staleness_window_hours" => tenant.staleness_window_hours,
      "staleness_check_interval_hours" => tenant.staleness_check_interval_hours,
      "staleness_max_pending_candidates" => tenant.staleness_max_pending_candidates
    }
  end

  # Atom-typed settings travel as strings; Ash casts them back on import. nil
  # stays nil so "unset, use the default" survives the round-trip.
  defp atom_to_string(nil), do: nil
  defp atom_to_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  # A value read from a version snapshot is already text.
  defp atom_to_string(text) when is_binary(text), do: text

  defp atoms_to_strings(nil), do: nil
  defp atoms_to_strings(atoms) when is_list(atoms), do: Enum.map(atoms, &atom_to_string/1)

  defp maybe_add_request(map, test, bodies, scope) do
    request = %{}

    request =
      if test.request_content_type,
        do: Map.put(request, "content_type", test.request_content_type),
        else: request

    request = put_exported_body(request, test, :request, bodies, scope)

    request =
      if test.request_headers && map_size(test.request_headers) > 0,
        do: Map.put(request, "headers", test.request_headers),
        else: request

    request =
      if test.query_params && map_size(test.query_params) > 0,
        do: Map.put(request, "query_params", test.query_params),
        else: request

    if map_size(request) > 0, do: Map.put(map, "request", request), else: map
  end

  # Written only when set, as `answer_over_pipeline` below is.
  defp maybe_add_concurrency(response, test) do
    [
      {"concurrency_limit", test.concurrency_limit},
      {"queue_size", test.queue_size},
      {"queue_timeout_ms", test.queue_timeout_ms},
      {"over_limit_status", test.over_limit_status}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.into(response)
  end

  defp maybe_add_response(map, test, bodies, scope) do
    response = %{
      "status_code" => test.status_code,
      "delay_ms" => test.response_delay_ms || 0
    }

    response =
      if test.response_content_type,
        do: Map.put(response, "content_type", test.response_content_type),
        else: response

    response =
      if test.response_content_encoding,
        do: Map.put(response, "content_encoding", test.response_content_encoding),
        else: response

    response =
      if test.response_script,
        do: Map.put(response, "script", test.response_script),
        else: response

    response = maybe_add_concurrency(response, test)

    # Written only when on, so an export of a test without it reads as
    # before; an import without the key turns it off.
    response =
      if test.answer_over_pipeline == true,
        do: Map.put(response, "answer_over_pipeline", true),
        else: response

    response =
      if test.response_headers && map_size(test.response_headers) > 0,
        do: Map.put(response, "headers", test.response_headers),
        else: response

    response = put_exported_body(response, test, :response, bodies, scope)

    Map.put(map, "response", response)
  end

  # Raw bytes cannot be embedded in YAML, so a binary body is either
  # base64-encoded in place (single file) or referenced (archive); the
  # "body_encoding" mark tells the importer which, and that the binary
  # attribute is the target. Text bodies inline, except that the archive
  # references them above the threshold to keep its YAML readable.
  defp put_exported_body(section_map, test, side, bodies, scope) do
    case {effective_body(test, side, scope), bodies} do
      {nil, _} ->
        section_map

      {{:text, ""}, _} ->
        section_map

      {{:text, body}, :inline} ->
        Map.put(section_map, "body", body)

      {{:text, body}, :ref} ->
        {body_value, _bodies} = extract_body(body, :text)
        if body_value, do: Map.put(section_map, "body", body_value), else: section_map

      {{:binary, body}, :inline} ->
        section_map
        |> Map.put("body", Base.encode64(body))
        |> Map.put("body_encoding", "base64")

      {{:binary, body}, :ref} ->
        {body_value, _bodies} = extract_body(body, :binary)

        section_map
        |> Map.put("body", body_value)
        |> Map.put("body_encoding", "binary")

      # The one deliberate exception to "a single-file export never carries a
      # body_ref" (see the moduledoc of `export_test/2`): this body could not
      # be masked, so it must not leave at all. A `body_ref` with no sidecar
      # to resolve it against is already how the importer says "leave this
      # body out" (`Alternera.ExportImport.Importer`), in both the archive
      # (a missing `bodies/` entry) and a single file (nothing ever resolves
      # one there); reusing it here, instead of just omitting the key, keeps
      # that fact visible in the file and in the import preview, rather than
      # silently looking like the test never had a body.
      {{:unavailable, raw}, _bodies} ->
        Map.put(section_map, "body", %{"body_ref" => "sha256:#{body_hash(raw)}"})
    end
  end

  defp maybe_add_probe_fields(map, %{type: :probe} = test) do
    probe = %{}

    probe =
      if test.target_url, do: Map.put(probe, "target_url", test.target_url), else: probe

    probe =
      if test.target_method,
        do: Map.put(probe, "target_method", test.target_method),
        else: probe

    probe = Map.put(probe, "timeout_ms", test.timeout_ms || 30_000)

    probe =
      if test.cron_schedule,
        do: Map.put(probe, "cron_schedule", test.cron_schedule),
        else: probe

    probe = Map.put(probe, "schedule_enabled", test.schedule_enabled || false)

    # Off is a deliberate bad-auth probe; it must not come back on.
    probe = Map.put(probe, "use_host_auth", test.use_host_auth != false)

    # The environment whose variables it runs with, by name: an id means
    # nothing in another tenant.
    probe =
      case environment_name(test) do
        nil -> probe
        name -> Map.put(probe, "environment", name)
      end

    if map_size(probe) > 0, do: Map.put(map, "probe", probe), else: map
  end

  defp maybe_add_probe_fields(map, _test), do: map

  defp environment_name(%{environment_id: id} = test) when is_binary(id) do
    case Ash.get(Alternera.Testing.Environment, id,
           tenant: Map.get(test, :tenant_id),
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{name: name}} ->
        name

      {:ok, nil} ->
        nil

      {:error, error} ->
        Logger.error(
          "Export: could not read the environment #{id} of test #{inspect(test.name)}: " <>
            inspect(error)
        )

        nil
    end
  end

  defp environment_name(_test), do: nil
end
