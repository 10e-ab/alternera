defmodule Alternera.ExportImport.Format do
  @moduledoc """
  Export format versioning.

  Manages format version constants and provides migration functions
  to upgrade older format versions to the current version.

  ## Versions

    * 1 — pipelines, tests and settings.
    * 2 — a Script step reads `req.body` / `res.body` and
      `req.content_type` / `res.content_type`; the bare `body` and
      `content_type` globals are gone (`Plugins.Script.Lua`). A version 1
      document's scripts that name either get the first line the database
      migration gives stored ones
      (`local body, content_type = req.body, req.content_type`, `res.` on a
      response step), so they import running as they were exported.
    * 3 — a pipeline has sections (`on_receive`, `on_send`,
      `on_error`, each a tree of nodes) and `deadline_ms` in place of the
      flat `steps` list; a step's settings carry no `direction`; a call
      step carries the called pipeline's `pipeline_name` next to its id.
      A version 2 document's steps are split into sections by their
      direction and marked `on_error: "continue"`, the rule the database
      migration applies (`Pipelines.Sections.split_flat/2`).
    * 4 — a bare entry in the tenant host lists (`ignored_hosts`,
      `recorded_hosts`, `save_large_payload_to_file_domains`) matches only
      that host; `*.x` covers the hosts below `x` (`HostPattern`). A
      version 3 document's `recording` section gets the `*.` twin beside
      each bare entry, as the database migration
      (`20261009140000_twin_bare_host_entries.exs`) gives stored lists, so
      the lists import meaning what they meant (`twin_host_list/1`). The
      TLS skip list is left as it is.
    * 5 — a pipeline's steps are in three sections, `before`,
      `implementation` (a `continue` or `upstream` step, or the pipeline's
      own steps) and `after`, plus `on_error`; `on_receive`, `on_send`
      and `continue` are gone. A version 4 document's pipelines are
      converted by the importer, not here: the rule needs the importing
      tenant's reverse sites (`Pipelines.Flow.from_legacy/2`,
      `Pipelines.SiteUpstream`), and the importer takes the old shape
      whatever version a document claims.
    * 6 — a pipeline step's settings are written `configuration`, the
      editor's word, and a Request step carries its client's
      `as_client_name` next to `as_client_id`. The importer reads a
      step's `settings` or `configuration` whatever version a document
      claims, so a version 5 document needs nothing here.
    * 7 — a pipeline may carry its pipeline tests (spec 067) under
      `tests`: each test's input, stubs, expectations, ignore rules and
      store seed (`Testing.PipelineTests.export_tests/2`). An older
      document has none, and imports without touching a pipeline's tests.
    * 8 — an archive carries the tenant's pipeline recipes
      (`Pipelines.Recipe`) under `recipes/`: each one's title, slug,
      description, category, labels, pipeline and tests texts, and
      whether it was stale with the reason (`Exporter.export_recipe/1`).
      A version 7 document has none: the importer's document gets an
      empty `:recipes` list (`no_recipes/1`), whatever entries an older
      archive happened to hold.
    * 9 — the tenant settings carry an `assistant` section: the tenant's
      own texts for parts of what the assistant reads
      (`Assistant.ContextOverride`), by part, each with its text and the
      hash of the shipped text it was written against. A version 8
      document has no such section and the importer treats a missing
      section as no statement, so nothing is converted.
    * 10 — the tenant settings carry an `assistant_switches` section:
      `off`, the items the tenant turned off in what the assistant reads
      (`Assistant.ContextSwitch`), the whole set, which an import makes
      the tenant's. A version 9 document has no such section and leaves
      the tenant's switches as they are, so nothing is converted.
    * 11 — the tenant settings carry an `assistant_guides` section: the
      tenant's own guide topics (`Assistant.GuideTopic`, migration guides
      so far), by slug, each with its kind, title, source platform, text
      and whether it is on. A version 10 document has no such section, and
      a missing section is no statement: nothing is converted.
    * 12 — the tenant settings carry an `assistant_plugin_notes` section:
      the tenant's notes for the assistant per plugin
      (`Assistant.PluginNote`), by plugin id, each with its text. A
      version 11 document has no such section, and a missing section is no
      statement: nothing is converted.
    * 13 — an archive carries the tenant's registry schemas
      (`Pipelines.Schema`) under `schemas/`: each one's name, description,
      labels, format and body, not its revision (`Exporter.export_schema/1`). A
      version 12 document has none: the importer's document gets an empty
      `:schemas` list (`no_schemas/1`), whatever entries an older archive
      happened to hold.
    * 14 — an archive carries the tenant's API definitions
      (`Pipelines.ApiDefinition`) under `api_definitions/`: each one's
      name, description, labels, namespace, document and hosts or reverse
      site by name, not its revision (`ExportImport.ApiDefinitionImport`).
      A version 13 document has none: the importer's document gets an
      empty `:api_definitions` list (`no_api_definitions/1`).
    * 15 — an API definition carries its examples (`Pipelines.ApiExample`)
      under `examples`, each one's operation, key, labels and YAML source,
      and each of its releases the examples it holds. A version 14
      document has none: nothing to convert. An older definition whose
      document still holds named examples has them taken out of it on
      import, as `ApiDefinitions.Import` does (`ApiDefinitionImport`).
    * 16 — the files a pipeline's steps pin (a WebAssembly module step's
      module) travel with it, named by digest: `files/<plugin>/<digest>.<ext>`
      in an archive, a top-level `files` list (plugin, digest, base64
      bytes) in a single pipeline or release (`ExportImport.StepFiles`).
      A version 15 document carries none: a pinned file must then be
      stored in the tenant already.
    * 17 — an archive carries the tenant's environments, variables,
      reverse sites and clients under `environments/`, `variables/`,
      `reverse_sites/` and `clients/`, every reference by name and a
      secret variable without its value (`ExportImport.TenantResources`).
      A version 16 document has none: the importer's document gets an
      empty list of each (`no_tenant_resources/1`).
    * 18 — an archive carries the records of the resource packages the
      build hosts, one file per resource,
      `resources/<package_id>.<resource_id>.json` with
      `"resource_type": "resource_records"`, each record's public
      attributes and primary key (`ExportImport.ResourceRecords`). A
      version 17 document has none: nothing to convert.
    * 19 — an archive carries the tenant's systems under `systems/`, each
      with its endpoints and their environments by name, and its
      dismissed hosts under `dismissed_hosts/`
      (`ExportImport.TenantResources`, spec 070). A version 18 document
      has none: the groups are empty, nothing to convert.
    * 20 — "proxy user" and "caller" are "client": an archive's
      `proxy_users/` folder is `clients/`, a step's `proxy_user_id` and
      `proxy_user_name` are `as_client_id` and `as_client_name`, an access
      block's `proxy_users` is `clients`, the `assert_caller` step is
      `pass_client_identity`, the `caller_group` and `caller_scope`
      conditions are `client_group` and `client_scope`, and a template or
      script reads `${client.…}` and `req.client`. Nothing is converted:
      an older document that holds one of the old names is refused
      (`pre_client_names?/1`, `pre_client_names_refusal/0`), since it
      would otherwise import without its clients and with steps that name
      none. An older document without them imports as before.
    * 21 — an archive carries the tenant's people under `people/`, each
      with the person who stands in by name and their parts in systems by
      system key (`ExportImport.TenantResources`, plan 072). A version 20
      document has none: the group is empty, nothing to convert.
    * 22 — an archive carries the tenant's request types under
      `request_types/`, each with every version of its fields, and, when
      the export asked for them, its requests under `requests/`, each with
      its answers, history and links, users by email
      (`ExportImport.IntakeRecords`, spec 071). A version 21 document has
      none: nothing to convert.
    * 23 — with the requests, an archive carries the conversation and
      files of requests, systems and people under `conversation_messages/`
      and `conversation_files/`, each naming what it is on by request id
      and title, system key or person name
      (`ExportImport.ConversationRecords`, plan 072). A version 22
      document has none: nothing to convert.
    * 24 — with the requests, an archive carries the task list under
      `work_tasks/`, each task with the time people recorded on it, and
      each request carries the builder's plan (review, estimate,
      decisions, the hand-over message not sent yet, owners' yeses by
      system key)
      (`ExportImport.WorkRecords`, plan 072 phase 5). A version 23
      document has none: nothing to convert.
    * 25 — an archive carries the tenant's settings of the watched rules
      under `alert_rules/`, and, with the requests, its alerts under
      `alerts/`, each with its timeline, its system by key and who has
      it by email, and with them the Solved before entries under
      `alert_entries/`, each with its sections, uses and history, its
      system by key and the alert it came from by id
      (`ExportImport.AlertRecords`, plan 072 phases 6 and 7). A version
      24 document has none: nothing to convert.
    * 26 — a request carries its history and coming changes, its
      revision numbers and the version its latest build stamped, each link
      the revision it is built against, and a request type version what changes the decision
      (`ExportImport.IntakeRecords`); a task carries its priority,
      estimate, steps, the tasks it waits on (by id)
      and its comments (taken out of the conversation's messages) and
      activity (`ExportImport.WorkRecords`). A
      version 25 document has none; its
      statuses "needs_information" and "done" import as submitted and
      built, and a submitted request as at version 1.
    * 27 — an archive names its requests `requests/` and their types
      `request_types/`, `intakes/` and `intake_types/` before. `Archive`
      reads both, so a version 26 document needs no change.
    * 28 — an archive carries the tenant's usage plans under
      `usage_plans/` and its trusted issuers under `trusted_issuers/`, an
      issuer's auth profile and usage plan by name, and a client carries
      its `jwt_subjects`, each an `issuer` and a `subject`
      (`ExportImport.TenantResources`). A version 27 document has none:
      the groups are empty and a client's subjects stay as they are,
      nothing to convert.
    * 29 — an archive carries the tenant's specs under `specs/`, each
      with its features, scenarios, links, the tests that prove its
      scenarios and its flows and data rows, all by name
      (`ExportImport.SpecRecords`), and a request names the spec it
      changes under `spec` with `spec_base`, the landscape it last met the
      spec at (`ExportImport.RequestSpecs`). A version 28
      document has none: nothing to convert.
    * 30 — a request carries `scenario_changes`, the scenarios it adds
      to, rewords in and removes from its spec, each with the tests that
      prove it by pipeline and test name and the spec's scenario it
      changes by that scenario's sentence, in place of `checks`
      (`ExportImport.IntakeRecords`, `ExportImport.RequestSpecs`). A
      version 29 document's `checks` are read as scenarios the request
      adds, not placed under a feature yet, and its specs' `headings`
      and their scenarios' `heading` as `features` and `feature`. A
      request's `review` (the builder's check of each section) is its
      `section_checks`.
  """

  alias Alternera.Pipelines.Sections

  @current_version 30

  # The names a document from before version 20 gives the client, whole
  # words, wherever they stand: a key, a plugin id, a condition type, a
  # template or a script's text.
  @pre_client_names ~r/\b(?:access_proxy_users|access_proxy_user_names|proxy_users|proxy_user|proxy_user_id|proxy_user_name|no_proxy_user|assert_caller|caller_group|caller_scope)\b|\$\{caller\.|\breq\.caller\b/

  @pre_client_names_refusal "Proxy users and callers were renamed to clients; this export predates that change and cannot be imported. Export it again from an upgraded server."

  # The parts of the importer's parsed document that can name a client.
  @client_parts [:settings, :pipelines, :tests, :recipes, :tenant_resources]

  # A name `body` or `content_type` not preceded by a dot nor part of a
  # longer name: what the old globals were read as.
  @bare_global ~r/(^|[^.\w])(body|content_type)(?!\w)/
  @binding_line ~r/\Alocal body, content_type = (req|res)\.body, (req|res)\.content_type\n/

  @doc "Returns the current export format version."
  def current_version, do: @current_version

  @doc "Returns true if the given version is supported (≤ current)."
  def supported?(version) when is_integer(version),
    do: version >= 1 and version <= @current_version

  def supported?(_), do: false

  @doc """
  Migrates data from the given version to the current version.
  Returns `{:ok, data}` or `{:error, reason}`.
  """
  def migrate(data, version) when version == @current_version, do: {:ok, data}

  def migrate(data, 1), do: data |> bind_script_globals() |> migrate(2)

  def migrate(data, 2), do: data |> split_sections() |> migrate(3)

  def migrate(data, 3), do: data |> twin_host_lists() |> migrate(4)

  # The flow conversion is the importer's (see version 5 above).
  def migrate(data, 4), do: migrate(data, 5)

  # So is reading `configuration` (see version 6 above).
  def migrate(data, 5), do: migrate(data, 6)

  # A version 6 document has no tests: nothing to convert.
  def migrate(data, 6), do: migrate(data, 7)

  def migrate(data, 7), do: data |> no_recipes() |> migrate(8)

  # A version 8 document has no `assistant` settings section: nothing to
  # convert (see version 9 above).
  def migrate(data, 8), do: migrate(data, 9)

  # A version 9 document has no `assistant_switches` section: nothing to
  # convert (see version 10 above).
  def migrate(data, 9), do: migrate(data, 10)

  # A version 10 document has no `assistant_guides` section: nothing to
  # convert (see version 11 above).
  def migrate(data, 10), do: migrate(data, 11)

  # A version 11 document has no `assistant_plugin_notes` section: nothing
  # to convert (see version 12 above).
  def migrate(data, 11), do: migrate(data, 12)

  def migrate(data, 12), do: data |> no_schemas() |> migrate(13)

  def migrate(data, 13), do: data |> no_api_definitions() |> migrate(14)

  # A version 14 definition has no `examples`: nothing to convert (see
  # version 15 above).
  def migrate(data, 14), do: migrate(data, 15)

  # Version 16 adds the files a step pins (`StepFiles`), optional.
  def migrate(data, 15), do: migrate(data, 16)

  def migrate(data, 16), do: data |> no_tenant_resources() |> migrate(17)

  # A version 17 document has no resource records: nothing to convert (see
  # version 18 above).
  def migrate(data, 17), do: migrate(data, 18)

  # A version 18 document has no systems nor dismissed hosts: nothing to
  # convert (see version 19 above).
  def migrate(data, 18), do: migrate(data, 19)

  # A version 19 document that names a proxy user or a caller is refused,
  # not converted (see version 20 above).
  def migrate(data, 19) do
    if pre_client_names?(data),
      do: {:error, @pre_client_names_refusal},
      else: migrate(data, 20)
  end

  # A version 20 document has no people: nothing to convert (see version
  # 21 above).
  def migrate(data, 20), do: migrate(data, 21)

  # A version 21 document has no request types nor requests: nothing to
  # convert (see version 22 above).
  def migrate(data, 21), do: migrate(data, 22)

  # A version 22 document has no conversations: nothing to convert (see
  # version 23 above).
  def migrate(data, 22), do: migrate(data, 23)

  # A version 23 document has no tasks and no request plans: nothing to
  # convert (see the moduledoc).
  def migrate(data, 23), do: migrate(data, 24)

  # A version 24 document has no alerts and no rule settings: nothing to
  # convert (see the moduledoc).
  def migrate(data, 24), do: migrate(data, 25)

  # A version 25 document has no request versions; `IntakeRecords` reads
  # its old statuses (see the moduledoc).
  def migrate(data, 25), do: migrate(data, 26)

  # A version 26 archive names its requests `intakes/` and its request
  # types `intake_types/`; `Archive` reads both names, so the document is
  # the same.
  def migrate(data, 26), do: migrate(data, 27)

  # A version 27 archive has no usage plans or trusted issuers, and its
  # clients no `jwt_subjects`: `TenantResources` leaves all three as they
  # are.
  def migrate(data, 27), do: migrate(data, 28)

  # A version 28 archive has no specs: nothing to convert (see the
  # moduledoc).
  def migrate(data, 28), do: migrate(data, 29)

  # A version 29 request's `checks` are read by `IntakeRecords` (see the
  # moduledoc). A version 29 spec says `headings` where it now says
  # `features`, and each of its scenarios `heading` where it says
  # `feature`, and a request `review` where it says `section_checks`.
  def migrate(data, 29) do
    specs =
      for spec <- List.wrap(Map.get(data, :specs)) do
        if is_map(spec),
          do: spec |> renamed("headings", "features") |> spec_scenarios_renamed(),
          else: spec
      end

    requests =
      for request <- List.wrap(Map.get(data, :requests)) do
        if is_map(request), do: renamed(request, "review", "section_checks"), else: request
      end

    data
    |> then(&if(Map.has_key?(&1, :specs), do: Map.put(&1, :specs, specs), else: &1))
    |> then(&if(Map.has_key?(&1, :requests), do: Map.put(&1, :requests, requests), else: &1))
    |> migrate(30)
  end

  def migrate(_data, version) when not is_integer(version) or version < 1 do
    {:error, "Invalid format version: #{inspect(version)}"}
  end

  def migrate(_data, version) when version > @current_version do
    {:error,
     "Unsupported format version #{version}. This system supports up to version #{@current_version}. Please upgrade."}
  end

  @doc "What an import is refused with when it holds the names from before version 20."
  @spec pre_client_names_refusal() :: String.t()
  def pre_client_names_refusal, do: @pre_client_names_refusal

  @doc """
  Whether a document holds a name from before "proxy user" and "caller"
  became "client" (version 20): on the importer's parsed document, the
  parts that can name a client; on any other term, all of it.
  """
  @spec pre_client_names?(term()) :: boolean()
  def pre_client_names?(%{format_version: _} = parsed),
    do: parsed |> Map.take(@client_parts) |> Map.values() |> old_name?()

  def pre_client_names?(term), do: old_name?(term)

  defp old_name?(text) when is_binary(text),
    do: String.valid?(text) and Regex.match?(@pre_client_names, text)

  defp old_name?(atom) when is_atom(atom) and atom not in [nil, true, false],
    do: Regex.match?(@pre_client_names, Atom.to_string(atom))

  defp old_name?(list) when is_list(list), do: Enum.any?(list, &old_name?/1)
  defp old_name?(%_{}), do: false

  defp old_name?(map) when is_map(map),
    do: Enum.any?(map, fn {key, value} -> old_name?(key) or old_name?(value) end)

  defp old_name?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> old_name?()
  defp old_name?(_other), do: false

  # Version 7 → 8, on the importer's parsed document (the one map here
  # with `:recipes`): a version 7 document has no recipes. Any other map
  # comes back as it is.
  defp no_recipes(%{recipes: _} = data), do: %{data | recipes: []}
  defp no_recipes(data), do: data

  # Version 12 → 13, on the importer's parsed document: a version 12
  # document has no registry schemas. Any other map comes back as it is.
  defp no_schemas(%{schemas: _} = data), do: %{data | schemas: []}
  defp no_schemas(data), do: data

  # Version 13 → 14, on the importer's parsed document: a version 13
  # document has no API definitions. Any other map comes back as it is.
  defp no_api_definitions(%{api_definitions: _} = data), do: %{data | api_definitions: []}
  defp no_api_definitions(data), do: data

  defp no_tenant_resources(%{tenant_resources: _} = data),
    do: %{data | tenant_resources: %{}}

  defp no_tenant_resources(data), do: data

  @twinned_lists ["ignored_hosts", "recorded_hosts", "save_large_payload_to_file_domains"]

  # Version 3 → 4, on the importer's parsed document (`:settings`, the
  # tenant-settings map or nil) or on a tenant-settings map itself.
  defp twin_host_lists(%{settings: settings} = data),
    do: %{data | settings: twin_host_lists(settings)}

  defp twin_host_lists(%{"recording" => recording} = settings) when is_map(recording) do
    twinned =
      Enum.reduce(@twinned_lists, recording, fn list, acc ->
        case acc do
          %{^list => entries} when is_list(entries) -> %{acc | list => twin_host_list(entries)}
          _ -> acc
        end
      end)

    %{settings | "recording" => twinned}
  end

  defp twin_host_lists(data), do: data

  @doc """
  A version 3 host list in version 4's meaning: every string entry
  trimmed, lowercased and stripped of one trailing dot; each entry with no
  `*`, no `:` and no all-digit last label followed by its `*.` twin, a
  single label such as `localhost` included. An IPv4 address, an IPv6
  literal and an entry with a port (which the old matcher never matched,
  so a twin would widen it) get none. Duplicates are dropped after their
  first place, empty entries dropped. The rule the database migration
  applies to stored lists.

      iex> Alternera.ExportImport.Format.twin_host_list(["MS.com.", "*.old.com", "localhost:9999"])
      ["ms.com", "*.ms.com", "*.old.com", "localhost:9999"]
  """
  @spec twin_host_list([term()]) :: [term()]
  def twin_host_list(entries) when is_list(entries) do
    entries
    |> Enum.flat_map(fn
      entry when is_binary(entry) ->
        case String.trim(entry) do
          # A `^` entry is a regular expression the lists never accepted:
          # kept as written apart from surrounding blanks, no twin (the
          # migration does the same).
          "^" <> _ = regex -> [regex]
          _ -> entry |> normalize_entry() |> with_twin()
        end

      other ->
        [other]
    end)
    |> Enum.uniq()
  end

  defp normalize_entry(entry) do
    entry = entry |> String.trim() |> String.downcase()
    if String.ends_with?(entry, "."), do: binary_part(entry, 0, byte_size(entry) - 1), else: entry
  end

  defp with_twin(""), do: []

  defp with_twin(entry) do
    if twin?(entry), do: [entry, "*." <> entry], else: [entry]
  end

  defp twin?(entry) do
    not String.contains?(entry, "*") and not String.contains?(entry, ":") and
      not Regex.match?(~r/(^|\.)[0-9]+$/, entry)
  end

  # Version 2 → 3, on the importer's parsed document (`:pipelines`) or on a
  # single pipeline's map: the flat steps go into sections.
  defp split_sections(%{pipelines: pipelines} = data) when is_list(pipelines),
    do: %{data | pipelines: Enum.map(pipelines, &split_pipeline/1)}

  defp split_sections(%{"steps" => _} = pipeline), do: split_pipeline(pipeline)
  defp split_sections(data), do: data

  @doc """
  A pipeline's map with its flat `"steps"` moved into sections
  (`Pipelines.Sections.split_flat/2`, every step `continue`). A map
  without `"steps"` comes back as it is.
  """
  @spec split_pipeline(map()) :: map()
  def split_pipeline(%{"steps" => steps} = pipeline) when is_list(steps) do
    pipeline
    |> Map.delete("steps")
    |> Map.merge(Sections.split_flat(steps, continue: true))
  end

  def split_pipeline(%{"steps" => _other} = pipeline), do: Map.delete(pipeline, "steps")
  def split_pipeline(pipeline), do: pipeline

  # Version 1 → 2, on the importer's parsed document (`:pipelines`, each
  # with string-keyed `"steps"`) or on a single pipeline's map.
  defp bind_script_globals(%{pipelines: pipelines} = data) when is_list(pipelines),
    do: %{data | pipelines: Enum.map(pipelines, &bind_pipeline/1)}

  defp bind_script_globals(data), do: data

  defp bind_pipeline(%{"steps" => steps} = pipeline) when is_list(steps),
    do: %{pipeline | "steps" => Enum.map(steps, &bind_step/1)}

  defp bind_pipeline(pipeline), do: pipeline

  defp bind_step(%{"plugin" => "script", "settings" => %{"source" => source} = settings} = step)
       when is_binary(source) do
    if Regex.match?(@bare_global, source) and not Regex.match?(@binding_line, source) do
      side = if settings["direction"] == "request", do: "req", else: "res"
      line = "local body, content_type = #{side}.body, #{side}.content_type\n"
      %{step | "settings" => %{settings | "source" => line <> source}}
    else
      step
    end
  end

  defp bind_step(step), do: step

  @doc """
  Validates a format version from parsed YAML data.
  Returns `{:ok, version}` or `{:error, reason}`.
  """
  def validate_version(%{"format_version" => version}) when is_integer(version) do
    if supported?(version) do
      {:ok, version}
    else
      {:error,
       "Unsupported format version #{version}. This system supports up to version #{@current_version}. Please upgrade."}
    end
  end

  def validate_version(%{"format_version" => version}) do
    {:error, "Invalid format_version: expected integer, got #{inspect(version)}"}
  end

  def validate_version(_) do
    {:error, "Missing format_version field"}
  end

  defp spec_scenarios_renamed(%{"scenarios" => scenarios} = spec) when is_list(scenarios) do
    scenarios =
      for scenario <- scenarios do
        if is_map(scenario), do: renamed(scenario, "heading", "feature"), else: scenario
      end

    Map.put(spec, "scenarios", scenarios)
  end

  defp spec_scenarios_renamed(spec), do: spec

  # The value under `from` moved to `to`, unless `to` is there already.
  defp renamed(map, from, to) do
    case Map.pop(map, from) do
      {nil, map} -> map
      {value, map} -> Map.put_new(map, to, value)
    end
  end
end
