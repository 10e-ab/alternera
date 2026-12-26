defmodule AlterneraWeb.PipelinesLive.Editor do
  @moduledoc """
  The pipeline editor, the flow's Parallel and Text layouts
  (`PipelinesLive.FlowParallel`, `embedded: true`) on the flow page
  (`PipelinesLive.Flow`) and in the Workbench's flow tab
  (`AlterneraWeb.Workbench.PipelineFlowItem`). Its messages to its
  LiveView process are the host's to handle; both hosts hand them to
  `AlterneraWeb.Live.Shared.PipelineEditorHost` (`FlowParallel.message/3`). A new pipeline's host
  may name the draft session to join (`new_document_id`, `"new:<uuid>"`),
  so the editor drawn again later finds its draft.

  The match fields (name, description, host pattern,
  priority, enabled, deadline, labels, conditions) and the pipeline's
  steps (`Pipelines.Flow`): four sections, top to bottom, **Before**,
  **Implementation**, **After** and **On error**, each a tree of steps and
  containers (`Pipelines.Node`) under a heading with a one-line note and
  its own **Add step...** picker (`add_step[<section>]`).

  Where the parts are described:

    * the Parameters and Context panels and the nesting lists:
      `Editor.Panels`; the preview's Context group: `Editor.PreviewFields`;
    * the sections, the tree, its pickers, folds and containers:
      `Editor.Sections`, the tree's state `PipelinesLive.EditorTree`;
    * a node's card and a step's plugin editor: `Editor.NodeCard`;
    * the Connected Exchange box: `Editor.Layout`;
    * steps that reach outside the proxy, Run and the upstream call:
      `Editor.Events`;
    * what Save writes: `Editor.Save`;
    * the preview's exchange and its runs, the steps' saved outputs:
      `Editor.PreviewRuntime`;
    * editing together, the editor as a participant of the editing session:
      `Editor.SessionBridge`;
    * the text mode (`text_mode`, the flow's Text layout): the pipeline as
      YAML in place of the fields and cards, `Editor.TextMode`.

  The editor itself keeps the LiveComponent's callbacks (`update/2`,
  `handle_event/3`, which hands the events to `Editor.Events`,
  `handle_async/3`) and `render/1`, whose parts are function components
  (`Editor.Heading`, `Editor.DetailsColumn`, `Editor.PreviewColumn`).
  """
  use AlterneraWeb, :live_component
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Editing.RenamePlan
  alias Alternera.Editing.StepRename
  alias Alternera.Pipelines
  alias Alternera.Pipelines.ApiDefinitions.StepSettings
  alias Alternera.Pipelines.CallAnswers
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.ConfiguredBy
  alias Alternera.Pipelines.ContextRefs
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.PathLabel
  alias Alternera.Pipelines.PathParams
  alias Alternera.Pipelines.PreviewInputs
  alias Alternera.Pipelines.PreviewUpstream
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Responses
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Pipelines.SchemaRegistry.Fields
  alias Alternera.Pipelines.SharedNames
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Pipelines.StepEditing
  alias Alternera.Pipelines.StoreRefs
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.VarRefs
  alias Alternera.Settings
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.EditingFeedback
  alias AlterneraWeb.NotificationHelpers
  alias AlterneraWeb.PipelinesLive.EditingPanels
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.PipelinesLive.Editor.DetailsColumn
  alias AlterneraWeb.PipelinesLive.Editor.Draft
  alias AlterneraWeb.PipelinesLive.Editor.Events
  alias AlterneraWeb.PipelinesLive.Editor.Heading
  alias AlterneraWeb.PipelinesLive.Editor.Layout
  alias AlterneraWeb.PipelinesLive.Editor.PreviewColumn
  alias AlterneraWeb.PipelinesLive.Editor.PreviewFields
  alias AlterneraWeb.PipelinesLive.Editor.PreviewRuntime
  alias AlterneraWeb.PipelinesLive.Editor.Save
  alias AlterneraWeb.PipelinesLive.Editor.Sections
  alias AlterneraWeb.PipelinesLive.Editor.SessionBridge
  alias AlterneraWeb.PipelinesLive.Editor.TextMode
  alias AlterneraWeb.PipelinesLive.EditorTree
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.LoopPipeline
  alias AlterneraWeb.PipelinesLive.OtherPipelines
  alias AlterneraWeb.PipelinesLive.PreviewPanel
  alias AlterneraWeb.PipelinesLive.RenameWizard
  alias AlterneraWeb.PipelinesLive.ReplayPicker
  alias AlterneraWeb.PipelinesLive.TestsPanel
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench.ApiDefinitionItem

  # What a read-only editor still answers: the history panel and the
  # preview are reads (the preview sends and writes nothing), and so are
  # where this participant is in the editing session, and *Start editing*
  # (which checks for itself that it may). A watcher points and has a
  # caret too, and gets back the folds its browser remembers, and folds a
  # section, a card or a part, which changes only what this page shows (a
  # revision in the flow's History is read only too). The Tests
  # panel's events (`TestsPanel.events/0`) run the draft without storing
  # anything, or write tests, which takes the test role and not the
  # pipeline one: they check it themselves.
  @read_only_events ~w(close_history run_preview set_preview_source refresh_last_match
    toggle_tests tests_run_all tests_run tests_accept tests_delete save_pipeline_test
    tests_run_saved tests_toggle_history tests_show_version tests_toggle_auto
    tests_schedule_edit tests_schedule_change tests_schedule_save tests_schedule_toggle
    tests_schedule_cancel tests_schedule_remove
    preview_sampling
    preview_full_body preview_inputs_change preview_inputs_reset preview_context_add
    preview_context_remove editing_focus editing_blur
    editing_cursor editing_start_editing toggle_change_diff toggle_activity_all
    editing_mark_seen editing_mark_open restore_folds pipeline_text_open
    toggle_section_collapsed toggle_step_collapsed toggle_part_collapsed
    toggle_otherwise_collapsed fold_section reveal_node)

  # Events that change nothing the editing session holds: reads, the
  # page's own folding, buffers that are not the pipeline yet, the step
  # outputs (written on the stored pipeline, not the draft), and Save and
  # the session's own buttons, which talk to the session themselves.
  @unsynced_events @read_only_events ++
                     ~w(save update_new_label set_exchange_id_input pipeline_text_suggest
                        run_step forget_step_output use_recorded_call
                        editing_confirm_resolve editing_take_theirs editing_overwrite
                        editing_discard_ask editing_discard_cancel editing_discard
                        editing_discard_close) ++ RenameWizard.events()

  # No value typed over a recorded input (`Pipelines.PreviewInputs`).
  @no_input_edits %{start: %{}, inner: %{}}

  @doc "No value typed over a recorded input: the preview's input edits at rest."
  def no_input_edits, do: @no_input_edits

  @doc """
  Logs `message` at `level` from this module (`Logger.log/2`). The
  editor's events (`Editor.Events`), its save (`Editor.Save`), its
  session participant (`Editor.SessionBridge`) and its preview
  (`Editor.PreviewRuntime`) log through here, so a level set for the
  editor, as its tests set one, covers them as it did when they were the
  editor's own clauses.
  """
  def log(level, message), do: Logger.log(level, message)

  @doc """
  Called by a For each's editor for **Make it a pipeline** (`LoopPipeline`):
  `assigns` are its own, as for `notify_step_settings_changed/2`.
  """
  @spec request_loop_pipeline(map()) :: :ok
  def request_loop_pipeline(%{notify: notify, node_key: key}) do
    send_update(notify, %{make_loop_pipeline: key})
    :ok
  end

  @doc "A step editor's new settings: `Alternera.Plugin.Editor.notify_step_settings_changed/2`."
  @spec notify_step_settings_changed(map(), map()) :: :ok
  defdelegate notify_step_settings_changed(assigns, settings), to: Alternera.Plugin.Editor

  @doc """
  Convert list to map for UI editing
  """
  def list_to_map_for_ui(nil), do: %{}
  def list_to_map_for_ui([]), do: %{}

  def list_to_map_for_ui(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.into(%{}, fn {item, idx} -> {"item_#{idx}", item} end)
  end

  def list_to_map_for_ui(map) when is_map(map), do: map

  # The lists of a pipeline that hold steps.
  @step_lists [:before, :implementation, :after, :on_error]

  @doc """
  `name_hints` with what `pipeline` itself names, in the form `NameHints`
  gives header names: its path template's parameters (`:path`, the From
  pickers' `path` kind, `LocationPicker.hints/2`, and `${path.<name>}`),
  its declared context names (`:context`) and its declared parameters
  (`:input`, `${input.<name>}`, `TemplateSuggestions`), and the
  variables its steps write (`:vars`, `Draft.var_hints/1`, which
  `Sections` works out again from the sections being edited), and the
  inner parameters of the wrappers around it (`:outer`, the names
  `outer_names/2` gave, worked out once by the caller), the names an
  Outer pipeline parameter target may write. The flow's step editor adds
  them the same way, for the pipeline the step is in.
  """
  def with_path_hints(name_hints, pipeline, outer \\ []) do
    names =
      pipeline
      |> Map.get(:conditions)
      |> Save.convert_map_to_list()
      |> PathParams.names()

    context = pipeline |> Map.get(:context) |> List.wrap() |> Draft.context_names()
    inputs = pipeline |> Map.get(:parameters) |> Draft.input_names()

    (name_hints || %{})
    |> Map.put(:path, Enum.map(names, &{&1, nil}))
    # The declared parameters, which a template reads as `${input.<name>}`
    # (`TemplateSuggestions`).
    |> Map.put(:input, Enum.map(inputs, &{&1, nil}))
    # The declared context names, the To place Context's suggestions; none
    # leaves the place out of the To pickers (`LocationPicker`).
    |> Map.put(:context, Enum.map(context, &{&1, nil}))
    |> Map.put(:vars, pipeline |> Map.take(@step_lists) |> Draft.var_hints())
    |> Map.put(:outer, Enum.map(outer, &{&1, nil}))
  end

  @doc """
  `name_hints` with the fields the schemas of `pipeline`'s json parameters
  declare (`:input_fields`, `{"<name>.<field>", type}`,
  `SchemaRegistry.Fields`), which a template reads as
  `${input.<name>.<field>}`; a registry name is read with `lookup`
  (`SchemaRegistry.lookup/2`, which reads only the names asked for). A
  caller works it out when the pipeline changes, not per render, where it
  can.
  """
  @spec with_input_fields(map() | nil, map() | nil, Closure.lookup()) :: map()
  def with_input_fields(name_hints, pipeline, lookup),
    do: Map.put(name_hints || %{}, :input_fields, input_fields(pipeline, lookup))

  @doc "The `:input_fields` of `with_input_fields/3` alone."
  @spec input_fields(map() | nil, Closure.lookup()) :: [{String.t(), String.t() | nil}]
  def input_fields(pipeline, lookup) do
    for row <- pipeline |> Kernel.||(%{}) |> Map.get(:parameters) |> Draft.parameter_rows(),
        row["type"] == "json",
        name = String.trim(row["name"]),
        CallInputs.name?(name),
        schema = Declarations.schema_of(row),
        {path, type} <- Fields.of(schema, lookup),
        uniq: true,
        do: {"#{name}.#{path}", type}
  end

  @doc """
  The inner parameters the pipelines among `others` that can wrap
  `pipeline` declare (`Nesting.wrappers/2`), once each: a walk over every
  pipeline, so a caller works it out when they are read, not per render.
  """
  @spec outer_names(map() | nil, [map()]) :: [String.t()]
  def outer_names(nil, _others), do: []
  def outer_names(_pipeline, []), do: []

  def outer_names(pipeline, others) do
    pipeline
    |> Nesting.wrappers(others)
    |> Enum.flat_map(&Declarations.names(&1.parameters))
    |> Enum.uniq()
  end

  # A message of the editing session, forwarded by the host (the Pipelines
  # page, or the Workbench's pipeline tab, `Live.Shared.PipelineEditorHost`):
  # the session sends to the host's process.
  @impl true
  def update(%{editing_message: message}, socket) do
    before = socket.assigns[:editing] && socket.assigns.editing.doc

    {:ok,
     socket
     |> SessionBridge.on_session_message(message)
     |> TextMode.after_session_message(message, before)
     |> assign_api_definitions()}
  end

  # A folded header's note has been shown long enough (`SessionBridge`'s
  # `@note_ms`); a newer note in its place stays.
  def update(%{editing_note_expired: {region, id}}, socket) do
    notes =
      case socket.assigns.editing_notes do
        %{^region => %{id: ^id}} = notes -> Map.delete(notes, region)
        notes -> notes
      end

    {:ok, assign(socket, :editing_notes, notes)}
  end

  # Another pipeline of the tenant saved or deleted, handed on by the host
  # (`OtherPipelines`): the lists read from the other pipelines are read
  # again a moment later, once for all the changes in between.
  def update(%{other_pipelines_changed: ids}, socket) do
    own_id = socket.assigns[:pipeline] && socket.assigns.pipeline.id
    {:ok, OtherPipelines.note(socket, ids, own_id)}
  end

  def update(%{refresh_other_pipelines: true}, socket) do
    socket = OtherPipelines.refreshed(socket)

    if Map.has_key?(socket.assigns, :call_targets) and connected?(socket),
      do: {:ok, assign_other_pipelines(socket)},
      else: {:ok, socket}
  end

  # Auto-test's debounced run (`TestsPanel.draft_changed/1`).
  def update(%{tests_auto_due: token}, socket),
    do: {:ok, TestsPanel.auto_due(socket, token)}

  # A staleness check or an update verdict changed the tests' pending
  # updates (spec 067 S7): the Tests panel's Update pills read them again.
  def update(%{tests_updates_changed: true}, socket),
    do: {:ok, TestsPanel.reload_updates(socket)}

  # A test of this pipeline was saved elsewhere (the pipeline test editor's
  # Workbench tab): the Tests panel lists them again.
  def update(%{tests_changed: true}, socket), do: {:ok, TestsPanel.reload(socket)}

  # A step editor's change (`notify_step_settings_changed/2`). A key the
  # tree no longer has (the step was removed in between) changes nothing.
  def update(%{step_settings_changed: {key, settings}}, socket) do
    sections = socket.assigns.sections

    cond do
      socket.assigns.read_only ->
        Logger.warning("PipelinesLive.Editor ignored a step change: the editor is read-only")
        {:ok, socket}

      match?({:ok, %{kind: :step}, _list, _index}, EditorTree.find(sections, key)) ->
        {:ok, step, _list, _index} = EditorTree.find(sections, key)
        settings = Draft.strip_direction(step.plugin, settings)

        sections =
          sections
          |> EditorTree.update_node(key, &Map.put(&1, :settings, settings))
          |> with_renamed_outputs(sections, step, settings)
          |> with_renamed_writes(sections, step, settings)

        {:ok,
         socket
         |> put_sections(sections)
         |> SessionBridge.sync_session()
         |> PreviewRuntime.draft_changed()}

      true ->
        Logger.warning("PipelinesLive.Editor ignored a change to step #{key}: no such step")
        {:ok, socket}
    end
  end

  # Apply to steps… in a Configuration step's review of a changed step
  # default (`ConfigurationEditor.StepDefaultsReview`): per step id, its new
  # On error and timeout, into the draft as any other edit.
  def update(%{apply_step_defaults: changes}, socket) when is_map(changes) do
    if socket.assigns.read_only do
      Logger.warning("PipelinesLive.Editor ignored step defaults: the editor is read-only")
      {:ok, socket}
    else
      sections =
        EditorTree.map_lists(socket.assigns.sections, fn _list, nodes ->
          Enum.map(nodes, fn
            %{kind: :step, step_id: id} = node when is_map_key(changes, id) ->
              Enum.reduce(changes[id], node, &put_step_default/2)

            node ->
              node
          end)
        end)

      {:ok,
       socket
       |> put_sections(sections)
       |> SessionBridge.sync_session()
       |> PreviewRuntime.draft_changed()}
    end
  end

  # Make it a pipeline on a For each (`LoopPipeline`). The private pipeline
  # is saved now; the step's change goes into the draft as any other.
  def update(%{make_loop_pipeline: key}, socket) do
    sections = socket.assigns.sections

    with false <- socket.assigns.read_only,
         {:ok, %{kind: :step} = node, _list, _index} <- EditorTree.find(sections, key),
         true <- EditorTree.inline_loop?(node) do
      {:ok, make_loop_pipeline(socket, node)}
    else
      _no_such_loop ->
        Logger.warning("PipelinesLive.Editor ignored Make it a pipeline on #{key}")
        {:ok, socket}
    end
  end

  # A Script step editor's "Generate from step input"
  # (`Plugin.Editor.request_step_input/3`).
  def update(%{step_input_requested: {key, step_editor, mode, source}}, socket) do
    sections = socket.assigns.sections

    found =
      if socket.assigns.read_only, do: :read_only, else: starter_step(sections, key)

    case found do
      :read_only ->
        Logger.warning("PipelinesLive.Editor ignored a starter request: the editor is read-only")
        {:ok, socket}

      {:ok, %{settings: settings}} ->
        case PreviewRuntime.step_input_starter(socket, sections, key, mode, source) do
          {:ok, starter} ->
            send_update(step_editor, %{generate_note: nil})

            sections =
              EditorTree.update_node(sections, key, fn step ->
                step
                |> Map.put(:settings, with_starter_settings(settings, starter))
                |> Map.put(:generated, starter.source)
              end)

            {:ok,
             socket
             |> put_sections(sections)
             |> SessionBridge.sync_session()
             |> PreviewRuntime.draft_changed()}

          {:none, why} ->
            Logger.info("PipelinesLive.Editor: no starter for step #{key}: #{why}")
            send_update(step_editor, %{generate_note: "No body before this step: #{why}."})
            {:ok, socket}
        end

      _other ->
        Logger.warning(
          "PipelinesLive.Editor ignored a starter request for step #{key}: it has none"
        )

        {:ok, socket}
    end
  end

  # The page rendered the editor again with the pipeline it opened on (a
  # patch that changed `preview_choice`): the unsaved edits stay, only the other
  # assigns and the preview's exchange follow.
  def update(%{pipeline: given} = assigns, %{assigns: %{given_pipeline: given}} = socket),
    do: {:ok, follow_assigns(socket, assigns)}

  # The same pipeline as saved since, which the flow hands on as it
  # follows every save (`FlowState.follow_saved/4`). In its editing
  # session the editor shows the session's draft, and the session reports
  # the save (a clean draft takes it, one with unsaved edits is diverged:
  # Take theirs or Overwrite), so the form is not read again from it.
  def update(
        %{pipeline: %{id: id} = given} = assigns,
        %{assigns: %{given_pipeline: %{id: id}, editing: %{}}} = socket
      )
      when not is_nil(id) do
    {:ok, socket |> assign(:given_pipeline, given) |> follow_assigns(assigns)}
  end

  def update(%{pipeline: given} = assigns, socket) do
    pipeline = given

    pipeline =
      %{
        pipeline
        | conditions: list_to_map_for_ui(pipeline.conditions),
          labels: pipeline.labels || %{}
      }
      |> Map.put(:parameters, Draft.parameter_rows(Map.get(pipeline, :parameters)))
      |> Map.put(:context, Draft.context_rows(Map.get(pipeline, :context)))

    changeset = Save.build_changeset(pipeline)
    socket_tenant_id = assigns[:tenant_id] || socket.assigns[:tenant_id]

    socket =
      socket
      |> assign(assigns)
      |> assign_dom_prefix()
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:read_only_note, fn -> nil end)
      # The flow's Parallel layout (`FlowParallel`): its tabs hold the flow,
      # History and Tests, and it folds a column per tab.
      |> assign_new(:embedded, fn -> false end)
      # The flow's Send request in the heading line, `%{id, target, picker, current_user}`
      # from `FlowParallelEditor` (`picker`: its chooser while open,
      # `PipelinesLive.ReplayPicker`); nil where the flow offers none.
      |> assign_new(:send_request, fn -> nil end)
      # The Workbench tab the editor is drawn in (`notify_host/2`); nil on a page.
      |> assign_new(:host_tag, fn -> nil end)
      # The Workbench's title row draws who is in the draft (unsplit), so
      # the heading keeps its own for fullscreen.
      |> assign_new(:presence_in_frame?, fn -> false end)
      |> assign_new(:force_collapsed, fn -> "" end)
      # The flow's Text layout: the pipeline as YAML in place of the
      # fields and cards (`Editor.TextMode`).
      |> assign_new(:text_mode, fn -> false end)
      |> assign_new(:diff_marks, fn -> %{steps: %{}, sections: []} end)
      |> assign(:read_only_access, Map.get(assigns, :read_only, false))
      |> assign(:pipeline, pipeline)
      |> assign_input_fields(false)
      |> assign(:sections, EditorTree.from_pipeline(pipeline, &Draft.stored_skipped/3))
      |> assign(:site, read_site(socket_tenant_id, pipeline))
      |> assign(:step_errors, %{})
      |> assign(:form, to_form(changeset))
      |> assign(:form_params, %{})
      |> assign(:form_error, nil)
      |> assign(:parameter_errors, [])
      |> assign(:context_errors, [])
      |> assign(:condition_types, ConditionEditor.match_types())
      |> assign_new(:client_options, fn ->
        ClientCondition.options(assigns[:tenant_id], assigns[:current_user])
      end)
      # The access block's fields (`Editor.AccessFields`): the clients
      # they offer.
      |> assign_new(:access_roster, fn ->
        AccessFields.roster(socket_tenant_id, assigns[:current_user])
      end)
      # Whether the saved block is the one clients meet (`Releases.live_access/1`).
      |> assign(:access_live, access_live(given))
      |> assign_new(:granted_clients, fn ->
        Client.granted_clients(socket_tenant_id)
      end)
      |> assign_new(:show_history, fn -> false end)
      |> TestsPanel.init()
      |> assign_new(:collapsed_sections, fn assigns ->
        Draft.empty_section_names(assigns.sections)
      end)
      |> assign(:given_pipeline, given)
      |> assign(:linked_exchange_id, Map.get(pipeline, :source_exchange_id))
      |> assign(:exchange_id_input, "")
      |> assign_new(:preview_choice, fn -> nil end)
      |> assign_new(:opened_from_exchange_id, fn -> nil end)
      |> assign_new(:reveal_step, fn -> nil end)
      |> assign_new(:revealed_step, fn -> nil end)
      |> assign_new(:running, fn -> nil end)
      |> assign_new(:preview_running, fn -> false end)
      |> assign_new(:preview_stale, fn -> false end)
      |> assign_new(:preview_failed, fn -> false end)
      |> assign_new(:preview_stale_full, fn -> false end)
      |> assign_new(:preview_generation, fn -> 0 end)
      # The variables other pipelines gave this one on the previewed
      # exchange (`Pipelines.PreviewInputs`), and the values typed over
      # them, for this editor session only.
      |> assign_new(:preview_inputs, fn -> PreviewInputs.none() end)
      |> assign_new(:preview_input_edits, fn -> @no_input_edits end)
      # The preview of a pipeline another calls (spec 059 FR-009): a field
      # per parameter (`PreviewInputs.load_parameters/4`), the declaration
      # they were read for, the values typed over them, and "Run as a
      # call" as the user set it (nil: on when the pipeline declares).
      |> assign_new(:preview_parameters, fn -> [] end)
      |> assign_new(:preview_parameters_for, fn -> nil end)
      |> assign_new(:preview_parameter_edits, fn -> %{} end)
      |> assign_new(:preview_as_call, fn -> nil end)
      # The drafts of the pipelines it calls open beside it in the
      # Workbench (`SessionBridge.tell_draft/1`); none on the flow page.
      |> assign_new(:called_drafts, fn -> %{} end)
      # The preview's Context group (spec 063): nil until the user edits
      # it (the rows are then worked out from the wrappers), else the rows.
      |> assign_new(:preview_context, fn -> nil end)
      |> assign_new(:response_paths_cache, fn -> nil end)
      # Sampling a large response body while editing, for this editor
      # session only (`Pipelines.BodySample`); `preview_full` while the
      # result shown is a run on the full body.
      |> assign_new(:preview_sampling, fn -> PreviewRuntime.default_sampling() end)
      |> assign_new(:preview_full, fn -> false end)
      |> assign_new(:preview_large, fn -> false end)
      |> assign_new(:run_error, fn -> nil end)
      # An upstream call made before the pipeline is stored, held here
      # until Create saves it (`ApiActions.call_upstream/2`).
      |> assign_new(:unsaved_outputs, fn -> %{} end)
      |> assign(:step_outputs, PreviewRuntime.read_step_outputs(pipeline, assigns, socket))
      |> assign_call_targets()
      |> assign_new(:nesting_pipelines, fn -> [] end)
      |> assign_new(:outer_names, fn -> [] end)
      |> assign_new(:input_fields, fn -> [] end)
      |> PreviewRuntime.assign_last_match()
      |> PreviewRuntime.assign_opened_exchange()
      |> PreviewRuntime.assign_preview_target()
      |> assign(:new_label_key, "")
      |> assign(:new_label_value, "")
      # Read on every update: the note under the conditions follows the
      # tenant setting, and both reads are settings-cache lookups.
      |> assign(:body_matching_enabled, Settings.body_matching_enabled?(socket_tenant_id))
      |> assign(:body_match_max_bytes, Settings.get_body_match_max_bytes(socket_tenant_id))
      |> assign_variable_warnings()
      |> assign_new(:editing, fn -> nil end)
      |> assign_new(:editing_diverged, fn -> nil end)
      |> assign_new(:editing_confirm, fn -> nil end)
      |> assign_new(:rename_wizard, fn -> nil end)
      |> assign_new(:editing_discard_confirm, fn -> false end)
      |> assign_new(:editing_dirty, fn -> false end)
      |> assign_new(:editing_participants, fn -> [] end)
      |> assign_new(:editing_refused, fn -> [] end)
      |> assign_new(:editing_activity, fn -> [] end)
      |> assign_new(:editing_activity_all, fn -> false end)
      |> assign_new(:editing_changes, fn -> [] end)
      |> assign_new(:editing_change_open, fn -> MapSet.new() end)
      |> assign_new(:editing_notes, fn -> %{} end)
      |> assign_new(:editing_focus, fn -> nil end)
      |> assign_new(:editing_watching, fn -> nil end)
      |> assign_new(:editing_can_start, fn -> false end)
      |> assign_new(:session_errors, fn -> %{} end)
      |> assign_new(:session_form_errors, fn -> [] end)
      |> assign_new(:session_errors_above_steps, fn -> [] end)
      |> assign_new(:session_access_errors, fn -> [] end)
      |> assign_new(:text_errors, fn -> nil end)
      |> assign_new(:text_unreadable, fn -> false end)
      |> SessionBridge.join_session()
      |> SessionBridge.put_read_only()
      |> PreviewRuntime.refresh_preview()
      |> TextMode.assign_ai()
      |> maybe_reveal_step()

    {:ok, socket}
  end

  # The host's other assigns, taken while the editor keeps its form: the
  # unsaved edits stay, and the preview's exchange follows.
  defp follow_assigns(socket, assigns) do
    socket
    |> assign(Map.delete(assigns, :pipeline))
    |> assign(:read_only_access, Map.get(assigns, :read_only, socket.assigns.read_only_access))
    |> assign_dom_prefix()
    |> SessionBridge.put_read_only()
    |> PreviewRuntime.assign_opened_exchange()
    |> PreviewRuntime.assign_preview_target()
    |> PreviewRuntime.refresh_preview()
    |> TextMode.assign_ai()
    |> maybe_reveal_step()
  end

  # `reveal_step` (`{id, ref}`, the page's `?step=` param, a step id or
  # a node key, `reveal_target/2`): the node, the containers and
  # branches or catches around it and its section unfold, and the
  # browser brings its card into view with a flash. For this user only:
  # the folding is the page's own state and the editing focus does not
  # move, so nobody else in the draft sees anything. Each ref is acted on
  # once; later renders hand the same one back. An id no node has
  # changes nothing and is logged.

  # What every DOM id of the editor starts with (`dom_prefix`): nothing on
  # the flow page, the pane's prefix in another pane of the Workbench
  # (`Workbench.dom_prefix/1`), so two editors drawn at once have ids of
  # their own. Its form's id is what the editing session's events to the
  # `EditingFocus` hook name (`EditingFeedback.push/3`).
  defp assign_dom_prefix(socket) do
    socket = assign_new(socket, :dom_prefix, fn -> "" end)
    assign(socket, :editing_scope, socket.assigns.dom_prefix <> "pipeline-editor-form")
  end

  defp make_loop_pipeline(
         %{assigns: %{given_pipeline: %{__metadata__: %{request_draft: %{}}}}} = socket,
         _node
       ) do
    Logger.warning("PipelinesLive.Editor: Make it a pipeline refused in a request's draft")
    NotificationHelpers.notify_error(socket, FlowRequestDraft.refusal("Make it a pipeline"))
  end

  defp make_loop_pipeline(socket, node) do
    %{form: form, tenant_id: tenant_id, current_user: user} = socket.assigns
    [loop] = EditorTree.stored_nodes([node], &Draft.strip_direction/2)

    source = %{
      name: Ecto.Changeset.get_field(form.source, :name),
      host_pattern: Ecto.Changeset.get_field(form.source, :host_pattern),
      labels: Ecto.Changeset.get_field(form.source, :labels)
    }

    case LoopPipeline.create(loop, source, tenant_id: tenant_id, actor: user) do
      {:ok, pipeline} ->
        sections =
          EditorTree.update_node(socket.assigns.sections, node.key, fn step ->
            step
            |> Map.delete(:steps)
            |> Map.put(:settings, LoopPipeline.call_settings(step.settings, pipeline))
          end)

        socket
        |> assign(:call_targets, [call_target(pipeline) | socket.assigns.call_targets])
        |> put_sections(sections)
        |> SessionBridge.sync_session()
        |> PreviewRuntime.draft_changed()
        |> NotificationHelpers.notify_success("The steps are now the pipeline #{pipeline.name}.")

      {:error, message} ->
        NotificationHelpers.notify_error(socket, message)
    end
  end

  defp maybe_reveal_step(
         %{assigns: %{reveal_step: {id, _ref} = request, revealed_step: revealed}} = socket
       )
       when request != revealed do
    socket = assign(socket, :revealed_step, request)
    sections = socket.assigns.sections

    case reveal_target(sections, id) do
      {node, list_key} ->
        socket
        |> assign(:sections, unfold_path(sections, node.key, list_key))
        |> unfold_section(EditorTree.section_of_list(sections, list_key))
        |> push_event("pipeline_scroll_to_node", %{key: node.key, flash: true})

      nil ->
        Logger.warning(
          "PipelinesLive.Editor: no step #{inspect(id)} to bring into view " <>
            "in pipeline #{inspect(socket.assigns.pipeline.id)}"
        )

        socket
    end
  end

  defp maybe_reveal_step(socket), do: socket

  @doc """
  Brings the node `key` into view for this user, as a `?step=` link does
  (`reveal_step`): it and everything around it unfold, and the browser
  scrolls to its card with a flash. A key the tree does not hold changes
  nothing and is logged.
  """
  def reveal_node(socket, key) do
    sections = socket.assigns.sections

    case EditorTree.find(sections, key) do
      {:ok, node, list_key, _index} ->
        socket
        |> assign(:sections, unfold_path(sections, node.key, list_key))
        |> unfold_section(EditorTree.section_of_list(sections, list_key))
        |> push_event("pipeline_scroll_to_node", %{key: node.key, flash: true})

      :error ->
        Logger.warning("PipelinesLive.Editor: no node #{inspect(key)} to bring into view")
        socket
    end
  end

  # The node a link names: by its step id (the id the pipeline stores,
  # unique in it, the one a link can know), else by the editor's own node
  # key, which lives only as long as this editor.
  defp reveal_target(sections, id) do
    walked = EditorTree.walk(sections)

    found =
      Enum.find(walked, fn {node, _list, _index} -> Map.get(node, :step_id) == id end) ||
        Enum.find(walked, fn {node, _list, _index} -> node.key == id end)

    case found do
      {node, list_key, _index} -> {node, list_key}
      nil -> nil
    end
  end

  # The node `key`, in `list_key`, unfolded with every container and
  # branch or catch it lies in.
  defp unfold_path(sections, key, list_key) do
    unfold = &Map.put(&1, :collapsed, false)

    sections
    |> enclosing(list_key, [{:node, key}])
    |> Enum.reduce(sections, fn
      {:node, node_key}, acc -> EditorTree.update_node(acc, node_key, unfold)
      {:part, part_key}, acc -> EditorTree.update_part(acc, part_key, unfold)
    end)
  end

  defp enclosing(sections, list_key, acc) do
    owner =
      Enum.find(EditorTree.walk(sections), fn {node, _list, _index} ->
        Enum.any?(EditorTree.child_lists(node), &(elem(&1, 0) == list_key))
      end)

    case owner do
      nil ->
        acc

      {node, owner_list, _index} ->
        acc = if EditorTree.part?(sections, list_key), do: [{:part, list_key} | acc], else: acc
        enclosing(sections, owner_list, [{:node, node.key} | acc])
    end
  end

  @doc """
  A change to the tree: the save's errors were about the tree as it was.
  """
  def put_sections(socket, sections) do
    socket
    |> assign(:sections, sections)
    |> assign(:step_errors, %{})
    |> assign_variable_warnings()
  end

  # ── the editing session (feature 055) ───────────────────────────────────
  #
  # The document lives in an editing session (`Alternera.Editing.Session`)
  # while the editor is open: its working copy is written to a draft row on
  # every change, survives a reload, and is what Save stores. The editor
  # keeps its own state for the page and changes it as before; after each
  # change `SessionBridge.sync_session/1` sends the difference (`EditorSync`,
  # `Editing.Diff`). A page that is not connected yet, or a session that
  # could not be reached, edits without one and saves as before.

  @doc """
  Sends `message` (`Live.Shared.PipelineEditorHost.message/2`) to the
  editor's LiveView process. A page gets it as it is; the Workbench, which
  can draw two editors at once (one in each pane), gets it as
  `{:workbench_item, host_tag, message}`, `host_tag` being the key of the
  tab the editor is drawn in (`Workbench.PipelineFlowItem`), so it reaches
  that tab and no other.
  """
  def notify_host(socket, message) do
    case socket.assigns[:host_tag] do
      nil -> send(self(), message)
      tag -> send(self(), {:workbench_item, tag, message})
    end
  end

  @doc """
  The tenant variables the sections and the match conditions reference
  that the tenant does not define (`TenantVars.warnings/3`). Recomputed
  only where the sections or the match conditions change; a save does
  not refuse them, so they are a note, not an error.
  """
  def assign_variable_warnings(socket) do
    %{sections: sections, pipeline: pipeline} = socket.assigns

    warnings =
      TenantVars.warnings(
        Draft.stored_sections(sections),
        Save.convert_map_to_list(Map.get(pipeline, :conditions)),
        socket.assigns[:tenant_id]
      )

    assign(socket, :variable_warnings, warnings)
  end

  @doc """
  The pipeline's stored sections and On error, for the step ids save gives
  and the exemptions of stored steps.
  """
  def previous_sections(socket_or_assigns) do
    pipeline = Map.get(socket_or_assigns, :given_pipeline) || %{}
    Map.new(Flow.keys(), &{Atom.to_string(&1), Flow.get(pipeline, &1)})
  end

  # The tenant's other pipelines a Call step may name, `%{id, name, calls,
  # inputs, parameters}` (`inputs`: the names each reads, `CallInputs.refs/1`,
  # `parameters`: its declaration, `Pipelines.Declarations`, for the Call
  # editor's fields), read when the editor connects and again whenever
  # another pipeline of the tenant is saved or deleted (`OtherPipelines`).
  # The same read gives `nesting_pipelines`, what `Pipelines.Nesting` needs
  # of each for the nesting lists (`nesting_entry/1`).
  defp assign_call_targets(socket) do
    cond do
      Map.has_key?(socket.assigns, :call_targets) ->
        socket

      not connected?(socket) ->
        socket
        |> assign(:call_targets, [])
        |> assign(:nesting_pipelines, [])
        |> assign(:outer_names, [])
        |> assign(:shared_names, %{})
        |> assign(:configured_by, %{})
        |> assign(:responses_around, [])
        |> assign(:responses_proxy, [])
        |> assign(:store_names, [])
        |> assign(:api_definitions, [])

      true ->
        socket
        |> assign_other_pipelines()
        |> assign(:store_names, StoreRefs.tenant_names(socket.assigns.tenant_id))
        |> assign_api_definitions()
    end
  end

  # The draft's place in the cascade, as the form holds it now: a Priority
  # or Name being edited moves where the step lists cut the other
  # pipelines (`ConfiguredBy.cut/2`). The stored values stand in for a
  # field left empty or not a number.
  defp cascade_place(form, pipeline) do
    priority =
      case form[:priority].value do
        value when is_integer(value) ->
          value

        value when is_binary(value) ->
          case Integer.parse(String.trim(value)) do
            {number, ""} -> number
            _other -> pipeline.priority
          end

        _other ->
          pipeline.priority
      end

    name =
      case form[:name].value do
        value when is_binary(value) and value != "" -> value
        _other -> pipeline.name
      end

    %{priority: priority, name: name}
  end

  @doc """
  The step editors' `api_definitions` for `tenant_id`:
  `ApiDefinitions.StepSettings.editor_list/1`, each entry with `href`
  (the APIs tab) and, with the Workbench on, `open_key` (the
  definition's tab), so an editor can link to the definition.
  """
  @spec api_definitions(String.t() | nil) :: [map()]
  def api_definitions(tenant_id) do
    workbench? = AlterneraWeb.Workbench.enabled?()
    href = ~p"/pipelines?#{[pipelines_tab: "apis"]}"

    for entry <- StepSettings.editor_list(tenant_id) do
      entry
      |> Map.put(:href, href)
      |> Map.put(:open_key, if(workbench?, do: ApiDefinitionItem.key(tenant_id, entry.id)))
    end
  end

  # What a step naming an API definition, or a schema of one, picks from
  # (`api_definitions/1`), read once a step whose plugin lists them
  # (`StepSettings.lists_definitions?/1`) is in the sections (at mount, or
  # once one is added or arrives from another editor), since it reads
  # every definition's document. Until then, and on the disconnected
  # render, `[]`.
  defp assign_api_definitions(socket) do
    cond do
      socket.assigns[:api_definitions_read?] ->
        socket

      not connected?(socket) or not is_map(socket.assigns[:sections]) ->
        assign_new(socket, :api_definitions, fn -> [] end)

      Enum.any?(EditorTree.walk(socket.assigns.sections), fn {node, _list, _index} ->
        StepSettings.lists_definitions?(Map.get(node, :plugin))
      end) ->
        socket
        |> assign(:api_definitions, api_definitions(socket.assigns.tenant_id))
        |> assign(:api_definitions_read?, true)

      true ->
        assign_new(socket, :api_definitions, fn -> [] end)
    end
  end

  # The fields the schemas of `@pipeline`'s json parameters declare
  # (`input_fields/2`), read whenever the pipeline's parameters change, as
  # the input names beside them follow `@pipeline` (`with_path_hints/3`),
  # and when `reread?` (a schema may have changed), never per render.
  defp assign_input_fields(socket, reread?) do
    parameters = Map.get(socket.assigns[:pipeline] || %{}, :parameters)

    case socket.assigns[:input_fields_of] do
      {^parameters, _fields} when not reread? ->
        socket

      _stale ->
        fields =
          input_fields(
            socket.assigns[:pipeline],
            SchemaRegistry.lookup(socket.assigns[:tenant_id], :newest)
          )

        socket
        |> assign(:input_fields_of, {parameters, fields})
        |> assign(:input_fields, fields)
    end
  end

  defp assign_other_pipelines(socket) do
    pipelines = read_tenant_pipelines(socket.assigns)
    nesting = Enum.map(pipelines, &nesting_entry/1)

    socket
    |> assign(:call_targets, Enum.map(pipelines, &call_target/1))
    |> assign(:nesting_pipelines, nesting)
    # The Outer pipeline parameter suggestions, worked out once here.
    |> assign(
      :outer_names,
      outer_names(socket.assigns[:given_pipeline] || socket.assigns[:pipeline], nesting)
    )
    # The fields its json parameters' schemas declare, read again here as
    # a schema may have changed (`assign_input_fields/2`).
    |> assign_input_fields(true)
    # The names the other pipelines' Throttle and Circuit breaker steps
    # and containers share gates under, which the step editors suggest.
    |> assign(:shared_names, SharedNames.by_plugin(pipelines))
    # The Configuration steps of the other pipelines that set a
    # plugin's settings, which a step's editor lists (`ConfiguredBy`).
    |> assign(:configured_by, ConfiguredBy.by_plugin(pipelines))
    # What the outer pipelines and the proxy may answer, for the
    # pipeline's list of possible responses (`ResponsesList`): from the
    # stored match, worked out once here.
    |> assign_responses(pipelines)
  end

  # From the pipeline as given: the editor's own copy holds its
  # conditions as the form's map, which `Nesting` reads as none.
  defp assign_responses(socket, pipelines) do
    case socket.assigns[:given_pipeline] || socket.assigns[:pipeline] do
      %{} = pipeline ->
        socket
        |> assign(:responses_around, Responses.around(pipeline, pipelines))
        |> assign(:responses_proxy, Responses.proxy(pipeline, socket.assigns.tenant_id))

      _none ->
        socket
        |> assign(:responses_around, [])
        |> assign(:responses_proxy, [])
    end
  end

  defp read_tenant_pipelines(%{tenant_id: tenant_id, current_user: user} = assigns) do
    own_id = assigns.pipeline.id

    # `tenant_id` too: a wrapper's possible responses prepare its steps
    # (`Responses.around/2`), and a step that reads the tenant's API
    # definitions or schemas cannot be prepared without it.
    Pipelines.Pipeline
    |> Ash.Query.select(
      [:id, :tenant_id, :name, :parameters, :context, :host_pattern, :priority, :enabled] ++
        [:private] ++
        [:conditions, :deadline_ms, :over_limit] ++
        [:access_groups, :access_clients, :access_scopes] ++
        Flow.keys()
    )
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Enum.reject(pipelines, &(&1.id == own_id))

      {:error, error} ->
        Logger.error(
          "PipelinesLive.Editor: failed to read the pipelines of tenant #{tenant_id} " <>
            "for the Call editor and the nesting lists: #{inspect(error)}"
        )

        []
    end
  end

  defp read_tenant_pipelines(_assigns), do: []

  @doc """
  What a Call step's editor (`Plugins.CallEditor`'s `pipelines`) needs of
  a pipeline it may call: its id and name, whether it is private
  (`Pipelines.Private`, listed first), the pipelines it calls, the inputs
  it reads and its declared parameters; and whether a call to it answers
  (`CallAnswers.summary/1`), for the Implementation's state.
  """
  @spec call_target(map()) :: map()
  def call_target(pipeline) do
    %{
      id: pipeline.id,
      name: pipeline.name,
      private?: Private.private?(pipeline),
      calls: stored_calls(pipeline),
      inputs: CallInputs.refs(pipeline),
      parameters: pipeline.parameters || [],
      answer: CallAnswers.summary(pipeline)
    }
  end

  # What `Nesting.inner/2` and `Nesting.wrappers/2` read of another
  # pipeline, and the inner parameters it fills worked out once
  # (`Nesting.outer_fills/1`). Only the Implementation's first node is kept:
  # it is the pivot, all `Nesting.endpoint?/1` and `wrapper?/1` look at,
  # and the sections are not held for every pipeline of the tenant.
  defp nesting_entry(pipeline) do
    %{
      id: pipeline.id,
      name: pipeline.name,
      host_pattern: pipeline.host_pattern,
      priority: pipeline.priority,
      enabled: pipeline.enabled,
      private: pipeline.private,
      conditions: pipeline.conditions || [],
      parameters: pipeline.parameters || [],
      # The context it declares (`Nesting.context_names/1`) and the names
      # it reads (`ContextRefs.reads/1`), for the nesting rows.
      context: pipeline.context || [],
      context_reads: ContextRefs.reads(pipeline),
      implementation: Enum.take(pipeline.implementation || [], 1),
      outer_fills: Nesting.outer_fills(pipeline),
      # Its access block, for the Access block's summary of the blocks a
      # request meets (`AccessFields.summary/1`).
      access_groups: pipeline.access_groups || [],
      access_clients: pipeline.access_clients || [],
      access_scopes: pipeline.access_scopes || []
    }
  end

  # The pipeline ids a stored pipeline's Call steps name.
  defp stored_calls(pipeline), do: CallTargets.called_ids(pipeline)

  # Where the pipeline's requests come in, for the mode control
  # (`SiteUpstream.site/3`): read when the editor opens and when the host
  # pattern changes.
  # A pipeline not saved yet has no release to be behind.
  defp access_live(%{id: id, tenant_id: tenant_id} = pipeline)
       when is_binary(id) and is_binary(tenant_id) do
    if String.starts_with?(id, "new:"), do: :saved, else: Releases.live_access(pipeline)
  end

  defp access_live(_pipeline), do: :saved

  defp read_site(tenant_id, pipeline) do
    SiteUpstream.site(tenant_id, Map.get(pipeline, :host_pattern))
  end

  # Every event goes through here: the handler changes the editor's state
  # the way it always has, then the change goes to the editing session
  # (`SessionBridge.sync_session/1`). Save syncs and commits itself. An
  # event that may change the draft also tells auto-test
  # (`TestsPanel.draft_changed/1`); a read-only editor's events change
  # nothing.
  @impl true
  def handle_event(event, params, socket) do
    {:noreply, socket} = editor_event(event, params, socket)
    socket = assign_api_definitions(socket)

    cond do
      event in @unsynced_events -> {:noreply, socket}
      socket.assigns.read_only -> {:noreply, socket}
      true -> {:noreply, socket |> SessionBridge.sync_session() |> TestsPanel.draft_changed()}
    end
  end

  # A read-only editor (the member may not write pipelines) renders its fields
  # disabled and has no Save, so none of the editing events can come from the
  # page itself. One pushed by hand changes nothing, not even the form state.
  defp editor_event(event, _params, %{assigns: %{read_only: true}} = socket)
       when event not in @read_only_events do
    if socket.assigns.read_only_access do
      {:noreply, refuse_write(socket, event, read_only_access(socket))}
    else
      # Watching: someone else edits and the licence allows one editor.
      names = Enum.join(socket.assigns.editing_watching || [], ", ")
      Logger.warning("PipelinesLive.Editor refused #{event}: watching while #{names} edits")

      {:noreply,
       NotificationHelpers.notify_info(
         socket,
         "You are watching: #{names} is editing this pipeline."
       )}
    end
  end

  # Every other event, by its family (`Editor.Events`).
  defp editor_event(event, params, socket), do: Events.handle(event, params, socket)

  @impl true
  def handle_async(:preview, {:ok, {generation, preview}}, socket) do
    if generation == socket.assigns.preview_generation do
      {:noreply,
       socket
       |> assign(preview: preview, preview_failed: false)
       |> PreviewRuntime.background_preview_done()}
    else
      Logger.info("PipelinesLive.Editor dropped a preview result from an earlier run")
      {:noreply, PreviewRuntime.background_preview_done(socket)}
    end
  end

  def handle_async(:tests, result, socket), do: TestsPanel.handle_async(:tests, result, socket)

  def handle_async(:text_suggestion, result, socket), do: TextMode.handle_async(result, socket)

  def handle_async(:tests_saved_run, result, socket),
    do: TestsPanel.handle_async(:tests_saved_run, result, socket)

  def handle_async(:tests_staleness, result, socket),
    do: TestsPanel.handle_async(:tests_staleness, result, socket)

  def handle_async(:preview, {:exit, reason}, socket) do
    Logger.error(
      "PipelinesLive.Editor: the background preview of #{PreviewRuntime.pipeline_label(socket)} exited: " <>
        inspect(reason)
    )

    # The last result stays, marked as from before the change.
    {:noreply,
     socket |> assign(:preview_failed, true) |> PreviewRuntime.background_preview_done()}
  end

  def handle_async(:run_step, {:ok, {:ok, shown}}, socket) do
    step_id = socket.assigns.running

    # A failed upstream call saves nothing and answers the run that tried,
    # whose node carries the sender's error; the refreshed preview would
    # not, so it is kept for the node's error line.
    run_error =
      case shown do
        %{run: nil, upstream: %{play_error: message}} when is_binary(message) ->
          Logger.error(
            "PipelinesLive.Editor: running step #{step_id} of #{PreviewRuntime.pipeline_label(socket)} " <>
              "failed: #{message}"
          )

          %{step_id: step_id, message: message}

        _ran ->
          nil
      end

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, run_error)
     |> PreviewRuntime.reload_step_outputs()}
  end

  def handle_async(:call_upstream, {:ok, {:ok, %{entry: entry, play_error: play_error}}}, socket) do
    key = PreviewUpstream.key()

    run_error =
      if is_binary(play_error) do
        Logger.error(
          "PipelinesLive.Editor: calling the upstream of #{PreviewRuntime.pipeline_label(socket)} " <>
            "failed: #{play_error}"
        )

        %{step_id: key, message: play_error}
      end

    unsaved =
      if entry,
        do: Map.put(socket.assigns.unsaved_outputs, key, entry),
        else: socket.assigns.unsaved_outputs

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, run_error)
     |> assign(:unsaved_outputs, unsaved)
     |> PreviewRuntime.reload_step_outputs()}
  end

  def handle_async(:call_upstream, {:ok, {:error, error}}, socket) do
    {:noreply,
     socket
     |> assign(:running, nil)
     |> PreviewRuntime.run_step_failed(PreviewUpstream.key(), "call the upstream of", error)}
  end

  def handle_async(:call_upstream, {:exit, reason}, socket) do
    Logger.error(
      "PipelinesLive.Editor: calling the upstream of #{PreviewRuntime.pipeline_label(socket)} exited: " <>
        inspect(reason)
    )

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, %{
       step_id: PreviewUpstream.key(),
       message: "Calling the upstream failed."
     })}
  end

  def handle_async(:run_step, {:ok, {:error, error}}, socket) do
    step_id = socket.assigns.running

    {:noreply,
     socket
     |> assign(:running, nil)
     |> PreviewRuntime.run_step_failed(step_id, "run", error)}
  end

  def handle_async(:run_step, {:exit, reason}, socket) do
    step_id = socket.assigns.running

    Logger.error(
      "PipelinesLive.Editor: running step #{step_id} of #{PreviewRuntime.pipeline_label(socket)} exited: " <>
        inspect(reason)
    )

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, %{step_id: step_id, message: "Running the step failed."})}
  end

  # Why the editor is read-only, for the message: "not a tenant admin" and
  # "could not be determined" must not read the same.
  defp read_only_access(socket) do
    case PipelineWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :unknown -> :unknown
      _ -> :denied
    end
  end

  @doc """
  Logs the refusal and hands the message to the page, which owns the
  notification.
  """
  def refuse_write(socket, event, access) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    PipelineWriteAccess.log_refusal("PipelinesLive.Editor #{event}", user, tenant_id, access)
    message = PipelineWriteAccess.refusal_message(access, "change pipelines")
    notify_host(socket, {:pipeline_write_refused, message})
    assign(socket, :form_error, message)
  end

  @doc "`section` unfolded (taken out of `collapsed_sections`), as adding a node to it does."
  def unfold_section(socket, section),
    do:
      assign(
        socket,
        :collapsed_sections,
        MapSet.delete(socket.assigns.collapsed_sections, section)
      )

  @doc """
  A Script starter goes into the step with the mode it is written for
  (a Stream starter names its array in its own `stream` line).
  """
  def with_starter_settings(settings, starter), do: Map.merge(settings, starter.settings)

  defp starter_step(sections, key) do
    with {:ok, %{kind: :step, plugin: plugin} = step, _list, _index} <-
           EditorTree.find(sections, key),
         true <- StepEditing.starter?(plugin) do
      {:ok, step}
    end
  end

  # The path label offered to a new pipeline (`PathLabel.suggest/2`), its
  # match conditions in the condition editor's row order.
  # The Details column's Possible responses, from the sections as they
  # stand and the form's Deadline and Over the limit (`Sections.responses/1`).
  defp side_responses(assigns) do
    Sections.responses(%{
      sections: assigns.sections,
      previous: assigns.previous,
      deadline_ms: assigns.form[:deadline_ms].value,
      over_limit: assigns.form[:over_limit].value,
      responses_around: assigns[:responses_around] || [],
      responses_proxy: assigns[:responses_proxy] || [],
      tenant_id: assigns.tenant_id,
      myself: assigns.myself
    })
  end

  defp suggested_path_label(%{id: nil} = pipeline) do
    pipeline
    |> Map.get(:conditions)
    |> ordered_conditions()
    |> PathLabel.suggest(Map.get(pipeline, :labels))
  end

  defp suggested_path_label(_pipeline), do: nil

  defp ordered_conditions(conditions) when is_map(conditions) do
    conditions
    |> Enum.sort_by(fn {key, _condition} -> {ConditionEditor.key_number(key), key} end)
    |> Enum.map(&elem(&1, 1))
  end

  defp ordered_conditions(conditions), do: Save.convert_map_to_list(conditions)

  # What the editor shows of the editing session's other participants: built
  # once per render, handed to every card and field that shows who is in
  # it.
  def collab(assigns) do
    EditingFeedback.collab(
      assigns[:editing],
      assigns[:editing_participants],
      assigns[:editing_changes],
      assigns[:editing_feedback],
      assigns[:myself],
      assigns[:editing_mark_open],
      (assigns[:dom_prefix] || "") <> "editing"
    )
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:previous, previous_sections(assigns))
      |> assign(:collab, collab(assigns))

    ~H"""
    <%!-- The component's root carries the pipeline in its id. A live patch
         from one pipeline's editor to another's (a host that keeps the
         page) would otherwise morph this editor's root into the next
         one's: the client never sees the old component leave, never has
         the server destroy it, and a patch back to it renders children the
         client has pruned ("no component for CID"). `#pipeline-editor`
         inside stays the stable id the page, the CSS and the hooks use. --%>
    <div id={"pipeline-editor-component-#{@id}"} class="contents">
      <%!-- `data-forced-collapsed`: the columns the host folds whatever
           the user chose (the flow's Parallel layout: Preview in History,
           Details in Tests); the EditorColumns hook adds them. --%>
      <div
        id={@dom_prefix <> "pipeline-editor"}
        data-pipeline-editor
        data-forced-collapsed={@force_collapsed}
        phx-hook="EditorColumns"
      >
        <Layout.editor_columns_style />
        <%!-- Keeps the step cards in view still when another member of the
           draft (the assistant, a colleague) changes something above them:
           assets/js/hooks/steps_scroll_anchor.js. --%>
        <div id={@dom_prefix <> "pipeline-editor-scroll-anchor"} phx-hook="StepsScrollAnchor" hidden>
        </div>
        <Heading.heading
          read_only={@read_only}
          pipeline={@pipeline}
          given_pipeline={@given_pipeline}
          form={@form}
          preview_exchange_id={@preview_exchange_id}
          editing={@editing}
          editing_participants={@editing_participants}
          presence_in_frame?={@presence_in_frame?}
          editing_dirty={@editing_dirty}
          editing_diverged={@editing_diverged}
          editing_discard_confirm={@editing_discard_confirm}
          myself={@myself}
          dom_prefix={@dom_prefix}
          embedded={@embedded}
        >
          <:tools>
            <TestsPanel.toggle
              :if={@pipeline.id && not @embedded}
              dom_prefix={@dom_prefix}
              open={@show_tests}
              status={
                TestsPanel.auto_status(%{
                  tests_auto: @tests_auto,
                  tests_running: @tests_running,
                  tests_auto_pending: @tests_auto_pending,
                  tests_list: @tests_list,
                  tests_results: @tests_results
                })
              }
              target={@myself}
            />
            <%!-- The flow's event, so the flow's target (nil on the page:
               its LiveView). --%>
            <span :if={@send_request} class="relative inline-flex shrink-0">
              <.alternera_button
                id={@send_request.id}
                size="sm"
                variant="secondary"
                phx-click="flow_execution_replay"
                phx-target={@send_request.target}
              >
                <.icon name="hero-paper-airplane" class="w-4 h-4 mr-1" /> Send request
              </.alternera_button>
              <ReplayPicker.popover
                :if={@send_request.picker}
                id={"#{@send_request.id}-picker"}
                picker={@send_request.picker}
                current_user={@send_request.current_user}
                target={@send_request.target}
              />
            </span>
          </:tools>
        </Heading.heading>

        <Heading.notices
          read_only={@read_only}
          read_only_access={@read_only_access}
          read_only_note={@read_only_note}
          editing_watching={@editing_watching}
          editing_can_start={@editing_can_start}
          editing_diverged={@editing_diverged}
          editing_confirm={@editing_confirm}
          form_error={@form_error}
          variable_warnings={@variable_warnings}
          current_user={@current_user}
          myself={@myself}
          dom_prefix={@dom_prefix}
        />

        <RenameWizard.wizard
          :if={@rename_wizard}
          id={@dom_prefix <> "pipeline-rename-wizard"}
          wizard={@rename_wizard}
          target={@myself}
        />

        <%!-- The preview sits to the right of the form on wide screens, each
           column scrolling on its own so the preview stays in view while
           the form scrolls; below xl it stacks under the form. Without an
           exchange to preview against it holds an empty state. --%>
        <div
          id={@dom_prefix <> "pipeline-editor-with-preview"}
          data-editor-with-preview
          class="flex flex-col gap-6 xl:grid xl:grid-cols-[minmax(0,3fr)_minmax(0,2fr)] xl:items-start"
        >
          <TextMode.text_column
            :if={@text_mode}
            form={@form}
            text={TextMode.text(assigns)}
            read_only={@read_only}
            session_form_errors={@session_form_errors}
            text_errors={@text_errors}
            unreadable={@text_unreadable}
            ai={assigns[:text_ai] == true}
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
          <div
            :if={not @text_mode}
            class="min-w-0 xl:max-h-[calc(100dvh-15rem)] xl:overflow-y-auto xl:pr-2"
          >
            <%!-- The Connected Exchange box's own form, empty: its input sits in
            the pipeline form below and names this one, since forms cannot
            nest. --%>
            <form
              id={@dom_prefix <> "pipeline-linked-exchange-form"}
              phx-submit="update_exchange_link"
              phx-target={@myself}
              class="hidden"
            >
            </form>
            <form
              id={@dom_prefix <> "pipeline-editor-form"}
              phx-hook="EditingFocus"
              data-presence-id={@dom_prefix <> "editing-presence"}
              phx-target={@myself}
              phx-change="validate"
              phx-submit="save"
              class="relative space-y-4"
            >
              <%!-- Two-column layout on large screens, single column on mobile.
             A fieldset so that one attribute disables every field and button
             in it for a member who may only read the pipeline. --%>
              <fieldset
                id={@dom_prefix <> "pipeline-editor-fields"}
                data-editor-fields
                disabled={@read_only}
                class={[
                  "grid grid-cols-1 gap-6 min-w-0 border-0 p-0",
                  "lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)] xl:grid-cols-1 2xl:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]"
                ]}
              >
                <DetailsColumn.details_column
                  pipeline={@pipeline}
                  given_pipeline={@given_pipeline}
                  form={@form}
                  sections={@sections}
                  collab={@collab}
                  read_only={@read_only}
                  linked_exchange_id={@linked_exchange_id}
                  exchange_id_input={@exchange_id_input}
                  last_match={@last_match}
                  last_match_exchange_id={PreviewRuntime.last_match_exchange_id(@last_match)}
                  opened_exchange_id={PreviewRuntime.opened_exchange_id(assigns)}
                  preview_exchange_id={@preview_exchange_id}
                  suggested_path_label={suggested_path_label(@pipeline)}
                  new_label_key={@new_label_key}
                  new_label_value={@new_label_value}
                  parameter_errors={@parameter_errors}
                  context_errors={@context_errors}
                  nesting_pipelines={@nesting_pipelines}
                  condition_types={@condition_types}
                  client_options={@client_options}
                  access_roster={@access_roster}
                  access_live={@access_live}
                  session_access_errors={@session_access_errors}
                  body_matching_enabled={@body_matching_enabled}
                  body_match_max_bytes={@body_match_max_bytes}
                  tenant_id={@tenant_id}
                  current_user={@current_user}
                  can_write={not @read_only_access}
                  triggers={assigns[:triggers]}
                  responses={side_responses(assigns)}
                  myself={@myself}
                  dom_prefix={@dom_prefix}
                />

                <%!-- Right Column: the steps --%>
                <div
                  id={@dom_prefix <> "pipeline-editor-column-pipeline"}
                  data-palette-section="Steps"
                  data-editor-column="pipeline"
                  class="min-w-0"
                >
                  <Layout.column_strip
                    column="pipeline"
                    label="Pipeline"
                    icon="hero-chevron-double-left"
                    dom_prefix={@dom_prefix}
                  />
                  <div
                    id={@dom_prefix <> "pipeline-editor-pipeline-content"}
                    data-editor-content="pipeline"
                    class="min-w-0 space-y-4"
                  >
                    <%!-- Always rendered, as in the Text layout (TextMode.text_column):
                         a callout coming and going ahead of the sections would move
                         them, and the field being typed in would lose the focus. --%>
                    <div
                      id={@dom_prefix <> "editing-session-errors-slot"}
                      class={@session_errors_above_steps == [] && "hidden"}
                    >
                      <.callout
                        :if={@session_errors_above_steps != []}
                        id={@dom_prefix <> "editing-session-errors"}
                        kind={:error}
                        size={:sm}
                      >
                        <p :for={message <- @session_errors_above_steps}>{message}</p>
                      </.callout>
                    </div>
                    <Sections.pipeline_sections
                      sections={@sections}
                      private?={@form[:private].value in [true, "true"]}
                      diff_marks={@diff_marks}
                      previous={@previous}
                      step_errors={@step_errors}
                      live_errors={@session_errors}
                      collab={@collab}
                      notes={@editing_notes}
                      tenant_id={@tenant_id}
                      read_only={@read_only}
                      json_paths={@json_paths}
                      name_hints={
                        @name_hints
                        |> with_path_hints(@pipeline, @outer_names)
                        |> Map.put(:input_fields, @input_fields)
                      }
                      step_input?={not is_nil(@preview_exchange_id)}
                      exchange_id={@preview_exchange_id}
                      client_options={@client_options}
                      call_targets={@call_targets}
                      granted_clients={@granted_clients}
                      store_names={assigns[:store_names] || []}
                      current_user_id={assigns[:current_user] && @current_user.id}
                      api_definitions={assigns[:api_definitions] || []}
                      shared_names={assigns[:shared_names] || %{}}
                      configured_by={assigns[:configured_by] || %{}}
                      cascade={cascade_place(@form, @pipeline)}
                      pipeline_id={@pipeline.id}
                      over_limit={@form[:over_limit].value}
                      deadline_ms={@form[:deadline_ms].value}
                      collapsed_sections={@collapsed_sections}
                      site={@site}
                      myself={@myself}
                      var_refs={PreviewFields.var_refs(assigns)}
                      step_refs={VarRefs.step_reads(Draft.stored_sections(@sections))}
                      run={
                        %{
                          read_only: @read_only,
                          can_run: Events.can_run?(assigns),
                          can_call: is_binary(@preview_exchange_id),
                          running: @running,
                          run_error: @run_error,
                          recorded_calls: @recorded_calls,
                          outputs: PreviewRuntime.card_outputs(@preview, @step_outputs),
                          upstream: PreviewRuntime.preview_upstream(@preview),
                          recorded: %{
                            status: PreviewRuntime.recorded_status(@preview),
                            at: PreviewRuntime.recorded_at(@preview_exchange),
                            by: PreviewPanel.recorded_by(@preview_exchange),
                            cut: PreviewRuntime.recorded_cut(@preview, @preview_exchange),
                            exchange_id: if(is_nil(@preview_copy_at), do: @preview_exchange_id)
                          },
                          current_user: @current_user
                        }
                      }
                      dom_prefix={@dom_prefix}
                    />
                  </div>
                </div>
              </fieldset>
              <%!-- The others' mouse pointers and text carets, drawn by the
                 EditingFocus hook over the form (relative to this layer). It
                 takes no clicks and patches leave it alone. Last child, so
                 the form's space-y leaves it no margin. --%>
              <div
                id={@dom_prefix <> "editing-cursors"}
                data-editing-cursors
                phx-update="ignore"
                aria-hidden="true"
                class="pointer-events-none absolute inset-0 z-30 overflow-hidden"
                style="margin: 0"
              >
              </div>
            </form>
          </div>

          <PreviewColumn.preview_column
            pipeline={@pipeline}
            sections={@sections}
            previous={@previous}
            preview_exchange_id={@preview_exchange_id}
            preview_exchange={@preview_exchange}
            preview={@preview}
            preview_options={@preview_options}
            preview_kind={@preview_kind}
            preview_copy_at={@preview_copy_at}
            preview_running={@preview_running}
            preview_failed={@preview_failed}
            preview_large={@preview_large}
            preview_sampling={@preview_sampling}
            preview_full={@preview_full}
            opened_exchange={@opened_exchange}
            input_rows={if(@preview_exchange_id, do: PreviewFields.preview_input_rows(assigns))}
            recorded_at={PreviewRuntime.recorded_at(@preview_exchange)}
            called_drafts={PreviewRuntime.draft_names(assigns, :call)}
            wrapper_drafts={PreviewRuntime.draft_names(assigns, :wrapper)}
            granted_clients={@granted_clients}
            current_user={@current_user}
            myself={@myself}
            dom_prefix={@dom_prefix}
            can_save_test={
              @can_create_test && @pipeline.id != nil && is_nil(@preview_copy_at) &&
                not FlowRequestDraft.draft?(@given_pipeline)
            }
          />
        </div>

        <EditingPanels.changes
          :if={@editing}
          id_prefix={@dom_prefix <> "editing"}
          items={@editing_changes}
          participants={@editing_participants}
          open={@editing_change_open}
          target={@myself}
        />

        <EditingPanels.activity
          :if={@editing}
          id_prefix={@dom_prefix <> "editing"}
          activity={@editing_activity}
          participants={@editing_participants}
          all?={@editing_activity_all}
          target={@myself}
        />

        <TestsPanel.panel
          :if={@show_tests && @pipeline.id}
          dom_prefix={@dom_prefix}
          tests={@tests_list}
          results={@tests_results}
          running={@tests_running}
          saved={@tests_saved}
          saving={@tests_saving}
          history_open={@tests_history_open}
          history={@tests_history}
          versions={@tests_versions}
          licensed={Alternera.Licensing.feature_enabled?(:version_history)}
          timezone={(@current_user && @current_user.timezone) || "UTC"}
          can_write={@can_create_test}
          masked={@tests_values_masked}
          auto={@tests_auto}
          schedule={@tests_schedule}
          schedule_form={@tests_schedule_form}
          updates={@tests_updates}
          staleness_licensed={
            Alternera.Licensing.feature_enabled?(:test_staleness) and
              Alternera.Settings.staleness_enabled?(@tenant_id, :pipeline_tests)
          }
          staleness_checking={@tests_staleness_checking}
          workbench={AlterneraWeb.Workbench.enabled?()}
          pipeline_id={@pipeline.id}
          target={@myself}
        />

        <%!-- Version History Panel --%>
        <%= if @show_history && Map.get(@pipeline, :id) && Alternera.Licensing.feature_enabled?(:version_history) do %>
          <div
            id={@dom_prefix <> "pipeline-editor-history-panel"}
            class="mt-6 border-t border-gray-200 dark:border-gray-700 pt-6"
          >
            <%!-- Opened from a test's history row (`tests_show_version`);
                 nothing else in the editor toggles it. --%>
            <div class="flex justify-end mb-2">
              <button
                type="button"
                id={@dom_prefix <> "pipeline-editor-history-close"}
                phx-click="close_history"
                phx-target={@myself}
                aria-label="Close version history"
                class="alternera-icon-btn"
              >
                <.icon name="hero-x-mark" class="w-4 h-4" />
              </button>
            </div>
            <.live_component
              module={AlterneraWeb.Components.VersionHistory}
              id={"pipeline-history-#{Map.get(@pipeline, :id)}"}
              version_module={Alternera.Pipelines.Pipeline.Version}
              resource_id={Map.get(@pipeline, :id)}
              tenant_id={@tenant_id}
              resource_label="Pipeline"
              current_user={@current_user}
              can_restore={not @read_only}
              focus_version={@history_focus_version}
            />
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  # A variable or a store the step writes under a new name takes the
  # pipeline's own uses along (`RenamePlan.write_renames/4`,
  # `EditorTree.rename/5`): the other pipelines follow at save.
  defp with_renamed_writes(sections, before, step, settings) do
    old_step = %{
      "id" => step[:step_id],
      "plugin" => step.plugin,
      "settings" => step.settings || %{}
    }

    new_step = Map.put(old_step, "settings", settings)

    # Judged on the lists as they would be stored: a node keeps what is
    # stored until the save (`:stored`), and read as it is, the step would
    # still write the old name.
    old_step
    |> RenamePlan.write_renames(
      new_step,
      EditorTree.to_stored(before),
      EditorTree.to_stored(sections)
    )
    |> Enum.reduce(sections, fn {kind, old, new}, acc ->
      EditorTree.rename(acc, kind, old, new)
    end)
  end

  # A key of the step's output renamed in its declaration (a Script's
  # declared named values) takes what reads it along, the step's own text
  # and To rows included (`StepRename.output_renames/3`, `EditorTree.rename/5`).
  # The nodes' `stored` stays: it stands for what is stored until the save.
  defp with_renamed_outputs(sections, before, step, settings) do
    old_step = %{step_id: step[:step_id], plugin: step.plugin, settings: step.settings || %{}}

    case {StepRename.output_renames(before, old_step, settings), step[:step_id]} do
      {[], _id} ->
        sections

      {renames, id} when is_binary(id) and id != "" ->
        Enum.reduce(renames, sections, fn {output, old, new}, acc ->
          EditorTree.rename(acc, :step_output, old, new, scope: {id, output})
        end)

      {_renames, _no_id} ->
        sections
    end
  end

  defp put_step_default({"on_error", policy}, node),
    do: node |> Map.put(:on_error, policy) |> Map.delete(:on_error_unset)

  defp put_step_default({"timeout_ms", ms}, node),
    do: Map.put(node, :timeout_ms, if(is_integer(ms), do: Integer.to_string(ms), else: ""))
end
