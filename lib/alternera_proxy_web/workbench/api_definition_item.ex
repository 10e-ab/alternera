defmodule AlterneraProxyWeb.Workbench.ApiDefinitionItem do
  @moduledoc """
  An API definition (`AlterneraProxy.Pipelines.ApiDefinition`) as a
  Workbench item (`AlterneraProxyWeb.Workbench.Item`), keyed
  `"api-definition:<tenant id>:<definition id>"`. The Pipelines page's APIs
  tab (`PipelinesLive.ApiDefinitionsTab`) opens it from New, Import,
  Generate and Edit. The tenant is in the key, as in `Workbench.SchemaItem`,
  and the tab opens with `tenant: :key`; `load/2` reads the definition as
  the signed-in user, so the resource policies decide what it may see and
  write.

  ## The tab

  Eight sub-tabs (`<.alternera_tabs>`), History only with version history
  licensed:

    * **Drift**: `ApiDefinitions.Drift.report/2`, read when the tab opens,
      on Refresh, after a save or a re-import, when the side changes, on a
      definition write elsewhere, and once half a second after a pipeline
      write in the tenant (`{:pipeline_changed, …}` / `{:pipelines_deleted,
      …}`, a burst read once; not while the Fix drifts wizard is open).
      With release control on, a segmented Candidates / Live control picks
      the side (`:saved`, the stored definition against the stored
      pipelines; `:live`, the released revision against the released
      pipelines); without it there is only the stored side. A segmented
      All / Drift / Not implemented filter, with counts, picks the
      operations shown. Per operation, one line: its method and path, the
      link kind (one-to-one, covered, not implemented) and whether it
      drifts (with how many facts differ), each a pill that says it in
      words in colours safe for red-green colour blindness (sky for
      agreement, orange for a difference, as `ObservatoryLive.StatusColours`).
      The pills, the fact table and an example's fit are drawn by
      `PipelinesLive.ApiDefinitionComponents`, which the APIs tab's read
      view of a definition shares.
      The line opens and closes its details, closed until opened: the chain of pipelines, each opening its editor; the reasons
      a link only covers it; and the facts that differ, with their status,
      values and notes (a note keeps its lines: the Answers and Parameters
      facts write one per finding), the ones that agree on request (a `:same` value
      once, across both columns). A value of words is cut to one line and
      unfolds on a click (`JS.toggle_class`). A not-implemented operation
      has Create pipeline on its line for writers, which opens a new
      pipeline editor seeded for it (`ApiDefinitions.PipelineSeed`, the
      editor's `from_operation`). The pipelines under the hosts that no
      operation reaches come last, folded with their count. The filter and
      what is open are the tab's state, kept across a save. On the saved
      side, writers whose report has a drifting fact with a fix
      (`ApiDefinitions.DriftFix`) get **Fix drifts**, with that count,
      disabled while the tab has unsaved changes: the fixes are made from
      the stored definition. It opens `Workbench.ApiDefinitionFixWizard`
      in the sub-tab's place (`fix` in the state, closed by a reload): one
      operation at a time, each fact's fix chosen (the definition, the
      pipeline, or left), then the changes checked with
      `Mcp.DriftFixes.check/3` and applied with `Mcp.DriftFixes.save/4`,
      both in a task (`start_async`) as they run the pipelines' tests. An
      applied save reads the tab again, as Save does.
    * **Document**: the stored OpenAPI document's YAML text, as written
      (`source`), in the shared code editor (the LuaEditor hook in its
      `yaml` language), filling the tab's height; JSON pasted in comes
      back as YAML (`"convert_json"`), and YAML that does not read is
      marked as it is typed. Its `x-alternera-dependencies` is completed
      from `data-fields`: every other namespace with a release and its
      versions (`dependency_choices`, `Versions.index/1`), read with the
      state and again on every definition write in the tenant. **Re-import** reads an uploaded file into the
      definition (`ApiDefinitions.Import.run/4` with `{:existing, def}`)
      and shows what it did to the registry, the schemas no longer in the
      file and the parts written without their comments among it;
      **Download** writes the saved text out whole as YAML, its registry
      schemas' texts back under `components.schemas`
      (`ApiDefinitions.whole_source/1`), through the `Download` hook,
      which the item mounts itself so the file comes on any page.
    * **Schemas**: the registry schemas the definition owns, the ones
      directly under its namespace (`SchemaForm.list_in_namespace/3`): the
      short name, description, labels, revision and what uses each
      (`SchemaRegistry.UsedBy.all/1`). A row opens the schema's own tab
      (`Workbench.SchemaItem`); writers get New schema, which opens a new
      schema's tab with the namespace fixed (`SchemaItem.key/2` with
      `{:new, namespace}`), and Delete, which the resource refuses while
      anything refers to the schema (the refusal shows above the list). The
      list is read when the sub-tab is selected and again on every schema
      write in the page's tenant (`{:pipeline_schemas_changed, tenant_id}`,
      which the Workbench hands every tab). A definition without
      operations (one that only holds schemas) opens on this sub-tab; any
      other on Drift.
    * **Docs**: the definition as browsable API docs (Swagger UI, the
      `ApiDocs` hook and its own bundle, `assets/js/api_docs.js`), as a
      Serve API step serves it (`ApiDefinitions.StepSettings.served/3`:
      registry schemas and examples written in): the saved definition, or
      a release picked from `Versions.index/1`. The hook asks for the
      document (`api_docs_document`) and draws it; Try it out is off,
      since the browser would call the API's hosts itself.
    * **Examples**: the definition's examples (`ApiExamples.Listing`),
      with their fit and Try; writers get New example for a picked
      operation, Delete, and an up and a down arrow on each row that
      shares its operation with another (`ApiExamples.reorder/5`: the
      order set by hand, written at once, the one every list of an
      operation's examples follows; the Drift tab's rows have the arrows
      too). **Generate examples** first shows its plan
      (`ApiExamples.Generate.plan/3`: the operations without an example,
      and how many it leaves alone) and, confirmed, makes one from the
      schemas for each still without one under the key `generated`
      (`Generate.run/2`),
      naming any it could not make above the list. **From traffic** reads
      the recorded traffic of the Drift sub-tab's time range in a task
      (`ApiExamples.FromTraffic.plan/3`) and shows its plan: an example
      per operation and status seen, under `traffic-<status>`, with the
      exchange it chose, whether it fits and what it leaves out, and what
      it cannot make; confirmed, it makes them in a task
      (`FromTraffic.run/3`). A plan read before a save of the definition
      is dropped.
    * **Releases**: the definition's releases
      (`ApiDefinitions.Versions.list_for_definition/3`), highest version
      first: version, the revision it was made from, who released it (an
      email, or "import" / "system" without a user), when, its notes, the
      dependency versions it took and how many schemas it holds. A line
      says whether the stored revision has changes since the newest
      release. The definition's Active version (`active_version`) is
      marked Active, and the version live traffic reads
      (`ApiDefinitions.ApiVersions.live/1`) Live; a line above the list
      names the Active version, or says there is none yet. Writers get
      Make active on every other release (`ApiDefinition.make_active/3`,
      after a confirm that says what it does to live traffic: under
      release control it goes live with the next pipeline release, without
      it live traffic checks against it at once), disabled while the tab
      has unsaved changes, since the write moves the stored row on; a
      refusal shows above the list. Writers get a Release form: the version, prefilled with the
      next minor (`Semver.next/2`) and set by Patch / Minor / Major, and
      notes; above it, what a release made now would take and hold, or why
      it would be refused (`Versions.contents/2`). While the tab has
      unsaved changes the form is disabled: a release is made from the
      stored definition. A refusal of `Versions.release/4` shows above the
      form. Like the Schemas list, the list is read when the sub-tab is
      selected and again on every definition write in the page's tenant
      (`{:api_definitions_changed, tenant_id}`, which the Workbench hands
      every tab), a release included.
    * **Settings**: `PipelinesLive.ApiDefinitionForm.fields/1` (name,
      namespace, description, labels, a reverse site or a host list).
    * **History**: the definition's versions, `ApiDefinitionHistoryItem`
      drawn `embedded` (`embedded_state/3`), as a pipeline's History is a
      sub-tab: what each save changed, a comparison, a restore of the
      document and of the schemas a version reached. Its restore messages
      come to this tab (`handle_info/3`).

  The document's text, the settings' params and labels and the chosen
  sub-tab and side are the tab's state, kept by the component, which sends
  `{:api_definition_item, key, state, effects}` to the Workbench after
  every change (`handle_info/3`), so switching to another tab and back
  keeps unsaved edits. The footer's Save writes the document and the
  settings in one update with `expected_updated_at`, so a save made
  elsewhere since the tab read the definition is refused (the error
  callout says so; Discard reads it again). A save made elsewhere (the
  assistant's `save_api_definition`, another tab) reaches the tab as
  `{:api_definitions_changed, tenant_id}`: a tab without unsaved changes
  or an open Fix drifts wizard reads the definition again at once; one
  with them keeps them and shows the callout before Save is tried. A refusal under a field
  selects the sub-tab that shows it. Close with unsaved changes asks
  first. Readers see everything without Save, Re-import or Create
  pipeline.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.PipelinesLive.ApiDefinitionComponents

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Mcp.DriftFixes
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.AddPipeline
  alias AlterneraProxy.Pipelines.ApiDefinitions.ApiVersions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Generate
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineSeed
  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.ApiDefinitions.Traffic
  alias AlterneraProxy.Pipelines.ApiDefinitions.TrafficDrift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples
  alias AlterneraProxy.Pipelines.ApiExamples.FromTraffic
  alias AlterneraProxy.Pipelines.ApiExamples.Generate, as: GenerateExamples
  alias AlterneraProxy.Pipelines.ApiExamples.Listing
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.SchemaRegistry.UsedBy
  alias AlterneraProxy.Pipelines.Semver
  alias AlterneraProxyWeb.Components.AskAssistant
  alias AlterneraProxyWeb.Components.EditorFind
  alias AlterneraProxyWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowExecutionsPanel
  alias AlterneraProxyWeb.PipelinesLive.SchemaForm
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ApiDefinitionDraft
  alias AlterneraProxyWeb.Workbench.ApiDefinitionFixWizard
  alias AlterneraProxyWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraProxyWeb.Workbench.EditorActions
  alias AlterneraProxyWeb.Workbench.ExampleItem
  alias AlterneraProxyWeb.Workbench.ReplayItem
  alias AlterneraProxyWeb.Workbench.SchemaHistoryItem
  alias AlterneraProxyWeb.Workbench.SchemaItem
  alias AlterneraProxyWeb.Workbench.TrafficWindow

  @log "[Workbench.ApiDefinitionItem]"

  @views ~w(drift document docs schemas examples releases settings history)

  @release_parts %{"patch" => :patch, "minor" => :minor, "major" => :major}
  @empty_release_form %{"version" => "", "notes" => ""}

  # The operations Generate examples' plan names before "and N more".
  @generate_plan_shown 20

  @drift_filters [{"all", "All"}, {"drift", "Drift"}, {"not_implemented", "Not implemented"}]
  @drift_filter_values Enum.map(@drift_filters, &elem(&1, 0))
  @form_keys ~w(name description namespace hosts_mode reverse_site_id hosts base_path)

  # How long after a pipeline write the drift report is read again
  # (`handle_info/3`): one read for a burst of writes.
  @drift_refresh_ms 500

  # ---- Keys ------------------------------------------------------------------

  @doc "The key of definition `id`'s tab in `tenant_id`."
  @spec key(String.t(), String.t()) :: String.t()
  def key(tenant_id, id), do: "api-definition:#{tenant_id}:#{id}"

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "api-definition"

  # An editor: its frame is pinned from the first tab (`Tabs`).
  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    with [tenant_id, definition_id] <- String.split(id, ":"),
         true <- uuid?(tenant_id) and uuid?(definition_id) do
      {tenant_id, definition_id}
    else
      _other -> :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def load(id, %{current_user: user}) do
    {tenant_id, definition_id} = parse_id(id)

    case ApiDefinitionForm.get(definition_id, tenant_id, user) do
      {:ok, definition} ->
        {:ok, new_state(tenant_id, definition, user)}

      {:error, :not_found} ->
        {:error, "API definition #{definition_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error,
         "API definition #{definition_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, definition: definition}), do: key(tenant_id, definition.id)

  @impl Workbench.Item
  def title(%{definition: definition}), do: definition.name

  @impl Workbench.Item
  def heading(%{definition: definition}), do: "API definition · " <> definition.name

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  @impl Workbench.Item
  def deactivate(%{state: state}),
    do: %{ApiDefinitionDraft.leave(state) | close_warning: false}

  # The component's change: the tab's next state and what the Workbench does.
  @impl Workbench.Item
  def handle_info({:api_definition_item, key, state, effects}, %{key: key}, _ctx),
    do: {:ok, state, effects}

  # A pipeline's Add to API definition (`PipelinesLive.ApiSection`, on
  # its flow and in its editor), sent to this tab right after opening it:
  # the saved pipeline's operations go into the document, unsaved.
  def handle_info({:add_pipeline, pipeline_id}, %{state: state}, %{current_user: user}) do
    if state.can_write? do
      case Ash.get(Pipeline, pipeline_id, actor: user, tenant: state.tenant_id) do
        {:ok, pipeline} ->
          {state, effects} = add_pipeline(state, pipeline)
          {:ok, ApiDefinitionDraft.sync(state), effects}

        {:error, error} ->
          Logger.error(
            "#{@log} pipeline #{pipeline_id} not read to add to API definition " <>
              "#{state.definition.id}: #{inspect(error)}"
          )

          {:ok, state, [{:notify, :error, "The pipeline could not be read"}]}
      end
    else
      Logger.warning(
        "#{@log} refused adding pipeline #{pipeline_id} to API definition " <>
          "#{state.definition.id}: no write access"
      )

      {:ok, state,
       [{:notify, :error, PipelineWriteAccess.refusal_message(state.write_access, "edit")}]}
    end
  end

  # From traffic (`PipelinesLive.ApiDefinitionsTab`), sent right after the
  # tab opened on the new, empty definition: the inferred text becomes the
  # unsaved document, for the user to review and save.
  def handle_info({:inferred, text, summary}, %{state: state}, _ctx) do
    state = %{state | document: text, inferred: summary, view: "document"}
    {:ok, ApiDefinitionDraft.sync(state), []}
  end

  # A registry schema written in the page's tenant (every tab hears it,
  # `WorkbenchLive`): the Schemas sub-tab's list, once read, is read again,
  # and the examples are checked against the schemas as they are now.
  def handle_info(
        {:pipeline_schemas_changed, tenant_id},
        %{state: %{tenant_id: tenant_id} = state},
        %{current_user: user}
      ) do
    state = %{state | examples_compiled: nil}

    state =
      if is_map(state.schemas), do: %{state | schemas: read_schemas(state, user)}, else: state

    # A release holds the namespace's schemas, so the Releases sub-tab's
    # preview (and whether Release is open) is read again too.
    state =
      if is_map(state.releases), do: with_releases(state, user), else: state

    {:ok, refresh_examples(state, user), []}
  end

  # A definition written in the page's tenant, a release included (every
  # tab hears it, `WorkbenchLive`): see `after_write_elsewhere/2`.
  def handle_info(
        {:api_definitions_changed, tenant_id},
        %{state: %{tenant_id: tenant_id} = state},
        %{current_user: user}
      ) do
    state = after_write_elsewhere(state, user)

    # An example's save says the definition changed (`ApiExample.saved/3`)
    # without writing it, and every tab of the tenant hears it: the list is
    # read again only where it is shown (`refresh_examples/2`).
    {:ok, refresh_examples(state, user), []}
  end

  # A pipeline saved or deleted in the page's tenant (every tab hears it,
  # `WorkbenchLive`): the drift report is read again, once, @drift_refresh_ms
  # after the first of a burst (an import writes hundreds), so a pipeline
  # changed by the assistant or in another tab shows without Refresh.
  def handle_info(
        {event, tenant_id, _ids, _meta},
        %{key: key, state: %{tenant_id: tenant_id} = state},
        _ctx
      )
      when event in [:pipeline_changed, :pipelines_deleted] do
    if Map.get(state, :drift_refresh) do
      {:ok, state, []}
    else
      Process.send_after(self(), {:api_definition_drift_refresh, key}, @drift_refresh_ms)
      {:ok, Map.put(state, :drift_refresh, :scheduled), []}
    end
  end

  # The read scheduled above. Not while the Fix drifts wizard is open: it
  # works from the report it opened on, and its Apply reads the tab again.
  def handle_info({:api_definition_drift_refresh, key}, %{key: key, state: state}, _ctx) do
    state = Map.put(state, :drift_refresh, nil)
    if state.fix, do: {:ok, state, []}, else: {:ok, with_report(state), []}
  end

  # The History sub-tab's restores (`VersionHistory`, and the schema
  # restores of `ApiDefinitionHistoryItem`): the toast. The definition's
  # own write reaches the tab as any save does (its draft, the report).
  def handle_info({:version_restored, id}, %{state: %{definition: %{id: id}} = state}, _ctx),
    do: {:ok, state, [{:notify, :success, "The document of #{state.definition.name} restored"}]}

  def handle_info(
        {:version_restore_failed, id},
        %{state: %{definition: %{id: id}} = state},
        _ctx
      ),
      do: {:ok, state, [{:notify, :error, "Failed to restore #{state.definition.name}"}]}

  def handle_info(
        {:version_restore_refused, id},
        %{state: %{definition: %{id: id}} = state},
        _ctx
      ),
      do:
        {:ok, state,
         [{:notify, :error, PipelineWriteAccess.refusal_message(state.write_access, "restore")}]}

  def handle_info(
        {:api_definition_history_notify, history_key, kind, message},
        %{state: state},
        _ctx
      )
      when is_map_key(state, :definition) do
    if history_key == ApiDefinitionHistoryItem.key(state.tenant_id, state.definition.id),
      do: {:ok, state, [{:notify, kind, message}]},
      else: :unhandled
  end

  # The text held back while typing (`ApiDefinitionDraft.sync/1`), sent now.
  def handle_info(
        {:api_definition_draft_flush, key},
        %{state: %{draft: %{key: key}} = state},
        _ctx
      ),
      do: {:ok, ApiDefinitionDraft.flush(state), []}

  def handle_info({:api_definition_join, key}, %{key: key, state: state}, %{current_user: user}),
    do:
      {:ok, if(Map.get(state, :draft), do: state, else: ApiDefinitionDraft.join(state, user)), []}

  # The shared draft's messages (`Editing.Session`, routed here by
  # `editing_key/1`): another client's edits, a resync, who is in it.
  def handle_info({:editing, key, message}, %{state: %{draft: %{key: key}} = state}, _ctx),
    do: {:ok, ApiDefinitionDraft.on_message(state, message), []}

  def handle_info(_message, _tab, _ctx), do: :unhandled

  # The others in the shared draft, on the frame's title row beside the
  # heading (unsplit; split, the component draws them itself).
  @impl Workbench.Item
  def title_center(assigns) do
    ~H"""
    <.draft_others id="wb-api-definition-draft-others" state={@state} />
    """
  end

  @impl Workbench.Item
  def title_center?(state), do: ApiDefinitionDraft.others(state) != []

  attr :id, :string, required: true
  attr :state, :map, required: true

  # Who else is in the shared draft (`ApiDefinitionDraft`): what they
  # change shows in the tab as they make it.
  defp draft_others(assigns) do
    ~H"""
    <span
      :if={ApiDefinitionDraft.others(@state) != []}
      id={@id}
      class="flex flex-wrap items-center gap-1 text-sm font-normal text-gray-600 dark:text-gray-300"
    >
      <.icon name="hero-users" class="h-4 w-4" /> Also in this draft:
      <.alternera_badge
        :for={client <- ApiDefinitionDraft.others(@state)}
        color={if(client[:client_kind] in [:agent, "agent"], do: "purple", else: "sky")}
      >
        {client[:name] || "someone"}{if client[:mode] in [:watch, "watch"], do: " (reading)"}
      </.alternera_badge>
    </span>
    """
  end

  # The tab's shared draft, while it is in one.
  @impl Workbench.Item
  def editing_key(%{state: %{draft: %{key: key}}}), do: key
  def editing_key(_tab), do: nil

  @doc """
  The footer: for writers Save and Discard (`EditorActions`), or the
  question Close asks while the tab has unsaved changes. History is a
  sub-tab.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true

  @impl Workbench.Item
  def actions(assigns) do
    # Called as a function with a plain map (`WorkbenchLive`), not as a
    # component: no change tracking to keep.
    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-api-definition", assigns.pane),
        dirty?: dirty?(assigns.state)
      })

    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span id={@id_prefix <> "-close-question"} class="text-sm text-gray-700 dark:text-gray-300">
        Discard your unsaved changes?
      </span>
      <button
        type="button"
        id={@id_prefix <> "-keep-editing"}
        phx-click="keep_editing"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-discard-close"}
        phx-click="discard_and_close"
        phx-target={@target}
        class="alternera-btn alternera-btn-danger w-full sm:w-auto"
      >
        Discard and close
      </button>
    </div>
    <EditorActions.editor_actions
      :if={not @state.close_warning}
      id_prefix={@id_prefix}
      target={@target}
      dirty?={@dirty?}
      saved?={true}
      can_save?={@state.can_write?}
      save_label="Save"
    >
    </EditorActions.editor_actions>
    """
  end

  # ---- State -----------------------------------------------------------------

  # Everything the editor shows, read as `user` in `tenant_id`; `keep` are
  # the view choices a fresh read keeps (the sub-tab, the side, a
  # re-import's outcome).
  defp new_state(tenant_id, definition, user, keep \\ %{}) do
    access = PipelineWriteAccess.check(user, tenant_id)
    params = ApiDefinitionForm.params_of(definition)
    labels = definition.labels || %{}
    document = definition.source
    release_control? = Releases.control?(tenant_id)
    side = if release_control?, do: Map.get(keep, :side, :saved), else: :saved

    view = Map.get(keep, :view, default_view(definition))

    state = %{
      tenant_id: tenant_id,
      definition: definition,
      view: view,
      drift_filter: Map.get(keep, :drift_filter, "all"),
      operations_open: Map.get(keep, :operations_open, %{}),
      all_facts: Map.get(keep, :all_facts, MapSet.new()),
      undocumented_open: Map.get(keep, :undocumented_open, false),
      side: side,
      release_control?: release_control?,
      report: nil,
      fixable: 0,
      # The traffic check: nil until Check traffic is pressed.
      traffic: nil,
      # The time range it reads (`TrafficWindow`), the last 7 days at first.
      traffic_window: Map.get(keep, :traffic_window, TrafficWindow.default()),
      # The Fix drifts wizard (`ApiDefinitionFixWizard`): nil while closed,
      # and closed again by a reload.
      fix: nil,
      document: document,
      saved_document: document,
      params: params,
      saved_params: params,
      labels: labels,
      saved_labels: labels,
      new_label: SchemaForm.empty_new_label(),
      field_errors: [],
      error: nil,
      sites: ApiDefinitionForm.sites(tenant_id, user),
      dependency_choices: dependency_choices(tenant_id, definition.namespace),
      # The tenant's stored schemas, for the editor's `registry:` references.
      schema_names: SchemaForm.names(tenant_id, user),
      write_access: access,
      can_write?: PipelineWriteAccess.granted?(access),
      reimport: Map.get(keep, :reimport),
      reimport_error: nil,
      # A document inferred from traffic (`{:inferred, text, summary}`),
      # unsaved: its summary, and Save writes the text as a re-import does.
      inferred: nil,
      added: nil,
      # What Add to the definition put into the unsaved document since the
      # tab last read the definition: pipeline ids and traffic groups
      # ("METHOD path"). The report reads the saved definition, so these
      # are marked as added rather than offered again.
      pending_adds: MapSet.new(),
      close_warning: false,
      # The Schemas sub-tab's list: nil until the sub-tab is shown.
      schemas: nil,
      schemas_error: nil,
      # The examples (`ApiExamples.Listing`), for the Examples sub-tab and
      # the Drift sub-tab's pills: nil until either is shown, `:error`
      # when they could not be read; the operation New example is for.
      examples: nil,
      examples_error: nil,
      # `{definition id, revision, Listing.compile/1}`: the document the
      # examples are checked against, compiled once per revision; dropped
      # when a registry schema changes.
      examples_compiled: Map.get(keep, :examples_compiled),
      new_example_operation: Map.get(keep, :new_example_operation, ""),
      # Generate examples' plan (`ApiExamples.Generate.plan/3`) while it
      # asks to go ahead: nil otherwise, and after any read of the
      # definition, so a plan never outlives the document it was made from.
      generate_plan: nil,
      # From traffic's plan (`ApiExamples.FromTraffic.plan/3`) with the
      # time range it read, `%{plan: plan, phrase: phrase}`, while it asks
      # to go ahead; dropped as Generate's is.
      traffic_example_plan: nil,
      # The Releases sub-tab's list and preview: nil until the sub-tab is
      # shown; its form's text, kept across a save.
      releases: nil,
      release_form: Map.get(keep, :release_form, @empty_release_form),
      release_error: nil,
      # The Docs sub-tab's releases to pick from, and the one picked (nil:
      # the saved definition), kept across a save.
      docs_versions: Map.get(keep, :docs_versions, []),
      docs_version: Map.get(keep, :docs_version),
      # The last refusal of Make active, shown above the list.
      active_error: nil
    }

    state = state |> Map.put(:draft, Map.get(keep, :draft)) |> with_report()

    case view do
      "docs" -> %{state | docs_versions: docs_versions(state)}
      "schemas" -> %{state | schemas: read_schemas(state, user)}
      "releases" -> with_releases(state, user)
      view when view in ["examples", "drift"] -> with_examples(state, user)
      _other -> state
    end
  end

  # The state with the Releases sub-tab's list read again; a version not
  # typed yet, or one released since, becomes the next minor.
  defp with_releases(state, user) do
    releases = read_releases(state, user)
    taken = release_versions(releases)
    form = Map.get(state, :release_form, @empty_release_form)

    form =
      if String.trim(form["version"]) in ["" | taken],
        do: %{form | "version" => Semver.next(taken, :minor)},
        else: form

    state
    |> Map.put(:releases, releases)
    |> Map.put(:release_form, form)
  end

  # The definition's releases, who released each, and what a release made
  # now would hold: `%{list: [release] | :error, by: %{user id => email},
  # preview: {:ok, %{dependencies: map, schemas: count, changes: [change]}} |
  # {:error, message}}`, `changes` saying how it differs from the newest release
  # (each failure logged).
  defp read_releases(state, user) do
    %{tenant_id: tenant_id, definition: definition} = state

    list =
      case Versions.list_for_definition(tenant_id, definition.id, user) do
        {:ok, releases} -> releases
        # `Versions` logged the failed read.
        {:error, _error} -> :error
      end

    preview =
      case Versions.contents(tenant_id, definition) do
        {:ok, attrs} ->
          {:ok,
           %{
             dependencies: attrs.dependencies,
             schemas: map_size(attrs.schemas),
             changes: changes_since_newest(list, attrs)
           }}

        {:error, message} ->
          Logger.warning(
            "#{@log} API definition #{definition.id} of tenant #{tenant_id} could not be " <>
              "released as it stands: #{message}"
          )

          {:error, message}
      end

    %{
      list: list,
      by: released_by(list),
      preview: preview,
      live: live_version(tenant_id, definition.id)
    }
  end

  # The version live traffic reads for the definition (`ApiVersions.live/1`):
  # nil when it reads no release, `:error` when that could not be read
  # (logged by `live/1`).
  defp live_version(tenant_id, definition_id) do
    case ApiVersions.live(tenant_id) do
      {:ok, versions} -> Map.get(versions || %{}, definition_id)
      :error -> :error
    end
  end

  # How a release now would differ from the highest one (`[]` with none).
  defp changes_since_newest([newest | _older], attrs), do: Versions.changes_since(newest, attrs)
  defp changes_since_newest(_none, _attrs), do: []

  # The emails of the users who made `releases`, by user id.
  defp released_by(releases) when is_list(releases) do
    case releases |> Enum.map(& &1.released_by_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :email])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, to_string(&1.email)})

          {:error, error} ->
            Logger.error(
              "#{@log} the users who made releases #{inspect(ids)} not read: #{inspect(error)}"
            )

            %{}
        end
    end
  end

  defp released_by(_list), do: %{}

  defp release_versions(%{list: list}) when is_list(list), do: Enum.map(list, & &1.version)
  defp release_versions(_releases), do: []

  # A definition that only holds schemas opens on them; one with operations
  # on its drift.
  defp default_view(definition),
    do: if(ApiDefinitions.operations?(definition.document), do: "drift", else: "schemas")

  # The state with the examples read again as `user` (`Listing.list/3`),
  # against the document compiled once per revision.
  defp with_examples(state, user) do
    %{definition: %{id: id, revision: revision} = definition} = state

    compiled = examples_compiled(state)

    rows =
      case Listing.list(definition, user, compiled) do
        {:ok, rows} -> rows
        :error -> :error
      end

    %{state | examples: rows, examples_compiled: {id, revision, compiled}}
  end

  # The definition compiled, as the examples were last listed with it when
  # that was this revision; compiled now otherwise.
  defp examples_compiled(%{definition: %{id: id, revision: revision} = definition} = state) do
    case state.examples_compiled do
      {^id, ^revision, compiled} -> compiled
      _other -> Listing.compile(definition)
    end
  end

  # After a write elsewhere: the examples are read again where a sub-tab
  # shows them (Examples, Drift); elsewhere they are dropped, and read when
  # one is shown.
  defp refresh_examples(%{view: view} = state, user) when view in ["examples", "drift"],
    do: with_examples(state, user)

  defp refresh_examples(state, _user), do: %{state | examples: nil}

  # The examples of one operation, for its Drift line; [] before they are
  # read or when they could not be.
  defp examples_of(%{examples: [_ | _] = rows}, operation),
    do: Enum.filter(rows, &(&1.example.operation == operation))

  defp examples_of(_state, _operation), do: []

  # The schemas the definition owns and what uses each, read as `user`:
  # `%{list: [schema] | :error, uses: map | :unknown}` (each failure logged).
  defp read_schemas(state, user) do
    %{tenant_id: tenant_id, definition: definition} = state

    list =
      case SchemaForm.list_in_namespace(tenant_id, definition.namespace, user) do
        {:ok, schemas} -> schemas
        :error -> :error
      end

    uses =
      case list do
        [_ | _] ->
          case UsedBy.all(tenant_id) do
            {:ok, uses} ->
              uses

            {:error, error} ->
              # `UsedBy` logged the failed read; this says what the tab does with it.
              Logger.warning(
                "#{@log} schema uses of tenant #{tenant_id} not read, shown as unknown: " <>
                  inspect(error)
              )

              :unknown
          end

        _none_or_error ->
          %{}
      end

    %{list: list, uses: uses}
  end

  # The state with its drift report read again (`report/2`) and how many
  # of its drifting facts have a fix (only the saved side has any).
  defp with_report(state) do
    report = report(state.definition, state.side)

    fixable =
      case report do
        {:ok, %{side: :saved} = report} ->
          ApiDefinitionFixWizard.fixable_count(state.definition, report)

        _live_or_error ->
          0
      end

    Map.merge(state, %{report: report, fixable: fixable})
  end

  # The drift report, or why there is none (`Drift.report/2` logged it).
  defp report(definition, side) do
    case Drift.report(definition, side: side) do
      {:ok, report} ->
        {:ok, report}

      {:error, message} ->
        Logger.warning(
          "#{@log} no drift report of API definition #{definition.id} (#{side}): #{message}"
        )

        {:error, message}
    end
  end

  # The traffic check, or why there is none (`TrafficDrift.report/3`
  # logged it).
  defp traffic(definition, side, user, pipelines, window) do
    opts = [side: side, pipelines: pipelines] ++ window.opts

    case TrafficDrift.report(definition, user, opts) do
      {:ok, report} ->
        {:ok, Map.put(report, :window_phrase, window.phrase)}

      {:error, message} ->
        Logger.warning(
          "#{@log} no traffic check of API definition #{definition.id} (#{side}): #{message}"
        )

        {:error, message}
    end
  end

  defp dirty?(state) do
    state.document != state.saved_document or
      Map.take(state.params, @form_keys) != Map.take(state.saved_params, @form_keys) or
      state.labels != state.saved_labels or
      String.trim(state.new_label["key"]) != ""
  end

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     # A traffic check running in a task (`check_traffic`): kept on the
     # component, not in the tab's state, so that a remount never waits
     # for a task it does not have.
     |> assign(:traffic_checking, false)
     # What an Add to the definition is reading the traffic for (a
     # pipeline's id, or "METHOD path" of a traffic group), in a task
     # (`add_from_traffic`): kept on the component, as `traffic_checking`.
     |> assign(:adding, nil)
     # From traffic on the Examples sub-tab while its plan (`:plan`) or
     # its run (`:run`) reads the traffic in a task: kept on the
     # component, as `traffic_checking`.
     |> assign(:traffic_examples, nil)
     |> allow_upload(:openapi,
       # Any file: the import reads JSON or YAML and says when it is
       # neither (`.yaml` has no MIME type the accept filter knows).
       accept: :any,
       max_entries: 1,
       max_file_size: Import.max_text_bytes()
     )}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: current_user} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:state, tab.state)
     |> assign(:fix_running, fix_running?(socket, tab.state))
     |> assign(:current_user, current_user)
     # Unsplit, the frame's title row draws `title_center/1`.
     |> assign(:in_frame?, Map.get(assigns, :in_frame?, false))
     # The user's timezone (`WorkbenchLive`), for the times of exchanges.
     |> assign(:timezone, assigns[:timezone] || "UTC")
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))
     |> fix_interrupted()
     |> join_draft()}
  end

  # Drawn: the tab joins its definition's shared draft
  # (`ApiDefinitionDraft`), once per mount; it left it when it was last
  # hidden (`deactivate/1`). The join runs in `handle_info/3`, on the tab's
  # state as the Workbench holds it then: one built from this render could
  # drop a change handed to the tab as it opened (an Add to API definition).
  defp join_draft(%{assigns: %{draft_tried: true}} = socket), do: socket

  defp join_draft(%{assigns: %{state: state}} = socket) do
    unless Map.get(state, :draft), do: send(self(), {:api_definition_join, socket.assigns.key})
    assign(socket, :draft_tried, true)
  end

  @impl Phoenix.LiveComponent
  # The Schemas sub-tab reads its list each time it is selected.
  def handle_event("select_view", %{"tab" => "schemas"}, socket) do
    state = socket.assigns.state

    push_state(socket, %{
      state
      | view: "schemas",
        schemas: read_schemas(state, socket.assigns.current_user)
    })
  end

  # The Examples sub-tab likewise, and Drift for its examples pills.
  def handle_event("select_view", %{"tab" => view}, socket) when view in ["examples", "drift"] do
    state = socket.assigns.state
    push_state(socket, with_examples(%{state | view: view}, socket.assigns.current_user))
  end

  # The Docs sub-tab reads the versions it picks from.
  def handle_event("select_view", %{"tab" => "docs"}, socket) do
    state = socket.assigns.state

    push_state(socket, %{state | view: "docs", docs_versions: docs_versions(state)})
  end

  # The Releases sub-tab likewise.
  def handle_event("select_view", %{"tab" => "releases"}, socket) do
    state = socket.assigns.state
    push_state(socket, with_releases(%{state | view: "releases"}, socket.assigns.current_user))
  end

  def handle_event("select_view", %{"tab" => view}, socket) when view in @views,
    do: push_state(socket, %{socket.assigns.state | view: view})

  # The Docs sub-tab's version: "" the saved definition, else a release.
  def handle_event("docs_version", %{"version" => version}, socket) when is_binary(version) do
    state = socket.assigns.state
    version = if version in state.docs_versions, do: version
    push_state(socket, %{state | docs_version: version})
  end

  # The ApiDocs hook asks for the document it draws. The definition is read
  # again by id first, so a rename made elsewhere since the tab opened does
  # not send it looking for the old name.
  def handle_event("api_docs_document", %{"version" => version}, socket) do
    state = socket.assigns.state
    version = if is_binary(version) and version != "", do: version

    reply =
      with {:ok, definition} <- docs_definition(state, socket.assigns.current_user),
           {:ok, %{"document" => document}} <-
             StepSettings.served(state.tenant_id, definition.name, version),
           {:ok, hosts} <- docs_hosts(definition) do
        %{document: OpenApi.with_hosts(document, hosts)}
      else
        {:error, reason} ->
          Logger.warning(
            "#{@log} no docs of #{state.definition.id} (#{version || "draft"}): #{reason}"
          )

          %{error: "The document could not be read: #{reason}"}
      end

    {:reply, reply, socket}
  end

  # New schema: a new schema's tab with this definition's namespace fixed.
  def handle_event("new_schema", _params, socket) do
    state = socket.assigns.state

    with_write(socket, "create a schema", fn socket ->
      key = SchemaItem.key(state.tenant_id, {:new, state.definition.namespace})
      send(self(), {:workbench_open, key, state.tenant_id})
      {:noreply, socket}
    end)
  end

  # A row of the Schemas sub-tab: the schema's own tab.
  def handle_event("open_schema", %{"id" => id}, socket) do
    state = socket.assigns.state

    case find_schema(state, id) do
      nil ->
        Logger.warning(
          "#{@log} no schema #{inspect(id)} under #{state.definition.namespace} to open"
        )

        {:noreply, socket}

      schema ->
        send(
          self(),
          {:workbench_open, SchemaItem.key(state.tenant_id, schema.id), state.tenant_id}
        )

        {:noreply, socket}
    end
  end

  # Delete asks first (`data-confirm`); the resource refuses it while
  # anything refers to the schema, and the refusal shows above the list.
  def handle_event("delete_schema", %{"id" => id}, socket) do
    %{state: state, current_user: user} = socket.assigns

    with_write(socket, "delete a schema", fn socket ->
      case find_schema(state, id) do
        nil ->
          Logger.warning(
            "#{@log} no schema #{inspect(id)} under #{state.definition.namespace} to delete"
          )

          push_state(socket, %{
            state
            | schemas: read_schemas(state, user),
              schemas_error: "That schema is gone; the list is read again."
          })

        schema ->
          case SchemaForm.delete(schema, state.tenant_id, user, "ApiDefinitionItem") do
            :ok ->
              push_state(
                socket,
                %{state | schemas: read_schemas(state, user), schemas_error: nil},
                [{:notify, :success, "Schema #{schema.name} deleted"}]
              )

            {:error, message} ->
              push_state(socket, %{
                state
                | schemas: read_schemas(state, user),
                  schemas_error: message
              })
          end
      end
    end)
  end

  # New example: the operation picked beside the button.
  def handle_event("new_example_operation", %{"operation" => operation}, socket),
    do: push_state(socket, %{socket.assigns.state | new_example_operation: operation})

  # A new example's tab, for the operation picked (one the document has).
  def handle_event("new_example", params, socket) do
    state = socket.assigns.state
    operation = Map.get(params, "operation", state.new_example_operation)

    with_write(socket, "create an example", fn socket ->
      if operation in operation_keys(state.definition) do
        key = ExampleItem.key(state.tenant_id, {:new, state.definition.id, operation})
        send(self(), {:workbench_open, key, state.tenant_id})
        {:noreply, socket}
      else
        Logger.warning("#{@log} no operation #{inspect(operation)} to make an example of")
        push_state(socket, %{state | examples_error: "Pick an operation of the definition."})
      end
    end)
  end

  # Delete asks first (`data-confirm`).
  def handle_event("delete_example", %{"id" => id}, socket) do
    %{state: state, current_user: user} = socket.assigns

    with_write(socket, "delete an example", fn socket ->
      case find_example(state, id) do
        nil ->
          Logger.warning("#{@log} no example #{inspect(id)} of #{state.definition.id} to delete")
          push_state(socket, with_examples(state, user))

        example ->
          case ApiExample.destroy(example, actor: user, tenant: state.tenant_id) do
            :ok ->
              push_state(
                socket,
                with_examples(%{state | examples_error: nil}, user),
                [{:notify, :success, "Example #{example.key} deleted"}]
              )

            {:error, error} ->
              Logger.error(
                "#{@log} example #{example.id} of tenant #{state.tenant_id} not deleted: " <>
                  inspect(error)
              )

              push_state(socket, %{
                with_examples(state, user)
                | examples_error: AlterneraProxy.ErrorMessage.human(error)
              })
          end
      end
    end)
  end

  # An arrow of an example's row: it changes places with the row above or
  # below it in its group, at once (the order is no part of the draft).
  def handle_event("move_example", %{"id" => id, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    %{state: state, current_user: user} = socket.assigns
    direction = if direction == "up", do: :up, else: :down

    with_write(socket, "move an example", fn socket ->
      # Read again first: the order shown may be older than the stored one.
      state = with_examples(state, user)

      row =
        is_list(state.examples) && Enum.find(state.examples, &(to_string(&1.example.id) == id))

      case row && moved_order(state.examples, row, direction) do
        order when order in [nil, false] ->
          Logger.warning(
            "#{@log} example #{inspect(id)} of #{state.definition.id} not moved #{direction}: " <>
              "it is not listed, or stands at that edge"
          )

          push_state(socket, state)

        order ->
          case ApiExamples.reorder(
                 state.tenant_id,
                 state.definition.id,
                 row.example.operation,
                 order,
                 actor: user
               ) do
            {:ok, _moved} ->
              push_state(socket, with_examples(%{state | examples_error: nil}, user))

            {:error, error} ->
              Logger.error(
                "#{@log} example #{row.example.id} of tenant #{state.tenant_id} not moved: " <>
                  inspect(error)
              )

              push_state(socket, %{
                with_examples(state, user)
                | examples_error: move_error(error)
              })
          end
      end
    end)
  end

  # Generate examples, first step: what a run would make, shown to confirm.
  def handle_event("generate_examples_plan", _params, socket) do
    %{state: state, current_user: user} = socket.assigns

    with_write(socket, "generate examples", fn socket ->
      state = with_examples(state, user)

      case state.examples do
        :error ->
          Logger.warning("#{@log} no examples of #{state.definition.id} read to plan generating")

          push_state(socket, %{
            state
            | generate_plan: nil,
              examples_error: "The examples could not be read."
          })

        rows ->
          case GenerateExamples.plan(state.definition, Enum.map(rows, & &1.example),
                 compiled: examples_compiled(state)
               ) do
            {:ok, plan} ->
              push_state(socket, %{
                state
                | generate_plan: plan,
                  traffic_example_plan: nil,
                  examples_error: nil
              })

            {:error, reason} ->
              Logger.warning(
                "#{@log} no examples of #{state.definition.id} to generate: #{reason}"
              )

              push_state(socket, %{state | generate_plan: nil, examples_error: reason})
          end
      end
    end)
  end

  # Generate examples, confirmed: one per operation of the plan shown that
  # still has none. With no plan (a read of the definition dropped it), no
  # run: the button that sent this is gone.
  def handle_event(
        "generate_examples",
        _params,
        %{assigns: %{state: %{generate_plan: nil}}} = socket
      ),
      do: push_state(socket, socket.assigns.state)

  def handle_event("generate_examples", _params, socket) do
    %{state: %{generate_plan: plan} = state, current_user: user} = socket.assigns

    with_write(socket, "generate examples", fn socket ->
      state = %{state | generate_plan: nil}

      case GenerateExamples.run(state.definition,
             actor: user,
             tenant: state.tenant_id,
             operations: plan.operations,
             compiled: examples_compiled(state)
           ) do
        {:ok, %{created: created, failed: failed}} ->
          Enum.each(failed, fn %{operation: operation, reason: reason} ->
            Logger.warning(
              "#{@log} no example generated for #{operation} of #{state.definition.id}: #{reason}"
            )
          end)

          error =
            if failed != [],
              do:
                "Not generated: " <> Enum.map_join(failed, "; ", &"#{&1.operation}: #{&1.reason}")

          count = length(created)

          push_state(
            socket,
            with_examples(%{state | examples_error: error}, user),
            [{:notify, :success, "#{count} #{plural(count, "example")} generated"}]
          )

        {:error, reason} ->
          Logger.error(
            "#{@log} examples of #{state.definition.id} of tenant #{state.tenant_id} not " <>
              "generated: #{reason}"
          )

          push_state(socket, %{with_examples(state, user) | examples_error: reason})
      end
    end)
  end

  # From traffic, first step: the plan, read from the traffic of the
  # tab's time range (the Drift sub-tab's) in a task, shown to confirm.
  def handle_event("traffic_examples_plan", _params, socket) do
    %{state: state, current_user: user} = socket.assigns

    with_write(socket, "make examples from traffic", fn socket ->
      state = with_examples(%{state | generate_plan: nil, traffic_example_plan: nil}, user)

      case state.examples do
        :error ->
          Logger.warning(
            "#{@log} no examples of #{state.definition.id} read to plan from traffic"
          )

          push_state(socket, %{state | examples_error: "The examples could not be read."})

        rows ->
          definition = state.definition
          examples = Enum.map(rows, & &1.example)
          compiled = examples_compiled(state)
          window = traffic_read(state, socket.assigns.timezone)
          tenant_id = state.tenant_id

          socket
          |> assign(:traffic_examples, :plan)
          |> start_async(:traffic_examples_plan, fn ->
            {{definition.id, definition.revision},
             FromTraffic.plan(definition, examples,
               actor: user,
               tenant: tenant_id,
               compiled: compiled,
               traffic: window.opts
             ), window.phrase}
          end)
          |> push_state(%{state | examples_error: nil})
      end
    end)
  end

  # From traffic, confirmed: the plan's examples, made in a task. With no
  # plan (a read of the definition dropped it), no run.
  def handle_event(
        "traffic_examples",
        _params,
        %{assigns: %{state: %{traffic_example_plan: nil}}} = socket
      ),
      do: push_state(socket, socket.assigns.state)

  def handle_event("traffic_examples", _params, socket) do
    %{state: %{traffic_example_plan: %{plan: plan}} = state, current_user: user} = socket.assigns

    with_write(socket, "make examples from traffic", fn socket ->
      definition = state.definition
      compiled = examples_compiled(state)
      tenant_id = state.tenant_id

      socket
      |> assign(:traffic_examples, :run)
      |> start_async(:traffic_examples_run, fn ->
        {definition.id,
         FromTraffic.run(definition, plan.items,
           actor: user,
           tenant: tenant_id,
           compiled: compiled
         )}
      end)
      |> push_state(%{state | traffic_example_plan: nil})
    end)
  end

  def handle_event("traffic_examples_cancel", _params, socket),
    do: push_state(socket, %{socket.assigns.state | traffic_example_plan: nil})

  def handle_event("generate_examples_cancel", _params, socket),
    do: push_state(socket, %{socket.assigns.state | generate_plan: nil})

  def handle_event("dismiss_examples_error", _params, socket),
    do: push_state(socket, %{socket.assigns.state | examples_error: nil})

  def handle_event("dismiss_schemas_error", _params, socket),
    do: push_state(socket, %{socket.assigns.state | schemas_error: nil})

  # The Release form's text; a change clears the last refusal.
  def handle_event("release_change", %{"release" => params}, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | release_form: release_form_of(params), release_error: nil})
  end

  # Patch / Minor / Major: the next such version after the released ones.
  def handle_event("release_bump", %{"part" => part}, socket)
      when is_map_key(@release_parts, part) do
    state = socket.assigns.state
    version = Semver.next(release_versions(state.releases), Map.fetch!(@release_parts, part))

    push_state(socket, %{
      state
      | release_form: Map.put(state.release_form, "version", version),
        release_error: nil
    })
  end

  # Make active: one of the definition's releases becomes its Active
  # version (`ApiDefinition.make_active/3`).
  def handle_event("make_active", %{"version" => version}, socket) do
    with_write(socket, "make an API version active", &make_active(&1, version))
  end

  def handle_event("dismiss_active_error", _params, socket),
    do: push_state(socket, %{socket.assigns.state | active_error: nil})

  def handle_event("release", %{"release" => params}, socket) do
    state = %{socket.assigns.state | release_form: release_form_of(params)}
    socket = assign(socket, :state, state)
    with_write(socket, "release an API definition", &release(&1, state))
  end

  def handle_event("set_side", %{"side" => side}, socket) when side in ["saved", "live"] do
    state = socket.assigns.state
    side = String.to_existing_atom(side)

    push_state(socket, with_report(%{state | side: side, traffic: nil}))
  end

  # Check traffic: the recorded requests to the hosts against the side's
  # document, read now and only now, in a task, so that the Workbench
  # stays live while thousands of bodies are read and checked.
  def handle_event("check_traffic", _params, socket),
    do: {:noreply, check_traffic(socket, socket.assigns.state)}

  # The check's time range (`TrafficWindow`): a check on show, or on its
  # way, is read again for the new window, else the new window waits for
  # Check traffic.
  def handle_event("traffic_range", %{"time_range" => value}, socket),
    do: traffic_window(socket, &TrafficWindow.change_range(&1, value))

  def handle_event("traffic_step", %{"dir" => dir}, socket),
    do: traffic_window(socket, &TrafficWindow.step(&1, dir, socket.assigns.timezone))

  def handle_event("traffic_dates", %{"date_from" => from, "date_to" => to}, socket),
    do: traffic_window(socket, &TrafficWindow.change_dates(&1, from, to))

  def handle_event("drift_filter", %{"filter" => filter}, socket)
      when filter in @drift_filter_values,
      do: push_state(socket, Map.put(socket.assigns.state, :drift_filter, filter))

  def handle_event("toggle_operation", %{"operation" => key}, socket) do
    state = socket.assigns.state

    open =
      case state.report do
        {:ok, report} ->
          row = Enum.find(report.operations, &(&1.operation.key == key))
          row != nil and operation_open?(state, row)

        {:error, _message} ->
          false
      end

    open_map = Map.put(Map.get(state, :operations_open, %{}), key, not open)
    push_state(socket, Map.put(state, :operations_open, open_map))
  end

  def handle_event("toggle_facts", %{"operation" => key}, socket) do
    state = socket.assigns.state
    all = Map.get(state, :all_facts, MapSet.new())
    all = if MapSet.member?(all, key), do: MapSet.delete(all, key), else: MapSet.put(all, key)
    push_state(socket, Map.put(state, :all_facts, all))
  end

  def handle_event("toggle_undocumented", _params, socket) do
    state = socket.assigns.state
    push_state(socket, Map.put(state, :undocumented_open, not undocumented_open?(state)))
  end

  def handle_event("refresh", _params, socket) do
    state = socket.assigns.state
    push_state(socket, with_report(state))
  end

  # The Settings form; a change clears the last refusal.
  def handle_event("change", %{"api_definition" => params} = form_params, socket) do
    state = socket.assigns.state

    push_state(socket, %{
      state
      | params: Map.merge(state.params, Map.take(params, @form_keys)),
        labels: SchemaForm.labels_from_params(form_params, state.labels),
        new_label: SchemaForm.new_label_from_params(form_params),
        field_errors: [],
        error: nil
    })
  end

  def handle_event("change", _params, socket), do: {:noreply, socket}

  # The code editor's text (the hook's input on the textarea).
  def handle_event("document_change", %{"document" => text}, socket) do
    state = socket.assigns.state

    socket =
      if text == state.document,
        do: socket,
        else:
          SchemaForm.check_source(
            socket,
            socket.assigns.dom_prefix <> "api-definition-document-text",
            text,
            "document"
          )

    push_state(socket, %{state | document: text, field_errors: [], error: nil})
  end

  # JSON pasted into the document's editor, as YAML (`data-paste-json`).
  def handle_event("convert_json", %{"text" => text}, socket) do
    {:reply, SchemaForm.convert_json(text, "ApiDefinitionItem"), socket}
  end

  # The document's Format button (`data-format-yaml`): the text formatted,
  # which the editor puts in as an edit.
  def handle_event("format_yaml", %{"text" => text}, socket) do
    {:reply, SchemaForm.format_yaml(text, "ApiDefinitionItem"), socket}
  end

  def handle_event("set_hosts_mode", %{"mode" => mode}, socket) when mode in ["site", "hosts"] do
    state = socket.assigns.state
    push_state(socket, %{state | params: Map.put(state.params, "hosts_mode", mode)})
  end

  def handle_event("add_label", _params, socket) do
    state = socket.assigns.state

    case String.trim(state.new_label["key"]) do
      "" ->
        {:noreply, socket}

      _key ->
        push_state(socket, %{
          state
          | labels: SchemaForm.put_label(state.labels, state.new_label),
            new_label: SchemaForm.empty_new_label()
        })
    end
  end

  def handle_event("remove_label", %{"key" => key}, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | labels: Map.delete(state.labels, key)})
  end

  # Enter in a Settings field submits its form.
  def handle_event("save", %{"api_definition" => _params} = form_params, socket) do
    {:noreply, socket} = handle_event("change", form_params, socket)
    with_write(socket, "save an API definition", &save(&1, socket.assigns.state))
  end

  def handle_event("save", _params, socket),
    do: with_write(socket, "save an API definition", &save(&1, socket.assigns.state))

  # Discard reads the definition as it is saved now, which may be a save
  # made elsewhere since the tab opened.
  def handle_event("discard", _params, socket) do
    # The draft's copy goes back to the stored one too, for everyone in it.
    reload_saved(socket, ApiDefinitionDraft.discard(socket.assigns.state))
  end

  def handle_event("keep_editing", _params, socket),
    do: push_state(socket, %{socket.assigns.state | close_warning: false})

  def handle_event("discard_and_close", _params, socket) do
    state = ApiDefinitionDraft.discard(socket.assigns.state)
    push_state(socket, ApiDefinitionDraft.leave(state), [:close])
  end

  # A divergence (saved elsewhere while the draft had changes): take the
  # saved definition, or keep the draft to save over it. Taking it drops
  # the draft's changes, so the tab reads the saved definition again as
  # Discard does: its revision, and no note of what the changes added.
  def handle_event("draft_take_theirs", _params, socket) do
    case ApiDefinitionDraft.resolve(socket.assigns.state, :take_theirs) do
      {:ok, state} -> reload_saved(socket, state)
      other -> resolved(socket, other)
    end
  end

  # Keep mine saves the draft over theirs at once.
  def handle_event("draft_keep_mine", _params, socket) do
    with_write(socket, "save an API definition", fn socket ->
      resolved(socket, ApiDefinitionDraft.resolve(socket.assigns.state, :overwrite))
    end)
  end

  # A not-implemented operation's Create pipeline: a new pipeline editor
  # seeded for it, as a tab after this one.
  def handle_event("create_pipeline", %{"operation" => operation_key}, socket) do
    state = socket.assigns.state

    with_write(socket, "create pipelines", fn socket ->
      case find_operation(state.report, operation_key) do
        nil ->
          Logger.warning(
            "#{@log} no operation #{inspect(operation_key)} in the report of API definition " <>
              "#{state.definition.id} to create a pipeline for"
          )

          {:noreply, socket}

        operation ->
          seed = PipelineSeed.seed_value(to_string(state.definition.id), operation)
          key = FlowComponents.new_workbench_key(%{"from_operation" => seed})
          send(self(), {:workbench_open, key, state.tenant_id})
          {:noreply, socket}
      end
    end)
  end

  # Add to the definition, on a pipeline the document does not describe:
  # its operations go into the document, unsaved, and the Document view
  # shows them.
  def handle_event("add_undocumented", %{"id" => id}, socket) do
    state = socket.assigns.state

    with_write(socket, "add pipelines to an API definition", fn socket ->
      case find_undocumented(state.report, id) do
        nil ->
          Logger.warning(
            "#{@log} no undocumented pipeline #{inspect(id)} in the report of API definition " <>
              "#{state.definition.id} to add"
          )

          {:noreply, socket}

        pipeline ->
          definition = state.definition
          user = socket.assigns.current_user
          window = traffic_read(state, socket.assigns.timezone)

          {:noreply,
           socket
           |> assign(:adding, pipeline.id)
           |> start_async(:add_from_traffic, fn ->
             {:pipeline, pipeline, recorded(definition, user, window)}
           end)}
      end
    end)
  end

  # A group of the traffic check's requests that no operation matches and
  # no undocumented pipeline answers: an operation inferred from them goes
  # into the document, unsaved, as a pipeline's does.
  def handle_event("add_traffic_group", %{"method" => method, "path" => path}, socket) do
    with_write(socket, "add traffic to an API definition", fn socket ->
      definition = socket.assigns.state.definition
      user = socket.assigns.current_user
      window = traffic_read(socket.assigns.state, socket.assigns.timezone)

      {:noreply,
       socket
       |> assign(:adding, "#{method} #{path}")
       |> start_async(:add_from_traffic, fn ->
         {:group, method, path, recorded(definition, user, window)}
       end)}
    end)
  end

  # A pipeline of a chain, or an undocumented one: its flow tab, as
  # every other link to a pipeline opens it; the flow decides what the
  # user may do there.
  def handle_event("open_pipeline", %{"id" => id}, socket) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        send(
          self(),
          {:workbench_open, FlowComponents.workbench_key(id), socket.assigns.state.tenant_id}
        )

      :error ->
        Logger.warning("#{@log} open_pipeline with no pipeline id: #{inspect(id)}")
    end

    {:noreply, socket}
  end

  # The re-import form: its upload needs a change event.
  def handle_event("reimport_validate", _params, socket), do: {:noreply, socket}

  def handle_event("reimport_cancel", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :openapi, ref)}

  def handle_event("reimport", _params, socket) do
    with_write(socket, "re-import an API definition", &reimport/1)
  end

  def handle_event("download", _params, socket) do
    state = socket.assigns.state
    definition = state.definition

    case ApiDefinitions.whole_source(definition) do
      {:ok, {yaml, missing}} ->
        socket =
          push_event(socket, "download", %{
            filename: file_name(definition.name),
            content: Base.encode64(yaml),
            content_type: "application/yaml"
          })

        effects =
          if missing == [],
            do: [],
            else: [
              {:notify, :warning,
               "Schemas not found, left as registry references: " <> Enum.join(missing, ", ")}
            ]

        push_state(socket, state, effects)

      :error ->
        Logger.error(
          "#{@log} API definition #{definition.id} not written out for download: its " <>
            "schemas could not be read"
        )

        push_state(socket, state, [{:notify, :error, "The document could not be written out."}])
    end
  end

  # ---- Fix drifts (`ApiDefinitionFixWizard`) ----

  # The wizard over the saved side's report as the tab shows it; refused
  # while the tab has unsaved edits, as the fixes are made from the stored
  # definition and the save reloads the tab.
  def handle_event("fix_open", _params, socket) do
    with_write(socket, "fix drifts", fn socket ->
      state = socket.assigns.state

      cond do
        dirty?(state) ->
          Logger.warning(
            "#{@log} Fix drifts of API definition #{state.definition.id} refused: the tab " <>
              "has unsaved changes"
          )

          push_state(socket, state, [{:notify, :warning, unsaved_fix_message()}])

        state.side != :saved ->
          Logger.warning(
            "#{@log} Fix drifts of API definition #{state.definition.id} refused on the " <>
              "#{state.side} side"
          )

          push_state(socket, state, [
            {:notify, :warning, "Drifts are fixed on the Candidates side."}
          ])

        true ->
          open_fix(socket, state)
      end
    end)
  end

  def handle_event("fix_choose", %{"item" => item, "choice" => choice}, socket),
    do: update_fix(socket, "fix_choose", &ApiDefinitionFixWizard.choose(&1, item, choice))

  def handle_event("fix_previous", _params, socket),
    do: update_fix(socket, "fix_previous", &ApiDefinitionFixWizard.previous/1)

  # Next, and on the last step the review.
  def handle_event("fix_next", _params, socket) do
    with_fix(socket, "fix_next", fn socket, wizard ->
      case ApiDefinitionFixWizard.next(wizard) do
        :review -> review_fixes(socket, wizard)
        wizard -> put_fix(socket, wizard)
      end
    end)
  end

  def handle_event("fix_goto", %{"index" => index}, socket) do
    case Integer.parse(to_string(index)) do
      {at, ""} ->
        update_fix(socket, "fix_goto", &ApiDefinitionFixWizard.go(&1, at))

      _bad ->
        Logger.warning("#{@log} fix_goto with no step index: #{inspect(index)}")
        {:noreply, socket}
    end
  end

  def handle_event("fix_review", _params, socket),
    do: with_fix(socket, "fix_review", &review_fixes/2)

  def handle_event("fix_back", _params, socket),
    do: update_fix(socket, "fix_back", &ApiDefinitionFixWizard.back/1)

  def handle_event("fix_apply", params, socket) do
    force_tests? = Map.get(params, "force_tests") == "true"
    with_fix(socket, "fix_apply", &apply_fixes(&1, &2, force_tests?))
  end

  # Cancel, and Close once applied: the report read again. Not while the
  # save runs, whose outcome the wizard is there to show.
  def handle_event("fix_close", _params, socket) do
    case Map.get(socket.assigns.state, :fix) do
      %{stage: :saving} ->
        Logger.warning(
          "#{@log} fix_close ignored for API definition " <>
            "#{socket.assigns.state.definition.id}: the fixes are being saved"
        )

        {:noreply, socket}

      _wizard ->
        push_state(socket, with_report(Map.put(socket.assigns.state, :fix, nil)))
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the API definition tab does " <>
        "not offer it"
    )

    {:noreply, socket}
  end

  # The editor's YAML problems, read in a task (`SchemaForm.check_source/4`).
  @impl true
  def handle_async({:source_diagnostics, id}, result, socket),
    do: {:noreply, SchemaForm.push_diagnostics(socket, id, result)}

  # The traffic check's result, for the side it was read on; one for a
  # side switched away from since is dropped.
  # A check for another side or another time range than the tab's now is
  # dropped: the range changed while it ran (`traffic_window/2` started
  # one for the new range, whose answer is the last).
  def handle_async(:traffic_check, {:ok, {side, window, result}}, socket) do
    socket = assign(socket, :traffic_checking, false)
    state = socket.assigns.state

    if state.side == side and state.traffic_window == window,
      do: push_state(socket, %{state | traffic: result}),
      else: {:noreply, socket}
  end

  # Add to the definition, with the recorded traffic read: a pipeline's
  # operations filled from it, or a traffic group's operation.
  def handle_async(:add_from_traffic, {:ok, {:pipeline, pipeline, samples}}, socket) do
    socket = assign(socket, :adding, nil)
    {state, effects} = add_pipeline(socket.assigns.state, pipeline, samples)
    push_state(socket, state, effects)
  end

  def handle_async(:add_from_traffic, {:ok, {:group, method, path, samples}}, socket) do
    socket = assign(socket, :adding, nil)
    push_state(socket, add_traffic_group(socket.assigns.state, method, path, samples))
  end

  def handle_async(:add_from_traffic, {:exit, reason}, socket) do
    state = socket.assigns.state

    Logger.error(
      "#{@log} adding to API definition #{state.definition.id} from traffic stopped: " <>
        inspect(reason)
    )

    socket
    |> assign(:adding, nil)
    |> push_state(%{state | error: "Nothing was added: reading the traffic stopped."})
  end

  # From traffic's plan, for the definition and revision it was read
  # for; one read before a save since (which drops every plan) or for a
  # definition the tab no longer shows is dropped.
  def handle_async(:traffic_examples_plan, {:ok, {{id, revision}, result, phrase}}, socket) do
    socket = assign(socket, :traffic_examples, nil)
    state = socket.assigns.state

    case result do
      _result when {id, revision} != {state.definition.id, state.definition.revision} ->
        Logger.info("#{@log} From traffic's plan for #{id} revision #{revision} dropped: stale")
        {:noreply, socket}

      {:ok, plan} ->
        push_state(socket, %{
          state
          | traffic_example_plan: %{plan: plan, phrase: phrase},
            generate_plan: nil
        })

      {:error, reason} ->
        Logger.warning("#{@log} no examples of #{id} to make from traffic: #{reason}")
        push_state(socket, %{state | examples_error: reason})
    end
  end

  def handle_async(:traffic_examples_plan, {:exit, reason}, socket) do
    state = socket.assigns.state

    Logger.error(
      "#{@log} From traffic's plan for API definition #{state.definition.id} stopped: " <>
        inspect(reason)
    )

    socket
    |> assign(:traffic_examples, nil)
    |> push_state(%{state | examples_error: "Reading the traffic stopped before it finished."})
  end

  def handle_async(:traffic_examples_run, {:ok, {id, result}}, socket) do
    socket = assign(socket, :traffic_examples, nil)
    %{state: state, current_user: user} = socket.assigns

    case result do
      _result when id != state.definition.id ->
        {:noreply, socket}

      {:ok, %{created: created, skipped: skipped, failed: failed}} ->
        Enum.each(failed, fn %{operation: operation, key: key, reason: reason} ->
          Logger.warning(
            "#{@log} no example #{key} made from traffic for #{operation} of #{id}: #{reason}"
          )
        end)

        error =
          if failed != [],
            do:
              "Not made: " <>
                Enum.map_join(failed, "; ", &"#{&1.operation} #{&1.key}: #{&1.reason}")

        count = length(created)

        notice =
          "#{count} #{plural(count, "example")} made from traffic" <>
            if(skipped != [],
              do:
                "; #{length(skipped)} skipped, made elsewhere since: #{Enum.join(skipped, ", ")}",
              else: ""
            )

        push_state(socket, with_examples(%{state | examples_error: error}, user), [
          {:notify, :success, notice}
        ])

      {:error, reason} ->
        Logger.error(
          "#{@log} examples of #{id} of tenant #{state.tenant_id} not made from traffic: " <>
            reason
        )

        push_state(socket, %{with_examples(state, user) | examples_error: reason})
    end
  end

  def handle_async(:traffic_examples_run, {:exit, reason}, socket) do
    %{state: state, current_user: user} = socket.assigns

    Logger.error(
      "#{@log} making examples of API definition #{state.definition.id} from traffic " <>
        "stopped: #{inspect(reason)}"
    )

    socket
    |> assign(:traffic_examples, nil)
    |> push_state(%{
      with_examples(state, user)
      | examples_error: "Making the examples stopped before it finished."
    })
  end

  def handle_async(:traffic_check, {:exit, reason}, socket) do
    state = socket.assigns.state

    Logger.error(
      "#{@log} traffic check of API definition #{state.definition.id} stopped: #{inspect(reason)}"
    )

    socket
    |> assign(:traffic_checking, false)
    |> push_state(%{state | traffic: {:error, "The check stopped before it finished."}})
  end

  # The Fix drifts wizard's check (`DriftFixes.check/3`): the summary. A
  # result that comes after the wizard moved on (Cancel, Back) changes
  # nothing (`ApiDefinitionFixWizard.checked/2`).
  def handle_async(:fix_check, result, socket) do
    # `fix_running` stays until the state this result makes reaches the
    # component (`update/2`): a render with the state from before it, which
    # another message (the draft's) can bring in between, is not a tab left
    # mid-task (`fix_interrupted/1`).

    with_fix(socket, "the fixes' check", fn socket, wizard ->
      outcome =
        case result do
          # `DriftFixes.check/3` logged a refusal.
          {:ok, outcome} ->
            outcome

          {:exit, reason} ->
            Logger.error(
              "#{@log} the drift fixes' check of API definition " <>
                "#{socket.assigns.state.definition.id} exited: #{inspect(reason)}"
            )

            {:error, "The check stopped before it finished."}
        end

      put_fix(socket, ApiDefinitionFixWizard.checked(wizard, outcome))
    end)
  end

  # The wizard's save (`DriftFixes.save/4`): the tab read again with what
  # was saved, the wizard on its done stage; a refusal back on the summary.
  def handle_async(:fix_save, result, socket) do
    # `fix_running` stays until the state this result makes reaches the
    # component (`update/2`): a render with the state from before it, which
    # another message (the draft's) can bring in between, is not a tab left
    # mid-task (`fix_interrupted/1`).
    id = socket.assigns.state.definition.id

    case result do
      {:ok, {:ok, saved}} ->
        fixes_saved(socket, saved)

      {:ok, {:error, message}} ->
        Logger.warning("#{@log} the drift fixes of API definition #{id} not saved: #{message}")

        with_fix(socket, "the fixes' save", fn socket, wizard ->
          put_fix(socket, ApiDefinitionFixWizard.failed(wizard, message))
        end)

      {:exit, reason} ->
        Logger.error(
          "#{@log} the drift fixes' save of API definition #{id} exited: #{inspect(reason)}"
        )

        with_fix(socket, "the fixes' save", fn socket, wizard ->
          put_fix(
            socket,
            ApiDefinitionFixWizard.failed(
              wizard,
              "The save stopped before it finished. Cancel and read the report again before " <>
                "applying anything."
            )
          )
        end)
    end
  end

  # The tab's next state, and what the Workbench does with it.
  # Every change the tab makes goes to its draft as well
  # (`ApiDefinitionDraft.sync/1`), so the others in it see it.
  defp push_state(socket, state, effects \\ []) do
    state = ApiDefinitionDraft.sync(state)
    send(self(), {:api_definition_item, socket.assigns.key, state, effects})
    {:noreply, assign(socket, :state, state)}
  end

  # After a definition write in the tenant, made anywhere (the assistant's
  # `save_api_definition`, another tab, a release). When this definition's
  # stored row moved on, a clean tab reads it again, as Discard does; a tab
  # with unsaved changes or an open Fix drifts wizard keeps them and says
  # so, since its Save would be refused. Otherwise only the Releases list,
  # once read, is read again.
  defp after_write_elsewhere(state, user) do
    case ApiDefinitionForm.get(state.definition.id, state.tenant_id, user) do
      # Only the Active version may have moved (`make_active` keeps
      # `updated_at`): it is taken in with the Releases list.
      {:ok, %{updated_at: updated_at} = stored} when updated_at == state.definition.updated_at ->
        definition = %{state.definition | active_version: stored.active_version}
        refresh_releases(%{state | definition: definition}, user)

      {:ok, definition} ->
        moved_elsewhere(state, definition, user)

      # Deleted elsewhere: the tab stays as it is until closed.
      {:error, :not_found} ->
        Logger.warning(
          "#{@log} API definition #{state.definition.id} of tenant #{state.tenant_id} " <>
            "no longer found after a write elsewhere"
        )

        state

      {:error, error} ->
        Logger.error(
          "#{@log} API definition #{state.definition.id} of tenant #{state.tenant_id} not " <>
            "read again after a write elsewhere: #{inspect(error)}"
        )

        refresh_releases(state, user)
    end
  end

  # The stored definition moved on: a clean tab reads it again; one with
  # unsaved changes or an open wizard keeps them, and says so unless its
  # shared draft says it itself (Take theirs or Keep mine).
  defp moved_elsewhere(state, definition, user) do
    cond do
      not (dirty?(state) or state.fix != nil) ->
        new_state(state.tenant_id, definition, user, keep(state))

      Map.get(state, :draft) != nil ->
        refresh_releases(state, user)

      true ->
        %{
          refresh_releases(state, user)
          | error:
              "This definition was saved elsewhere since this tab read it. " <>
                "Discard reads the saved version; Save would be refused."
        }
    end
  end

  defp refresh_releases(state, user) do
    state =
      state
      |> Map.put(
        :dependency_choices,
        dependency_choices(state.tenant_id, state.definition.namespace)
      )
      |> Map.put(:schema_names, SchemaForm.names(state.tenant_id, user))

    case state.releases do
      %{} -> with_releases(state, user)
      nil -> state
    end
  end

  # What the document's `x-alternera-dependencies` may list, for the
  # editor's completion (`lua_editor/openapi_completions.js`): every other
  # namespace with a release, `[%{namespace, name, versions: [%{version,
  # released}]}]` by namespace; none when the releases cannot be read
  # (`Versions.index/1` logs it).
  defp dependency_choices(tenant_id, own_namespace) do
    case Versions.index(tenant_id) do
      {:ok, entries} ->
        entries
        |> Enum.reject(&(&1.namespace == own_namespace))
        |> Enum.group_by(& &1.namespace)
        |> Enum.map(fn {namespace, [newest | _] = releases} ->
          %{
            namespace: namespace,
            name: newest.name,
            versions:
              Enum.map(releases, fn release ->
                %{
                  version: release.version,
                  released: release.inserted_at |> DateTime.to_date() |> Date.to_iso8601()
                }
              end)
          }
        end)
        |> Enum.sort_by(& &1.namespace)

      :error ->
        []
    end
  end

  defp keep(state),
    do:
      Map.take(state, [
        :draft,
        :view,
        :side,
        :reimport,
        :drift_filter,
        :operations_open,
        :all_facts,
        :undocumented_open,
        :release_form,
        :traffic_window,
        :examples_compiled,
        :docs_versions,
        :docs_version
      ])

  defp with_write(socket, action, fun) do
    %{state: state, current_user: user} = socket.assigns
    access = PipelineWriteAccess.check(user, state.tenant_id)

    if PipelineWriteAccess.granted?(access) do
      fun.(socket)
    else
      PipelineWriteAccess.log_refusal(
        "ApiDefinitionItem #{action}",
        user,
        state.tenant_id,
        access
      )

      push_state(socket, state, [
        {:notify, :error, PipelineWriteAccess.refusal_message(access, action)}
      ])
    end
  end

  defp find_operation({:ok, report}, key),
    do: Enum.find_value(report.operations, &(&1.operation.key == key && &1.operation))

  defp find_operation(_report, _key), do: nil

  defp move_error(:forbidden), do: "You may not change the order of this definition's examples."
  defp move_error(_error), do: "The example could not be moved."

  defp find_example(%{examples: [_ | _] = rows}, id),
    do: Enum.find_value(rows, &(to_string(&1.example.id) == id and &1.example))

  defp find_example(_state, _id), do: nil

  # The operations of the stored document, by their keys (`GET /orders`).
  defp operation_keys(definition),
    do: definition.document |> Operations.list() |> Enum.map(& &1.key)

  defp find_schema(%{schemas: %{list: [_ | _] = list}}, id),
    do: Enum.find(list, &(to_string(&1.id) == id))

  defp find_schema(_state, _id), do: nil

  defp file_name(name) do
    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")

    if(slug == "", do: "api", else: slug) <> ".yaml"
  end

  # ---- Save ----

  # An inferred document: the settings are saved first, with the document
  # as saved, so that the import reads the namespace the form holds now;
  # then the text is written as a re-import (its schemas into the registry
  # under that namespace).
  defp save(socket, %{inferred: %{}} = state) do
    %{current_user: user} = socket.assigns
    # Written here, not through the draft (an import writes the schemas
    # too): the draft first lets go of its copy, so the write is not taken
    # for one made elsewhere over unsaved changes.
    state = ApiDefinitionDraft.discard(state)

    with {:ok, definition} <- update_settings(state, user),
         {:ok, result} <- reimport_inferred(state, definition, user) do
      fresh = new_state(state.tenant_id, result.definition, user, keep(state))

      push_state(socket, fresh, [
        {:notify, :success, "API definition #{result.definition.name} saved"}
      ])
    else
      {:settings_refused, labels, field_errors, other} ->
        push_state(socket, %{
          state
          | labels: labels,
            new_label: SchemaForm.empty_new_label(),
            field_errors: field_errors,
            error: other,
            view: view_of_errors(field_errors, state.view)
        })

      {:import_refused, definition, messages} ->
        # The settings are saved; the inferred text stays unsaved.
        saved = new_state(state.tenant_id, definition, user, keep(state))

        push_state(socket, %{
          saved
          | document: state.document,
            inferred: state.inferred,
            error: Enum.join(messages, " "),
            view: "document"
        })
    end
  end

  defp save(socket, state) do
    # A pair typed into the new row and not yet added goes with the save.
    labels = SchemaForm.put_label(state.labels, state.new_label)
    state = %{state | labels: labels, new_label: SchemaForm.empty_new_label()}

    case ApiDefinitionDraft.commit(state) do
      {:no_draft, state} -> save_directly(socket, state)
      {result, state} -> saved_through_draft(socket, state, result)
    end
  end

  # The tab on the definition as it is saved now (Discard, Take theirs).
  defp reload_saved(socket, state) do
    user = socket.assigns.current_user

    case ApiDefinitionForm.get(state.definition.id, state.tenant_id, user) do
      {:ok, definition} ->
        push_state(socket, new_state(state.tenant_id, definition, user, keep(state)))

      {:error, error} ->
        Logger.error(
          "#{@log} API definition #{state.definition.id} of tenant #{state.tenant_id} not " <>
            "reloaded: #{inspect(error)}"
        )

        push_state(socket, unread_saved(state))
    end
  end

  # The tab when the definition could not be read again: on the draft's
  # copy, which Discard and Take theirs put back to the saved one, so the
  # push sends nothing into the draft; without a draft, as the tab opened.
  defp unread_saved(state) do
    {state, error} =
      case ApiDefinitionDraft.follow(state) do
        {:ok, state} ->
          {state,
           "The saved definition could not be read again; this shows the draft's copy of it."}

        :error ->
          {%{
             state
             | document: state.saved_document,
               params: state.saved_params,
               labels: state.saved_labels
           }, "The saved definition could not be read again; this shows it as the tab opened it."}
      end

    %{
      state
      | new_label: SchemaForm.empty_new_label(),
        field_errors: [],
        inferred: nil,
        added: nil,
        error: error
    }
  end

  defp resolved(socket, {:ok, state}), do: push_state(socket, %{state | error: nil})

  defp resolved(socket, {:saved, state}), do: saved_through_draft(socket, state, {:ok, nil})

  defp resolved(socket, {:error, state}),
    do: push_state(socket, %{state | error: "The draft could not be resolved; try again."})

  # Save through the shared draft (`Session.commit/3`): the session writes
  # the definition with its stale guard, and everyone in the draft follows.
  defp saved_through_draft(socket, state, {:ok, _info}) do
    %{current_user: user} = socket.assigns

    case ApiDefinitionForm.get(state.definition.id, state.tenant_id, user) do
      {:ok, definition} ->
        push_state(socket, new_state(state.tenant_id, definition, user, keep(state)), [
          {:notify, :success, "API definition #{definition.name} saved"}
        ])

      {:error, error} ->
        Logger.error(
          "#{@log} API definition #{state.definition.id} saved, but not read again: " <>
            inspect(error)
        )

        push_state(socket, %{state | error: "Saved, but the saved definition could not be read."})
    end
  end

  defp saved_through_draft(socket, state, {:error, {:base_moved, _info}}) do
    Logger.warning("#{@log} API definition #{state.definition.id} not saved: saved elsewhere")

    push_state(socket, %{
      state
      | error:
          "#{state.definition.name} was saved elsewhere since this draft started. Take " <>
            "theirs, or keep yours to save over it."
    })
  end

  defp saved_through_draft(socket, state, {:error, {:not_in_draft, reason}}) do
    Logger.error(
      "#{@log} API definition #{state.definition.id} not saved: the draft refused the tab's " <>
        "last change: #{inspect(reason)}"
    )

    push_state(socket, %{
      state
      | error: "Not saved: the shared draft did not take your last change. Try Save again."
    })
  end

  defp saved_through_draft(socket, state, {:error, error}) do
    Logger.error(
      "#{@log} API definition #{state.definition.id} not saved through its draft: " <>
        inspect(error)
    )

    {field_errors, other} = ApiDefinitionForm.split_errors(error)

    push_state(socket, %{
      state
      | field_errors: field_errors,
        error: other,
        view: view_of_errors(field_errors, state.view)
    })
  end

  defp save_directly(socket, state) do
    %{current_user: user} = socket.assigns
    labels = state.labels

    attrs =
      state.params
      |> ApiDefinitionForm.attrs(labels)
      |> Map.put(:source, state.document)

    case ApiDefinitionForm.update(
           state.definition,
           attrs,
           state.tenant_id,
           user,
           "ApiDefinitionItem"
         ) do
      {:ok, definition} ->
        fresh = new_state(state.tenant_id, definition, user, keep(state))

        push_state(socket, fresh, [
          {:notify, :success, "API definition #{definition.name} saved"}
        ])

      {:error, field_errors, other} ->
        push_state(socket, %{
          state
          | labels: labels,
            new_label: SchemaForm.empty_new_label(),
            field_errors: field_errors,
            error: other,
            view: view_of_errors(field_errors, state.view)
        })
    end
  end

  defp update_settings(state, user) do
    labels = SchemaForm.put_label(state.labels, state.new_label)

    attrs =
      state.params
      |> ApiDefinitionForm.attrs(labels)
      |> Map.put(:source, state.saved_document)

    case ApiDefinitionForm.update(
           state.definition,
           attrs,
           state.tenant_id,
           user,
           "ApiDefinitionItem"
         ) do
      {:ok, definition} -> {:ok, definition}
      {:error, field_errors, other} -> {:settings_refused, labels, field_errors, other}
    end
  end

  defp reimport_inferred(state, definition, user) do
    case Import.run(state.tenant_id, user, state.document, {:existing, definition}) do
      {:ok, result} ->
        {:ok, result}

      {:error, messages} ->
        Logger.warning(
          "#{@log} inferred document of API definition #{definition.id} refused for " <>
            "#{user_id(user)}: #{Enum.join(messages, "; ")}"
        )

        {:import_refused, definition, messages}
    end
  end

  # A refusal under a field shows the sub-tab that holds the field.
  defp view_of_errors(field_errors, view) do
    cond do
      document_messages(field_errors) != [] -> "document"
      field_errors != [] -> "settings"
      true -> view
    end
  end

  # ---- Fix drifts ----

  defp unsaved_fix_message,
    do: "Save or discard your changes first: the fixes are made from the saved definition."

  defp open_fix(socket, state) do
    case state.report do
      {:ok, report} ->
        case ApiDefinitionFixWizard.open(state.definition, report) do
          nil ->
            Logger.warning(
              "#{@log} Fix drifts of API definition #{state.definition.id}: no drift has a fix"
            )

            push_state(socket, state, [{:notify, :warning, "No drift has a fix to choose."}])

          wizard ->
            push_state(socket, Map.put(state, :fix, wizard))
        end

      # `report/2` logged it.
      {:error, message} ->
        push_state(socket, state, [
          {:notify, :error, "The drift report could not be made: #{message}"}
        ])
    end
  end

  # `fun` on the open wizard; an event or a result with none is ignored.
  defp with_fix(socket, what, fun) do
    case Map.get(socket.assigns.state, :fix) do
      nil ->
        Logger.warning(
          "#{@log} #{what} ignored: the Fix drifts wizard of API definition " <>
            "#{socket.assigns.state.definition.id} is not open"
        )

        {:noreply, socket}

      wizard ->
        fun.(socket, wizard)
    end
  end

  defp update_fix(socket, what, fun),
    do: with_fix(socket, what, fn socket, wizard -> put_fix(socket, fun.(wizard)) end)

  defp put_fix(socket, wizard, effects \\ []),
    do: push_state(socket, Map.put(socket.assigns.state, :fix, wizard), effects)

  defp fix_context(socket),
    do: %{tenant: socket.assigns.state.tenant_id, actor: socket.assigns.current_user}

  # The summary: the chosen fixes checked in a task, as the check runs the
  # pipelines' tests; nothing chosen goes straight to a summary that
  # changes nothing.
  defp review_fixes(socket, wizard) do
    with_write(socket, "check drift fixes", fn socket ->
      case ApiDefinitionFixWizard.checking(wizard) do
        %{stage: :checking} = wizard ->
          definition = socket.assigns.state.definition
          ids = ApiDefinitionFixWizard.chosen_ids(wizard)
          context = fix_context(socket)

          socket
          |> assign(:fix_running, true)
          |> start_async(:fix_check, fn -> DriftFixes.check(definition, ids, context) end)
          |> put_fix(wizard)

        wizard ->
          put_fix(socket, wizard)
      end
    end)
  end

  # Apply: the chosen fixes saved in a task, refused over anything written
  # since the wizard read it, and over failing tests unless `force_tests?`.
  defp apply_fixes(socket, wizard, force_tests?) do
    with_write(socket, "apply drift fixes", fn socket ->
      state = socket.assigns.state
      ids = ApiDefinitionFixWizard.chosen_ids(wizard)

      cond do
        dirty?(state) ->
          Logger.warning(
            "#{@log} drift fixes of API definition #{state.definition.id} refused: the tab " <>
              "has unsaved changes"
          )

          put_fix(socket, ApiDefinitionFixWizard.failed(wizard, unsaved_fix_message()))

        wizard.stage != :summary or ids == [] ->
          Logger.warning(
            "#{@log} fix_apply ignored for API definition #{state.definition.id}: " <>
              "#{length(ids)} fixes chosen, stage #{wizard.stage}"
          )

          {:noreply, socket}

        true ->
          definition = state.definition
          context = fix_context(socket)

          opts =
            [
              expected_updated_at: wizard.seen.definition,
              pipelines_updated_at: wizard.seen.pipelines
            ] ++ if(force_tests?, do: [allow_failing_tests: true], else: [])

          socket
          |> assign(:fix_running, true)
          |> start_async(:fix_save, fn -> DriftFixes.save(definition, ids, context, opts) end)
          |> put_fix(ApiDefinitionFixWizard.saving(wizard))
      end
    end)
  end

  # The tab read again as `save/2` does, with the saved definition (read
  # again when only pipelines changed), the wizard on its done stage.
  defp fixes_saved(socket, saved) do
    %{state: state, current_user: user} = socket.assigns

    definition =
      case saved.definition do
        nil ->
          case ApiDefinitionForm.get(state.definition.id, state.tenant_id, user) do
            {:ok, definition} ->
              definition

            {:error, error} ->
              Logger.error(
                "#{@log} API definition #{state.definition.id} of tenant #{state.tenant_id} " <>
                  "not read again after its drift fixes: #{inspect(error)}"
              )

              state.definition
          end

        definition ->
          definition
      end

    wizard = Map.get(state, :fix)
    count = length(saved.applied)

    done =
      if wizard,
        do: ApiDefinitionFixWizard.saved(wizard, saved),
        else: nil

    fresh =
      state.tenant_id
      |> new_state(definition, user, keep(state))
      |> Map.put(:fix, done)

    push_state(socket, fresh, [
      {:notify, :success, "#{count} #{if count == 1, do: "fix", else: "fixes"} applied"}
    ])
  end

  # A check or save that was running when the tab was left: its component
  # went with it, and its outcome with the component, so the wizard says so.
  # The wizard's task runs until the state it was given is no longer busy.
  defp fix_running?(socket, state),
    do:
      Map.get(socket.assigns, :fix_running, false) and
        ApiDefinitionFixWizard.busy?(Map.get(state, :fix))

  defp fix_interrupted(socket) do
    state = socket.assigns.state
    wizard = Map.get(state, :fix)

    if ApiDefinitionFixWizard.busy?(wizard) and not Map.get(socket.assigns, :fix_running, false) do
      Logger.warning(
        "#{@log} the Fix drifts wizard of API definition #{state.definition.id} was " <>
          "#{wizard.stage} when its tab was left"
      )

      state = Map.put(state, :fix, ApiDefinitionFixWizard.interrupted(wizard))
      send(self(), {:api_definition_item, socket.assigns.key, state, []})
      assign(socket, :state, state)
    else
      socket
    end
  end

  # ---- Release ----

  defp release_form_of(params) do
    %{
      "version" => to_string(Map.get(params, "version", "")),
      "notes" => to_string(Map.get(params, "notes", ""))
    }
  end

  # A release of the stored definition; unsaved edits would not be in it,
  # so it waits for them to be saved or discarded.
  defp release(socket, state) do
    %{current_user: user} = socket.assigns
    definition = state.definition
    version = String.trim(state.release_form["version"])

    if dirty?(state) do
      Logger.warning(
        "#{@log} release #{version} of API definition #{definition.id} refused for " <>
          "#{user_id(user)}: the tab has unsaved changes"
      )

      push_state(socket, %{state | release_error: unsaved_release_message()})
    else
      notes =
        case String.trim(state.release_form["notes"]) do
          "" -> nil
          notes -> notes
        end

      case Versions.release(state.tenant_id, definition.id, version, notes: notes, actor: user) do
        {:ok, release} ->
          state = %{state | release_form: @empty_release_form, release_error: nil}

          push_state(socket, with_releases(state, user), [
            {:notify, :success, "Released #{release.version}"}
          ])

        {:error, message} ->
          Logger.warning(
            "#{@log} release #{version} of API definition #{definition.id} refused for " <>
              "#{user_id(user)}: #{message}"
          )

          push_state(socket, %{state | release_error: message})
      end
    end
  end

  defp unsaved_release_message,
    do: "Save or discard your changes first: a release is made from the saved definition."

  # Makes `version` the definition's Active version. It waits for unsaved
  # changes, as Release does, so that what the tab shows is the saved
  # definition the release belongs to. The write keeps `updated_at`
  # (`ApiDefinition`'s `make_active`), so a Save elsewhere is not refused;
  # the row's new `active_version` is taken in, and the write's own
  # broadcast reads only the Releases list again.
  defp make_active(socket, version) do
    %{current_user: user} = socket.assigns
    state = socket.assigns.state
    definition = state.definition

    if dirty?(state) do
      Logger.warning(
        "#{@log} making #{version} active on API definition #{definition.id} refused for " <>
          "#{user_id(user)}: the tab has unsaved changes"
      )

      push_state(socket, %{state | active_error: unsaved_active_message()})
    else
      case ApiDefinition.make_active(definition, version, actor: user, tenant: state.tenant_id) do
        {:ok, updated} ->
          definition = %{
            definition
            | active_version: updated.active_version,
              updated_at: updated.updated_at
          }

          state = with_releases(%{state | definition: definition, active_error: nil}, user)

          push_state(socket, state, [
            {:notify, :success, "#{updated.active_version} is the Active version"}
          ])

        {:error, error} ->
          Logger.error(
            "#{@log} making #{version} active on API definition #{definition.id} failed for " <>
              "#{user_id(user)}: #{inspect(error)}"
          )

          push_state(socket, %{
            state
            | active_error: AlterneraProxy.ErrorMessage.human(error)
          })
      end
    end
  end

  defp unsaved_active_message,
    do: "Save or discard your changes first: making a version active writes the definition."

  # What making a version active does to live traffic.
  defp make_active_effect(true), do: "Goes live with the next pipeline release."
  defp make_active_effect(false), do: "Live traffic checks against it at once."

  # ---- Re-import ----

  defp reimport(socket) do
    %{state: state, current_user: user} = socket.assigns

    case read_upload(socket) do
      {:ok, text} ->
        # Written here (an import writes the schemas too): the draft lets
        # go of its copy first, as Save of an inferred text does.
        state = ApiDefinitionDraft.discard(state)

        case Import.run(state.tenant_id, user, text, {:existing, state.definition}) do
          {:ok, result} ->
            keep = state |> keep() |> Map.merge(%{view: "document", reimport: result})
            fresh = new_state(state.tenant_id, result.definition, user, keep)

            push_state(socket, fresh, [
              {:notify, :success, "API definition #{result.definition.name} re-imported"}
            ])

          {:error, messages} ->
            Logger.warning(
              "#{@log} re-import into API definition #{state.definition.id} refused for " <>
                "#{user_id(user)}: #{Enum.join(messages, "; ")}"
            )

            push_state(socket, %{state | reimport_error: Enum.join(messages, " ")})
        end

      {:error, message} ->
        push_state(socket, %{state | reimport_error: message})
    end
  end

  # The uploaded file's text: `{:ok, text}` or `{:error, message}`.
  defp read_upload(socket) do
    case uploaded_entries(socket, :openapi) do
      {[_entry], []} ->
        [result] =
          consume_uploaded_entries(socket, :openapi, fn %{path: path}, entry ->
            case File.read(path) do
              {:ok, text} ->
                {:ok, {:ok, text}}

              {:error, reason} ->
                Logger.error(
                  "#{@log} uploaded file #{entry.client_name} not read: #{inspect(reason)}"
                )

                {:ok, {:error, "The file could not be read."}}
            end
          end)

        result

      {[], [_entry | _]} ->
        {:error, "The file is still uploading; try again in a moment."}

      {[], []} ->
        {:error, "Choose an OpenAPI file to re-import."}
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  defp inferred_text(summary, namespace) do
    [
      "#{summary.operations} #{plural(summary.operations, "operation")} from " <>
        "#{summary.requests} recorded #{plural(summary.requests, "request")}.",
      summary.outside_base > 0 &&
        "#{summary.outside_base} outside the base path were left out.",
      summary.cut > 0 &&
        "#{summary.cut} #{plural(summary.cut, "body")} recorded only in part or too large " <>
          "to read were left out; " <>
          "the schemas they belong to say so.",
      "Review it: Save writes it, its #{summary.schemas} #{plural(summary.schemas, "schema")} " <>
        "under #{namespace}/ in the registry; Discard leaves the definition empty."
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp plural(1, word), do: word
  defp plural(_count, "body"), do: "bodies"
  defp plural(_count, "operation status"), do: "operation statuses"
  defp plural(_count, word), do: word <> "s"

  # ---- Template helpers --------------------------------------------------------

  defp drift_count(report), do: Enum.count(report.operations, & &1.drift?)

  # Fix drifts: for writers, on the saved side, when a drifting fact has a
  # fix to choose.
  defp fix_offered?(state),
    do: state.can_write? and state.side == :saved and Map.get(state, :fixable, 0) > 0

  defp drift_filters, do: @drift_filters

  # The view's choices live in the tab's state; a tab opened before they
  # existed has none, so each is read with its default.
  defp drift_filter(state), do: Map.get(state, :drift_filter, "all")
  defp undocumented_open?(state), do: Map.get(state, :undocumented_open, false)

  defp filter_count(report, filter), do: Enum.count(report.operations, &shown?(&1, filter))

  defp shown?(_row, "all"), do: true
  defp shown?(row, "drift"), do: row.drift?
  defp shown?(row, "not_implemented"), do: row.link.kind == :not_implemented

  defp filter_noun("drift"), do: "drifting"
  defp filter_noun("not_implemented"), do: "without a pipeline"
  defp filter_noun(_all), do: "listed"

  # The rows the filter keeps, with their place in the whole report (the
  # DOM ids stay put when the filter changes).
  defp shown_rows(report, state) do
    filter = drift_filter(state)

    report.operations
    |> Enum.with_index()
    |> Enum.filter(fn {row, _index} -> shown?(row, filter) end)
  end

  # Open by default when it drifts; a click flips that, per operation.
  defp find_undocumented({:ok, report}, id), do: Enum.find(report.undocumented, &(&1.id == id))
  defp find_undocumented(_report, _id), do: nil

  # `pipeline`'s operations added to the document as the editor holds it
  # (`AddPipeline.source/3`), shown in the Document view; why not, as the
  # tab's error.
  defp add_pipeline(state, pipeline, samples \\ {:ok, []}) do
    {samples, unread} =
      case samples do
        {:ok, samples} -> {samples, false}
        {:error, _message} -> {[], true}
      end

    case AddPipeline.source(state.definition, pipeline, state.document, samples) do
      {:ok, text, keys, used} ->
        {%{
           state
           | document: text,
             view: "document",
             added: %{from: pipeline.name, keys: keys, used: used, unread: unread},
             field_errors: [],
             error: nil
         }
         |> pending_add(pipeline.id), []}

      {:error, reason} ->
        Logger.warning(
          "#{@log} pipeline #{pipeline.id} not added to API definition " <>
            "#{state.definition.id}: #{reason}"
        )

        {%{state | error: "#{pipeline.name} was not added: #{reason}."}, []}
    end
  end

  # A traffic group's operation added to the document as the editor holds
  # it (`AddPipeline.traffic_source/5`); why not, as the tab's error.
  defp add_traffic_group(state, method, path, {:error, message}) do
    Logger.warning(
      "#{@log} #{method} #{path} not added to API definition #{state.definition.id}: " <>
        message
    )

    %{state | error: "#{method} #{path} was not added: #{message}"}
  end

  defp add_traffic_group(state, method, path, {:ok, samples}) do
    case AddPipeline.traffic_source(state.definition, state.document, method, path, samples) do
      {:ok, text, keys, used} ->
        %{
          state
          | document: text,
            view: "document",
            added: %{from: nil, keys: keys, used: used, unread: false},
            field_errors: [],
            error: nil
        }
        |> pending_add("#{String.upcase(method)} #{path}")

      {:error, reason} ->
        Logger.warning(
          "#{@log} #{method} #{path} not added to API definition " <>
            "#{state.definition.id}: #{reason}"
        )

        %{state | error: "#{method} #{path} was not added: #{reason}."}
    end
  end

  # The recorded traffic to the definition's hosts in the check's time
  # range, read as `user` within their masking access
  # (`Traffic.samples/4`, which logs a failure).
  defp recorded(definition, user, window) do
    case ApiDefinitions.hosts(definition) do
      {:ok, [_ | _] = hosts} ->
        Traffic.samples(definition.tenant_id, hosts, user, window.opts)

      {:ok, []} ->
        {:ok, []}

      error ->
        Logger.error(
          "#{@log} the hosts of API definition #{definition.id} could not be read: " <>
            inspect(error)
        )

        {:error, "the definition's hosts could not be read"}
    end
  end

  defp traffic_window(socket, change) do
    state = socket.assigns.state
    window = change.(state.traffic_window)

    cond do
      window == state.traffic_window ->
        {:noreply, socket}

      (state.traffic != nil or socket.assigns.traffic_checking) and
          TrafficWindow.ready?(window) ->
        state = %{state | traffic_window: window}
        socket |> check_traffic(state) |> push_state(state)

      true ->
        push_state(socket, %{state | traffic_window: window, traffic: nil})
    end
  end

  # Check traffic: the recorded requests to the hosts in the picked time
  # range against the side's document, read now and only now, in a task,
  # so that the Workbench stays live while thousands of bodies are read
  # and checked.
  defp check_traffic(socket, %{definition: definition, side: side} = state) do
    user = socket.assigns.current_user
    pipelines = traffic_pipelines(state)
    window = traffic_read(state, socket.assigns.timezone)
    picked = state.traffic_window

    if TrafficWindow.ready?(picked) do
      socket
      |> assign(:traffic_checking, true)
      |> start_async(:traffic_check, fn ->
        {side, picked, traffic(definition, side, user, pipelines, window)}
      end)
    else
      socket
    end
  end

  # What a read of the traffic takes from the picked window: its bounds
  # as `Traffic.samples/4` options, and its name for the summary.
  defp traffic_read(state, timezone) do
    {since, until} = TrafficWindow.bounds(state.traffic_window, timezone)

    %{
      opts: [since: since, until: until],
      phrase: TrafficWindow.phrase(state.traffic_window, timezone)
    }
  end

  # The undocumented pipelines the traffic check groups requests by
  # (`TrafficDrift.report/3`'s `pipelines`): the ones Add to the definition
  # can add, with their methods and their template under the base path.
  defp traffic_pipelines(%{report: {:ok, report}}) do
    for pipeline <- report.undocumented,
        Map.get(report.addable, pipeline.id) == :ok,
        {:ok, methods, template} <- [Generate.shape(Contract.of(pipeline), report.base_path)],
        do: %{
          id: pipeline.id,
          name: pipeline.name,
          methods: Enum.map(methods, &String.upcase/1),
          template: template
        }
  end

  defp traffic_pipelines(_state), do: []

  defp pending_add(state, key),
    do: Map.put(state, :pending_adds, MapSet.put(pending_adds(state), to_string(key)))

  defp pending_adds(state), do: Map.get(state, :pending_adds) || MapSet.new()

  defp pending_add?(state, key), do: MapSet.member?(pending_adds(state), to_string(key))

  defp addable(%{addable: addable}, id), do: Map.get(addable, id)

  defp history?, do: AlterneraProxy.Licensing.feature_enabled?(:version_history)

  defp operation_open?(state, row),
    do: Map.get(Map.get(state, :operations_open, %{}), row.operation.key, false)

  defp all_facts?(state, row),
    do: MapSet.member?(Map.get(state, :all_facts, MapSet.new()), row.operation.key)

  defp operation_dom_id(dom_prefix, index), do: dom_prefix <> "api-definition-op-#{index}"

  # The document's errors as text: on the text (`source`, YAML that does
  # not read) or on the map read from it (`document`).
  defp document_messages(field_errors) do
    for {field, {message, _opts}} <- field_errors, field in [:source, :document], do: message
  end

  # ---- Render ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :form,
        to_form(assigns.state.params, as: :api_definition, errors: assigns.state.field_errors)
      )

    ~H"""
    <%!-- data-schema-fill on the Document sub-tab: app.css gives the frame
         all the height it may have, as for a schema, and the column below
         hands what the rows above leave to the code editor. --%>
    <div
      id={Workbench.item_dom_id(@key)}
      data-workbench-item={@key}
      data-schema-fill={@state.view == "document"}
      class="flex min-h-full flex-col gap-3 text-sm"
    >
      <%!-- Download pushes a file to the page; this hook saves it on any
           page, and a page's own hook does not save it twice. --%>
      <div id={@dom_prefix <> "api-definition-download"} phx-hook="Download" hidden></div>

      <div class="flex flex-wrap items-center gap-x-3 gap-y-1 shrink-0">
        <span
          id={@dom_prefix <> "api-definition-revision"}
          class="text-gray-500 dark:text-gray-300 tabular-nums"
        >
          revision {@state.definition.revision}
        </span>
        <span class="text-gray-500 dark:text-gray-300">
          namespace <span class="font-mono">{@state.definition.namespace}</span>
        </span>
        <span
          id={@dom_prefix <> "api-definition-hosts-summary"}
          class="text-gray-500 dark:text-gray-300"
        >
          {if ApiDefinitionForm.schemas_only?(@state.definition),
            do: "schemas only",
            else: ApiDefinitionForm.hosts_text(@state.definition, @state.sites)}
        </span>
        <span
          :if={@state.definition.base_path}
          id={@dom_prefix <> "api-definition-base-path-summary"}
          class="text-gray-500 dark:text-gray-300"
        >
          base path <span class="font-mono">{@state.definition.base_path}</span>
        </span>
        <%!-- Split in panes the frame has no title row: the others in the
             draft are named here instead (`title_center/1`). --%>
        <.draft_others
          :if={not @in_frame?}
          id={@dom_prefix <> "api-definition-draft-others"}
          state={@state}
        />
      </div>

      <.callout
        :if={match?(%{diverged: %{}}, Map.get(@state, :draft))}
        id={@dom_prefix <> "api-definition-draft-diverged"}
        kind={:warning}
        size={:sm}
      >
        <:title>Saved elsewhere while this draft had unsaved changes</:title>
        Take the saved definition (this draft's changes are dropped), or keep this draft: Keep mine saves it over the other at once.
        <div :if={@state.can_write?} class="mt-2 flex flex-wrap gap-2">
          <.alternera_button
            id={@dom_prefix <> "api-definition-draft-take-theirs"}
            variant="secondary"
            size="xs"
            phx-click="draft_take_theirs"
            phx-target={@myself}
          >
            Take theirs
          </.alternera_button>
          <.alternera_button
            id={@dom_prefix <> "api-definition-draft-keep-mine"}
            variant="outline"
            size="xs"
            phx-click="draft_keep_mine"
            phx-target={@myself}
          >
            Keep mine
          </.alternera_button>
        </div>
      </.callout>

      <.callout
        :if={@state.error}
        id={@dom_prefix <> "api-definition-error"}
        kind={:error}
        size={:sm}
      >
        {@state.error}
      </.callout>

      <%!-- Sticky: a long tab (Docs, Document) scrolls under the bar, not
           the bar under the window's title. --%>
      <.alternera_tabs
        id={@dom_prefix <> "api-definition-tabs"}
        active={@state.view}
        on_change="select_view"
        target={@myself}
        size="sm"
        class="shrink-0 sticky -top-4 z-10 bg-white dark:bg-gray-800"
      >
        <:tab id="drift" label="Drift" />
        <:tab id="document" label="Document" />
        <:tab id="docs" label="Docs" />
        <:tab id="schemas" label="Schemas" />
        <:tab id="examples" label="Examples" />
        <:tab id="releases" label="Releases" />
        <:tab id="settings" label="Settings" />
        <:tab :if={history?()} id="history" label="History" />
      </.alternera_tabs>

      <%!-- The definition's versions (`ApiDefinitionHistoryItem`, embedded):
           a sub-tab, as a pipeline's History is. --%>
      <div :if={@state.view == "history" and history?()} id={@dom_prefix <> "api-definition-history"}>
        <.live_component
          module={ApiDefinitionHistoryItem}
          id={@dom_prefix <> "api-definition-history-panel"}
          tab={
            %{
              key: ApiDefinitionHistoryItem.key(@state.tenant_id, @state.definition.id),
              state:
                ApiDefinitionHistoryItem.embedded_state(
                  @state.tenant_id,
                  @state.definition,
                  @state.write_access
                )
            }
          }
          current_user={@current_user}
          embedded
        />
      </div>

      <.docs
        :if={@state.view == "docs"}
        state={@state}
        dom_prefix={@dom_prefix}
        myself={@myself}
      />

      <.schemas
        :if={@state.view == "schemas"}
        state={@state}
        dom_prefix={@dom_prefix}
        myself={@myself}
      />

      <.examples
        :if={@state.view == "examples"}
        state={@state}
        traffic_examples={@traffic_examples}
        timezone={@timezone}
        dom_prefix={@dom_prefix}
        myself={@myself}
      />

      <.releases
        :if={@state.view == "releases"}
        state={@state}
        dom_prefix={@dom_prefix}
        myself={@myself}
      />

      <.drift
        :if={@state.view == "drift"}
        state={@state}
        traffic_checking={@traffic_checking}
        adding={@adding}
        timezone={@timezone}
        dom_prefix={@dom_prefix}
        myself={@myself}
      />

      <.document
        :if={@state.view == "document"}
        state={@state}
        dom_prefix={@dom_prefix}
        myself={@myself}
        uploads={@uploads}
      />

      <.form
        :if={@state.view == "settings"}
        for={@form}
        id={@dom_prefix <> "api-definition-settings-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="space-y-4"
      >
        <fieldset disabled={not @state.can_write?} class="space-y-4">
          <ApiDefinitionForm.fields
            form={@form}
            sites={@state.sites}
            labels={@state.labels}
            new_label={@state.new_label}
            dom_prefix={@dom_prefix}
            target={@myself}
          />
        </fieldset>
      </.form>
    </div>
    """
  end

  # ---- Schemas ----

  attr :state, :map, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  defp schemas(assigns) do
    assigns =
      assign(
        assigns,
        :history?,
        AlterneraProxy.Licensing.feature_enabled?(:version_history)
      )

    ~H"""
    <div id={@dom_prefix <> "api-definition-schemas"} class="space-y-3">
      <div class="flex flex-wrap items-start justify-between gap-2">
        <h3 class="flex items-center gap-2 text-sm font-medium text-gray-700 dark:text-gray-200">
          Schemas under <span class="font-mono">{@state.definition.namespace}/</span>
          <.help_link topic={:api_definition_schemas} />
        </h3>
        <button
          :if={@state.can_write?}
          type="button"
          id={@dom_prefix <> "api-definition-schemas-new"}
          phx-click="new_schema"
          phx-target={@myself}
          class="alternera-btn alternera-btn-primary alternera-btn-xs"
        >
          <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New schema
        </button>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        A Validate JSON step refers to one as <code class="font-mono">{SchemaForm.ref_text(@state.definition.namespace <> "/<name>")}</code>.
      </p>

      <.callout
        :if={@state.schemas_error}
        id={@dom_prefix <> "api-definition-schemas-error"}
        kind={:error}
        size={:sm}
      >
        <div class="flex items-start justify-between gap-2">
          <span id={@dom_prefix <> "api-definition-schemas-error-text"}>
            {@state.schemas_error}
          </span>
          <button
            type="button"
            phx-click="dismiss_schemas_error"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <%= case @state.schemas do %>
        <% %{list: :error} -> %>
          <.callout id={@dom_prefix <> "api-definition-schemas-unread"} kind={:error} size={:sm}>
            The schemas could not be read.
          </.callout>
        <% %{list: []} -> %>
          <p
            id={@dom_prefix <> "api-definition-schemas-empty"}
            class="text-sm text-gray-500 dark:text-gray-300"
          >
            No schemas under this namespace yet.
          </p>
        <% %{list: list, uses: uses} -> %>
          <div class="alternera-card overflow-x-auto">
            <table
              id={@dom_prefix <> "api-definition-schemas-table"}
              class="alternera-table alternera-table-compact text-sm"
            >
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Description</th>
                  <th>Labels</th>
                  <th class="text-right">Revision</th>
                  <th>Used by</th>
                  <th :if={@state.can_write? or @history?}>
                    <span class="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={schema <- list}
                  id={@dom_prefix <> "api-definition-schema-#{schema.id}"}
                >
                  <td class="whitespace-nowrap">
                    <button
                      type="button"
                      id={@dom_prefix <> "api-definition-schema-open-#{schema.id}"}
                      phx-click="open_schema"
                      phx-value-id={schema.id}
                      phx-target={@myself}
                      title={"Open #{schema.name}"}
                      class="font-mono text-blue-700 dark:text-blue-300 hover:underline"
                    >
                      {SchemaForm.short_name(schema.name)}
                    </button>
                  </td>
                  <td class="min-w-[10rem] text-gray-700 dark:text-gray-200">
                    {schema.description}
                  </td>
                  <td>
                    <SchemaForm.label_pills
                      id={@dom_prefix <> "api-definition-schema-labels-#{schema.id}"}
                      labels={schema.labels}
                    />
                  </td>
                  <td
                    id={@dom_prefix <> "api-definition-schema-revision-#{schema.id}"}
                    class="text-right tabular-nums"
                  >
                    {schema.revision}
                  </td>
                  <td
                    id={@dom_prefix <> "api-definition-schema-uses-#{schema.id}"}
                    class="min-w-[10rem]"
                  >
                    <SchemaForm.uses_list uses={uses_of(uses, schema.name)} />
                  </td>
                  <td :if={@state.can_write? or @history?} class="whitespace-nowrap text-right">
                    <div class="flex justify-end gap-2">
                      <%!-- The schema's versions (`Workbench.SchemaHistoryItem`),
                         for everyone who may read the schema. --%>
                      <button
                        :if={@history?}
                        type="button"
                        id={@dom_prefix <> "api-definition-schema-history-#{schema.id}"}
                        data-workbench-open={SchemaHistoryItem.key(@state.tenant_id, schema.id)}
                        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                      >
                        History
                      </button>
                      <button
                        :if={@state.can_write?}
                        type="button"
                        id={@dom_prefix <> "api-definition-schema-delete-#{schema.id}"}
                        phx-click="delete_schema"
                        phx-value-id={schema.id}
                        phx-target={@myself}
                        data-confirm={"Delete the schema #{schema.name}? Its revisions stay readable for the releases that pinned them."}
                        class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                      >
                        Delete
                      </button>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        <% _not_read -> %>
          <p class="text-sm text-gray-500 dark:text-gray-300">Reading the schemas…</p>
      <% end %>
    </div>
    """
  end

  # ---- Examples ----

  # The Docs sub-tab: a version picker and the ApiDocs hook's panel. The
  # docs follow the app's theme: the bundle sets Swagger UI's own
  # html.dark-mode class from data-theme. The Servers list names the
  # definition's hosts (`OpenApi.with_hosts/2`, https on its default
  # port); Try it out is off, so nothing here sends to them.
  attr :state, :map, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  defp docs(assigns) do
    assigns =
      assign(assigns,
        versions: assigns.state.docs_versions,
        version: assigns.state.docs_version
      )

    ~H"""
    <div id={@dom_prefix <> "api-definition-docs"} class="space-y-3">
      <div class="flex flex-wrap items-center gap-3">
        <h3 class="flex items-center gap-2 text-sm font-medium text-gray-700 dark:text-gray-200">
          Docs <.help_link topic={:api_definition_docs} />
        </h3>
        <form
          id={@dom_prefix <> "api-definition-docs-version-form"}
          phx-change="docs_version"
          phx-target={@myself}
          class="flex items-center gap-2"
        >
          <label
            for={@dom_prefix <> "api-definition-docs-version"}
            class="text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Version
          </label>
          <select
            id={@dom_prefix <> "api-definition-docs-version"}
            name="version"
            class="alternera-input-sm w-56"
          >
            <option value="" selected={is_nil(@version)}>Saved definition (draft)</option>
            <option :for={version <- @versions} value={version} selected={version == @version}>
              Release {version}
            </option>
          </select>
        </form>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          As a Serve API docs step shows it, examples included. Try an example from its own tab: Try it out is off here.
        </p>
      </div>
      <div
        id={@dom_prefix <> "api-definition-docs-panel"}
        phx-hook="ApiDocs"
        phx-target={@myself}
        data-src={~p"/assets/js/api_docs.js"}
        data-css={~p"/assets/js/api_docs.css"}
        data-version={@version || ""}
        data-revision={@state.definition.revision}
        class="alternera-card overflow-hidden"
      >
        <div id={@dom_prefix <> "api-definition-docs-view"} phx-update="ignore">
          <p
            id={@dom_prefix <> "api-definition-docs-status"}
            data-api-docs-status
            class="px-4 py-3 text-sm text-gray-500 dark:text-gray-300"
          >
            Loading…
          </p>
          <div
            id={@dom_prefix <> "api-definition-docs-target"}
            data-api-docs-target
            class="bg-white text-gray-900 dark:bg-[#1c2022] dark:text-gray-100"
          >
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp docs_definition(state, user) do
    case ApiDefinitionForm.get(state.definition.id, state.tenant_id, user) do
      {:ok, definition} ->
        {:ok, definition}

      {:error, error} ->
        Logger.error(
          "#{@log} API definition #{state.definition.id} of tenant #{state.tenant_id} not " <>
            "read for its docs: #{inspect(error)}"
        )

        {:error, "the definition could not be read"}
    end
  end

  # The hosts the Docs tab names its servers on. The served page names
  # the host the reader opened it on; here that would be the app's.
  defp docs_hosts(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} -> {:ok, hosts}
      :error -> {:error, "the definition's hosts could not be read"}
    end
  end

  defp docs_versions(state) do
    case Versions.index(state.tenant_id) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&(&1.api_definition_id == state.definition.id))
        |> Enum.map(& &1.version)
        |> Semver.sort_desc()

      # Logged by `Versions.index/1`.
      :error ->
        []
    end
  end

  attr :state, :map, required: true
  attr :traffic_examples, :atom, default: nil, doc: "From traffic's task: `:plan`, `:run` or nil"
  attr :timezone, :string, default: "UTC"
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  defp examples(assigns) do
    assigns =
      assign(assigns,
        operations: operation_keys(assigns.state.definition),
        new_form: to_form(%{"operation" => assigns.state.new_example_operation}),
        misfit_count:
          case assigns.state.examples do
            [_ | _] = rows -> Enum.count(rows, &(&1.misfits != []))
            _none -> 0
          end
      )

    ~H"""
    <div id={@dom_prefix <> "api-definition-examples"} class="space-y-3">
      <div class="flex flex-wrap items-start justify-between gap-2">
        <h3 class="flex items-center gap-2 text-sm font-medium text-gray-700 dark:text-gray-200">
          Examples <.help_link topic={:api_definition_examples} />
        </h3>
        <.form
          :if={@state.can_write? and @operations != []}
          for={@new_form}
          id={@dom_prefix <> "api-definition-examples-new-form"}
          phx-change="new_example_operation"
          phx-submit="new_example"
          phx-target={@myself}
          class="flex flex-wrap items-center gap-2"
        >
          <.input
            field={@new_form[:operation]}
            type="select"
            id={@dom_prefix <> "api-definition-examples-new-operation"}
            options={@operations}
            prompt="Pick an operation…"
            aria-label="The operation of the new example"
            control_size="xs"
            class="w-64 font-mono"
          />
          <button
            type="submit"
            id={@dom_prefix <> "api-definition-examples-new"}
            disabled={@state.new_example_operation not in @operations}
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New example
          </button>
        </.form>
        <.alternera_button
          :if={@state.can_write? and @operations != []}
          id={@dom_prefix <> "api-definition-examples-generate"}
          variant="secondary"
          size="xs"
          phx-click="generate_examples_plan"
          phx-target={@myself}
          title="Make an example from the schemas for every operation that has none"
        >
          <.icon name="hero-sparkles" class="w-3.5 h-3.5 mr-1" /> Generate examples
        </.alternera_button>
        <.alternera_button
          :if={@state.can_write? and @operations != []}
          id={@dom_prefix <> "api-definition-examples-traffic"}
          variant="secondary"
          size="xs"
          phx-click="traffic_examples_plan"
          phx-target={@myself}
          disabled={@traffic_examples != nil}
          title="Make an example from the recorded traffic for every operation and status seen"
        >
          <.icon
            name={if(@traffic_examples, do: "hero-arrow-path", else: "hero-signal")}
            class={["w-3.5 h-3.5 mr-1", @traffic_examples && "animate-spin"]}
          />
          {if(@traffic_examples == :run, do: "Making examples…", else: "From traffic")}
        </.alternera_button>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Scenarios of the operations: a request to Try and the responses it expects. Download and
        Serve API write them into the document as named examples.
      </p>

      <.generate_plan
        :if={@state.generate_plan}
        id={@dom_prefix <> "api-definition-examples-generate"}
        plan={@state.generate_plan}
        myself={@myself}
      />

      <.traffic_example_plan
        :if={@state.traffic_example_plan}
        id={@dom_prefix <> "api-definition-examples-traffic"}
        plan={@state.traffic_example_plan.plan}
        phrase={@state.traffic_example_plan.phrase}
        timezone={@timezone}
        myself={@myself}
      />

      <.callout
        :if={@state.examples_error}
        id={@dom_prefix <> "api-definition-examples-error"}
        kind={:error}
        size={:sm}
      >
        <div class="flex items-start justify-between gap-2">
          <span>{@state.examples_error}</span>
          <button
            type="button"
            phx-click="dismiss_examples_error"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <%= case @state.examples do %>
        <% :error -> %>
          <.callout id={@dom_prefix <> "api-definition-examples-unread"} kind={:error} size={:sm}>
            The examples could not be read.
          </.callout>
        <% [] -> %>
          <p
            id={@dom_prefix <> "api-definition-examples-empty"}
            class="text-sm text-gray-500 dark:text-gray-300"
          >
            No examples yet. Import a document with named examples, or pick an operation and
            press New example.
          </p>
        <% [_ | _] = rows -> %>
          <p
            :if={@misfit_count > 0}
            id={@dom_prefix <> "api-definition-examples-misfit-count"}
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            {@misfit_count} {if(@misfit_count == 1, do: "example has", else: "examples have")} values that do not fit their schemas.
          </p>
          <div class="alternera-card overflow-x-auto">
            <.example_rows
              id={@dom_prefix <> "api-definition-examples-table"}
              rows={rows}
              tenant_id={@state.tenant_id}
              operation?={true}
              can_write?={@state.can_write?}
              can_move?={@state.can_write?}
              myself={@myself}
            />
          </div>
        <% nil -> %>
          <p class="text-sm text-gray-500 dark:text-gray-300">Reading the examples…</p>
      <% end %>
    </div>
    """
  end

  attr :id, :string, required: true, doc: "the Generate examples button's id, the plan's prefix"
  attr :plan, :map, required: true, doc: "`ApiExamples.Generate.plan/3`'s plan"
  attr :myself, :any, required: true

  # Generate examples' plan, asking to go ahead: the operations it would
  # make an example of (the first `@generate_plan_shown`) and how many it
  # leaves alone.
  defp generate_plan(assigns) do
    %{operations: operations, with_examples: with_examples} = assigns.plan
    count = length(operations)

    assigns =
      assign(assigns,
        count: count,
        shown: Enum.take(operations, @generate_plan_shown),
        more: max(count - @generate_plan_shown, 0),
        with_examples: with_examples
      )

    ~H"""
    <.callout kind={:info} size={:sm} id={@id <> "-plan"}>
      <div class="space-y-2">
        <%= if @count > 0 do %>
          <p>
            Generate an example, named <code class="font-mono">{GenerateExamples.key()}</code>, for {@count} {plural(
              @count,
              "operation"
            )}:
          </p>
          <ul id={@id <> "-plan-operations"} class="font-mono text-xs space-y-0.5">
            <li :for={operation <- @shown}>{operation}</li>
            <li :if={@more > 0} class="font-sans">and {@more} more</li>
          </ul>
          <p :if={@with_examples > 0} id={@id <> "-plan-left"}>
            {@with_examples} {if(@with_examples == 1,
              do: "operation already has examples and is",
              else: "operations already have examples and are"
            )} left alone.
          </p>
          <div class="flex flex-wrap items-center gap-2">
            <.alternera_button
              id={@id <> "-confirm"}
              variant="primary"
              size="xs"
              phx-click="generate_examples"
              phx-target={@myself}
            >
              Generate {@count} {plural(@count, "example")}
            </.alternera_button>
            <.alternera_button
              id={@id <> "-cancel"}
              variant="secondary"
              size="xs"
              phx-click="generate_examples_cancel"
              phx-target={@myself}
            >
              Cancel
            </.alternera_button>
          </div>
        <% else %>
          <p id={@id <> "-plan-none"}>Every operation has an example already; nothing to generate.</p>
          <.alternera_button
            id={@id <> "-cancel"}
            variant="secondary"
            size="xs"
            phx-click="generate_examples_cancel"
            phx-target={@myself}
          >
            Dismiss
          </.alternera_button>
        <% end %>
      </div>
    </.callout>
    """
  end

  attr :id, :string, required: true, doc: "the From traffic button's id, the plan's prefix"
  attr :plan, :map, required: true, doc: "`ApiExamples.FromTraffic.plan/3`'s plan"
  attr :phrase, :string, required: true, doc: "the time range the plan read, in words"
  attr :timezone, :string, required: true
  attr :myself, :any, required: true

  # From traffic's plan, asking to go ahead: each example it would make
  # with the exchange it chose (opening its tab), whether that fits the
  # schemas and what it leaves out; what it leaves alone and why.
  defp traffic_example_plan(assigns) do
    assigns = assign(assigns, :count, length(assigns.plan.items))

    ~H"""
    <.callout kind={:info} size={:sm} id={@id <> "-plan"}>
      <div class="space-y-2">
        <p id={@id <> "-plan-read"}>
          {@plan.requests} {plural(@plan.requests, "request")} recorded {@phrase}<span :if={
            @plan.unmatched > 0
          }>, {@plan.unmatched} under no operation</span>.
        </p>
        <%= if @count > 0 do %>
          <p>
            Make {@count} {plural(@count, "example")} from them, one for each operation and status:
          </p>
          <ul id={@id <> "-plan-items"} class="space-y-1 text-xs">
            <li :for={item <- @plan.items} id={@id <> "-plan-" <> item.exchange_id}>
              <span class="font-mono">{item.operation}</span>
              <code class="font-mono">{item.key}</code>
              <span class="text-gray-600 dark:text-gray-300">
                from <.link
                  navigate={"/search?exchange_id=#{item.exchange_id}"}
                  data-workbench-open={"exchange:#{item.exchange_id}"}
                  data-place={"exchange:#{item.exchange_id}"}
                  title="Open the exchange"
                  class="text-blue-700 underline decoration-dotted underline-offset-2 hover:decoration-solid dark:text-blue-300"
                >{exchange_time(item.requested_at, @timezone)}</.link>, {if(item.fits,
                  do: "fits its schemas",
                  else: "does not fit its schemas"
                )}<span :if={item.left_out != []}>; leaves out {Enum.join(item.left_out, ", ")}</span>
              </span>
            </li>
          </ul>
        <% else %>
          <p id={@id <> "-plan-none"}>Nothing to make from them.</p>
        <% end %>
        <p :if={@plan.more > 0} id={@id <> "-plan-more"}>
          {@plan.more} more {plural(@plan.more, "operation status")} are left for a next run (at most {FromTraffic.max_examples()} at once).
        </p>
        <p :if={@plan.have > 0} id={@id <> "-plan-have"}>
          {@plan.have} {if(@plan.have == 1,
            do: "operation status has its example already and is",
            else: "operation statuses have their example already and are"
          )} left alone.
        </p>
        <div :if={@plan.unmade != []} id={@id <> "-plan-unmade"}>
          <p>Not made:</p>
          <ul class="space-y-0.5 text-xs">
            <li :for={%{group: group, reason: reason} <- @plan.unmade}>
              <span class="font-mono">{group}</span>: {reason}
            </li>
          </ul>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <.alternera_button
            :if={@count > 0}
            id={@id <> "-confirm"}
            variant="primary"
            size="xs"
            phx-click="traffic_examples"
            phx-target={@myself}
          >
            Make {@count} {plural(@count, "example")}
          </.alternera_button>
          <.alternera_button
            id={@id <> "-cancel"}
            variant="secondary"
            size="xs"
            phx-click="traffic_examples_cancel"
            phx-target={@myself}
          >
            {if(@count > 0, do: "Cancel", else: "Dismiss")}
          </.alternera_button>
        </div>
      </div>
    </.callout>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :tenant_id, :string, required: true
  attr :operation?, :boolean, required: true, doc: "an Operation column (the Examples sub-tab)"
  attr :can_write?, :boolean, required: true
  attr :can_move?, :boolean, default: false, doc: "the arrows that move a row in its group"
  attr :myself, :any, required: true

  # Examples as a table: key (opening the example's tab), summary,
  # statuses, revision, fit in words, and Try; Delete for writers. With
  # `can_move?`, a row that shares its group (`example_group/1`) has an up
  # and a down arrow, off at the group's edges.
  defp example_rows(assigns) do
    rows = with_moves(assigns.rows)

    assigns =
      assign(assigns,
        rows: rows,
        movable?: assigns.can_move? and Enum.any?(rows, fn {_row, moves} -> moves != nil end)
      )

    ~H"""
    <table id={@id} class="alternera-table alternera-table-compact text-xs">
      <thead>
        <tr>
          <th :if={@movable?}><span class="sr-only">Order</span></th>
          <th :if={@operation?}>Operation</th>
          <th>Name</th>
          <%!-- Summary and Revision wait for a wide window: in a narrow tab
               they pushed the Schemas pill and the actions out of sight.
               The summary stays in the name's tooltip. --%>
          <th class="hidden xl:table-cell">Summary</th>
          <th>Responses</th>
          <th class="hidden xl:table-cell text-right">Revision</th>
          <th>Schemas</th>
          <th><span class="sr-only">Actions</span></th>
        </tr>
      </thead>
      <tbody>
        <tr :for={{row, moves} <- @rows} id={@id <> "-#{row.example.id}"}>
          <%!-- First, not among the actions: the table scrolls sideways in
               a narrow tab, and the last column is the part it hides. --%>
          <td :if={@movable?} class="whitespace-nowrap">
            <span :if={@can_move? and moves != nil} class="inline-flex items-center">
              <button
                :for={
                  {direction, icon, enabled?} <- [
                    {"up", "hero-chevron-up", moves.up?},
                    {"down", "hero-chevron-down", moves.down?}
                  ]
                }
                type="button"
                id={@id <> "-move-#{direction}-#{row.example.id}"}
                phx-click="move_example"
                phx-value-id={row.example.id}
                phx-value-direction={direction}
                phx-target={@myself}
                disabled={not enabled?}
                aria-label={"Move #{row.example.key} #{direction}"}
                title={"Move #{row.example.key} #{direction}"}
                class="alternera-icon-btn"
              >
                <.icon name={icon} class="h-4 w-4" />
              </button>
            </span>
          </td>
          <td :if={@operation?} class="whitespace-nowrap font-mono">{row.example.operation}</td>
          <td class="whitespace-nowrap">
            <button
              type="button"
              id={@id <> "-open-#{row.example.id}"}
              data-workbench-open={ExampleItem.key(@tenant_id, row.example.id)}
              title={
                if(row.summary in [nil, ""],
                  do: "Open #{row.example.key}",
                  else: "Open #{row.example.key}: #{row.summary}"
                )
              }
              class="font-mono text-blue-700 dark:text-blue-300 hover:underline"
            >
              {row.example.key}
            </button>
          </td>
          <td class="hidden xl:table-cell min-w-[10rem] text-gray-700 dark:text-gray-200">
            {row.summary}
          </td>
          <td class="whitespace-nowrap font-mono">{Enum.join(row.statuses, ", ")}</td>
          <td class="hidden xl:table-cell text-right tabular-nums">{row.example.revision}</td>
          <td id={@id <> "-fit-#{row.example.id}"} class="whitespace-nowrap">
            <.example_fit row={row} />
          </td>
          <td class="whitespace-nowrap text-right">
            <div class="flex items-center justify-end gap-2">
              <button
                :if={row.missing == []}
                type="button"
                id={@id <> "-try-#{row.example.id}"}
                data-workbench-open={ReplayItem.key_for(%{example: %{example_id: row.example.id}})}
                class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              >
                Try
              </button>
              <button
                :if={@can_write?}
                type="button"
                id={@id <> "-delete-#{row.example.id}"}
                phx-click="delete_example"
                phx-value-id={row.example.id}
                phx-target={@myself}
                data-confirm={"Delete the example #{row.example.key} of #{row.example.operation}?"}
                class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
              >
                Delete
              </button>
            </div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  # The rows that stand together in the list and move among themselves:
  # an operation's examples, its detached ones apart (the list puts those
  # first, `ApiExamples.Listing`).
  defp example_group(row), do: {row.missing == [], row.example.operation}

  # Each row with whether it may move up and down in its group, nil for a
  # row alone in its group (no arrows).
  defp with_moves(rows) do
    groups = Enum.group_by(rows, &example_group/1, & &1.example.id)

    Enum.map(rows, fn row ->
      case Map.fetch!(groups, example_group(row)) do
        [_alone] ->
          {row, nil}

        ids ->
          {row, %{up?: hd(ids) != row.example.id, down?: List.last(ids) != row.example.id}}
      end
    end)
  end

  # The ids of `row`'s operation in the order the list would show after
  # `row` moved one place in its group; nil at the group's edge.
  defp moved_order(rows, row, direction) do
    step = if direction == :up, do: -1, else: 1
    group = for other <- rows, example_group(other) == example_group(row), do: other.example.id
    at = Enum.find_index(group, &(&1 == row.example.id))
    to = at + step

    if to >= 0 and to < length(group) do
      neighbour = Enum.at(group, to)

      rows
      |> Enum.filter(&(&1.example.operation == row.example.operation))
      |> Enum.map(fn other ->
        cond do
          other.example.id == row.example.id -> neighbour
          other.example.id == neighbour -> row.example.id
          true -> other.example.id
        end
      end)
    end
  end

  defp uses_of(:unknown, _name), do: :unknown
  defp uses_of(uses, name), do: Map.get(uses, name, [])

  # ---- Releases ----

  attr :state, :map, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  defp releases(assigns) do
    assigns =
      assigns
      |> assign(:dirty?, dirty?(assigns.state))
      |> assign(:form, to_form(assigns.state.release_form, as: :release))

    ~H"""
    <div id={@dom_prefix <> "api-definition-releases"} class="space-y-3">
      <h3 class="flex items-center gap-2 text-sm font-medium text-gray-700 dark:text-gray-200">
        Releases of {@state.definition.name}
        <.help_link topic={:api_definition_releases} />
      </h3>

      <%= case @state.releases do %>
        <% %{list: :error} -> %>
          <.callout id={@dom_prefix <> "api-definition-releases-unread"} kind={:error} size={:sm}>
            The releases could not be read.
          </.callout>
        <% %{list: list, by: by} = releases -> %>
          <p
            id={@dom_prefix <> "api-definition-release-status"}
            class="text-sm text-gray-600 dark:text-gray-300"
          >
            {release_status(@state.definition, list, releases.preview)}
          </p>

          <div :if={@state.can_write?} class="alternera-card p-4 space-y-3">
            <.callout
              :if={match?({:error, _message}, releases.preview)}
              id={@dom_prefix <> "api-definition-release-preview-error"}
              kind={:warning}
              size={:sm}
            >
              A release now would be refused: {elem(releases.preview, 1)}
            </.callout>
            <p
              :if={match?({:ok, _preview}, releases.preview)}
              id={@dom_prefix <> "api-definition-release-preview"}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              {preview_text(elem(releases.preview, 1))}
            </p>

            <.callout
              :if={@state.release_error}
              id={@dom_prefix <> "api-definition-release-error"}
              kind={:error}
              size={:sm}
            >
              {@state.release_error}
            </.callout>

            <p
              :if={@dirty?}
              id={@dom_prefix <> "api-definition-release-unsaved"}
              class="text-sm text-gray-600 dark:text-gray-300"
            >
              {unsaved_release_message()}
            </p>

            <.form
              for={@form}
              id={@dom_prefix <> "api-definition-release-form"}
              phx-change="release_change"
              phx-submit="release"
              phx-target={@myself}
            >
              <fieldset disabled={@dirty?} class="space-y-3">
                <div class="flex flex-wrap items-end gap-2">
                  <.input
                    field={@form[:version]}
                    id={@dom_prefix <> "api-definition-release-version"}
                    label="Version"
                    control_size="sm"
                    class="w-32 font-mono"
                    autocomplete="off"
                  />
                  <div
                    role="group"
                    aria-label="Next version"
                    class="flex gap-1 pb-0.5"
                  >
                    <button
                      :for={
                        {part, label} <- [{"patch", "Patch"}, {"minor", "Minor"}, {"major", "Major"}]
                      }
                      type="button"
                      id={@dom_prefix <> "api-definition-release-bump-" <> part}
                      phx-click="release_bump"
                      phx-value-part={part}
                      phx-target={@myself}
                      class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                    >
                      {label}
                    </button>
                  </div>
                </div>
                <.input
                  field={@form[:notes]}
                  id={@dom_prefix <> "api-definition-release-notes"}
                  type="textarea"
                  label="Notes"
                  control_size="sm"
                  rows="2"
                />
                <%!-- Closed while the preview says a release would be
                     refused: the callout above says why, and the preview is
                     read again on every write that could change it. --%>
                <.alternera_button
                  type="submit"
                  id={@dom_prefix <> "api-definition-release-submit"}
                  size="sm"
                  disabled={@dirty? or match?({:error, _message}, releases.preview)}
                >
                  Release
                </.alternera_button>
              </fieldset>
            </.form>
          </div>

          <p
            :if={list == []}
            id={@dom_prefix <> "api-definition-releases-empty"}
            class="text-sm text-gray-500 dark:text-gray-300"
          >
            No releases yet.
          </p>

          <p
            :if={list != []}
            id={@dom_prefix <> "api-definition-active-status"}
            class="text-sm text-gray-600 dark:text-gray-300"
          >
            <%= if @state.definition.active_version do %>
              Active version <span class="font-mono">{@state.definition.active_version}</span>:
              what the next pipeline release takes{if @state.release_control?,
                do: ".",
                else: ", and what live traffic checks against."}
            <% else %>
              No Active version yet: make a release active before a pipeline release holds a pipeline that names {@state.definition.name}.
            <% end %>
            <span :if={@state.can_write?} id={@dom_prefix <> "api-definition-make-active-effect"}>
              Making a version active: {make_active_effect(@state.release_control?)}
            </span>
          </p>
          <.callout
            :if={releases.live == :error}
            id={@dom_prefix <> "api-definition-live-unread"}
            kind={:warning}
            size={:sm}
          >
            The version live traffic reads could not be read.
          </.callout>
          <.callout
            :if={@state.active_error}
            id={@dom_prefix <> "api-definition-active-error"}
            kind={:error}
            size={:sm}
          >
            {@state.active_error}
            <button
              type="button"
              id={@dom_prefix <> "api-definition-active-error-dismiss"}
              phx-click="dismiss_active_error"
              phx-target={@myself}
              class="ml-2 underline"
            >
              Dismiss
            </button>
          </.callout>

          <div :if={list != []} class="alternera-card overflow-x-auto">
            <table
              id={@dom_prefix <> "api-definition-releases-table"}
              class="alternera-table alternera-table-compact text-sm"
            >
              <thead>
                <tr>
                  <th>Version</th>
                  <th>From</th>
                  <th>Released by</th>
                  <th>When</th>
                  <th>Notes</th>
                  <th>Dependencies</th>
                  <th class="text-right">Schemas</th>
                  <th :if={@state.can_write?}><span class="sr-only">Make active</span></th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={release <- list}
                  id={@dom_prefix <> "api-definition-release-#{release.id}"}
                >
                  <td class="whitespace-nowrap">
                    <span class="font-mono">{release.version}</span>
                    <.alternera_badge
                      :if={release.version == @state.definition.active_version}
                      id={@dom_prefix <> "api-definition-release-active-#{release.id}"}
                      color="blue"
                      variant="small"
                      title="The Active version: what the next pipeline release takes"
                    >
                      Active
                    </.alternera_badge>
                    <.alternera_badge
                      :if={release.version == releases.live}
                      id={@dom_prefix <> "api-definition-release-live-#{release.id}"}
                      color="emerald"
                      variant="small"
                      title="The version live traffic checks against"
                    >
                      Live
                    </.alternera_badge>
                  </td>
                  <td class="whitespace-nowrap tabular-nums">revision {release.revision}</td>
                  <td
                    id={@dom_prefix <> "api-definition-release-by-#{release.id}"}
                    class="whitespace-nowrap"
                  >
                    {released_by_label(release, by)}
                  </td>
                  <td class="whitespace-nowrap tabular-nums">
                    {Calendar.strftime(release.inserted_at, "%Y-%m-%d %H:%M UTC")}
                  </td>
                  <td class="min-w-[10rem] whitespace-pre-line text-gray-700 dark:text-gray-200">
                    {release.notes}
                  </td>
                  <td
                    id={@dom_prefix <> "api-definition-release-deps-#{release.id}"}
                    class="font-mono"
                  >
                    {dependencies_text(release.dependencies)}
                  </td>
                  <td
                    id={@dom_prefix <> "api-definition-release-schemas-#{release.id}"}
                    class="text-right tabular-nums"
                  >
                    {map_size(release.schemas || %{})}
                  </td>
                  <td :if={@state.can_write?} class="whitespace-nowrap text-right">
                    <.alternera_button
                      :if={release.version != @state.definition.active_version}
                      id={@dom_prefix <> "api-definition-make-active-#{release.id}"}
                      variant="outline"
                      size="xs"
                      disabled={@dirty?}
                      phx-click="make_active"
                      phx-value-version={release.version}
                      phx-target={@myself}
                      data-confirm={
                        "Make #{release.version} the Active version of #{@state.definition.name}? " <>
                          make_active_effect(@state.release_control?)
                      }
                    >
                      Make active
                    </.alternera_button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        <% _not_read -> %>
          <p class="text-sm text-gray-500 dark:text-gray-300">Reading the releases…</p>
      <% end %>
    </div>
    """
  end

  # Whether a release now would hold what the newest release holds (the
  # list is highest version first), by content (`Versions.changes_since/2`):
  # the revision alone misses a schema of the namespace changed in the
  # registry and a dependency's new release, and moves on a change saved
  # back as it was. Only when the contents could not be read does the
  # revision decide.
  defp release_status(_definition, [], _preview), do: "Not released yet."

  defp release_status(definition, [newest | _older], {:ok, %{changes: changes}}) do
    moved? = definition.revision > newest.revision
    described = Enum.map_join(changes, "; ", &Versions.describe_change/1)

    case {moved?, changes} do
      {true, []} ->
        "Revision #{definition.revision} holds what #{newest.version} holds, " <>
          "made from revision #{newest.revision}."

      {true, _changes} ->
        "Revision #{definition.revision} has changes since #{newest.version}, " <>
          "made from revision #{newest.revision}: #{described}."

      {false, []} ->
        "Revision #{definition.revision} is released as #{newest.version}."

      {false, _changes} ->
        "Revision #{definition.revision} is released as #{newest.version}, but a release " <>
          "now would differ: #{described}."
    end
  end

  defp release_status(definition, [newest | _older], _not_read) do
    if definition.revision > newest.revision,
      do:
        "Revision #{definition.revision} has changes since #{newest.version}, " <>
          "made from revision #{newest.revision}.",
      else: "Revision #{definition.revision} is released as #{newest.version}."
  end

  defp released_by_label(%{released_by_id: nil, imported: true}, _by), do: "import"
  defp released_by_label(%{released_by_id: nil}, _by), do: "system"
  defp released_by_label(%{released_by_id: id}, by), do: Map.get(by, id, "a removed user")

  defp dependencies_text(deps) when map_size(deps) > 0,
    do: deps |> Enum.sort() |> Enum.map_join(", ", fn {namespace, v} -> "#{namespace} #{v}" end)

  defp dependencies_text(_deps), do: "none"

  defp preview_text(%{dependencies: deps, schemas: schemas}) do
    holds = if schemas == 1, do: "1 schema", else: "#{schemas} schemas"

    if map_size(deps) == 0,
      do: "A release now would hold #{holds} and take no dependencies.",
      else: "A release now would take #{dependencies_text(deps)} and hold #{holds}."
  end

  # ---- Drift ----

  attr :state, :map, required: true
  attr :traffic_checking, :boolean, required: true
  attr :adding, :any, required: true
  attr :timezone, :string, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  defp drift(assigns) do
    ~H"""
    <div id={@dom_prefix <> "api-definition-drift"} class="space-y-3">
      <%!-- While the Fix drifts wizard is open it takes the sub-tab's place. --%>
      <ApiDefinitionFixWizard.wizard
        :if={Map.get(@state, :fix)}
        wizard={@state.fix}
        dom_prefix={@dom_prefix}
        myself={@myself}
      />
      <div
        :if={is_nil(Map.get(@state, :fix))}
        class="flex flex-wrap items-center justify-between gap-2"
      >
        <div
          :if={@state.release_control?}
          id={@dom_prefix <> "api-definition-side"}
          role="radiogroup"
          aria-label="What to compare"
          class="alternera-segmented"
        >
          <button
            type="button"
            id={@dom_prefix <> "api-definition-side-saved"}
            role="radio"
            aria-checked={to_string(@state.side == :saved)}
            phx-click="set_side"
            phx-value-side="saved"
            phx-target={@myself}
            title="The saved definition against the saved pipelines"
            class="alternera-segment px-3"
          >
            Candidates
          </button>
          <button
            type="button"
            id={@dom_prefix <> "api-definition-side-live"}
            role="radio"
            aria-checked={to_string(@state.side == :live)}
            phx-click="set_side"
            phx-value-side="live"
            phx-target={@myself}
            title="The released definition against the released pipelines"
            class="alternera-segment px-3"
          >
            Live
          </button>
        </div>
        <span
          :if={match?({:ok, _report}, @state.report)}
          id={@dom_prefix <> "api-definition-drift-summary"}
          class="text-gray-600 dark:text-gray-300"
        >
          {length(elem(@state.report, 1).operations)} operations, {drift_count(elem(@state.report, 1))} with drift<span :if={
            elem(@state.report, 1).side == :live and elem(@state.report, 1).released?
          }>, released revision {elem(@state.report, 1).revision}</span>
        </span>
        <div class="flex items-center gap-2">
          <button
            type="button"
            id={@dom_prefix <> "api-definition-refresh"}
            phx-click="refresh"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs h-[26px]"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1" /> Refresh
          </button>
          <button
            :if={fix_offered?(@state)}
            type="button"
            id={@dom_prefix <> "api-definition-fix-open"}
            phx-click="fix_open"
            phx-target={@myself}
            disabled={dirty?(@state)}
            title={if(dirty?(@state), do: unsaved_fix_message())}
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
          >
            <.icon name="hero-wrench-screwdriver" class="w-3.5 h-3.5 mr-1" />
            Fix drifts ({@state.fixable})
          </button>
        </div>
      </div>

      <%= case if(is_nil(Map.get(@state, :fix)), do: @state.report, else: :wizard) do %>
        <% :wizard -> %>
        <% {:error, message} -> %>
          <.callout id={@dom_prefix <> "api-definition-drift-error"} kind={:error} size={:sm}>
            The drift report could not be made: {message}
          </.callout>
        <% {:ok, report} -> %>
          <.callout
            :if={report.hosts == []}
            id={@dom_prefix <> "api-definition-no-hosts"}
            kind={:warning}
            size={:sm}
          >
            The definition covers no hosts, so no pipeline is compared with it. Pick a reverse site or list hosts under Settings.
          </.callout>
          <.callout
            :if={report.side == :live and not report.released?}
            id={@dom_prefix <> "api-definition-not-released"}
            kind={:info}
            size={:sm}
          >
            No release holds this definition yet: it was made after the active release. Make a release to compare what is live.
          </.callout>
          <p
            :if={report.request_host}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            Each operation is tried as a request to
            <span class="font-mono">{report.request_host}{report.base_path}</span><span :if={
              report.base_path
            }>, followed by its path</span>.
          </p>

          <p
            :if={report.operations == [] and not (report.side == :live and not report.released?)}
            id={@dom_prefix <> "api-definition-no-operations"}
            class="text-gray-500 dark:text-gray-300"
          >
            The document has no operations.
          </p>

          <div
            :if={report.operations != []}
            id={@dom_prefix <> "api-definition-filter"}
            role="radiogroup"
            aria-label="Which operations to show"
            class="alternera-segmented"
          >
            <button
              :for={{filter, label} <- drift_filters()}
              type="button"
              id={@dom_prefix <> "api-definition-filter-" <> filter}
              role="radio"
              aria-checked={to_string(drift_filter(@state) == filter)}
              phx-click="drift_filter"
              phx-value-filter={filter}
              phx-target={@myself}
              class="alternera-segment px-3"
            >
              {label} ({filter_count(report, filter)})
            </button>
          </div>

          <p
            :if={report.operations != [] and shown_rows(report, @state) == []}
            id={@dom_prefix <> "api-definition-filter-empty"}
            class="text-gray-500 dark:text-gray-300"
          >
            No operation is {filter_noun(drift_filter(@state))}.
          </p>

          <div
            :if={shown_rows(report, @state) != []}
            id={@dom_prefix <> "api-definition-operations"}
            class="alternera-card alternera-card-rows"
          >
            <div
              :for={{row, index} <- shown_rows(report, @state)}
              id={operation_dom_id(@dom_prefix, index)}
              data-operation={row.operation.key}
            >
              <.operation_row
                row={row}
                index={index}
                open={operation_open?(@state, row)}
                all_facts={all_facts?(@state, row)}
                examples={examples_of(@state, row.operation.key)}
                tenant_id={@state.tenant_id}
                can_write?={@state.can_write?}
                dom_prefix={@dom_prefix}
                myself={@myself}
              />
            </div>
          </div>

          <section
            :if={report.undocumented != []}
            id={@dom_prefix <> "api-definition-undocumented"}
            class="space-y-1"
          >
            <button
              type="button"
              id={@dom_prefix <> "api-definition-undocumented-toggle"}
              phx-click="toggle_undocumented"
              phx-target={@myself}
              aria-expanded={to_string(undocumented_open?(@state))}
              class="flex items-center gap-1.5 text-sm font-medium text-gray-700 dark:text-gray-300"
            >
              <.disclosure_chevron open={undocumented_open?(@state)} size={:sm} spin={false} />
              Pipelines the definition does not describe ({length(report.undocumented)})
            </button>
            <div :if={undocumented_open?(@state)} class="pl-5 space-y-1">
              <p class="text-xs text-gray-500 dark:text-gray-300">
                They answer requests to the definition's hosts<span :if={report.base_path}>
                  under <span class="font-mono">{report.base_path}</span></span>, but no
                operation in the document reaches them: an endpoint the document leaves
                out, or a pipeline that matches any host or path.
              </p>
              <ul class="space-y-0.5 text-xs">
                <li :for={pipeline <- report.undocumented} class="flex items-baseline gap-3">
                  <button
                    type="button"
                    id={@dom_prefix <> "api-definition-undocumented-#{pipeline.id}"}
                    phx-click="open_pipeline"
                    phx-value-id={pipeline.id}
                    phx-target={@myself}
                    class="text-blue-700 dark:text-blue-300 hover:underline"
                  >
                    {pipeline.name}
                  </button>
                  <%= if @state.can_write? do %>
                    <%= case if(pending_add?(@state, pipeline.id), do: :pending, else: addable(report, pipeline.id)) do %>
                      <% :pending -> %>
                        <.added_unsaved id={@dom_prefix <> "api-definition-added-#{pipeline.id}"} />
                      <% :ok -> %>
                        <button
                          type="button"
                          id={@dom_prefix <> "api-definition-add-#{pipeline.id}"}
                          phx-click="add_undocumented"
                          phx-value-id={pipeline.id}
                          phx-target={@myself}
                          disabled={@adding != nil}
                          title="Its operations, with what its recorded traffic shows that it does not state"
                          class="alternera-btn alternera-btn-outline alternera-btn-xs"
                        >
                          <.icon name="hero-plus" class="w-3 h-3 mr-1" />
                          {if @adding == pipeline.id, do: "Adding…", else: "Add to the definition"}
                        </button>
                      <% {:skip, reason} -> %>
                        <span
                          id={@dom_prefix <> "api-definition-add-skip-#{pipeline.id}"}
                          class="text-gray-500 dark:text-gray-400"
                        >
                          Not added: {reason}
                        </span>
                      <% nil -> %>
                    <% end %>
                  <% end %>
                </li>
              </ul>
            </div>
          </section>

          <.traffic_check
            :if={report.hosts != []}
            traffic={@state.traffic}
            window={@state.traffic_window}
            definition_name={@state.definition.name}
            checking={@traffic_checking}
            adding={@adding}
            timezone={@timezone}
            pending_adds={pending_adds(@state)}
            can_write={@state.can_write?}
            side={report.side}
            dom_prefix={@dom_prefix}
            myself={@myself}
          />
      <% end %>
    </div>
    """
  end

  attr :traffic, :any, required: true
  attr :window, :map, required: true, doc: "The time range read (`TrafficWindow`)"
  attr :definition_name, :string, required: true
  attr :checking, :boolean, required: true
  attr :adding, :any, required: true
  attr :timezone, :string, required: true
  attr :pending_adds, :any, required: true
  attr :can_write, :boolean, required: true
  attr :side, :atom, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  # The traffic check: its time range and a button, then what the
  # recorded requests say.
  defp traffic_check(assigns) do
    ~H"""
    <section id={@dom_prefix <> "api-definition-traffic"} class="space-y-2 pt-2">
      <form
        id={@dom_prefix <> "api-definition-traffic-window"}
        class="flex flex-wrap items-center gap-2"
        phx-submit="check_traffic"
        phx-target={@myself}
      >
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">Recorded traffic</h3>
        <button
          type="button"
          id={@dom_prefix <> "api-definition-check-traffic"}
          phx-click="check_traffic"
          phx-target={@myself}
          disabled={@checking or not TrafficWindow.ready?(@window)}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs h-[26px]"
        >
          <.icon name="hero-signal" class="w-3.5 h-3.5 mr-1" />
          {cond do
            @checking -> "Checking…"
            @traffic -> "Check again"
            true -> "Check traffic"
          end}
        </button>
        <.range_select
          id={@dom_prefix <> "api-definition-traffic-range"}
          name="time_range"
          label="Time range of the traffic"
          range={@window.range}
          anchor={@window.anchor}
          date_from={@window.date_from}
          date_to={@window.date_to}
          timezone={@timezone}
          default={TrafficWindow.default_range()}
          compact
          step_event="traffic_step"
          step_target={@myself}
          phx-change="traffic_range"
          phx-target={@myself}
        />
        <%= if @window.range == :custom do %>
          <FlowExecutionsPanel.date_field
            id={@dom_prefix <> "api-definition-traffic-date-from"}
            name="date_from"
            label="From"
            value={@window.date_from}
            error={@window.errors[:date_from]}
            event="traffic_dates"
            target={@myself}
          />
          <FlowExecutionsPanel.date_field
            id={@dom_prefix <> "api-definition-traffic-date-to"}
            name="date_to"
            label="To"
            value={@window.date_to}
            error={@window.errors[:date_to]}
            event="traffic_dates"
            target={@myself}
          />
        <% end %>
      </form>
      <p :if={is_nil(@traffic)} class="text-xs text-gray-500 dark:text-gray-300">
        Checks the requests recorded to the definition's hosts in the time range picked (the newest {format_count(
          Traffic.limit()
        )}) against the {if(@side == :live, do: "released", else: "saved")} document: statuses it does not list, bodies its schemas refuse, and requests no operation matches.
      </p>

      <%= case @traffic do %>
        <% nil -> %>
        <% {:error, message} -> %>
          <.callout id={@dom_prefix <> "api-definition-traffic-error"} kind={:error} size={:sm}>
            The traffic could not be checked: {message}
          </.callout>
        <% {:ok, traffic} -> %>
          <p
            id={@dom_prefix <> "api-definition-traffic-summary"}
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            {traffic_summary(traffic)}
          </p>

          <table
            :if={traffic.operations != []}
            id={@dom_prefix <> "api-definition-traffic-operations"}
            class="alternera-table alternera-table-compact text-xs"
          >
            <thead>
              <tr>
                <th>Operation</th>
                <th class="text-right">Requests</th>
                <th>Statuses not listed</th>
                <th>Request bodies</th>
                <th>Response bodies</th>
                <th>Query names not declared</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{operation, index} <- Enum.with_index(traffic.operations)}
                id={@dom_prefix <> "api-definition-traffic-op-#{index}"}
                data-operation={operation.key}
              >
                <td class="align-top">
                  <div class="flex flex-wrap items-center gap-1.5">
                    <span class="font-mono">{operation.method} {operation.path}</span>
                    <.alternera_badge color={if(operation.drift?, do: "orange", else: "sky")}>
                      {if(operation.drift?, do: "Drift", else: "In step")}
                    </.alternera_badge>
                  </div>
                  <AskAssistant.button
                    :if={operation.drift?}
                    id={@dom_prefix <> "api-definition-traffic-op-#{index}-ask"}
                    text={traffic_question(@definition_name, @side, operation)}
                    class="mt-1"
                  />
                </td>
                <td class="align-top text-right">{operation.requests}</td>
                <td class="align-top">
                  <span :if={operation.statuses == []} class="text-gray-400">–</span>
                  <div :for={{status, count} <- operation.statuses}>
                    <span class="font-mono">{status} ×{count}</span>
                    <.exchange_links
                      timezone={@timezone}
                      id={@dom_prefix <> "api-definition-traffic-op-#{index}-status-#{status}"}
                      examples={Map.get(Map.get(operation, :status_examples, %{}), status, [])}
                      lead="answered in the exchanges of"
                      what={"the exchange answered #{status}"}
                      total={count}
                    />
                  </div>
                </td>
                <td class="align-top">
                  <.body_check
                    timezone={@timezone}
                    id={@dom_prefix <> "api-definition-traffic-op-#{index}-request"}
                    check={operation.request_body}
                  />
                </td>
                <td class="align-top">
                  <.body_check
                    timezone={@timezone}
                    id={@dom_prefix <> "api-definition-traffic-op-#{index}-response"}
                    check={operation.response_body}
                  />
                </td>
                <td class="align-top font-mono">
                  <span :if={operation.query_names == []} class="text-gray-400">–</span>
                  {Enum.join(operation.query_names, ", ")}
                </td>
              </tr>
            </tbody>
          </table>

          <div
            :if={traffic.unmatched != []}
            id={@dom_prefix <> "api-definition-traffic-unmatched"}
            class="space-y-1"
          >
            <p class="text-xs font-medium text-gray-700 dark:text-gray-300">
              Requests no operation matches ({traffic.unmatched
              |> Enum.map(& &1.requests)
              |> Enum.sum()})
            </p>
            <ul class="pl-3 space-y-1 text-xs">
              <li
                :for={{group, n} <- Enum.with_index(traffic.unmatched)}
                id={@dom_prefix <> "api-definition-traffic-unmatched-#{n}"}
                class="flex flex-wrap items-baseline gap-x-3 gap-y-1"
              >
                <span class="font-mono">{group.method} {group.path}</span>
                <span class="text-gray-500 dark:text-gray-400">×{group.requests}</span>
                <%= case Map.get(group, :pipeline) do %>
                  <% %{id: id, name: name} -> %>
                    <span class="text-gray-500 dark:text-gray-400">
                      answered by pipeline
                      <span class="text-gray-700 dark:text-gray-200">{name}</span>
                    </span>
                    <.added_unsaved
                      :if={@can_write and MapSet.member?(@pending_adds, to_string(id))}
                      id={@dom_prefix <> "api-definition-traffic-unmatched-#{n}-added"}
                    />
                    <.alternera_button
                      :if={@can_write and not MapSet.member?(@pending_adds, to_string(id))}
                      id={@dom_prefix <> "api-definition-traffic-unmatched-#{n}-add"}
                      variant="outline"
                      size="xs"
                      phx-click="add_undocumented"
                      phx-value-id={id}
                      phx-target={@myself}
                      disabled={@adding != nil}
                      title="The pipeline's operations, with what this traffic shows that it does not state"
                    >
                      <.icon name="hero-plus" class="w-3 h-3 mr-1" />
                      {if @adding == id, do: "Adding…", else: "Add with its pipeline"}
                    </.alternera_button>
                  <% nil -> %>
                    <span class="text-gray-500 dark:text-gray-400">no pipeline</span>
                    <.added_unsaved
                      :if={
                        @can_write and MapSet.member?(@pending_adds, "#{group.method} #{group.path}")
                      }
                      id={@dom_prefix <> "api-definition-traffic-unmatched-#{n}-added"}
                    />
                    <.alternera_button
                      :if={
                        @can_write and
                          not MapSet.member?(@pending_adds, "#{group.method} #{group.path}")
                      }
                      id={@dom_prefix <> "api-definition-traffic-unmatched-#{n}-add"}
                      variant="outline"
                      size="xs"
                      phx-click="add_traffic_group"
                      phx-value-method={group.method}
                      phx-value-path={group.path}
                      phx-target={@myself}
                      disabled={@adding != nil}
                      title="An operation inferred from these requests: their statuses, query names and JSON body schemas"
                    >
                      <.icon name="hero-plus" class="w-3 h-3 mr-1" />
                      {if @adding == "#{group.method} #{group.path}",
                        do: "Adding…",
                        else: "Add to the definition"}
                    </.alternera_button>
                <% end %>
              </li>
            </ul>
          </div>

          <p
            :if={traffic.without_traffic != [] and traffic.read > 0}
            id={@dom_prefix <> "api-definition-traffic-none"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            No recorded request for:
            <span class="font-mono">{Enum.join(traffic.without_traffic, ", ")}</span>
          </p>
      <% end %>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :check, :map, required: true
  attr :timezone, :string, required: true

  # What the bodies of one side said: checked, refused (each of the newest
  # refused exchanges linked, with its errors), skipped. A side with no
  # schema checks nothing.
  defp body_check(assigns) do
    assigns = assign(assigns, :refused, Map.get(assigns.check, :refused, []))

    ~H"""
    <div class="space-y-0.5">
      <span :if={@check.checked == 0 and @check.skipped == 0} class="text-gray-400">–</span>
      <div :if={@check.checked > 0}>
        {@check.checked} checked<span
          :if={@check.failed > 0}
          class="text-orange-700 dark:text-orange-300"
        >, {@check.failed} refused</span>
      </div>
      <div
        :if={@refused == [] and @check.first_error}
        class="font-mono text-gray-600 dark:text-gray-300 break-all"
      >
        {@check.first_error}
      </div>
      <div :for={{refused, n} <- Enum.with_index(@refused)} class="space-y-0.5">
        <.exchange_links
          timezone={@timezone}
          id={@id <> "-refused-#{n}"}
          examples={[refused]}
          lead="Refused body in the exchange of"
          what="the exchange whose body the schema refused"
        />
        <div class="font-mono text-gray-600 dark:text-gray-300 break-all">{refused.error}</div>
      </div>
      <div
        :if={@check.failed > length(@refused) and @refused != []}
        class="text-gray-500 dark:text-gray-400"
      >
        and {@check.failed - length(@refused)} more
      </div>
      <div :if={@check.skipped > 0} class="text-gray-500 dark:text-gray-400">
        {@check.skipped} not checked (recorded only in part, too large, unreadable or not JSON)
      </div>
    </div>
    """
  end

  attr :id, :string, required: true

  # In place of Add to the definition once it put the operations into the
  # unsaved document: the report reads the saved one until Save.
  defp added_unsaved(assigns) do
    ~H"""
    <.alternera_badge
      id={@id}
      color="sky"
      title="In the document, not saved yet: Save, and the report reads it"
    >
      <.icon name="hero-check" class="mr-0.5 h-3 w-3" /> Added, not saved
    </.alternera_badge>
    """
  end

  attr :id, :string, required: true
  attr :timezone, :string, required: true
  attr :examples, :list, required: true
  attr :lead, :string, required: true, doc: "What the links are, before them"
  attr :what, :string, required: true, doc: "One link's tooltip: which exchange it opens"

  attr :total, :integer,
    default: nil,
    doc: "How many there are in all, when the check keeps only the newest"

  # Recorded exchanges the traffic check names, after a lead saying what
  # they are, each opening its tab (or Search without the Workbench), by
  # the time it was made. `data-place` names the exchange to the
  # assistant when the user clicks it.
  defp exchange_links(assigns) do
    ~H"""
    <span :if={@examples != []} id={@id} class="block text-gray-600 dark:text-gray-300">
      {@lead}
      <%= for {example, n} <- Enum.with_index(@examples) do %>
        <span :if={n > 0}>, </span>
        <.link
          navigate={"/search?exchange_id=#{example.id}"}
          data-workbench-open={"exchange:#{example.id}"}
          data-place={"exchange:#{example.id}"}
          title={"Open " <> @what}
          class="text-blue-700 underline decoration-dotted underline-offset-2 hover:decoration-solid dark:text-blue-300"
        >
          {exchange_time(example.at, @timezone)}<.icon
            name="hero-arrow-top-right-on-square"
            class="ml-0.5 h-3 w-3 align-[-1px]"
          />
        </.link>
      <% end %>
      <span :if={@total && @total > length(@examples)}>
        and {@total - length(@examples)} more
      </span>
    </span>
    """
  end

  # In the user's timezone, as the exchange's own tab shows it.
  defp exchange_time(nil, _timezone), do: "exchange"
  defp exchange_time(at, timezone), do: FormatHelpers.format_timestamp(at, timezone)

  # What Ask the assistant puts in its box for a drifting row: what the
  # check found and the exchanges, which the assistant's tools read by id.
  defp traffic_question(name, side, operation) do
    statuses =
      for {status, count} <- operation.statuses do
        ids = operation |> Map.get(:status_examples, %{}) |> Map.get(status, []) |> ids()
        "status #{status} (#{count}×, not listed#{ids})"
      end

    bodies =
      for {label, check} <- [request: operation.request_body, response: operation.response_body],
          check.failed > 0 do
        errors =
          check
          |> Map.get(:refused, [])
          |> Enum.map_join("; ", &"#{&1.id}: #{&1.error}")

        "#{check.failed} of #{check.checked} #{label} bodies refused by the schema (#{errors})"
      end

    "API definition #{name}, #{operation.method} #{operation.path}: the traffic check of the " <>
      "#{if(side == :live, do: "released", else: "saved")} document found " <>
      Enum.join(statuses ++ bodies, "; ") <>
      ". Read those exchanges, explain what differs from the definition, and propose a fix."
  end

  defp ids([]), do: ""
  defp ids(examples), do: "; exchanges " <> Enum.map_join(examples, ", ", & &1.id)

  defp traffic_summary(%{read: 0, window_phrase: window}),
    do: "No request to the definition's hosts recorded #{window}."

  defp traffic_summary(traffic) do
    drifting = Enum.count(traffic.operations, & &1.drift?)

    [
      "#{format_count(traffic.read)} #{plural(traffic.read, "request")} " <>
        traffic.window_phrase <>
        if(traffic.read >= traffic.limit,
          do: " (the newest #{format_count(traffic.limit)})",
          else: ""
        ),
      "#{length(traffic.operations)} #{plural(length(traffic.operations), "operation")} seen, " <>
        "#{drifting} with drift",
      traffic.outside_base > 0 && "#{traffic.outside_base} outside the base path, left out"
    ]
    |> Enum.filter(& &1)
    |> Enum.join("; ")
    |> Kernel.<>(".")
  end

  defp format_count(n) when n >= 1000,
    do: "#{div(n, 1000)},#{n |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")}"

  defp format_count(n), do: Integer.to_string(n)

  attr :row, :map, required: true
  attr :index, :integer, required: true
  attr :open, :boolean, required: true
  attr :all_facts, :boolean, required: true
  attr :examples, :list, default: [], doc: "its examples (`ApiExamples.Listing` rows)"
  attr :tenant_id, :string, required: true
  attr :can_write?, :boolean, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  # One operation: a line that says what it is and whether it drifts, and,
  # opened, its pipelines and the facts that differ (all of them on
  # request).
  defp operation_row(assigns) do
    id = operation_dom_id(assigns.dom_prefix, assigns.index)
    {differ, same} = Enum.split_with(assigns.row.facts, &(&1.status != :same))
    facts = if assigns.all_facts, do: assigns.row.facts, else: differ

    assigns = assign(assigns, id: id, differ: differ, same: same, facts: facts)

    ~H"""
    <div class="flex items-center gap-2 px-3 py-1.5">
      <button
        type="button"
        id={@id <> "-toggle"}
        phx-click="toggle_operation"
        phx-value-operation={@row.operation.key}
        phx-target={@myself}
        aria-expanded={to_string(@open)}
        class="flex min-w-0 flex-1 items-center gap-2 text-left"
      >
        <.disclosure_chevron open={@open} size={:sm} spin={false} class="shrink-0 text-gray-400" />
        <.method_pill method={@row.operation.method} />
        <span class="font-mono text-gray-900 dark:text-white truncate">
          {@row.operation.path}
        </span>
        <span
          :if={@row.operation.operation_id || @row.operation.summary}
          class="text-xs text-gray-500 dark:text-gray-300 truncate"
        >
          {@row.operation.operation_id || @row.operation.summary}
        </span>
      </button>
      <button
        :if={@row.link.kind == :not_implemented and @can_write?}
        type="button"
        id={@id <> "-create-pipeline"}
        phx-click="create_pipeline"
        phx-value-operation={@row.operation.key}
        phx-target={@myself}
        class="alternera-btn alternera-btn-primary alternera-btn-xs shrink-0"
      >
        <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Create pipeline
      </button>
      <.kind_pill id={@id <> "-kind"} kind={@row.link.kind} />
      <.examples_pill
        :if={@examples != []}
        id={@id <> "-examples"}
        count={length(@examples)}
        title="Its examples: open the line to Try them"
      />
      <.drift_pill id={@id <> "-drift"} row={@row} />
    </div>

    <div :if={@open} id={@id <> "-details"} class="space-y-2 px-3 pb-3 pl-9">
      <div :if={@row.link.chain != []} class="flex flex-wrap items-center gap-1 text-xs">
        <span class="text-gray-500 dark:text-gray-300">Pipelines</span>
        <%= for {pipeline, position} <- Enum.with_index(@row.link.chain) do %>
          <.icon :if={position > 0} name="hero-chevron-right" class="w-3 h-3 text-gray-400" />
          <button
            type="button"
            id={@id <> "-pipeline-#{position}"}
            phx-click="open_pipeline"
            phx-value-id={pipeline.id}
            phx-target={@myself}
            title={
              if @row.link.endpoint && pipeline.id == @row.link.endpoint.id,
                do: "The endpoint: its Implementation answers",
                else: "Continues to the next pipeline"
            }
            class="text-blue-700 dark:text-blue-300 hover:underline"
          >
            {pipeline.name}
          </button>
        <% end %>
      </div>

      <ul
        :if={@row.link.reasons != []}
        id={@id <> "-reasons"}
        class="list-disc pl-5 text-xs text-gray-600 dark:text-gray-300"
      >
        <li :for={reason <- @row.link.reasons}>{reason}</li>
      </ul>

      <p :if={@row.link.kind == :not_implemented} class="text-xs text-gray-600 dark:text-gray-300">
        No pipeline answers it.
      </p>

      <div :if={@examples != []} id={@id <> "-example-rows"} class="space-y-1">
        <p class="text-xs font-medium text-gray-700 dark:text-gray-200">Examples</p>
        <.example_rows
          id={@id <> "-example-table"}
          rows={@examples}
          tenant_id={@tenant_id}
          operation?={false}
          can_write?={false}
          can_move?={@can_write?}
          myself={@myself}
        />
      </div>

      <div :if={@facts != []} class="overflow-x-auto">
        <.fact_table id={@id <> "-facts"} facts={@facts} />
      </div>

      <p :if={@row.facts != [] and @differ == []} class="text-xs text-gray-600 dark:text-gray-300">
        The definition and the pipeline agree on every fact.
      </p>

      <button
        :if={@same != []}
        type="button"
        id={@id <> "-all-facts"}
        phx-click="toggle_facts"
        phx-value-operation={@row.operation.key}
        phx-target={@myself}
        class="text-xs text-blue-700 dark:text-blue-300 hover:underline"
      >
        {if @all_facts,
          do: "Hide the facts that agree",
          else: "Show the #{length(@same)} facts that agree"}
      </button>
    </div>
    """
  end

  # ---- Document ----

  attr :state, :map, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true
  attr :uploads, :map, required: true

  defp document(assigns) do
    ~H"""
    <div id={@dom_prefix <> "api-definition-document"} class="flex flex-1 flex-col gap-3">
      <.callout
        :if={@state.inferred}
        id={@dom_prefix <> "api-definition-inferred"}
        kind={:info}
        size={:sm}
      >
        <:title>Inferred from traffic, not saved yet</:title>
        {inferred_text(@state.inferred, @state.definition.namespace)}
      </.callout>
      <div class="flex flex-wrap items-center gap-2 shrink-0">
        <.form
          :if={@state.can_write?}
          for={%{}}
          as={:reimport}
          id={@dom_prefix <> "api-definition-reimport-form"}
          phx-change="reimport_validate"
          phx-submit="reimport"
          phx-target={@myself}
          class="flex flex-wrap items-center gap-2"
        >
          <%!-- The browser's own file input says "Choose File No file
               chosen" in plain text that does not look like a control: it
               is hidden, and a button-styled label opens it. Re-import
               shows once a file is chosen. --%>
          <.live_file_input upload={@uploads.openapi} class="hidden" />
          <label
            :if={@uploads.openapi.entries == []}
            for={@uploads.openapi.ref}
            id={@dom_prefix <> "api-definition-reimport-choose"}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs cursor-pointer"
          >
            <.icon name="hero-arrow-up-tray" class="w-3.5 h-3.5 mr-1" /> Re-import from a file…
          </label>
          <span
            :for={entry <- @uploads.openapi.entries}
            id={@dom_prefix <> "api-definition-reimport-file"}
            class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-200"
          >
            <.icon name="hero-document" class="w-3.5 h-3.5 text-gray-400" />
            <span class="font-mono">{entry.client_name}</span>
            <button
              type="button"
              phx-click="reimport_cancel"
              phx-value-ref={entry.ref}
              phx-target={@myself}
              aria-label="Choose another file"
              title="Choose another file"
              class="alternera-icon-btn"
            >
              <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
            </button>
          </span>
          <button
            :if={@uploads.openapi.entries != []}
            type="submit"
            id={@dom_prefix <> "api-definition-reimport"}
            data-confirm={
              if @state.document != @state.saved_document,
                do: "Re-import replaces the document; your unsaved edits to it are lost."
            }
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
          >
            Re-import
          </button>
        </.form>
        <span class="flex-1"></span>
        <button
          type="button"
          id={@dom_prefix <> "api-definition-download-button"}
          phx-click="download"
          phx-target={@myself}
          title="The saved document as YAML, its schemas written back under components.schemas"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <.icon name="hero-arrow-down-tray" class="w-3.5 h-3.5 mr-1" /> Download
        </button>
      </div>

      <.callout
        :if={@state.reimport_error}
        id={@dom_prefix <> "api-definition-reimport-error"}
        kind={:error}
        size={:sm}
      >
        {@state.reimport_error}
      </.callout>

      <.callout
        :if={@state.reimport}
        id={@dom_prefix <> "api-definition-reimport-result"}
        kind={ApiDefinitionForm.import_result_kind(@state.reimport)}
        size={:sm}
      >
        <:title>Re-imported</:title>
        <ApiDefinitionForm.import_summary
          id={@dom_prefix <> "api-definition-reimport-summary"}
          result={@state.reimport}
        />
      </.callout>

      <.callout
        :if={@state.added}
        id={@dom_prefix <> "api-definition-added"}
        kind={:info}
        size={:sm}
      >
        <:title>
          {if from = Map.get(@state.added, :from) || Map.get(@state.added, :pipeline),
            do: "Added from " <> from,
            else: "Added from the recorded traffic"}
        </:title>
        <span class="font-mono">{Enum.join(@state.added.keys, ", ")}</span>
        is in the document below, not saved yet: look it over, then Save.
        <span :if={Map.get(@state.added, :used, 0) > 0}>
          What the pipeline does not state was filled from {Map.get(@state.added, :used)} recorded {if(
            Map.get(@state.added, :used) == 1,
            do: "request",
            else: "requests"
          )}: statuses, content types and query names. Body schemas come from the pipeline's Validate JSON steps.
        </span>
        <span :if={Map.get(@state.added, :unread)}>
          The recorded traffic could not be read, so only what the pipeline states was added.
        </span>
      </.callout>

      <.form
        for={%{}}
        as={:document_form}
        id={@dom_prefix <> "api-definition-document-form"}
        phx-change="document_change"
        phx-submit="save"
        phx-target={@myself}
        class="flex flex-1 flex-col"
      >
        <div class="flex flex-wrap items-center justify-between gap-2">
          <label
            id={@dom_prefix <> "api-definition-document-label"}
            for={@dom_prefix <> "api-definition-document-text"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-200"
          >
            OpenAPI document (YAML)
          </label>
          <div class="flex items-center gap-1">
            <SchemaForm.format_button
              :if={@state.can_write?}
              id={@dom_prefix <> "api-definition-document-format"}
              textarea={@dom_prefix <> "api-definition-document-text"}
              title="Format the document's YAML, comments kept"
            />
            <EditorFind.editor_find
              id={@dom_prefix <> "api-definition-document-find"}
              target_id={@dom_prefix <> "api-definition-document-text"}
              placeholder="Find in document"
            />
          </div>
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Kept as written, comments included; JSON pasted in is turned into YAML. Schemas are referred to as <code class="font-mono">{"$ref: registry:<name>"}</code>; Download writes them back as components.
        </p>
        <%!-- data-paste-json: JSON pasted in goes to "convert_json" and
          comes back as YAML; YAML that does not read is marked as it is
          typed ("lua_editor:diagnostics"). --%>
        <div
          id={@dom_prefix <> "api-definition-document-cm"}
          class="mt-2 min-h-64 flex-1 basis-0"
          phx-update="ignore"
        >
        </div>
        <textarea
          id={@dom_prefix <> "api-definition-document-text"}
          name="document"
          rows="20"
          spellcheck="false"
          phx-hook="LuaEditor"
          data-language="yaml"
          data-fields={
            Jason.encode!(%{
              dependencies: Map.get(@state, :dependency_choices, []),
              schemas: Map.get(@state, :schema_names, [])
            })
          }
          data-paste-json="convert_json"
          data-format-yaml="format_yaml"
          data-format-error={@dom_prefix <> "api-definition-document-format-error"}
          data-format-changed={@dom_prefix <> "api-definition-document-format-changed"}
          data-format-too-large={@dom_prefix <> "api-definition-document-format-too-large"}
          data-format-failed={@dom_prefix <> "api-definition-document-format-failed"}
          data-find="true"
          data-editor-parent={@dom_prefix <> "api-definition-document-cm"}
          data-editor-src={~p"/assets/js/lua_editor.js"}
          data-labelled-by={@dom_prefix <> "api-definition-document-label"}
          data-read-only={to_string(not @state.can_write?)}
          data-fill="true"
          class={[
            "alternera-input mt-2 block w-full font-mono text-xs",
            document_messages(@state.field_errors) != [] && "alternera-input-error"
          ]}
        >{Phoenix.HTML.Form.normalize_value("textarea", @state.document)}</textarea>
        <SchemaForm.format_notes prefix={@dom_prefix <> "api-definition-document"} />
        <.error :for={message <- document_messages(@state.field_errors)}>{message}</.error>
      </.form>
    </div>
    """
  end
end
