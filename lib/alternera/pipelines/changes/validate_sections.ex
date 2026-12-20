defmodule Alternera.Pipelines.Changes.ValidateSections do
  @moduledoc """
  Checks a pipeline's sections (Before, Implementation, After) and On
  error on every write that changes one
  (UI, JSON:API, MCP, import), with `Pipelines.FlowCheck`: every node at
  every depth, the plugins and their settings, the containers' shapes,
  branch and catch conditions, ids unique across the pipeline, and where
  the pivot stands. A refused write carries one error per problem on the
  section's field, `"<section> step <id>: …"`. What FlowCheck needs from
  the database it is given here: whether the pipeline's host reaches a
  site with an upstream (`Pipelines.SiteUpstream`, read only when the
  Implementation is an Upstream step). The warnings an accepted write
  carries (an Implementation that cannot produce a response; a Return in
  a pipeline no other calls; an input no caller passes, read with
  `Pipelines.Callers`) are logged
  and put in the changeset's context
  (`warnings_key/0`) for `validate` to report.

  A step that reads a store nothing in the tenant writes and no
  `StoreConfig` names is a warning too (`Pipelines.StoreRefs`): most
  likely a misspelt name. So is a For each whose called pipeline holds
  steps its one phase will not run (`Pipelines.ForEachSkips`).

  Accepted lists are stored normalized, every node with an id
  (`Pipelines.Step.assign_flow_ids/2`: a stored identical step keeps its
  id, a new node gets `<plugin>-<n>`, `choice-<n>` or `try-<n>`).

  A call step must name a pipeline of the tenant that exists (enabled or
  not; a call to a disabled one fails with `not_found` when it runs). The
  pipeline's own id is allowed: recursion is bounded at run time
  (`Pipelines.Runner.max_call_depth/0`). When the called pipeline declares
  parameters (`Pipelines.Declarations`), a name it does not declare is
  refused and a required one the step does not pass is a warning; the
  callee's own side of that is `Changes.ValidateDeclarations`.

  A Request step must name a client of the tenant that is active and
  granted to pipelines (FR-045a); a grant removed later fails the step
  with `not_found` when it runs.

  A step reading a path parameter (`${path.<name>}`, the location
  `{"in": "path"}`) must name one the pipeline's template declares
  (`FlowCheck.path_param_errors/2`), and a step reading a variable must
  read one a step of the same pipeline writes (`FlowCheck.var_ref_errors/1`,
  spec 063 S3: a pipeline's variables are its own); both are checked on a
  write that changes the sections or the conditions.

  Only a write that changes a section or On error is checked, so a pipeline holding a
  step its plugin no longer accepts stays editable and can be disabled.

  The tenant's conventions (`Pipelines.Conventions`) are checked on the
  name, description and labels a write sets and on the ids of the nodes
  it adds: a refusing rule is an error, a warning one of the warnings. An
  import is not refused: a pipeline that breaks a refusing rule lands
  disabled, with the rule's message among the warnings and in the
  record's `convention_landing/0` metadata (`landing_key/0` in the
  changeset context, which the import preview reads).
  """
  use Ash.Resource.Change

  require Logger
  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.Pipelines.ApiDefinitions.StepSettings
  alias Alternera.Pipelines.CallAnswers
  alias Alternera.Pipelines.Callers
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.ForEachSkips
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.PluginSaveWarnings
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Pipelines.StoredFileRefs
  alias Alternera.Pipelines.StoreRefs
  alias Alternera.Pipelines.UnfilledSettings

  @import_key :pipeline_import
  @warnings_key :flow_warnings

  @pending_key :pending_pipelines
  @no_plugin_checks_key :no_plugin_checks

  @doc """
  The changeset context key under which a write saved together with other
  pipelines gives them as they will be, `%{id => %{name, parameters}}`, so
  its calls are checked against those and not the stored versions
  (`Mcp.PipelineChangeSet`).
  """
  @spec pending_key() :: atom()
  def pending_key, do: @pending_key

  @doc "The changeset context key the warnings of an accepted write go under."
  @spec warnings_key() :: atom()
  def warnings_key, do: @warnings_key

  @doc """
  How a log line names the pipeline a changeset writes: `Pipeline "name"
  (id)` for a stored one, and by its tenant for a new one, whose name may
  still be empty (a draft is checked on every edit, before it has one).
  """
  @spec log_label(Ash.Changeset.t()) :: String.t()
  def log_label(changeset) do
    name = Ash.Changeset.get_attribute(changeset, :name)
    named = if name in [nil, ""], do: "unnamed", else: inspect(name)

    tenant_id =
      Ash.Changeset.get_attribute(changeset, :tenant_id) ||
        if is_binary(changeset.tenant), do: changeset.tenant

    case changeset do
      %{action_type: :create} -> "New pipeline #{named} of tenant #{tenant_id}"
      %{data: %{id: id}} -> "Pipeline #{named} (#{id}) of tenant #{tenant_id}"
    end
  end

  @doc """
  The changeset context an import writes a pipeline with
  (`Ash.Changeset.for_create/4`, `for_update/4` `:context`), so a step
  naming a plugin that is not installed is kept rather than refused.
  """
  @spec import_context() :: map()
  def import_context, do: %{@import_key => true}

  @import_schemas_key :import_schemas
  @import_files_key :import_files

  @doc """
  The changeset context key under which an import's preview lends the
  files it carries (a `MapSet` of `{plugin_id, digest}`, each one its
  plugin's checks pass) to the save check: a step pinning one is not
  refused as unstored, since Apply stores it just before it writes the
  pipeline (`ExportImport.StepFiles`).
  """
  @spec import_files_key() :: atom()
  def import_files_key, do: @import_files_key

  @doc """
  The changeset context key under which an import preview lends its file's
  registry schemas (`%{name => body}`) to the save check: a step's
  reference to one of them resolves to the file's body, as it will once the
  import has written the schemas, which it does before the pipelines.
  """
  @spec import_schemas_key() :: atom()
  def import_schemas_key, do: @import_schemas_key

  @doc """
  The changeset context key that, set to true, leaves out the checks
  plugins make outside the proxy (`Pipelines.PluginSaveWarnings`): a draft
  checked on every edit (`Pipelines.Validation`'s `plugin_checks: false`),
  where a plugin host's round trip would hold each edit up.
  """
  @spec no_plugin_checks_key() :: atom()
  def no_plugin_checks_key, do: @no_plugin_checks_key

  @doc "The changeset context key `import_context/0` sets."
  @spec import_key() :: atom()
  def import_key, do: @import_key

  @impl true
  def change(changeset, _opts, _context) do
    changed =
      Enum.reduce(Flow.keys(), %{}, fn section, acc ->
        case Ash.Changeset.fetch_change(changeset, section) do
          {:ok, nodes} -> Map.put(acc, section, nodes || [])
          :error -> acc
        end
      end)

    changeset =
      cond do
        changed != %{} ->
          validate(changeset, changed)

        Ash.Changeset.changing_attribute?(changeset, :conditions) ->
          check_path_params(changeset, %{})

        true ->
          changeset
      end

    check_conventions(changeset, Map.keys(changed))
  end

  # The tenant's conventions (`Pipelines.Conventions`) on what this write
  # sets: the name, the description and the labels on a create or when the
  # write changes them, and the ids of the nodes it adds (an id the stored
  # pipeline already has, in any section, is not checked again). So a
  # pipeline saved before a rule existed stays editable and can be
  # disabled, as a step its plugin no longer accepts does. A refusing rule
  # is an error on the field, or `"<section> step <id>: …"` for a node; a
  # warning joins the write's warnings. An import is never refused here,
  # so a migration is not stopped: what a refusing rule catches lands the
  # pipeline disabled (`land_disabled/2`) and joins the warnings.
  defp check_conventions(changeset, changed_sections) do
    tenant_id =
      Ash.Changeset.get_attribute(changeset, :tenant_id) ||
        if is_binary(changeset.tenant), do: changeset.tenant

    case Conventions.for_tenant(tenant_id) do
      [] ->
        changeset

      rules ->
        import? = Map.get(changeset.context, @import_key) == true
        create? = changeset.action_type == :create

        findings =
          field_findings(changeset, rules, create?) ++
            id_findings(changeset, rules, changed_sections)

        findings
        |> Enum.reduce(changeset, fn {field, severity, message, warning}, acc ->
          if severity == :refuse and not import? do
            Logger.warning("Pipeline convention refused: #{message}")
            Ash.Changeset.add_error(acc, field: field, message: message)
          else
            Logger.info("Pipeline convention warning: #{warning}")

            Ash.Changeset.put_context(
              acc,
              @warnings_key,
              Map.get(acc.context, @warnings_key, []) ++ [warning]
            )
          end
        end)
        |> land_disabled(if import?, do: for({_, :refuse, _, w} <- findings, do: w), else: [])
    end
  end

  @landing_key :convention_landing

  @doc """
  The changeset context key, and the record metadata key, under which an
  import's write lists what a refusing convention caught: the pipeline
  lands disabled for it.
  """
  @spec landing_key() :: atom()
  def landing_key, do: @landing_key

  defp land_disabled(changeset, []), do: changeset

  defp land_disabled(changeset, caught) do
    Logger.warning(
      "Imported pipeline #{inspect(Ash.Changeset.get_attribute(changeset, :name))} breaks " <>
        "the tenant's conventions and lands disabled: #{Enum.join(caught, "; ")}"
    )

    changeset
    |> Ash.Changeset.force_change_attribute(:enabled, false)
    |> Ash.Changeset.put_context(@landing_key, caught)
    |> Ash.Changeset.after_action(fn _changeset, record ->
      {:ok, Ash.Resource.put_metadata(record, @landing_key, caught)}
    end)
  end

  @convention_fields [
    {:name, :pipeline_name, "name"},
    {:description, :pipeline_description, "description"},
    {:labels, :pipeline_label, "labels"}
  ]

  defp field_findings(changeset, rules, create?) do
    for {field, kind, about} <- @convention_fields,
        create? or Ash.Changeset.changing_attribute?(changeset, field),
        {severity, message} <-
          Conventions.check_rules(rules, kind, Ash.Changeset.get_attribute(changeset, field)),
        do: {field, severity, message, "#{about}: #{message}"}
  end

  defp id_findings(_changeset, _rules, []), do: []

  defp id_findings(changeset, rules, changed_sections) do
    stored =
      changeset
      |> stored_sections()
      |> Map.values()
      |> Enum.flat_map(&Node.ids/1)
      |> MapSet.new()

    for section <- changed_sections,
        nodes = Ash.Changeset.get_attribute(changeset, section),
        is_list(nodes),
        id <- Node.ids(nodes),
        not MapSet.member?(stored, id),
        {severity, message} <- Conventions.check_rules(rules, :step_id, id),
        do: {section, severity, "#{section} step #{id}: #{message}", "Step #{id}: #{message}"}
  end

  # A step reading a path parameter needs the pipeline's template to name
  # it (`FlowCheck.path_param_errors/2`). Checked when the write changes
  # the sections or the conditions, against the lists as they will stand.
  defp check_path_params(changeset, normalized) do
    lists =
      changeset
      |> stored_sections()
      |> Map.new(fn {section, nodes} -> {to_string(section), nodes} end)
      |> Map.merge(Map.new(normalized, fn {section, nodes} -> {to_string(section), nodes} end))

    conditions = Ash.Changeset.get_attribute(changeset, :conditions)

    # And a read of a variable no step of the pipeline writes (spec 063
    # S3): a pipeline's variables are its own.
    case FlowCheck.path_param_errors(lists, conditions) ++ FlowCheck.var_ref_errors(lists) do
      [] ->
        changeset

      errors ->
        Logger.warning("Pipeline steps refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

        Enum.reduce(errors, changeset, fn {section, message}, acc ->
          Ash.Changeset.add_error(acc, field: section, message: message)
        end)
    end
  end

  # A step's registry references name schemas the tenant has, and resolve
  # to schemas that build (`SchemaRegistry`), an import's too: its schemas
  # are imported before its pipelines, and its preview lends the file's
  # (`import_schemas_key/0`).
  defp check_schemas(changeset, lists) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    lent = Map.get(changeset.context, @import_schemas_key, %{})

    case SchemaRegistry.step_errors(lists, tenant_id, lent) do
      [] ->
        changeset

      errors ->
        Logger.warning("Pipeline steps refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

        Enum.reduce(errors, changeset, fn {section, message}, acc ->
          Ash.Changeset.add_error(acc, field: section, message: message)
        end)
    end
  end

  # A step's API definition field names a definition of the tenant
  # (`ApiDefinitions.StepSettings`); an import's names are not checked,
  # since its definitions are written before its pipelines.
  defp check_api_definitions(changeset, lists, import?) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    case StepSettings.step_errors(lists, tenant_id, import?) do
      [] ->
        changeset

      errors ->
        Logger.warning("Pipeline steps refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

        Enum.reduce(errors, changeset, fn {section, message}, acc ->
          Ash.Changeset.add_error(acc, field: section, message: message)
        end)
    end
  end

  # A step that pins an uploaded file names one the tenant stored
  # (`StoredFileRefs`), on an import too: there one the file carries
  # counts (`import_files_key/0`).
  defp check_stored_files(changeset, lists) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    lent = Map.get(changeset.context, @import_files_key, MapSet.new())

    case StoredFileRefs.step_errors(lists, tenant_id, lent) do
      [] ->
        changeset

      errors ->
        Logger.warning("Pipeline steps refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

        Enum.reduce(errors, changeset, fn {section, message}, acc ->
          Ash.Changeset.add_error(acc, field: section, message: message)
        end)
    end
  end

  defp validate(changeset, changed) do
    stored = stored_sections(changeset)
    unchanged = Map.drop(stored, Map.keys(changed))
    import? = Map.get(changeset.context, @import_key) == true

    opts =
      [
        import?: import?,
        tenant_id: Ash.Changeset.get_attribute(changeset, :tenant_id),
        unchanged: unchanged,
        private?: private?(changeset),
        callee_answers: callee_answers(changeset)
      ] ++ upstream_opt(changeset, changed)

    case FlowCheck.check_with_warnings(changed, stored, opts) do
      {:ok, normalized, warnings} ->
        lists =
          stored
          |> Map.new(fn {key, nodes} -> {to_string(key), nodes} end)
          |> Map.merge(normalized)

        warnings =
          warnings ++
            call_warnings(changeset, lists, import?) ++
            store_warnings(changeset, lists, import?) ++
            for_each_warnings(changeset, lists, import?) ++
            unfilled_warnings(changeset, lists, import?) ++
            plugin_warnings(changeset, lists, import?)

        Enum.each(
          warnings,
          &Logger.warning("#{log_label(changeset)}: #{&1}")
        )

        changeset =
          normalized
          |> Enum.reduce(changeset, fn {name, nodes}, acc ->
            Ash.Changeset.force_change_attribute(
              acc,
              String.to_existing_atom(name),
              text_call_values(nodes)
            )
          end)
          |> Ash.Changeset.put_context(@warnings_key, warnings)

        changeset
        |> check_calls(normalized, import?)
        |> check_request_users(normalized, import?)
        |> check_path_params(normalized)
        |> check_schemas(lists)
        |> check_api_definitions(lists, import?)
        |> check_stored_files(lists)

      {:error, errors} ->
        Logger.warning("Pipeline steps refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

        Enum.reduce(errors, changeset, fn {section, message}, acc ->
          Ash.Changeset.add_error(acc, field: section, message: message)
        end)
    end
  end

  # Whether the pipeline's host reaches a site with an upstream: read only
  # when the Implementation written is an Upstream step.
  defp upstream_opt(changeset, changed) do
    if Flow.pivot_kind(Map.get(changed, :implementation, [])) == :upstream do
      tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

      [
        upstream?:
          SiteUpstream.for_host(tenant_id, Ash.Changeset.get_attribute(changeset, :host_pattern))
      ]
    else
      []
    end
  end

  defp stored_sections(%{data: %{} = data}) do
    Map.new(Flow.keys(), fn section ->
      {section,
       case Map.get(data, section) do
         list when is_list(list) -> list
         _ -> []
       end}
    end)
  end

  defp stored_sections(_changeset), do: %{}

  # A called pipeline's Return and inputs only mean something when another
  # pipeline calls it (`Pipelines.Callers`): Return in a pipeline no other
  # calls only ends the side's steps, and an input no caller passes reads
  # as missing. An import is not checked: its callers land after it. A
  # private pipeline only ever runs as a call, so having no caller yet (it
  # is often saved before them) changes neither.
  defp call_warnings(_changeset, _lists, true), do: []

  defp call_warnings(changeset, lists, _import?) do
    returns? =
      lists
      |> Map.values()
      |> Enum.filter(&is_list/1)
      |> Enum.concat()
      |> Node.without_inline()
      |> Node.steps_in()
      |> Enum.any?(&(Node.step_kind(&1) == "return"))

    # An inner parameter is read as an input too, and the pipelines
    # inside the wrapper fill it, not a caller (spec 059 Q10).
    wrapper =
      changeset
      |> Ash.Changeset.get_attribute(:parameters)
      |> Declarations.inner_parameters()
      |> Declarations.names()

    reads = CallInputs.refs(lists) -- wrapper

    if returns? or reads != [] do
      pipeline = %{
        id: Ash.Changeset.get_attribute(changeset, :id),
        name: Ash.Changeset.get_attribute(changeset, :name),
        tenant_id: Ash.Changeset.get_attribute(changeset, :tenant_id)
      }

      case Callers.passed_inputs(pipeline) do
        {:ok, %{callers: 0}} ->
          if private?(changeset),
            do: [],
            else: return_warning(returns?) ++ uncalled_input_warning(reads)

        {:ok, %{unknown?: true}} ->
          []

        # A declaring pipeline's callers are checked against its
        # declaration instead (`Changes.ValidateDeclarations`).
        {:ok, %{passed: passed}} ->
          if declares?(changeset),
            do: [],
            else: input_warning(Enum.reject(reads, &MapSet.member?(passed, &1)))

        {:error, _error} ->
          []
      end
    else
      []
    end
  end

  # A store this pipeline reads that nothing in the tenant writes and no
  # admin configured: most likely a misspelt name (spec 062, Q12). An
  # import is not checked: the pipelines that write may land after it.
  defp store_warnings(_changeset, _lists, true), do: []

  defp store_warnings(changeset, lists, _import?) do
    lists
    |> StoreRefs.unwritten(
      Ash.Changeset.get_attribute(changeset, :tenant_id),
      Ash.Changeset.get_attribute(changeset, :id)
    )
    |> Enum.map(
      &"reads store #{inspect(&1)}, which no pipeline of the tenant writes and no store setting names: is the name right?"
    )
  end

  # A For each runs its callee in one phase (`Pipelines.ForEachSkips`). An
  # import is not checked: its callees may land after it.
  defp for_each_warnings(_changeset, _lists, true), do: []

  defp for_each_warnings(changeset, lists, _import?) do
    ForEachSkips.warnings(lists, %{
      tenant_id: Ash.Changeset.get_attribute(changeset, :tenant_id),
      id: Ash.Changeset.get_attribute(changeset, :id),
      name: Ash.Changeset.get_attribute(changeset, :name)
    })
  end

  # A required setting a step leaves empty that no Configuration step could
  # fill (`Pipelines.UnfilledSettings`). An import is not checked: the
  # pipelines around it may land after it.
  defp unfilled_warnings(_changeset, _lists, true), do: []

  defp unfilled_warnings(changeset, lists, _import?) do
    UnfilledSettings.warnings(
      lists,
      Map.new(
        ~w(id tenant_id name priority host_pattern conditions enabled)a,
        &{&1, Ash.Changeset.get_attribute(changeset, &1)}
      )
    )
  end

  # What the steps' plugins warn of (`Pipelines.PluginSaveWarnings`), such
  # as a plugin host's check of the routes a Camel step holds. An import is
  # not checked: it would ask every host in turn; nor is a draft checked on
  # every edit (`no_plugin_checks_key/0`).
  defp plugin_warnings(_changeset, _lists, true), do: []

  defp plugin_warnings(changeset, lists, _import?) do
    if Map.get(changeset.context, @no_plugin_checks_key) == true,
      do: [],
      else: PluginSaveWarnings.warnings(lists, Ash.Changeset.get_attribute(changeset, :tenant_id))
  end

  defp private?(changeset), do: Ash.Changeset.get_attribute(changeset, :private) == true

  # A Call step answers through a callee that answers (`CallAnswers`), as
  # each is stored.
  defp callee_answers(changeset) do
    changeset
    |> Ash.Changeset.get_attribute(:tenant_id)
    |> CallAnswers.for_tenant()
    |> CallAnswers.answering()
  end

  defp declares?(changeset),
    do: (Ash.Changeset.get_attribute(changeset, :parameters) || []) != []

  defp return_warning(false), do: []

  defp return_warning(true),
    do: [
      "Return ends a called pipeline's flow and gives its caller a result, and no pipeline " <>
        "calls this one: here it only ends the steps of its side (use Respond to answer)"
    ]

  defp uncalled_input_warning([]), do: []

  defp uncalled_input_warning(names),
    do: [
      "the steps read input #{Enum.join(names, ", ")}, and no pipeline calls this one: " <>
        "an input reads as missing outside a call"
    ]

  defp input_warning([]), do: []

  defp input_warning(names),
    do: [
      "the steps read input #{Enum.join(names, ", ")}, which no Call step that calls this " <>
        "pipeline passes: it reads as missing"
    ]

  # Every call names a pipeline of the tenant. A call to a pipeline that
  # declares parameters (`Pipelines.Declarations`, spec 059 FR-006) passes
  # only declared names (else refused) and every required one (else a
  # warning: the call fails at run time). An import writes its pipelines
  # before every callee has landed and remaps the calls after
  # (`ExportImport.Importer.remap_calls/2`), so it is not checked there.
  defp check_calls(changeset, _normalized, true), do: changeset

  defp check_calls(changeset, normalized, _import?) do
    targets =
      normalized
      |> Enum.flat_map(fn {name, nodes} ->
        nodes
        |> Node.steps_in()
        |> Enum.filter(&(Node.pipeline_step?(&1) and not Node.inline_scope?(&1)))
        |> Enum.map(&{name, &1})
      end)

    if targets == [] do
      changeset
    else
      tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
      own_id = Ash.Changeset.get_attribute(changeset, :id)

      known =
        tenant_id
        |> known_pipelines()
        # Pipelines saved with this one, as they will be (a change set).
        |> Map.merge(Map.get(changeset.context, @pending_key, %{}))
        |> then(fn known ->
          if own_id,
            do:
              Map.put(known, to_string(own_id), %{
                name: Ash.Changeset.get_attribute(changeset, :name),
                parameters: Ash.Changeset.get_attribute(changeset, :parameters) || []
              }),
            else: known
        end)

      schemas = call_schemas(targets, known, SchemaRegistry.lookup(tenant_id, :newest))

      Enum.reduce(targets, changeset, fn {name, step}, acc ->
        target = call_target(step)

        case Map.fetch(known, target) do
          {:ok, callee} ->
            check_call_parameters(acc, name, step, target, callee, schemas)

          :error ->
            Ash.Changeset.add_error(acc,
              field: String.to_existing_atom(name),
              message: "#{name} step #{step["id"]}: the called pipeline #{target} does not exist"
            )
        end
      end)
    end
  end

  # Trimmed, as `Constructs.Call.init/1` trims it before the step runs.
  defp call_target(step) do
    case get_in(step, ["settings", "pipeline_id"]) do
      id when is_binary(id) -> String.trim(id)
      other -> other
    end
  end

  # The schemas of the callee parameters a constant input fills, each
  # resolved once for every Call that fills it
  # (`Declarations.resolve_schema/2`), by the schema as it is stored
  # (`Declarations.schema_of/1`); a registry name is read only here, and
  # only when a constant reaches it.
  defp call_schemas(targets, known, lookup) do
    for {_section, step} <- targets,
        {:ok, callee} <- [Map.fetch(known, call_target(step))],
        parameter <- Declarations.input_parameters(callee.parameters || []),
        schema = Declarations.schema_of(parameter),
        schema != nil,
        name <- Declarations.names([parameter]),
        constant_input?(step, name) do
      {schema, parameter}
    end
    |> Enum.uniq_by(&elem(&1, 0))
    |> Map.new(fn {schema, parameter} ->
      {schema, Declarations.resolve_schema(parameter, lookup)}
    end)
  end

  defp constant_input?(step, name) do
    Enum.any?(List.wrap(get_in(step, ["settings", "inputs"])), fn
      %{"name" => input, "value" => value} when is_binary(input) ->
        String.trim(input) == name and Declarations.constant?(value)

      _other ->
        false
    end)
  end

  defp check_call_parameters(
         changeset,
         section,
         step,
         target,
         %{parameters: parameters} = callee,
         schemas
       )
       when parameters in [nil, []] do
    check_call_values(changeset, section, step, "#{callee.name} (#{target})", [], schemas)
  end

  defp check_call_parameters(changeset, section, step, target, callee, schemas) do
    calls = Declarations.input_parameters(callee.parameters)
    declared = Declarations.names(calls)
    wrapper = Declarations.names(Declarations.inner_parameters(callee.parameters))
    callee_label = "#{callee.name} (#{target})"
    changeset = check_call_values(changeset, section, step, callee_label, calls, schemas)

    passes =
      for %{"name" => name} <- List.wrap(get_in(step, ["settings", "inputs"])),
          is_binary(name),
          do: String.trim(name)

    changeset =
      passes
      |> Enum.reject(&(&1 in declared))
      |> Enum.reduce(changeset, fn input, acc ->
        message =
          if input in wrapper,
            do:
              "#{section} step #{step["id"]}: #{input} is an inner parameter of " <>
                "#{callee_label}: the pipelines inside it fill it, not a caller",
            else:
              "#{section} step #{step["id"]}: #{callee_label} takes no parameter #{input} " <>
                Declarations.declared_note(declared)

        Ash.Changeset.add_error(acc, field: String.to_existing_atom(section), message: message)
      end)

    case Enum.reject(Declarations.required(calls), &(&1 in passes)) do
      [] ->
        changeset

      missing ->
        warnings =
          Enum.map(
            missing,
            &("#{section} step #{step["id"]}: #{&1} is required by #{callee_label}, and this " <>
                "Call does not pass it: the call fails with input_error")
          )

        Enum.each(warnings, &Logger.warning("Pipeline call: #{&1}"))

        Ash.Changeset.put_context(
          changeset,
          @warnings_key,
          Map.get(changeset.context, @warnings_key, []) ++ warnings
        )
    end
  end

  # Each value a call passes fits the type of the parameter it fills, as
  # far as the save can tell. A JSON boolean or number is taken only by a
  # parameter of that type (or json), and is stored as its text
  # (`text_call_values/1`). A text with no `${…}` or `{{…}}` is a constant:
  # one a boolean, number or json parameter cannot convert, or one a json
  # parameter's schema refuses, would fail the call with input_error when
  # it runs, so it is refused here. A template is only known when the call
  # runs, and is converted and checked then.
  defp check_call_values(changeset, section, step, callee_label, parameters, schemas) do
    by_name = Map.new(parameters, &{String.trim(&1["name"] || ""), &1})

    for %{"name" => name, "value" => value} <- List.wrap(get_in(step, ["settings", "inputs"])),
        is_binary(name),
        name = String.trim(name),
        # A name the callee does not declare is refused on its own.
        by_name == %{} or Map.has_key?(by_name, name),
        # Bound by a generator: a `parameter = …` here would also filter,
        # dropping every input of a callee that declares none (nil).
        parameter <- [Map.get(by_name, name)],
        message =
          value_error(value, parameter && (parameter["type"] || "text"), name) ||
            schema_error(parameter, value, name, schemas),
        reduce: changeset do
      acc ->
        Ash.Changeset.add_error(acc,
          field: String.to_existing_atom(section),
          # The label holds its id in parentheses already, so it leads
          # rather than trailing in another pair.
          message: "#{section} step #{step["id"]}, calling #{callee_label}: #{message}"
        )
    end
  end

  # nil when a constant `value` fits the schema of `parameter` (nil when
  # not declared), resolved in `schemas` (`call_schemas/3`), the message
  # naming the parameter otherwise.
  defp schema_error(nil, _value, _name, _schemas), do: nil

  defp schema_error(parameter, value, name, schemas) do
    resolved = Map.get(schemas, Declarations.schema_of(parameter), :none)

    case Declarations.constant_schema_check(parameter, value, resolved) do
      :ok -> nil
      {:error, why} -> "#{name} #{why}"
    end
  end

  # nil when `value` fits a parameter of `type` (nil when not declared).
  defp value_error(value, type, name) when is_boolean(value) or is_number(value) do
    cond do
      type == "json" -> nil
      is_boolean(value) and type == "boolean" -> nil
      is_number(value) and type == "number" -> nil
      true -> "#{name} is #{type_label(type)}: write the value as text"
    end
  end

  defp value_error(value, type, name) when is_binary(value) and type in ~w(boolean number json) do
    cond do
      String.contains?(value, ["${", "{{"]) ->
        nil

      Declarations.convert(value, type) != :error ->
        nil

      true ->
        "#{name} is #{type_label(type)}: #{inspect(value)} #{Declarations.type_mismatch(type)}"
    end
  end

  defp value_error(_value, _type, _name), do: nil

  defp type_label(nil), do: "an input the called pipeline does not declare a type for"
  defp type_label("text"), do: "a text parameter"
  defp type_label(type), do: "a #{type} parameter"

  # The values a Call or For each step passes, stored as text: a JSON
  # boolean or number becomes its text (`CallInputs.value_text/1`), which
  # the called pipeline converts as it converts any text.
  defp text_call_values(nodes) when is_list(nodes) do
    Node.map_tree(nodes, "", fn node, _path ->
      with true <- Node.type(node) == :step,
           true <- Node.pipeline_step?(node),
           inputs when is_list(inputs) <- get_in(node, ["settings", "inputs"]) do
        put_in(node, ["settings", "inputs"], Enum.map(inputs, &text_call_value/1))
      else
        _other -> node
      end
    end)
  end

  defp text_call_values(other), do: other

  defp text_call_value(%{"value" => value} = input) when not is_binary(value) do
    case CallInputs.value_text(value) do
      {:ok, text} -> Map.put(input, "value", text)
      :error -> input
    end
  end

  defp text_call_value(input), do: input

  # Every step that calls as a client (Request, Anypoint MQ:
  # `PluginRegistry.as_client_plugin_ids/0`) names a granted client
  # of the tenant, and so does an Async step that names one (without, its
  # run is made as the exchange's own user, `Constructs.Async`). An import
  # comes from another installation or tenant, whose users are not these:
  # its steps are kept, and fail `not_found` until edited, unless the export
  # named a user this tenant has one of (`Importer`, `as_client_name`).
  defp check_request_users(changeset, _normalized, true), do: changeset

  defp check_request_users(changeset, normalized, _import?) do
    plugins = PluginRegistry.as_client_plugin_ids()

    steps =
      for {name, nodes} <- normalized,
          step <- Node.steps_in(nodes),
          names_user?(step, plugins),
          do: {name, step}

    if steps == [] do
      changeset
    else
      tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
      granted = MapSet.new(Client.granted_clients(tenant_id), &to_string(&1.id))

      Enum.reduce(steps, changeset, fn {name, step}, acc ->
        user =
          case get_in(step, ["settings", "as_client_id"]) do
            id when is_binary(id) -> String.trim(id)
            other -> other
          end

        if MapSet.member?(granted, user) do
          acc
        else
          Ash.Changeset.add_error(acc,
            field: String.to_existing_atom(name),
            message:
              "#{name} step #{step["id"]}: the client #{user} is not one of this tenant's " <>
                "active clients that pipelines may act as"
          )
        end
      end)
    end
  end

  defp names_user?(step, plugins) do
    case Node.step_kind(step) do
      # Empty is none, as `Constructs.Async` reads it.
      "async" -> Node.settings(step)["as_client_id"] not in [nil, ""]
      kind -> kind in plugins
    end
  end

  # The tenant's pipelines by id, with what a call is checked against.
  defp known_pipelines(nil), do: %{}

  defp known_pipelines(tenant_id) do
    Alternera.Pipelines.Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name, :parameters])
    |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, fn pipeline ->
          {to_string(pipeline.id), %{name: pipeline.name, parameters: pipeline.parameters || []}}
        end)

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to check calls: #{inspect(error)}"
        )

        %{}
    end
  end
end
