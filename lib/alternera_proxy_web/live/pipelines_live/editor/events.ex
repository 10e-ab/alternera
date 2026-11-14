defmodule AlterneraProxyWeb.PipelinesLive.Editor.Events do
  @moduledoc """
  The pipeline editor's events (`PipelinesLive.Editor`), by family. The
  editor's `handle_event/3` stays the one entry point: it refuses an
  editing event on a read-only editor (`@read_only_events`), passes every
  other one here (`handle/3`), and syncs the editing session afterwards
  unless the event is one of `@unsynced_events`. Each family is one
  function, its clauses in the order they had in the editor:

    * `session_event/3`: the editing session (focus, caret and pointer,
      Start editing, Take theirs, Overwrite, Discard, the marks of an
      agent's changes, the Changes and Activity panels);
    * `fields_event/3`: the pipeline's own fields (the form, the host
      mode, labels, Parameters, Context, Save);
    * `steps_event/3`: the steps (nodes, containers, branches, catches,
      cache settings, conditions, folding);
    * `run_event/3`: a step that reaches outside (Run, Forget, Use the
      recorded call);
    * `preview_event/3`: the preview and its exchange (History, sampling,
      inputs, Run preview, the linked exchange, the last match);
    * the Tests panel's (`TestsPanel`) and the text mode's
      (`Editor.TextMode`), each in its own module.

  The helpers only these events use live here; the ones the editor's
  callbacks use too are public on `Editor`, `Editor.SessionBridge` or
  `Editor.PreviewRuntime`. An event name no list holds
  raises, as it did in the editor. The events log through `Editor.log/2`,
  so they log as the editor: a level set for that module (the editor's
  tests set one) covers them as it did when they were its own clauses.

  ## Steps that run for real

  A step whose plugin reaches outside the proxy (`side_effect?/0`,
  `Pipelines.Catalogue.side_effect?/1`: the Request step) is marked with a
  globe beside its plugin's name on its card and in the preview, and a `↗`
  on its option in the plugin picker (a `<select>` holds no icon). The
  preview runs it dry, unless it has a saved output (`step_outputs`, read
  with the pipeline: a private attribute not selected by default), which
  its dry run then writes. Such a step's card has, under its header (shown
  while the card is collapsed too), the state badge
  (`PipelineExecutionComponents.output_state_badge/1`: dry, ran,
  recorded, stale or dropped, the same badge the preview's row carries),
  **Run** (**Run again** once an output exists; `run_step`:
  `Pipelines.ApiActions.run_step/2` on the pipeline as the editor holds
  it, run with `start_async/3` since the call can take up to the step's
  timeout; `running` names the step meanwhile) and, when the pipeline's
  execution for the preview's exchange recorded a call of the step
  (`recorded_calls`, read again when the preview's exchange changes),
  **Use the recorded call** (`use_recorded_call`, a text link). Under
  them, the saved output as the last preview run judged it (`Editor.PreviewRuntime.card_outputs/2`:
  stale or not, and for a stale one what changed; before a run, the stored
  entry without a verdict) with **Forget** (`forget_step_output`). The
  preview's step row shows the same badge and output read-only, with a
  coloured edge when it uses a saved output and a copy of the call. Run needs a saved pipeline, the
  output being kept on it. The three events write, so a read-only editor
  refuses them and hides their buttons; it still shows the saved outputs.
  After each the editor reads `step_outputs` again and re-runs the
  preview; a failure is logged and shown on the card (`run_error`).

  Implementation with a pivot carries the upstream call
  (`#pipeline-upstream-node`, `PreviewPanel.upstream_node/1`, as in the
  preview). It names the request the steps forward and says, as one
  sentence, what the response side runs on (the preview's `upstream`,
  `Pipelines.PreviewUpstream`: the recorded response, the response of a call, either
  with the request changed since, or no call because a step answered).
  For editors, Call upstream now (`run_step` with `PreviewUpstream.key/0`;
  Call again once called; confirmed for a method that is not safe; not
  offered when a step answers; disabled for an exchange that cannot be called)
  and, once called, Use the recording again (`forget_step_output`). A
  failed call saves nothing; the sender's error from the run that tried is
  kept in `run_error`. Unlike a step, the upstream can be called before
  the pipeline is stored: `ApiActions.call_upstream/2` (refused unless the
  user may create pipelines) answers the kept copy without saving it, the
  editor holds it in `unsaved_outputs` and previews on it, Use the
  recording again drops it, and Create saves it onto the new pipeline
  (`ApiActions.keep_upstream_output/3`, a failure logged without undoing
  the create).
  """

  import Phoenix.Component, only: [assign: 2, assign: 3, to_form: 1, update: 3]
  import Phoenix.LiveView, only: [push_event: 3, start_async: 3]

  alias AlterneraProxy.Editing.RenamePlan
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.PathLabel
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.SiteUpstream
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Pipelines.StepEditing
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Pipelines.StepRefs
  alias AlterneraProxy.Pipelines.StepWatchdog
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxyWeb.Components.ConditionEditor
  alias AlterneraProxyWeb.Components.HostPatternField
  alias AlterneraProxyWeb.Components.ProxyUserCondition
  alias AlterneraProxyWeb.EditingFeedback
  alias AlterneraProxyWeb.EditingPostedFields
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.PipelinesLive.DeclarationRows
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.Editor.Folds
  alias AlterneraProxyWeb.PipelinesLive.Editor.PreviewFields
  alias AlterneraProxyWeb.PipelinesLive.Editor.PreviewRuntime
  alias AlterneraProxyWeb.PipelinesLive.Editor.Save
  alias AlterneraProxyWeb.PipelinesLive.Editor.SessionBridge
  alias AlterneraProxyWeb.PipelinesLive.Editor.TextMode
  alias AlterneraProxyWeb.PipelinesLive.EditorTree
  alias AlterneraProxyWeb.PipelinesLive.ExchangePairs
  alias AlterneraProxyWeb.PipelinesLive.GuardText
  alias AlterneraProxyWeb.PipelinesLive.NewStep
  alias AlterneraProxyWeb.PipelinesLive.OnErrorRaises
  alias AlterneraProxyWeb.PipelinesLive.RenameWizard
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel
  alias AlterneraProxyWeb.PipelineWriteAccess

  # The containers an Add step... picker adds (`container:<type>`).
  @container_types ["choice", "try", "cache", "throttle", "circuit_breaker"]
  # A cache's settings its panel edits, as `set_cache_field` names them.
  # (`EditorTree.cache_limits/0` names the three limits.)
  # `statuses` is a response cache's rule, its text kept in `response`.
  @cache_fields ~w(key ttl store wait_ms max_entries max_value_bytes max_bytes statuses)

  # An `editing_cursor` event's kind and position, with only the keys the
  # session protocol names: a pointer's `rx`/`ry` clamped to 0..1, a
  # caret's `offset` (and `input`, the text input's index in its field) a
  # non-negative integer. nil is no pointer or caret.
  @cursor_name_max 200

  # Each family's event names, as its clauses match them.
  @session_events ~w(editing_blur editing_confirm_resolve editing_cursor editing_discard editing_discard_ask editing_discard_cancel editing_discard_close editing_focus editing_mark_open editing_mark_seen editing_overwrite editing_start_editing editing_take_theirs toggle_activity_all toggle_change_diff)
  @fields_events ~w(add_context add_label add_parameter add_path_label clear_access context_change declare_parameters parameter_change remove_context remove_label remove_parameter save set_host_mode update_label_value update_new_label validate)
  @steps_events ~w(reveal_node add_error_switch add_branch add_catch add_condition add_container add_node_condition add_otherwise add_step cache_upstream drop_node fold_section move_node remove_branch remove_catch remove_condition remove_node remove_otherwise restore_folds set_branch_description set_branch_id set_cache_field set_cache_rule set_catch_errors set_guard_field set_guard_on set_catch_then set_step_description set_step_id set_step_on_error set_step_timeout toggle_otherwise_collapsed toggle_part_collapsed toggle_section_collapsed toggle_step_collapsed toggle_step_enabled uncache_upstream update_condition update_condition_field update_condition_operator)
  @run_events ~w(forget_step_output run_step use_recorded_call)
  @tests_events ~w(toggle_tests tests_run_all tests_run tests_accept tests_delete save_pipeline_test
    tests_run_saved tests_toggle_history tests_show_version tests_toggle_auto
    tests_schedule_edit tests_schedule_change tests_schedule_save tests_schedule_toggle
    tests_schedule_cancel tests_schedule_remove tests_review tests_check_staleness
    tests_review_updates)
  @text_events ~w(pipeline_text_change pipeline_text_open pipeline_text_suggest)
  @preview_events ~w(clear_exchange_link link_last_match link_opened_exchange preview_context_add preview_context_remove preview_full_body preview_inputs_change preview_inputs_reset preview_sampling refresh_last_match run_preview set_exchange_id_input set_preview_source toggle_history update_exchange_link)

  @doc """
  An editor event the read-only check let through, handled by its
  family. Returns `{:noreply, socket}`, as `handle_event/3` does.
  """
  def handle(event, params, socket) when event in @session_events,
    do: session_event(event, params, socket)

  def handle(event, params, socket) when event in @fields_events,
    do: fields_event(event, params, socket)

  def handle(event, params, socket) when event in @steps_events,
    do: steps_event(event, params, socket)

  def handle(event, params, socket) when event in @run_events,
    do: run_event(event, params, socket)

  def handle(event, params, socket) when event in @preview_events,
    do: preview_event(event, params, socket)

  # The Tests panel (spec 067), its own module.
  def handle(event, params, socket) when event in @tests_events,
    do: TestsPanel.handle_event(event, params, socket)

  # The text mode (the flow's Text layout), its own module.
  def handle(event, params, socket) when event in @text_events,
    do: TextMode.handle(event, params, socket)

  # Save's question about the pipelines a renamed input reaches.
  def handle("rename_wizard_" <> _ = event, params, socket),
    do: rename_wizard_event(event, params, socket)

  # ── session ─────────────────────────────────────────────
  #
  # The editing session: where this client is (focus, caret, pointer),
  # Start editing, the draft against the stored pipeline (Take theirs,
  # Overwrite, Discard), the marks of what an agent changed, and the
  # Changes and Activity panels.

  # Where this client is: the field (or node) with the focus.
  # The page's user has seen what an agent changed there
  # (`EditingFeedback.collab/6`): the mark goes until a newer change. The
  # keys come joined by "|" from the mark's Seen, as a list from the
  # EditingFocus hook (the ones this browser saw on an earlier visit).
  defp session_event("editing_mark_seen", %{"keys" => keys}, socket) when is_binary(keys),
    do:
      {:noreply,
       socket
       |> EditingFeedback.seen(String.split(keys, "|", trim: true))
       |> TextMode.push_marks()}

  defp session_event("editing_mark_seen", %{"keys" => keys}, socket) when is_list(keys),
    do: {:noreply, socket |> EditingFeedback.seen(keys) |> TextMode.push_marks()}

  defp session_event("editing_mark_seen", params, socket) do
    Editor.log(:warning, "Editor ignored a malformed editing_mark_seen: #{inspect(params)}")
    {:noreply, socket}
  end

  # A mark's before and after, open or closed (one at a time).
  defp session_event("editing_mark_open", %{"key" => key}, socket) when is_binary(key) do
    open = if socket.assigns[:editing_mark_open] == key, do: nil, else: key
    {:noreply, assign(socket, :editing_mark_open, open)}
  end

  defp session_event("editing_focus", %{"node" => node} = params, socket) when is_binary(node) do
    tell_step(socket, node)
    {:noreply, SessionBridge.move_focus(socket, node, field_param(params["field"]))}
  end

  defp session_event("editing_focus", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored editing_focus: #{inspect(params)}")
    {:noreply, socket}
  end

  defp session_event("editing_blur", _params, socket),
    do: {:noreply, SessionBridge.move_focus(socket, nil, nil)}

  # This client's mouse pointer or text caret, for the others to see.
  defp session_event("editing_cursor", params, socket) do
    with %{editing: %{pid: pid, client_id: client_id}} <- socket.assigns,
         {:ok, kind, position} <- cursor_params(params) do
      Session.cursor(pid, client_id, kind, position)
    else
      {:error, reason} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored editing_cursor (#{reason}): #{inspect(params, limit: 20)}"
        )

      # Not in a session (it could not be joined): nobody to tell.
      _no_session ->
        :ok
    end

    {:noreply, socket}
  end

  # *Start editing*, once nobody else edits: the watcher joins as an
  # editor, then leaves as a watcher.
  defp session_event(
         "editing_start_editing",
         _params,
         %{assigns: %{editing: %{} = editing, editing_watching: [_ | _], read_only_access: false}} =
           socket
       ) do
    user = socket.assigns.current_user

    case session_call(fn -> Session.join(editing.pid, user, mode: :edit) end) do
      {:ok, client_id, snapshot} ->
        session_call(fn -> Session.leave(editing.pid, editing.client_id) end)

        {:noreply,
         socket
         |> assign(:editing, %{
           editing
           | client_id: client_id,
             doc: snapshot.document,
             rev: snapshot.rev
         })
         |> assign(:editing_watching, nil)
         |> assign(:editing_focus, nil)
         |> SessionBridge.put_read_only()
         |> SessionBridge.assign_snapshot_state(snapshot)
         |> SessionBridge.show_document(snapshot.document)
         |> SessionBridge.tell_session()}

      {:error, {:editor_cap, names}} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor: start editing refused, #{Enum.join(names, ", ")} edits"
        )

        {:noreply,
         socket
         |> assign(:editing_watching, names)
         |> assign(:editing_can_start, false)}

      {:error, reason} ->
        Editor.log(:warning, "PipelinesLive.Editor: start editing refused: #{inspect(reason)}")
        {:noreply, socket}
    end
  end

  defp session_event("editing_start_editing", _params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored editing_start_editing: not watching")
    {:noreply, socket}
  end

  # The first click on *Take theirs* or *Overwrite* only asks: the
  # callout's button row turns into a sentence and a Yes/Cancel pair. An
  # in-page question, not `data-confirm`: a browser that suppresses
  # dialogs answers `window.confirm` with false at once, and every click
  # would be cancelled.
  defp session_event("editing_confirm_resolve", %{"choice" => choice}, socket)
       when choice in ["take_theirs", "overwrite"] do
    {:noreply, assign(socket, :editing_confirm, String.to_existing_atom(choice))}
  end

  defp session_event("editing_confirm_resolve", %{"choice" => "cancel"}, socket),
    do: {:noreply, assign(socket, :editing_confirm, nil)}

  defp session_event("editing_confirm_resolve", params, socket) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor ignored editing_confirm_resolve: #{inspect(params)}"
    )

    {:noreply, socket}
  end

  # *Discard draft*: the first click asks on the draft note's own line,
  # in the page (not `data-confirm`, which a browser that suppresses
  # dialogs cancels at once).
  defp session_event("editing_discard_ask", _params, socket),
    do: {:noreply, assign(socket, :editing_discard_confirm, true)}

  defp session_event("editing_discard_cancel", _params, socket),
    do: {:noreply, assign(socket, :editing_discard_confirm, false)}

  # A saved pipeline's draft goes back to the stored pipeline: every client
  # gets `{:resync, snapshot}`, this one too. A new pipeline's draft is
  # deleted and its session stops: the editor closes. *Discard and close*,
  # in the page's close warning (which is its confirmation), discards the
  # same way and closes either way.
  defp session_event(event, _params, %{assigns: %{editing: %{} = editing}} = socket)
       when event in ["editing_discard", "editing_discard_close"] do
    new? = editing.key |> elem(2) |> String.starts_with?("new:")
    close? = event == "editing_discard_close"
    socket = assign(socket, :editing_discard_confirm, false)

    case session_call(fn -> Session.discard(editing.pid, editing.client_id) end) do
      :ok when close? ->
        Editor.notify_host(socket, {:pipeline_draft_discarded, "Unsaved changes discarded"})
        {:noreply, assign(socket, :editing, nil)}

      :ok when new? ->
        Editor.notify_host(socket, {:pipeline_draft_discarded, "Draft discarded"})
        {:noreply, assign(socket, :editing, nil)}

      :ok ->
        {:noreply,
         socket
         |> assign(:step_errors, %{})
         |> assign(:form_error, nil)
         |> Save.clear_save_warnings()
         |> NotificationHelpers.notify_info("Unsaved changes discarded")}

      {:error, access} when access in [:denied, :unknown] ->
        {:noreply, Editor.refuse_write(socket, event, access)}

      {:error, reason} ->
        Editor.log(
          :error,
          "PipelinesLive.Editor: discarding the draft failed: #{inspect(reason)}"
        )

        {:noreply,
         socket
         |> assign(:form_error, "The draft was not discarded: try again.")
         |> NotificationHelpers.notify_error("The draft was not discarded")}
    end
  end

  defp session_event(event, _params, socket)
       when event in ["editing_discard", "editing_discard_close"] do
    Editor.log(:warning, "PipelinesLive.Editor ignored #{event}: not in an editing session")
    {:noreply, socket}
  end

  # The stored pipeline changed outside the session: *Take theirs* drops
  # the unsaved edits for it, *Overwrite* saves them over it.
  defp session_event(
         "editing_take_theirs",
         _params,
         %{assigns: %{editing: %{} = editing}} = socket
       ) do
    case Session.resolve_divergence(editing.pid, editing.client_id, :take_theirs) do
      {:ok, snapshot} ->
        {:noreply,
         socket
         |> assign(:editing, %{editing | doc: snapshot.document, rev: snapshot.rev})
         |> SessionBridge.assign_snapshot_state(snapshot)
         |> SessionBridge.show_document(snapshot.document)
         |> assign(:step_errors, %{})
         |> Save.clear_save_warnings()
         |> PreviewRuntime.refresh_preview()}

      {:error, reason} ->
        Editor.log(:error, "PipelinesLive.Editor: take theirs failed: #{inspect(reason)}")

        {:noreply,
         assign(socket, :form_error, "The stored pipeline could not be loaded: try again.")}
    end
  end

  defp session_event("editing_overwrite", _params, %{assigns: %{editing: %{} = editing}} = socket) do
    socket = SessionBridge.sync_session(socket)

    case Session.resolve_divergence(editing.pid, editing.client_id, :overwrite) do
      {:ok, %{pipeline_id: id} = info} ->
        saved(socket, id, false, save_warnings(info))

      {:error, %Ash.Error.Invalid{} = error} ->
        Editor.log(:error, "Failed to save pipeline over the stored one: #{inspect(error)}")
        {:noreply, Save.assign_save_error(socket, error)}

      {:error, reason} ->
        Editor.log(:error, "PipelinesLive.Editor: overwrite failed: #{inspect(reason)}")
        {:noreply, assign(socket, :form_error, "The pipeline was not saved: #{inspect(reason)}")}
    end
  end

  # A section folds to its header (its count in place of its list); adding
  # a node to a folded section unfolds it, so the node is seen.
  # The Changes panel's *Show diff* of one item.
  defp session_event("toggle_change_diff", %{"key" => key}, socket) when is_binary(key) do
    open = socket.assigns.editing_change_open

    open =
      if MapSet.member?(open, key), do: MapSet.delete(open, key), else: MapSet.put(open, key)

    {:noreply, assign(socket, :editing_change_open, open)}
  end

  defp session_event("toggle_change_diff", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored toggle_change_diff: #{inspect(params)}")
    {:noreply, socket}
  end

  # The Activity panel's *Show all* / *Show fewer*.
  defp session_event("toggle_activity_all", _params, socket),
    do: {:noreply, update(socket, :editing_activity_all, &(not &1))}

  # An embedded editor (the flow's Parallel) tells its host the node the
  # user went into (its `data-editing-node`, a step's stored id), so the
  # flow selects that step on the canvas.
  defp tell_step(%{assigns: %{embedded: true}} = socket, node) do
    unless match?({^node, _field}, socket.assigns[:editing_focus]),
      do: Editor.notify_host(socket, {:pipeline_editor_step, node})
  end

  defp tell_step(_socket, _node), do: :ok

  # ── fields ─────────────────────────────────────────────
  #
  # The pipeline's own fields: the form (`validate`), the host mode, the
  # labels, the Parameters and Context panels, and Save.

  defp fields_event("update_new_label", %{"field" => "key", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_key, value)}
  end

  defp fields_event("update_new_label", %{"field" => "value", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_value, value)}
  end

  defp fields_event("add_label", params, socket) do
    # A pair sent with the event, else the new row as its fields' blurs
    # left it (`update_new_label`). Add's click carries the button's own
    # `value`, empty (LiveView puts an element's value in its click), so
    # a lone "value" is not a pair: taken, it dropped the value typed.
    {key, value} =
      case params do
        %{"key" => key, "value" => value} -> {key, value}
        _click -> {socket.assigns.new_label_key || "", socket.assigns.new_label_value || ""}
      end

    trimmed_key = String.trim(key)

    if trimmed_key == "" do
      {:noreply, socket}
    else
      pipeline = socket.assigns.pipeline
      updated_labels = Map.put(pipeline.labels || %{}, trimmed_key, value)
      updated_pipeline = Map.put(pipeline, :labels, updated_labels)

      {:noreply,
       socket
       |> assign(:pipeline, updated_pipeline)
       |> assign(:new_label_key, "")
       |> assign(:new_label_value, "")}
    end
  end

  defp fields_event("remove_label", %{"key" => key}, socket) do
    pipeline = socket.assigns.pipeline
    updated_labels = Map.delete(pipeline.labels || %{}, key)
    updated_pipeline = Map.put(pipeline, :labels, updated_labels)

    {:noreply, assign(socket, :pipeline, updated_pipeline)}
  end

  # The suggested path label's chip. Not `update_label_value`: a clicked
  # button sends its own (empty) `value`, which would replace a
  # `phx-value-value`.
  defp fields_event("add_path_label", %{"path" => path}, socket) do
    fields_event("update_label_value", %{"key" => PathLabel.key(), "value" => path}, socket)
  end

  defp fields_event("update_label_value", %{"key" => key, "value" => value}, socket) do
    pipeline = socket.assigns.pipeline
    updated_labels = Map.put(pipeline.labels || %{}, key, value)
    updated_pipeline = Map.put(pipeline, :labels, updated_labels)
    {:noreply, assign(socket, :pipeline, updated_pipeline)}
  end

  # ── declared parameters (spec 059 FR-008) ──────────────────────────────

  defp fields_event("add_parameter", _params, socket) do
    rows = Map.get(socket.assigns.pipeline, :parameters) || []

    if length(rows) >= Declarations.max() do
      Editor.log(
        :warning,
        "PipelinesLive.Editor ignored add_parameter: #{Declarations.max()} declared already"
      )

      {:noreply, socket}
    else
      {:noreply, put_parameters(socket, rows ++ [DeclarationRows.new_parameter("")])}
    end
  end

  defp fields_event("remove_parameter", %{"index" => index}, socket) do
    rows = Map.get(socket.assigns.pipeline, :parameters) || []

    case DeclarationRows.index(index, rows) do
      {:ok, at} ->
        {:noreply, put_parameters(socket, List.delete_at(rows, at))}

      :error ->
        Editor.log(:warning, "PipelinesLive.Editor ignored remove_parameter #{inspect(index)}")
        {:noreply, socket}
    end
  end

  # "Declare from the steps": every input the steps read and the
  # declaration lacks, as an optional text parameter, to be completed.
  defp fields_event("declare_parameters", _params, socket) do
    rows = Map.get(socket.assigns.pipeline, :parameters) || []
    lists = Draft.stored_sections(socket.assigns.sections)
    {:noreply, put_parameters(socket, DeclarationRows.declare_from_steps(lists, rows))}
  end

  defp fields_event("parameter_change", %{"parameters" => submitted}, socket)
       when is_map(submitted) do
    pipeline = socket.assigns.pipeline
    rows = Map.get(pipeline, :parameters) || []
    {:noreply, put_parameters(socket, DeclarationRows.put_submitted_parameters(rows, submitted))}
  end

  defp fields_event("parameter_change", params, socket) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor ignored a parameter change: #{inspect(Map.keys(params))}"
    )

    {:noreply, socket}
  end

  # ── declared context (spec 063 FR-020) ─────────────────────────────────

  defp fields_event("add_context", _params, socket) do
    rows = Map.get(socket.assigns.pipeline, :context) || []

    if length(rows) >= ContextDeclarations.max() do
      Editor.log(
        :warning,
        "PipelinesLive.Editor ignored add_context: #{ContextDeclarations.max()} declared already"
      )

      {:noreply, socket}
    else
      {:noreply, put_context(socket, rows ++ [DeclarationRows.new_context("")])}
    end
  end

  defp fields_event("remove_context", %{"index" => index}, socket) do
    rows = Map.get(socket.assigns.pipeline, :context) || []

    case DeclarationRows.index(index, rows) do
      {:ok, at} ->
        {:noreply, put_context(socket, List.delete_at(rows, at))}

      :error ->
        Editor.log(:warning, "PipelinesLive.Editor ignored remove_context #{inspect(index)}")
        {:noreply, socket}
    end
  end

  defp fields_event("context_change", %{"context" => submitted}, socket)
       when is_map(submitted) do
    pipeline = socket.assigns.pipeline
    rows = Map.get(pipeline, :context) || []
    {:noreply, put_context(socket, DeclarationRows.put_submitted_context(rows, submitted))}
  end

  defp fields_event("context_change", params, socket) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor ignored a context change: #{inspect(Map.keys(params))}"
    )

    {:noreply, socket}
  end

  defp fields_event("validate", %{"pipeline" => pipeline_params} = params, socket) do
    # Merge the current conditions with params
    pipeline = socket.assigns.pipeline

    # Only the field the user changed, on top of the ones typed before: the
    # form posts every field, and one another client changed while it had
    # the focus here still holds the old text (`EditingPostedFields`).
    typed =
      socket.assigns.form_params
      |> Map.merge(EditingPostedFields.take(pipeline_params, :change, target: params["_target"]))
      |> Map.delete("conditions")

    updated_params = Map.put(typed, "conditions", pipeline.conditions)

    changeset =
      pipeline
      |> Save.build_changeset(updated_params)
      |> Map.put(:action, :validate)

    # DON'T update the pipeline in the socket - this causes Ash to not see changes
    # Only update the form to show validation errors. The typed params are
    # kept so a condition or label edit rebuilds the form with them
    # (`rebuild_form/2`) instead of the values the editor opened with.
    #
    # Of this form, the preview's result depends on the host pattern and the
    # deadline (`preview_form_fields/1`; the name it also takes only labels
    # the step contexts), so only a change to one of those re-runs it: a
    # keystroke in Name, Description or Priority ran the whole pipeline
    # against the exchange for a result that could not differ.
    previous = socket.assigns.form.source

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:form_params, typed)
      |> follow_host_default(previous, changeset)
      |> follow_private_path(previous, changeset)

    socket =
      if preview_form_fields(changeset) == preview_form_fields(previous),
        do: socket,
        else: PreviewRuntime.refresh_preview(socket)

    {:noreply, socket}
  end

  # Fallback for validate events that don't have pipeline params
  # (e.g., when a condition dropdown changes)
  defp fields_event("validate", _params, socket) do
    {:noreply, socket}
  end

  # The host field's two choices. "Any host" stores `*`, which
  # `HostPattern` reads as any host, and keeps what was typed so
  # "Specific hosts" can put it back; the field never shows the `*`.
  defp fields_event("set_host_mode", %{"mode" => mode}, socket) when mode in ["any", "pattern"] do
    current = Ecto.Changeset.get_field(socket.assigns.form.source, :host_pattern)

    {host_pattern, socket} =
      case mode do
        "any" ->
          draft = if any_host_pattern?(current), do: nil, else: current
          {"*", assign(socket, :host_pattern_draft, draft)}

        "pattern" ->
          draft =
            if any_host_pattern?(current), do: socket.assigns[:host_pattern_draft], else: current

          {draft || "", socket}
      end

    form_params = Map.put(socket.assigns.form_params, "host_pattern", host_pattern)
    previous = socket.assigns.form.source

    changeset =
      socket.assigns.pipeline
      |> Save.build_changeset(form_params)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(form: to_form(changeset), form_params: form_params)
     |> follow_host_default(previous, changeset)
     |> PreviewRuntime.refresh_preview()}
  end

  # The access block emptied (`AccessFields`): what an install without the
  # client auth licence may still do to a stored block.
  defp fields_event("clear_access", _params, socket) do
    form_params =
      Map.merge(socket.assigns.form_params, %{
        "access_groups" => [],
        "access_proxy_users" => [],
        "access_scopes" => []
      })

    changeset =
      socket.assigns.pipeline
      |> Save.build_changeset(form_params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset), form_params: form_params)}
  end

  defp fields_event("save", %{"pipeline" => pipeline_params} = params, socket) do
    # The role is read again: the editor can have been open since before the
    # user's role changed.
    case PipelineWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :granted ->
        # A parameter typed just before Save may not have arrived as its
        # own change yet; the submitted form carries it.
        pipeline =
          socket.assigns.pipeline
          |> put_submitted_rows(params)

        socket = assign(socket, :pipeline, pipeline)

        # A step id, description or timeout typed just before Save may not
        # have arrived as its own change yet; the submitted form carries it.
        sections =
          socket.assigns.sections
          |> with_typed(:step_id, submitted(params, "step_id"))
          |> with_typed(:description, submitted(params, "step_description"))
          |> with_typed(:timeout_ms, submitted(params, "step_timeout"))
          |> with_typed_parts(:errors, submitted(params, "catch_errors"))
          |> with_typed_cache(submitted(params, "cache_field"))
          |> with_typed_guard(submitted(params, "guard_field"))

        stored =
          sections
          |> Draft.stored_sections()
          |> EditorTree.with_ids(Editor.previous_sections(socket.assigns))

        complete_params =
          pipeline_params
          |> Map.put("conditions", pipeline.conditions)
          |> Map.put("sections", stored)
          |> Map.put("labels", pipeline.labels || %{})
          |> Map.put("parameters", Draft.stored_parameters(Map.get(pipeline, :parameters)))
          |> Map.put("context", Map.get(pipeline, :context) || [])

        socket = assign(socket, :sections, sections)

        if socket.assigns.editing do
          # The submitted form is the last word on its fields: one typed
          # without a change event of its own is in it. Not on a field
          # another client set after this page last changed it, unless it
          # has the focus here (`EditingPostedFields`).
          posted =
            pipeline_params
            |> Map.delete("conditions")
            |> EditingPostedFields.take(:save,
              stale: socket.assigns[:editing_stale],
              focus: socket.assigns[:editing_focus]
            )

          form_params =
            socket.assigns.form_params
            |> Map.merge(posted)
            |> Map.update("enabled", nil, &checkbox/1)
            |> Map.update("private", nil, &checkbox/1)
            |> Map.update("continue", nil, &checkbox/1)
            |> Map.reject(fn {_key, value} -> is_nil(value) end)

          socket
          |> assign(:form, to_form(Save.build_changeset(pipeline, form_params)))
          |> assign(:form_params, form_params)
          |> session_save(Map.get(params, "close") == "true")
        else
          Save.save_pipeline(socket, pipeline.id, complete_params)
        end

      access ->
        {:noreply, Editor.refuse_write(socket, "save", access)}
    end
  end

  # ── steps ─────────────────────────────────────────────
  #
  # The steps: adding, moving and removing nodes, a step's Id,
  # description, timeout, error policy and Enabled, a section's, card's or
  # part's fold, the branches and catches of a container, a cache's
  # settings and rules, and the conditions of a branch, a catch, a cache
  # or the match.

  # An "Add step..." picker, named after its list (`add_step[<list key>]`):
  # a change event carries only the input's name and value. Only an
  # installed plugin this installation may use is added: the picker offers
  # no other, so anything else came from outside the page. Its last two
  # entries, `container:choice`, `container:try` and `container:cache`,
  # add a container.
  defp steps_event(
         "add_step",
         %{"_target" => ["add_step", list_key], "add_step" => picked},
         socket
       )
       when is_map(picked) do
    case Map.get(picked, list_key) do
      "container:" <> type when type in @container_types -> add_container(socket, list_key, type)
      id when is_binary(id) and id != "" -> add_step(socket, list_key, id)
      _none -> {:noreply, socket}
    end
  end

  defp steps_event("add_step", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored add_step: #{inspect(params)}")
    {:noreply, socket}
  end

  # A container at the end of the list `list`; the picker's container
  # entries arrive as `add_step` above, this event stays for a caller that
  # names the type outright.
  defp steps_event("add_container", %{"type" => type, "list" => list_key}, socket)
       when type in @container_types,
       do: add_container(socket, list_key, type)

  defp steps_event("add_container", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored add_container: #{inspect(params)}")
    {:noreply, socket}
  end

  # On error's list's button (`OnErrorRaises`): a choice with a branch per
  # error not handled yet at the end of On error, or those branches added
  # to the choice there that already switches on error types. A row's
  # + branch button carries its `type`: that type's branch alone.
  defp steps_event("add_error_switch", params, socket) do
    sections = socket.assigns.sections

    summary =
      sections
      |> Draft.stored_sections()
      |> EditorTree.with_ids(Editor.previous_sections(socket.assigns))
      |> OnErrorRaises.summary()
      |> OnErrorRaises.only(error_type_param(params))

    case OnErrorRaises.tree_change(sections, summary) do
      {:ok, sections, key} ->
        {:noreply,
         socket
         |> Editor.put_sections(sections)
         |> Editor.unfold_section("on_error")
         |> scroll_to_node(%{key: key})
         |> PreviewRuntime.refresh_preview()}

      :none ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored add_error_switch: every error has its branch " <>
            inspect(params)
        )

        {:noreply, socket}
    end
  end

  defp steps_event("toggle_section_collapsed", %{"name" => name}, socket)
       when name in ["before", "implementation", "after", "on_error"] do
    collapsed = socket.assigns.collapsed_sections

    collapsed =
      if MapSet.member?(collapsed, name),
        do: MapSet.delete(collapsed, name),
        else: MapSet.put(collapsed, name)

    {:noreply, assign(socket, :collapsed_sections, collapsed)}
  end

  defp steps_event("toggle_section_collapsed", params, socket) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor ignored toggle_section_collapsed: #{inspect(params)}"
    )

    {:noreply, socket}
  end

  # A node's Id, Description, On failure or Timeout field: the form's
  # change, `_target` naming the field (`step_id[<key>]`, …). Kept as
  # typed; save trims the id and description.
  defp steps_event("set_step_id", params, socket),
    do: set_node_field(socket, params, "step_id", :step_id)

  defp steps_event("set_step_description", params, socket),
    do: set_node_field(socket, params, "step_description", :description)

  defp steps_event("set_step_timeout", params, socket),
    do: set_node_field(socket, params, "step_timeout", :timeout_ms)

  defp steps_event("set_step_on_error", %{"_target" => ["step_on_error", key]} = params, socket) do
    case get_in(params, ["step_on_error", key]) do
      policy when policy in ["fail", "continue"] ->
        change_node(socket, key, "set_step_on_error", fn node ->
          node |> Map.put(:on_error, policy) |> Map.delete(:on_error_unset)
        end)

      other ->
        Editor.log(:warning, "PipelinesLive.Editor ignored an On failure of #{inspect(other)}")
        {:noreply, socket}
    end
  end

  defp steps_event("set_step_on_error", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored set_step_on_error: #{inspect(params)}")
    {:noreply, socket}
  end

  # A node's Enabled switch, by the node's key (it stays with the node when
  # it moves).
  defp steps_event("toggle_step_enabled", %{"key" => key}, socket) do
    change_node(socket, key, "toggle_step_enabled", fn node ->
      Map.put(node, :enabled, Map.get(node, :enabled, true) == false)
    end)
  end

  # Collapsing is the editor's own state, on the node (`:collapsed`), so it
  # moves with the node; save never stores it.
  defp steps_event("toggle_step_collapsed", %{"key" => key}, socket) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, _node, _list, _index} ->
        sections =
          EditorTree.update_node(socket.assigns.sections, key, fn node ->
            Map.put(node, :collapsed, not Map.get(node, :collapsed, false))
          end)

        info = Draft.node_info(sections, Editor.previous_sections(socket.assigns))

        {:noreply,
         socket
         |> assign(:sections, sections)
         |> push_folds(Folds.card_folds(sections, info, [key]), %{})}

      :error ->
        Editor.log(:warning, "PipelinesLive.Editor ignored toggle_step_collapsed #{inspect(key)}")
        {:noreply, socket}
    end
  end

  # A section's ⋮ menu: every card in it, at any depth, folds or opens
  # (`what` "steps"), or every branch, catch and Otherwise in it
  # (`what` "parts"). The section itself opens, so the result shows.
  defp steps_event(
         "fold_section",
         %{"section" => name, "what" => what, "collapsed" => collapsed},
         socket
       )
       when name in ["before", "implementation", "after", "on_error"] and
              what in ["steps", "parts"] and collapsed in ["true", "false"] do
    folded = Folds.fold_section(socket.assigns.sections, name, what, collapsed == "true")
    sections = Map.merge(socket.assigns.sections, folded)
    info = Draft.node_info(sections, Editor.previous_sections(socket.assigns))

    {cards, parts} =
      case what do
        "steps" -> {Folds.card_folds(folded, info, :all), %{}}
        "parts" -> {%{}, Folds.part_folds(folded, info, :all)}
      end

    {:noreply,
     socket
     |> assign(:sections, sections)
     |> Editor.unfold_section(name)
     |> push_folds(cards, parts)}
  end

  defp steps_event("fold_section", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored fold_section: #{inspect(params)}")
    {:noreply, socket}
  end

  # The folds this browser remembers for the pipeline (the `PipelineFolds`
  # hook, once it mounts): the cards whose step id is in `cards` fold, and
  # the branches, catches and Otherwise lists in `parts`
  # (`Editor.Folds`). An id the tree no longer holds (a step
  # since renamed or removed) is left out.
  defp steps_event("restore_folds", %{"cards" => cards, "parts" => parts}, socket)
       when is_list(cards) and is_list(parts) do
    if Enum.all?(cards ++ parts, &is_binary/1) do
      sections = socket.assigns.sections
      info = Draft.node_info(sections, Editor.previous_sections(socket.assigns))
      {sections, unknown} = Folds.restore(sections, info, cards, parts)

      if unknown != [] do
        Editor.log(
          :debug,
          "PipelinesLive.Editor restore_folds: no step or part #{Enum.join(unknown, ", ")}"
        )
      end

      {:noreply, assign(socket, :sections, sections)}
    else
      Editor.log(
        :warning,
        "PipelinesLive.Editor ignored restore_folds: #{inspect({cards, parts})}"
      )

      {:noreply, socket}
    end
  end

  defp steps_event("restore_folds", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored restore_folds: #{inspect(params)}")
    {:noreply, socket}
  end

  # A pair's link on a card (`NodeCard`): the other half of the pair
  # comes into view.
  defp steps_event("reveal_node", %{"key" => key}, socket) when is_binary(key),
    do: {:noreply, Editor.reveal_node(socket, key)}

  defp steps_event("reveal_node", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored reveal_node: #{inspect(params)}")
    {:noreply, socket}
  end

  # Move up / move down, within the node's list.
  defp steps_event("move_node", %{"key" => key, "direction" => direction}, socket) do
    case EditorTree.shift(socket.assigns.sections, key, direction) do
      {:ok, sections} ->
        put_paired(socket, sections, "move_node")

      :error ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored move_node #{inspect(key)} #{direction}"
        )

        {:noreply, socket}
    end
  end

  # A drop from the `SortableNodes` hook: the node `key` to `index` of the
  # list `list`, which may be another list, at any depth.
  defp steps_event("drop_node", %{"key" => key, "list" => list_key, "index" => index}, socket) do
    with {at, ""} <- Integer.parse(to_string(index)),
         {:ok, sections} <- EditorTree.move(socket.assigns.sections, key, list_key, at) do
      put_paired(socket, sections, "drop_node")
    else
      {:error, reason} ->
        Editor.log(:warning, "PipelinesLive.Editor ignored drop_node #{inspect(key)}: #{reason}")
        {:noreply, socket}

      _not_a_number ->
        Editor.log(:warning, "PipelinesLive.Editor ignored drop_node at #{inspect(index)}")
        {:noreply, socket}
    end
  end

  defp steps_event("remove_node", %{"key" => key}, socket) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, _node, _list, _index} ->
        put_paired(socket, EditorTree.remove(socket.assigns.sections, key), "remove_node")

      :error ->
        Editor.log(:warning, "PipelinesLive.Editor ignored remove_node #{inspect(key)}")
        {:noreply, socket}
    end
  end

  # The Upstream card's "Cache its response": the pivot Upstream wrapped
  # in a new cache, the response cache, where it stands (Implementation or
  # the Try around it). The generic picker still refuses a container next
  # to the pivot (`add_container/3`).
  defp steps_event("cache_upstream", _params, socket) do
    case EditorTree.cache_pivot_upstream(socket.assigns.sections) do
      {:ok, sections, cache} ->
        {:noreply,
         socket
         |> Editor.put_sections(sections)
         |> Editor.unfold_section("implementation")
         |> scroll_to_node(cache)
         |> PreviewRuntime.refresh_preview()}

      :error ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored cache_upstream: the pivot is not a bare Upstream step"
        )

        {:noreply, socket}
    end
  end

  # The response cache's "Remove the cache": the bare Upstream again.
  defp steps_event("uncache_upstream", %{"key" => key}, socket) do
    case EditorTree.uncache_pivot_upstream(socket.assigns.sections, key) do
      {:ok, sections, upstream} ->
        {:noreply,
         socket
         |> Editor.put_sections(sections)
         |> scroll_to_node(upstream)
         |> PreviewRuntime.refresh_preview()}

      :error ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored uncache_upstream #{inspect(key)}: not the response cache"
        )

        {:noreply, socket}
    end
  end

  # A choice's branches and otherwise.
  defp steps_event("add_branch", %{"key" => key}, socket) do
    change_container(socket, key, :choice, "add_branch", fn choice ->
      %{choice | branches: choice.branches ++ [EditorTree.new_branch(nil)]}
    end)
  end

  # A branch's Id and Description fields (`branch_id[<branch key>]`,
  # `branch_description[<branch key>]`), kept as typed; save trims them.
  defp steps_event("set_branch_id", %{"_target" => ["branch_id", key]} = params, socket) do
    set_branch_field(socket, key, get_in(params, ["branch_id", key]), :step_id, "set_branch_id")
  end

  defp steps_event(
         "set_branch_description",
         %{"_target" => ["branch_description", key]} = params,
         socket
       ) do
    set_branch_field(
      socket,
      key,
      get_in(params, ["branch_description", key]),
      :description,
      "set_branch_description"
    )
  end

  defp steps_event("set_branch_id", params, socket),
    do: ignore_part(socket, "set_branch_id", params)

  defp steps_event("set_branch_description", params, socket),
    do: ignore_part(socket, "set_branch_description", params)

  # A choice's Otherwise folds to its header row (editor state on the
  # choice, `:otherwise_collapsed`, never saved).
  defp steps_event("toggle_otherwise_collapsed", %{"key" => key}, socket) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, %{kind: :choice}, _list, _index} ->
        sections =
          EditorTree.update_node(socket.assigns.sections, key, fn choice ->
            Map.put(
              choice,
              :otherwise_collapsed,
              not Map.get(choice, :otherwise_collapsed, false)
            )
          end)

        info = Draft.node_info(sections, Editor.previous_sections(socket.assigns))

        {:noreply,
         socket
         |> assign(:sections, sections)
         |> push_folds(%{}, Folds.part_folds(sections, info, [key <> "/otherwise"]))}

      _other ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored toggle_otherwise_collapsed for #{inspect(key)}: no such choice"
        )

        {:noreply, socket}
    end
  end

  # A branch or catch folds to its header row (editor state on the part,
  # `:collapsed`, never saved).
  defp steps_event("toggle_part_collapsed", %{"key" => key}, socket) do
    {:noreply, socket} =
      change_part(socket, key, "toggle_part_collapsed", fn part ->
        Map.put(part, :collapsed, not Map.get(part, :collapsed, false))
      end)

    sections = socket.assigns.sections
    info = Draft.node_info(sections, Editor.previous_sections(socket.assigns))
    {:noreply, push_folds(socket, %{}, Folds.part_folds(sections, info, [key]))}
  end

  defp steps_event("remove_branch", %{"key" => key, "branch" => branch_key}, socket) do
    change_container(socket, key, :choice, "remove_branch", fn choice ->
      %{choice | branches: Enum.reject(choice.branches, &(&1.key == branch_key))}
    end)
  end

  defp steps_event("add_otherwise", %{"key" => key}, socket) do
    change_container(socket, key, :choice, "add_otherwise", fn choice ->
      %{choice | otherwise: choice.otherwise || []}
    end)
  end

  defp steps_event("remove_otherwise", %{"key" => key}, socket) do
    change_container(socket, key, :choice, "remove_otherwise", &%{&1 | otherwise: nil})
  end

  # A try's catches.
  defp steps_event("add_catch", %{"key" => key}, socket) do
    change_container(socket, key, :try, "add_catch", fn node ->
      %{node | catches: node.catches ++ [EditorTree.new_catch()]}
    end)
  end

  defp steps_event("remove_catch", %{"key" => key, "catch" => catch_key}, socket) do
    change_container(socket, key, :try, "remove_catch", fn node ->
      %{node | catches: Enum.reject(node.catches, &(&1.key == catch_key))}
    end)
  end

  # A catch's Errors (`catch_errors[<catch key>]`, as typed) and Then
  # (`catch_then[<catch key>]`).
  defp steps_event("set_catch_errors", %{"_target" => ["catch_errors", key]} = params, socket) do
    case get_in(params, ["catch_errors", key]) do
      text when is_binary(text) ->
        change_part(socket, key, "set_catch_errors", &%{&1 | errors: text})

      _ ->
        ignore_part(socket, "set_catch_errors", params)
    end
  end

  defp steps_event("set_catch_then", %{"_target" => ["catch_then", key]} = params, socket) do
    case get_in(params, ["catch_then", key]) do
      then when then in ["continue", "propagate"] ->
        change_part(socket, key, "set_catch_then", &%{&1 | then: then})

      _ ->
        ignore_part(socket, "set_catch_then", params)
    end
  end

  defp steps_event(event, params, socket) when event in ["set_catch_errors", "set_catch_then"],
    do: ignore_part(socket, event, params)

  # A cache's settings (`cache_field[<cache key>][<field>]`), kept as
  # typed; `EditorTree` stores them as `set_cache` keeps them.
  defp steps_event(
         "set_cache_field",
         %{"_target" => ["cache_field", key, field]} = params,
         socket
       )
       when field in @cache_fields do
    case get_in(params, ["cache_field", key, field]) do
      text when is_binary(text) ->
        change_container(
          socket,
          key,
          :cache,
          "set_cache_field",
          &put_cache_field(&1, field, text)
        )

      _ ->
        ignore_part(socket, "set_cache_field", params)
    end
  end

  defp steps_event("set_cache_field", params, socket),
    do: ignore_part(socket, "set_cache_field", params)

  # A response cache's yes/no rule (`cache_rule[<cache key>][<rule>]`,
  # a hidden "false" before the checkbox's "true").
  defp steps_event("set_cache_rule", %{"_target" => ["cache_rule", key, rule]} = params, socket) do
    case get_in(params, ["cache_rule", key, rule]) do
      value when value in ["true", "false"] ->
        if rule in EditorTree.cache_rules(),
          do:
            change_container(
              socket,
              key,
              :cache,
              "set_cache_rule",
              &%{&1 | response: Map.put(&1.response, rule, value == "true")}
            ),
          else: ignore_part(socket, "set_cache_rule", params)

      _ ->
        ignore_part(socket, "set_cache_rule", params)
    end
  end

  defp steps_event("set_cache_rule", params, socket),
    do: ignore_part(socket, "set_cache_rule", params)

  # A throttle's or circuit breaker's setting
  # (`guard_field[<node key>][<field>]`), kept as typed; `EditorTree`
  # stores it as `set_guard` keeps it.
  defp steps_event(
         "set_guard_field",
         %{"_target" => ["guard_field", key, field]} = params,
         socket
       ) do
    with text when is_binary(text) <- get_in(params, ["guard_field", key, field]),
         {:ok, %{kind: kind}, _list, _index} when kind in [:throttle, :circuit_breaker] <-
           EditorTree.find(socket.assigns.sections, key),
         true <- field in guard_text_fields(kind) do
      change_container(socket, key, kind, "set_guard_field", &put_guard(&1, field, text))
    else
      _ -> ignore_part(socket, "set_guard_field", params)
    end
  end

  defp steps_event("set_guard_field", params, socket),
    do: ignore_part(socket, "set_guard_field", params)

  # A circuit breaker's outcome checkbox (`guard_on[<node key>][<outcome>]`,
  # a hidden "false" before the checkbox's "true"): the outcomes it
  # counts, in their order; none left keeps the one there was.
  defp steps_event("set_guard_on", %{"_target" => ["guard_on", key, outcome]} = params, socket) do
    with value when value in ["true", "false"] <- get_in(params, ["guard_on", key, outcome]),
         true <- outcome in Guards.failure_kinds() do
      change_container(socket, key, :circuit_breaker, "set_guard_on", fn node ->
        counted = GuardText.failures_counted(node.guard["on"])
        counted = if value == "true", do: [outcome | counted], else: counted -- [outcome]
        on = Enum.filter(Guards.failure_kinds(), &(&1 in counted))
        if on == [], do: node, else: put_guard(node, "on", on)
      end)
    else
      _ -> ignore_part(socket, "set_guard_on", params)
    end
  end

  defp steps_event("set_guard_on", params, socket),
    do: ignore_part(socket, "set_guard_on", params)

  # The match's condition picker.
  defp steps_event("add_condition", %{"condition_type" => condition_type}, socket)
       when condition_type != "" do
    pipeline = socket.assigns.pipeline
    conditions = Editor.list_to_map_for_ui(Map.get(pipeline, :conditions))
    new_key = EditorTree.new_key("cond_")

    new_conditions =
      Map.put(conditions, new_key, ConditionEditor.default_condition(condition_type))

    {:noreply, put_match_conditions(socket, new_conditions)}
  end

  defp steps_event("add_condition", _params, socket) do
    # Ignore when no selection
    {:noreply, socket}
  end

  # A branch's or catch's condition picker (`node_condition_type[<owner>]`).
  defp steps_event(
         "add_node_condition",
         %{"_target" => ["node_condition_type", owner], "node_condition_type" => picked},
         socket
       )
       when is_map(picked) do
    sections = socket.assigns.sections
    type = Map.get(picked, owner)
    allowed = ConditionEditor.node_types(side_of_part(sections, owner))

    cond do
      type in [nil, ""] ->
        {:noreply, socket}

      not Enum.any?(allowed, &(elem(&1, 1) == type)) ->
        Editor.log(:warning, "PipelinesLive.Editor refused a #{inspect(type)} condition here")
        {:noreply, socket}

      true ->
        condition = ConditionEditor.default_condition(type)

        change_part(socket, owner, "add_node_condition", fn part ->
          %{part | conditions: Map.put(part.conditions, EditorTree.new_key("cond_"), condition)}
        end)
    end
  end

  defp steps_event("add_node_condition", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored add_node_condition: #{inspect(params)}")
    {:noreply, socket}
  end

  defp steps_event("remove_condition", %{"key" => key}, socket) do
    {:noreply, change_condition(socket, key, :remove)}
  end

  # The proxy user select names itself after its condition: a change event
  # carries the input's own name and value, not its phx-value-* attributes.
  defp steps_event("update_condition", %{"proxy_user_condition" => _} = params, socket) do
    {key, value} = ProxyUserCondition.changed(params)
    {:noreply, change_condition(socket, key, &Map.put(&1, "value", value))}
  end

  defp steps_event(
         "update_condition",
         %{"key" => key, "field" => field, "value" => value},
         socket
       ) do
    {:noreply, change_condition(socket, key, &Map.put(&1, field, value))}
  end

  defp steps_event("update_condition", params, socket) do
    Editor.log(:debug, "Ignoring update_condition event: #{inspect(params)}")
    {:noreply, socket}
  end

  defp steps_event("update_condition_operator", params, socket) do
    case extract_operator_key_value(params) do
      {key, value} when is_binary(key) and is_binary(value) ->
        {:noreply, change_condition(socket, key, &Map.put(&1, "operator", value))}

      _ ->
        {:noreply, socket}
    end
  end

  # A field of a variable, response status, response header or error condition
  # (`condition[<key>][<field>]`).
  defp steps_event(
         "update_condition_field",
         %{"_target" => ["condition", key, field]} = params,
         socket
       )
       when field in ["name", "path", "operator", "value", "key", "id", "output"] do
    case get_in(params, ["condition", key, field]) do
      # A `step` condition's step picked anew: its output and key were the
      # old step's, so they are picked again; a new output drops the key.
      value when is_binary(value) and field in ["id", "output"] ->
        {:noreply,
         change_condition(socket, key, fn condition ->
           cond do
             Map.get(condition, field) == value ->
               condition

             field == "id" ->
               condition |> Map.merge(%{"id" => value, "output" => ""}) |> Map.delete("key")

             true ->
               condition |> Map.put("output", value) |> Map.delete("key")
           end
         end)}

      value when is_binary(value) ->
        {:noreply, change_condition(socket, key, &Map.put(&1, field, value))}

      _ ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored update_condition_field: #{inspect(params)}"
        )

        {:noreply, socket}
    end
  end

  defp steps_event("update_condition_field", params, socket) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor ignored update_condition_field: #{inspect(params)}"
    )

    {:noreply, socket}
  end

  # ── run ─────────────────────────────────────────────
  #
  # A step that reaches outside: Run, Forget its output, Use the recorded
  # call.

  # Run: sends the step's call for real and keeps its output on the saved
  # pipeline (`ApiActions.run_step/2`, which refuses a user who may not
  # edit the pipeline before anything is sent). The call can take up to
  # the step's timeout, so it runs in a task; the button shows it running.
  defp run_event("run_step", %{"step-id" => step_id}, socket) when is_binary(step_id) do
    cond do
      socket.assigns.running ->
        Editor.log(
          :info,
          "PipelinesLive.Editor ignored run_step #{step_id}: step " <>
            "#{socket.assigns.running} of #{PreviewRuntime.pipeline_label(socket)} is running"
        )

        {:noreply, socket}

      unsaved_call?(socket.assigns, step_id) ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns

        arguments = %{
          exchange_id: socket.assigns.preview_exchange_id,
          pipeline: Save.preview_pipeline(socket)
        }

        {:noreply,
         socket
         |> assign(:running, step_id)
         |> assign(:run_error, nil)
         |> start_async(:call_upstream, fn ->
           ApiActions.call_upstream(arguments, %{actor: user, tenant: tenant_id})
         end)}

      not can_run?(socket.assigns) ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor refused run_step #{step_id} of #{PreviewRuntime.pipeline_label(socket)}: " <>
            "the pipeline is not saved or has no exchange to preview against"
        )

        {:noreply, assign(socket, :run_error, %{step_id: step_id, message: run_needs()})}

      true ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        arguments = run_arguments(socket, step_id)

        {:noreply,
         socket
         |> assign(:running, step_id)
         |> assign(:run_error, nil)
         |> start_async(:run_step, fn ->
           # A step past its timeout is stopped with this task
           # (`Pipelines.StepWatchdog`).
           StepWatchdog.enable()
           ApiActions.run_step(arguments, %{actor: user, tenant: tenant_id})
         end)}
    end
  end

  # An unsaved pipeline's call is only held here: forgetting drops it.
  defp run_event("forget_step_output", %{"step-id" => step_id}, socket)
       when is_binary(step_id) and is_nil(socket.assigns.pipeline.id) do
    {:noreply,
     socket
     |> assign(:run_error, nil)
     |> assign(:unsaved_outputs, Map.delete(socket.assigns.unsaved_outputs, step_id))
     |> PreviewRuntime.reload_step_outputs()}
  end

  defp run_event("forget_step_output", %{"step-id" => step_id}, socket)
       when is_binary(step_id) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    case ApiActions.forget_step_output(
           %{pipeline_id: pipeline.id, step_id: step_id},
           %{actor: user, tenant: tenant_id}
         ) do
      {:ok, _forgotten} ->
        {:noreply, socket |> assign(:run_error, nil) |> PreviewRuntime.reload_step_outputs()}

      {:error, error} ->
        {:noreply, PreviewRuntime.run_step_failed(socket, step_id, "forget the output of", error)}
    end
  end

  defp run_event("use_recorded_call", %{"step-id" => step_id}, socket)
       when is_binary(step_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case ApiActions.use_recorded_call(run_arguments(socket, step_id), %{
           actor: user,
           tenant: tenant_id
         }) do
      {:ok, _shown} ->
        {:noreply, socket |> assign(:run_error, nil) |> PreviewRuntime.reload_step_outputs()}

      {:error, error} ->
        {:noreply,
         PreviewRuntime.run_step_failed(socket, step_id, "use the recorded call of", error)}
    end
  end

  defp run_event(event, params, socket)
       when event in ["run_step", "forget_step_output", "use_recorded_call"] do
    Editor.log(:warning, "PipelinesLive.Editor ignored #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  # ── preview ─────────────────────────────────────────────
  #
  # The preview and the exchange it runs against: History, sampling, the
  # full body, the preview's inputs, Run preview, its source, and the
  # linked exchange and the last match.

  defp preview_event("toggle_history", _params, socket) do
    {:noreply, assign(socket, :show_history, !socket.assigns.show_history)}
  end

  # Refresh: reads the exchange again (it may have been deleted since the
  # editor opened) and re-runs the preview. With "Last match" selected it
  # first looks for the last match again, so the preview moves to a newer
  # one.
  # The preview's sampling controls (`PreviewPanel.sampling_controls/1`):
  # this editor session's, read-only editors included, since nothing is
  # written.
  defp preview_event("preview_sampling", %{"sampling" => params}, socket) when is_map(params) do
    sampling = PreviewFields.posted_sampling(socket.assigns.preview_sampling, params)

    {:noreply,
     socket
     |> assign(:preview_sampling, sampling)
     |> PreviewRuntime.assign_json_paths()
     |> PreviewRuntime.refresh_preview()}
  end

  # One run on the whole response body; the next change samples again.
  defp preview_event("preview_full_body", _params, socket) do
    {:noreply, PreviewRuntime.refresh_preview(socket, true)}
  end

  # A value typed over a recorded input (`PreviewPanel.inputs/1`): kept
  # when it differs from the recorded text, and the preview runs again.
  defp preview_event("preview_inputs_change", %{"inputs" => params}, socket) do
    edits = PreviewFields.posted_input_edits(socket.assigns.preview_inputs, params)

    {:noreply,
     socket
     |> assign(:preview_input_edits, edits)
     |> put_parameter_edits(params)
     |> put_preview_context(params)
     |> PreviewRuntime.refresh_preview()}
  end

  defp preview_event("preview_inputs_change", _params, socket), do: {:noreply, socket}

  defp preview_event("preview_inputs_reset", _params, socket) do
    {:noreply,
     socket
     |> assign(:preview_input_edits, Editor.no_input_edits())
     |> assign(:preview_parameter_edits, %{})
     |> assign(:preview_context, nil)
     |> PreviewRuntime.refresh_preview()}
  end

  # The preview's Context group (spec 063): a row more, or one less.
  defp preview_event("preview_context_add", _params, socket) do
    rows = PreviewFields.preview_context_rows(socket.assigns) ++ [%{"name" => "", "value" => ""}]
    {:noreply, socket |> assign(:preview_context, rows) |> PreviewRuntime.refresh_preview()}
  end

  defp preview_event("preview_context_remove", %{"index" => index}, socket) do
    rows = PreviewFields.preview_context_rows(socket.assigns)

    case DeclarationRows.index(index, rows) do
      {:ok, at} ->
        {:noreply,
         socket
         |> assign(:preview_context, List.delete_at(rows, at))
         |> PreviewRuntime.refresh_preview()}

      :error ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored preview_context_remove #{inspect(index)}"
        )

        {:noreply, socket}
    end
  end

  defp preview_event("run_preview", _params, socket) do
    case socket.assigns.preview_kind do
      nil ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored run_preview: no exchange to preview against"
        )

        {:noreply, socket}

      kind ->
        socket =
          if kind == :last,
            do: assign(socket, :last_match, PreviewRuntime.fetch_last_match(socket)),
            else: socket

        {:noreply,
         socket
         |> PreviewRuntime.assign_preview_target()
         |> assign(:preview_exchange, nil)
         |> PreviewRuntime.refresh_preview()}
    end
  end

  # The preview selector. The choice goes into the URL through the page,
  # which hands it back as `preview_choice`.
  defp preview_event("set_preview_source", %{"source" => choice}, socket)
       when choice in ["opened", "source", "last"] do
    Editor.notify_host(socket, {:pipeline_editor_preview, choice})
    {:noreply, socket}
  end

  defp preview_event("set_preview_source", params, socket) do
    Editor.log(:warning, "PipelinesLive.Editor ignored a preview choice: #{inspect(params)}")
    {:noreply, socket}
  end

  # The Connected Exchange box, as the Mock/Spy editor's: the pasted id, then
  # Update links it once it names an exchange the user can read in the
  # tenant; Clear removes the link. Both change the editor's state; Save
  # writes it.
  defp preview_event("set_exchange_id_input", %{"exchange_id" => exchange_id}, socket) do
    {:noreply, assign(socket, :exchange_id_input, exchange_id)}
  end

  # Update, or Enter in the box (its own form's submit, which carries the
  # input's value).
  defp preview_event("update_exchange_link", params, socket) do
    typed = Map.get(params, "exchange_id", socket.assigns.exchange_id_input)

    case String.trim(typed || "") do
      "" -> {:noreply, socket}
      exchange_id -> {:noreply, link_exchange(socket, exchange_id)}
    end
  end

  # The refresh button after "Last matched …" in the header: reads the last
  # match again. The header, the selector's Last match and Link to last
  # match follow; a preview on the last match runs again against it (as
  # Refresh does), any other preview stays where it is.
  defp preview_event("refresh_last_match", _params, %{assigns: %{pipeline: %{id: nil}}} = socket) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor ignored refresh_last_match: the pipeline is not saved"
    )

    {:noreply, socket}
  end

  defp preview_event("refresh_last_match", _params, socket) do
    before = PreviewRuntime.last_match_exchange_id(socket.assigns.last_match)
    last_match = PreviewRuntime.fetch_last_match(socket)

    Editor.log(
      :info,
      "PipelinesLive.Editor refreshed the last match of #{PreviewRuntime.pipeline_label(socket)}: " <>
        "exchange #{inspect(before)} -> #{inspect(PreviewRuntime.last_match_exchange_id(last_match))}"
    )

    socket =
      socket
      |> assign(:last_match, last_match)
      |> PreviewRuntime.assign_preview_target()

    socket =
      if socket.assigns.preview_kind == :last,
        do: socket |> assign(:preview_exchange, nil) |> PreviewRuntime.refresh_preview(),
        else: socket

    {:noreply, socket}
  end

  defp preview_event("link_last_match", _params, socket) do
    case socket.assigns.last_match do
      {:ok, %{exchange_id: exchange_id}} when is_binary(exchange_id) ->
        {:noreply, link_exchange(socket, exchange_id)}

      other ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored link_last_match: no last match (#{inspect(other)})"
        )

        {:noreply, socket}
    end
  end

  # "Link it" under the Connected Exchange box: links the exchange the editor
  # was opened from, as Update links a pasted id.
  defp preview_event("link_opened_exchange", _params, socket) do
    case PreviewRuntime.opened_exchange_id(socket.assigns) do
      nil ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored link_opened_exchange: no opened exchange " <>
            "(#{inspect(socket.assigns.opened_exchange)})"
        )

        {:noreply, socket}

      exchange_id ->
        {:noreply, link_exchange(socket, exchange_id)}
    end
  end

  defp preview_event("clear_exchange_link", _params, socket) do
    Editor.log(
      :info,
      "PipelinesLive.Editor cleared the linked exchange of #{PreviewRuntime.pipeline_label(socket)}"
    )

    {:noreply,
     socket
     |> assign(:linked_exchange_id, nil)
     |> PreviewRuntime.assign_preview_target()
     |> PreviewRuntime.refresh_preview()}
  end

  # ── helpers only these events use ─────────────────────────────

  defp session_call(fun) do
    fun.()
  catch
    :exit, reason ->
      Editor.log(
        :error,
        "PipelinesLive.Editor: the editing session did not answer: #{inspect(reason)}"
      )

      {:error, {:session_down, reason}}
  end

  defp field_param(field) when is_binary(field) and field != "", do: field
  defp field_param(_field), do: nil

  defp cursor_params(%{"kind" => kind} = params) when kind in ["pointer", "caret"] do
    kind = String.to_existing_atom(kind)

    case cursor_position(kind, Map.get(params, "position")) do
      {:ok, position} -> {:ok, kind, position}
      :error -> {:error, "bad #{kind} position"}
    end
  end

  defp cursor_params(_params), do: {:error, "bad kind"}

  defp cursor_position(_kind, nil), do: {:ok, nil}

  defp cursor_position(:pointer, %{"node" => node, "rx" => rx, "ry" => ry} = position)
       when is_number(rx) and is_number(ry) do
    with {:ok, node, field} <- cursor_place(node, Map.get(position, "field")) do
      {:ok, %{"node" => node, "field" => field, "rx" => unit(rx), "ry" => unit(ry)}}
    end
  end

  defp cursor_position(:caret, %{"node" => node, "offset" => offset} = position)
       when is_integer(offset) and offset >= 0 do
    input = Map.get(position, "input", 0)

    with true <- is_integer(input) and input >= 0,
         {:ok, node, field} <- cursor_place(node, Map.get(position, "field")) do
      {:ok, %{"node" => node, "field" => field, "offset" => offset, "input" => input}}
    else
      _bad -> :error
    end
  end

  defp cursor_position(_kind, _position), do: :error

  defp cursor_place(node, field)
       when is_binary(node) and node != "" and byte_size(node) <= @cursor_name_max and
              (is_nil(field) or (is_binary(field) and byte_size(field) <= @cursor_name_max)),
       do: {:ok, node, field_param(field)}

  defp cursor_place(_node, _field), do: :error

  defp unit(value), do: value |> max(0) |> min(1) |> Kernel.*(1.0)

  # Save, through the session: the editor's last changes first (a field
  # typed just before Save), then the session stores the working copy.
  defp session_save(socket, close?) do
    socket = SessionBridge.sync_session(socket)

    if socket.assigns.editing_refused == [] do
      %{editing: editing, tenant_id: tenant_id, current_user: user} = socket.assigns

      case RenameWizard.prepare(editing.pid, tenant_id, user) do
        :none ->
          commit(socket, close?, [])

        {:open, wizard} ->
          {:noreply, assign(socket, :rename_wizard, %{wizard | close?: close?})}

        {:error, message} ->
          {:noreply, assign(socket, :form_error, "The pipeline was not saved: #{message}")}
      end
    else
      # A change the session refused (a malformed or taken step id) is
      # still on the page: saving now would store something else than
      # what the page shows.
      Editor.log(
        :warning,
        "PipelinesLive.Editor: save refused, the editor holds changes the session refused: " <>
          inspect(socket.assigns.editing_refused)
      )

      {:noreply,
       socket
       |> assign(:step_errors, refusal_errors(socket))
       |> assign(:form_error, "The pipeline was not saved: a step needs attention.")}
    end
  end

  defp refusal_errors(socket) do
    socket
    |> assign(:step_errors, %{})
    |> SessionBridge.show_refusals(socket.assigns.editing_refused)
    |> Map.get(:assigns)
    |> Map.fetch!(:step_errors)
  end

  # The rename wizard's events (`RenameWizard`): its next step, or the save
  # it asks for, with the writes to the pipelines said Yes to, or alone.
  defp rename_wizard_event(event, _params, %{assigns: %{rename_wizard: nil}} = socket) do
    Editor.log(:warning, "PipelinesLive.Editor: #{event} with no rename wizard open")
    {:noreply, socket}
  end

  defp rename_wizard_event(event, params, socket) do
    wizard = socket.assigns.rename_wizard

    case RenameWizard.event(wizard, event, params) do
      {:ok, wizard} ->
        {:noreply, assign(socket, :rename_wizard, wizard)}

      :cancel ->
        {:noreply, assign(socket, :rename_wizard, nil)}

      :save_only ->
        socket |> assign(:rename_wizard, nil) |> commit(wizard.close?, [])

      :save ->
        case RenameWizard.final(wizard, socket.assigns.current_user) do
          {:ok, writes} ->
            commit(socket, wizard.close?, writes)

          {:moved, wizard} ->
            {:noreply, assign(socket, :rename_wizard, wizard)}

          {:error, message} ->
            {:noreply, assign(socket, :rename_wizard, %{wizard | notice: message})}
        end
    end
  end

  defp commit(socket, close?, writes) do
    editing = socket.assigns.editing

    case Session.commit(editing.pid, editing.client_id, close: close?, with: writes) do
      {:ok, %{created: true, pipeline_id: id} = info} ->
        Save.created(socket, id, close?, save_warnings(info))
        {:noreply, socket |> assign(:editing, nil) |> assign(:rename_wizard, nil)}

      {:ok, %{pipeline_id: id} = info} ->
        info = RenameWizard.settled(socket.assigns.rename_wizard, info)
        saved(assign(socket, :rename_wizard, nil), id, close?, save_warnings(info))

      {:error, {:with, index, reason}} when socket.assigns.rename_wizard != nil ->
        {:noreply,
         assign(
           socket,
           :rename_wizard,
           RenameWizard.failed(socket.assigns.rename_wizard, index, reason)
         )}

      {:error, {:base_moved, info}} ->
        {:noreply,
         socket
         |> assign(:rename_wizard, nil)
         |> assign(:editing_diverged, info)
         |> assign(:editing_confirm, nil)
         |> assign(:form_error, nil)}

      {:error, access} when access in [:denied, :unknown] ->
        {:noreply, Editor.refuse_write(socket, "save", access)}

      {:error, error} ->
        if editing.key |> elem(2) |> String.starts_with?("new:"),
          do: Editor.log(:error, "Failed to create pipeline: #{inspect(error)}"),
          else: Editor.log(:error, "Failed to update pipeline: #{inspect(error)}")

        {:noreply, socket |> assign(:rename_wizard, nil) |> Save.assign_save_error(error)}
    end
  catch
    :exit, reason ->
      Editor.log(
        :error,
        "PipelinesLive.Editor: the editing session did not answer Save: #{inspect(reason)}"
      )

      {:noreply, assign(socket, :form_error, "The pipeline was not saved: try again.")}
  end

  # The warnings a save returned (`Session.commit/3`: the record's
  # `ValidateDeclarations` warnings), for the page to show.
  defp save_warnings(info), do: Map.get(info, :warnings, [])

  # Saved and staying open (D1): the page shows the stored pipeline as the
  # one the editor opened on, so a re-render keeps the editor as it is. The
  # page shows the save's `warnings` above the Save bar (kept open) or as a
  # notification (closed).
  defp saved(socket, id, close?, warnings) do
    case Ash.get(AlterneraProxy.Pipelines.Pipeline, id, actor: socket.assigns.current_user) do
      {:ok, pipeline} ->
        PipelineTests.after_save(pipeline.id, pipeline.tenant_id,
          actor: socket.assigns.current_user
        )

        Editor.notify_host(
          socket,
          {:pipeline_saved, if(close?, do: :updated, else: {:kept_open, pipeline}), warnings}
        )

        {:noreply,
         socket
         |> assign(:given_pipeline, pipeline)
         |> assign(
           :step_outputs,
           PreviewRuntime.read_step_outputs(pipeline, socket.assigns, socket)
         )
         |> assign(:step_errors, %{})
         |> assign(:form_error, nil)
         |> assign(:editing_diverged, nil)
         |> assign(:editing_confirm, nil)}

      {:error, error} ->
        Editor.log(
          :error,
          "PipelinesLive.Editor: saved pipeline #{id} could not be read back: #{inspect(error)}"
        )

        Editor.notify_host(socket, {:pipeline_saved, :updated, warnings})
        {:noreply, socket}
    end
  end

  # The content type a new step's field starts with: the one the step
  # would see at its place on `side` of the preview exchange, as the
  # enabled steps before it leave it (`Pipelines.Preview.step_content_type/4`).
  # nil without an exchange or a content type.
  defp step_content_type(socket, sections, key, side) do
    case PreviewRuntime.step_input_pipeline(socket, sections, key) do
      {:ok, pipeline, exchange} ->
        Pipelines.Preview.step_content_type(pipeline, exchange, side)

      {:none, why} ->
        Editor.log(:info, "PipelinesLive.Editor: no content type for step #{key}: #{why}")
        nil
    end
  end

  # A new pipeline's sections follow its host pattern while they are still
  # the default for the host before (`Flow.default_sections/1`):
  # `[Upstream]` on the forward proxy, `[Continue]` on a reverse site with
  # an upstream, an empty Implementation on an answer-only one
  # (`SiteUpstream.site/3`). Sections the user edited, or a saved
  # pipeline's, stay as they are. A pivot the user chose counts as edited
  # even though it is another host's default: a Continue put in place of the
  # forward proxy's Upstream is kept when the host is typed after it, not
  # swapped back. The site is kept either way, for the mode control's
  # Upstream.
  defp follow_host_default(socket, previous, changeset) do
    host = Ecto.Changeset.get_field(changeset, :host_pattern)

    if host == Ecto.Changeset.get_field(previous, :host_pattern) do
      socket
    else
      previous_site = socket.assigns.site
      site = SiteUpstream.site(socket.assigns.tenant_id, host)
      socket = assign(socket, :site, site)
      stored = Draft.stored_sections(socket.assigns.sections)

      if is_nil(socket.assigns.pipeline.id) and Flow.default?(stored) and
           stored == Flow.default_sections(previous_site) do
        defaults = Flow.default_sections(site)

        if defaults == stored,
          do: socket,
          else: Editor.put_sections(socket, EditorTree.from_pipeline(defaults))
      else
        socket
      end
    end
  end

  defp link_exchange(socket, exchange_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with {:ok, uuid} <- PreviewRuntime.cast_exchange_id(exchange_id),
         {:ok, _exchange} <- PreviewRuntime.readable_exchange(uuid, user, tenant_id) do
      Editor.log(
        :info,
        "PipelinesLive.Editor linked #{PreviewRuntime.pipeline_label(socket)} to exchange #{uuid}"
      )

      socket
      |> assign(:linked_exchange_id, uuid)
      |> assign(:exchange_id_input, "")
      |> PreviewRuntime.assign_preview_target()
      |> PreviewRuntime.refresh_preview()
    else
      {:error, message} ->
        push_event(socket, "notification", %{type: "error", message: message})
    end
  end

  # The Parameters group's fields (`PreviewPanel.inputs/1`): a value kept
  # when it differs from the one the field started from, and "Run as a
  # call" as switched.
  defp put_parameter_edits(socket, params) do
    socket =
      case Map.get(params, "call") do
        %{} = typed ->
          edits = PreviewFields.posted_parameter_edits(socket.assigns.preview_parameters, typed)
          assign(socket, :preview_parameter_edits, edits)

        _none ->
          socket
      end

    case Map.get(params, "as_call") do
      nil -> socket
      value -> assign(socket, :preview_as_call, value == "true")
    end
  end

  # The Context group's rows as posted (`PreviewFields.posted_context/1`).
  defp put_preview_context(socket, %{"context" => %{} = submitted}),
    do: assign(socket, :preview_context, PreviewFields.posted_context(submitted))

  defp put_preview_context(socket, _params), do: socket

  # What the three run-step events hand `ApiActions`: the pipeline as
  # the editor holds it, so the step runs as it stands, saved or not, and
  # the preview's exchange. Against the copy of a linked exchange no longer
  # stored, no exchange id: `ApiActions` then takes the pipeline's linked
  # exchange, and its copy.
  defp run_arguments(socket, step_id) do
    %{
      pipeline_id: socket.assigns.pipeline.id,
      step_id: step_id,
      exchange_id:
        if(socket.assigns.preview_copy_at, do: nil, else: socket.assigns.preview_exchange_id),
      pipeline: Save.preview_pipeline(socket)
    }
  end

  defp can_run?(assigns),
    do: is_binary(assigns.pipeline.id) and is_binary(assigns.preview_exchange_id)

  # The upstream of a pipeline not stored yet: called and held in the
  # editor until Create saves it. Other steps still need a saved pipeline.
  defp unsaved_call?(assigns, step_id),
    do:
      step_id == PreviewUpstream.key() and is_nil(assigns.pipeline.id) and
        is_binary(assigns.preview_exchange_id)

  defp run_needs,
    do:
      "Save the pipeline first: a step's run output is kept on the saved pipeline, " <>
        "and it needs an exchange to preview against."

  # The pipeline `Preview.run/3` takes, from the editor's current state:
  # the host pattern and name as the form holds them (the last change
  # event), the conditions converted to the stored list as save converts
  # them, the sections in their stored form (`sections`, the editor's by
  # default) and the deadline. A timeout that is not a whole number yet is
  # left out (save refuses it by name).
  # The form fields the preview's result depends on; `validate` re-runs the
  # preview only when one of them changed.
  # Switching the pipeline to private sets its path label to `[private]`
  # once (`Private.path_label/0`); the user may change it after, and
  # switching back leaves it.
  defp follow_private_path(socket, previous, changeset) do
    if Ecto.Changeset.get_field(changeset, :private) == true and
         Ecto.Changeset.get_field(previous, :private) != true do
      pipeline = socket.assigns.pipeline
      labels = Map.put(pipeline.labels || %{}, PathLabel.key(), Private.path_label())
      assign(socket, :pipeline, Map.put(pipeline, :labels, labels))
    else
      socket
    end
  end

  defp preview_form_fields(%Ecto.Changeset{} = changeset) do
    {Ecto.Changeset.get_field(changeset, :host_pattern),
     Ecto.Changeset.get_field(changeset, :private),
     Ecto.Changeset.get_field(changeset, :deadline_ms),
     Ecto.Changeset.get_field(changeset, :body_max_bytes),
     Ecto.Changeset.get_field(changeset, :over_limit)}
  end

  # The change event carries every `operator_<key>` select of the form (path
  # and body conditions both have one), so `_target` names the one that
  # changed; the first `operator_` key is the fallback when it is absent.
  defp extract_operator_key_value(%{"_target" => ["operator_" <> _ = field_name]} = params)
       when is_map_key(params, field_name) do
    {String.replace_prefix(field_name, "operator_", ""), Map.fetch!(params, field_name)}
  end

  defp extract_operator_key_value(params) do
    case Enum.find(params, fn {k, _v} -> String.starts_with?(k, "operator_") end) do
      {field_name, val} ->
        key = String.replace_prefix(field_name, "operator_", "")
        {key, val}

      nil ->
        {nil, nil}
    end
  end

  # A container from a picker, at the end of its list. Implementation
  # takes none while it holds the pivot.
  defp add_container(socket, list_key, type) do
    sections = socket.assigns.sections

    cond do
      list_key not in EditorTree.list_keys(sections) ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored add_container: no list #{inspect(list_key)}"
        )

        {:noreply, socket}

      EditorTree.pivot_list?(sections, list_key) ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored add_container to #{list_key}: it holds the Continue or Upstream step"
        )

        {:noreply, socket}

      true ->
        kind = String.to_existing_atom(type)
        index = length(EditorTree.list_nodes(sections, list_key))
        section = EditorTree.section_of_list(sections, list_key)
        # A new choice's branch starts with no condition: the user picks one.
        node = EditorTree.new_container(kind, "", nil)
        sections = EditorTree.insert(sections, list_key, index, node)

        {:noreply,
         socket
         |> Editor.put_sections(sections)
         |> Editor.unfold_section(section)
         |> scroll_to_node(node)
         |> PreviewRuntime.refresh_preview()}
    end
  end

  # The browser brings the new node's card into view once it is drawn
  # (`phx:pipeline_scroll_to_node` in app.js, by the card's data-node-key).
  defp scroll_to_node(socket, node),
    do: push_event(socket, "pipeline_scroll_to_node", %{key: node.key})

  # A pivot's default id: the plugin's own (`continue`, `upstream`), or
  # the next free one when another node has it.
  defp pivot_id(plugin, taken),
    do: if(plugin in taken, do: Pipelines.Step.default_id(plugin, taken), else: plugin)

  # A step from a picker, at the end of its list: a plugin allowed on the
  # list's side, never into a list that holds the pivot; a pivot only
  # where a picker offers one (`EditorTree.pivot_place?/2`).
  defp add_step(socket, list_key, id) do
    sections = socket.assigns.sections
    known? = list_key in EditorTree.list_keys(sections)

    with {:list, true} <- {:list, known?},
         {:plugin, {:ok, plugin}} <- {:plugin, StepKinds.fetch(id)},
         {:licensed, true} <- {:licensed, StepKinds.licensed?(plugin)},
         place_list = list_key,
         index = length(EditorTree.list_nodes(sections, list_key)),
         side = EditorTree.side_of_list(sections, list_key),
         {:section, true} <-
           {:section, step_allowed?(socket, sections, list_key, plugin, side)} do
      section = EditorTree.section_of_list(sections, place_list)

      taken =
        sections
        |> Draft.node_info(Editor.previous_sections(socket.assigns))
        |> Map.values()
        |> Enum.map(& &1.id)
        |> Enum.reject(&is_nil/1)

      step =
        if EditorTree.pivot_plugin?(plugin),
          do: EditorTree.new_step(id, %{}, pivot_id(id, taken)),
          else:
            EditorTree.new_step(
              id,
              NewStep.initial_settings(id, side, socket.assigns.granted_proxy_users),
              Pipelines.Step.default_id(id, taken)
            )

      sections = EditorTree.insert(sections, place_list, index, step)
      sections = with_starter(socket, sections, step)
      # An opener brings its Close into After (`ExchangePairs`).
      sections =
        case ExchangePairs.pair_sections(socket.assigns.sections, sections) do
          {:ok, paired} ->
            paired

          {:error, message} ->
            Editor.log(:warning, "PipelinesLive.Editor added #{id} unpaired: #{message}")
            sections
        end

      {:noreply,
       socket
       |> Editor.put_sections(sections)
       |> Editor.unfold_section(section)
       |> scroll_to_node(step)
       |> PreviewRuntime.refresh_preview()}
    else
      {:list, false} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor refused to add a step: no list #{inspect(list_key)}"
        )

        {:noreply, socket}

      {:plugin, :error} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor refused to add a step: no plugin #{inspect(id)}"
        )

        {:noreply, socket}

      {:licensed, false} ->
        Editor.log(:warning, "PipelinesLive.Editor refused to add a #{id} step: not licensed")
        {:noreply, socket}

      {:section, false} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor refused to add a #{id} step to #{list_key}: not allowed on that side, " <>
            "a pivot where none may stand, or a list that holds the pivot"
        )

        {:noreply, socket}
    end
  end

  # Whether a picker on `list_key` may add `plugin`: a pivot only where
  # one may stand alone (Upstream not on an answer-only site), a step that
  # opens the rest of the exchange only where it may stand
  # (`EditorTree.opener_lists/1`), never a Close (it comes with its
  # opener), any other plugin of the list's side unless the list holds the
  # pivot.
  defp step_allowed?(socket, sections, list_key, plugin, side) do
    cond do
      EditorTree.pivot_plugin?(plugin) ->
        pivot_offered?(plugin, socket.assigns.site, sections, list_key)

      ExchangePairs.opener?(StepKinds.meta(plugin).id) ->
        list_key in EditorTree.opener_lists(sections)

      ExchangePairs.close?(StepKinds.meta(plugin).id) ->
        false

      true ->
        not EditorTree.pivot_list?(sections, list_key) and
          StepKinds.allowed_in?(plugin, Draft.plugin_side(side))
    end
  end

  defp pivot_offered?(plugin, site, sections, list_key),
    do:
      EditorTree.pivot_place?(sections, list_key) and
        EditorTree.pivot_fits?(StepKinds.meta(plugin).id, site, list_key)

  # A step just added gets its plugin's starter of its input in its settings
  # when there is one; the settings it was added with stay otherwise.
  defp with_plugin_starter(socket, sections, %{key: key} = step) do
    case PreviewRuntime.step_input_starter(socket, sections, key) do
      {:ok, starter} ->
        EditorTree.update_node(sections, key, fn node ->
          node
          |> Map.put(:settings, Editor.with_starter_settings(step.settings, starter))
          |> Map.put(:generated, starter.source)
        end)

      {:none, why} ->
        Editor.log(:info, "PipelinesLive.Editor: no starter for step #{key}: #{why}")
        sections
    end
  end

  # A Transform or Respond step just added starts with the content type
  # its place on the exchange carries, when there is one: a Transform's
  # its side's, a Respond's the response's, which its answer replaces.
  defp with_starter(socket, sections, %{plugin: plugin, key: key} = step)
       when plugin in ["transform", "respond"] do
    side =
      if plugin == "respond" or EditorTree.side_of(sections, key) == "response",
        do: :response,
        else: :request

    case step_content_type(socket, sections, key, side) do
      type when is_binary(type) ->
        EditorTree.update_node(sections, key, fn node ->
          Map.put(node, :settings, Map.put(step.settings, "content_type", type))
        end)

      nil ->
        sections
    end
  end

  defp with_starter(socket, sections, %{plugin: plugin} = step) do
    if StepEditing.starter?(plugin),
      do: with_plugin_starter(socket, sections, step),
      else: sections
  end

  # The side a branch or catch lies on (`EditorTree.side_of/2` of its
  # container).
  defp side_of_part(sections, part_key) do
    case Enum.find(EditorTree.walk(sections), fn {node, _list, _index} ->
           Enum.any?(EditorTree.condition_parts(node), &(&1.key == part_key))
         end) do
      {node, _list, _index} -> EditorTree.side_of(sections, node.key)
      nil -> nil
    end
  end

  # The sections after an edit, with every opener and its Close kept
  # paired (`ExchangePairs`); an edit that would break a pair is refused.
  defp put_paired(socket, sections, event) do
    case ExchangePairs.pair_sections(socket.assigns.sections, sections) do
      {:ok, sections} ->
        {:noreply, socket |> Editor.put_sections(sections) |> PreviewRuntime.refresh_preview()}

      {:error, message} ->
        Editor.log(:warning, "PipelinesLive.Editor refused #{event}: #{message}")
        {:noreply, socket}
    end
  end

  defp change_node(socket, key, event, fun) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, _node, _list, _index} ->
        put_paired(socket, EditorTree.update_node(socket.assigns.sections, key, fun), event)

      :error ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor ignored #{event} for #{inspect(key)}: no such node"
        )

        {:noreply, socket}
    end
  end

  defp change_container(socket, key, kind, event, fun) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, %{kind: ^kind}, _list, _index} -> change_node(socket, key, event, fun)
      _other -> change_node(socket, nil, event, fun)
    end
  end

  defp error_type_param(%{"type" => type}) when is_binary(type) and type != "", do: type
  defp error_type_param(_params), do: nil

  defp set_branch_field(socket, key, value, field, event) when is_binary(value),
    do: change_part(socket, key, event, &Map.put(&1, field, value))

  defp set_branch_field(socket, _key, value, _field, event),
    do: ignore_part(socket, event, %{"value" => value})

  defp change_part(socket, key, event, fun) do
    if EditorTree.part?(socket.assigns.sections, key) do
      sections = EditorTree.update_part(socket.assigns.sections, key, fun)
      {:noreply, socket |> Editor.put_sections(sections) |> PreviewRuntime.refresh_preview()}
    else
      Editor.log(
        :warning,
        "PipelinesLive.Editor ignored #{event} for #{inspect(key)}: no such part"
      )

      {:noreply, socket}
    end
  end

  # The folds that just changed, for the `PipelineFolds` hook to remember
  # in this browser: `cards` and `parts` map a fold key to whether it is
  # folded. A pipeline not saved yet has no id to keep them under.
  defp push_folds(socket, cards, parts) when cards == %{} and parts == %{}, do: socket

  defp push_folds(socket, cards, parts) do
    case socket.assigns.pipeline.id do
      nil -> socket
      id -> push_event(socket, "pipeline_folds", %{pipeline: id, cards: cards, parts: parts})
    end
  end

  defp ignore_part(socket, event, params) do
    Editor.log(:warning, "PipelinesLive.Editor ignored #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  # The match conditions changed: the form is rebuilt with the typed
  # params, and the preview runs again.
  defp put_match_conditions(socket, conditions) do
    pipeline = Map.put(socket.assigns.pipeline, :conditions, conditions)
    changeset = Save.build_changeset(pipeline, socket.assigns.form_params)

    socket
    |> assign(form: to_form(changeset), pipeline: pipeline)
    |> Editor.assign_variable_warnings()
    |> PreviewRuntime.refresh_preview()
  end

  # A condition by its key, wherever it sits: the match's, or a branch's
  # or catch's. `change` is a function of the condition, or `:remove`.
  defp change_condition(socket, key, change) do
    match_conditions = Editor.list_to_map_for_ui(Map.get(socket.assigns.pipeline, :conditions))

    if Map.has_key?(match_conditions, key) do
      put_match_conditions(socket, apply_condition_change(match_conditions, key, change))
    else
      owner = condition_owner(socket.assigns.sections, key)

      if owner do
        sections =
          EditorTree.update_part(socket.assigns.sections, owner, fn part ->
            %{part | conditions: apply_condition_change(part.conditions, key, change)}
          end)

        socket |> Editor.put_sections(sections) |> PreviewRuntime.refresh_preview()
      else
        Editor.log(:warning, "PipelinesLive.Editor ignored a change to condition #{inspect(key)}")
        socket
      end
    end
  end

  defp apply_condition_change(conditions, key, :remove), do: Map.delete(conditions, key)

  defp apply_condition_change(conditions, key, fun),
    do: Map.put(conditions, key, fun.(Map.get(conditions, key, %{})))

  defp condition_owner(sections, key) do
    sections
    |> EditorTree.walk()
    |> Enum.flat_map(fn {node, _list, _index} -> EditorTree.condition_parts(node) end)
    |> Enum.find_value(fn part -> if Map.has_key?(part.conditions, key), do: part.key end)
  end

  defp set_node_field(socket, %{"_target" => [param, key]} = params, param, field) do
    value = get_in(params, [param, key])

    if is_binary(value) and match?({:ok, _, _, _}, EditorTree.find(socket.assigns.sections, key)) do
      sections =
        socket.assigns.sections
        |> with_typed(field, %{key => value})
        |> with_renamed_refs(socket.assigns.sections, field, key, value)

      put_paired(socket, sections, param)
    else
      Editor.log(:warning, "PipelinesLive.Editor ignored a #{param} change for #{inspect(key)}")
      {:noreply, socket}
    end
  end

  defp set_node_field(socket, params, param, _field) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor ignored a #{param} change: #{inspect(params["_target"])}"
    )

    {:noreply, socket}
  end

  # A step id typed into its field takes what reads the step along
  # (`StepRefs.rename/3`): its outputs read by later steps, step
  # conditions, templates and scripts. Only for an id that is valid, no
  # other node's and named by nothing yet: a half-typed or taken one, or
  # one a stale reference already names (`steps.p` of a step since
  # removed, met while typing `price`), leaves the references where they
  # are, so they never merge with others. The node remembers the id they
  # point at (`refs_id`), since the field reports as it is typed and its id
  # may pass through another step's on the way.
  defp with_renamed_refs(sections, before, :step_id, key, typed) do
    new = String.trim(typed)

    with {:ok, node, _list, _index} <- EditorTree.find(before, key),
         old when is_binary(old) and old != "" <- refs_id(node),
         nil <- Step.id_error(new),
         false <- taken_id?(before, key, new),
         false <- new != old and StepRefs.refers?(before, new) do
      sections
      |> StepRefs.rename(old, new)
      |> keep_stored(sections)
      |> EditorTree.update_node(key, &Map.put(&1, :refs_id, new))
    else
      _no_rename ->
        case EditorTree.find(before, key) do
          {:ok, node, _list, _index} ->
            EditorTree.update_node(sections, key, &Map.put(&1, :refs_id, refs_id(node)))

          :error ->
            sections
        end
    end
  end

  defp with_renamed_refs(sections, _before, _field, _key, _typed), do: sections

  # A node's `stored` is the settings as loaded (`EditorTree`), which the
  # rename must not touch: it stands for what is stored until the save.
  defp keep_stored(renamed, sections) do
    sections
    |> EditorTree.walk()
    |> Enum.reduce(renamed, fn
      {%{key: key, stored: stored}, _list, _index}, acc ->
        EditorTree.update_node(acc, key, &Map.put(&1, :stored, stored))

      _other, acc ->
        acc
    end)
  end

  defp refs_id(node), do: String.trim(Map.get(node, :refs_id) || Map.get(node, :step_id) || "")

  defp taken_id?(sections, key, id) do
    sections
    |> EditorTree.walk()
    |> Enum.any?(fn {node, _list, _index} ->
      node.key != key and Map.get(node, :step_id) == id
    end)
  end

  # The nodes with `field` set to the values typed into their fields, by
  # node key.
  defp with_typed(sections, _field, values) when map_size(values) == 0, do: sections

  defp with_typed(sections, field, values) do
    EditorTree.map_lists(sections, fn _list, nodes ->
      Enum.map(nodes, fn node ->
        case Map.fetch(values, node.key) do
          {:ok, value} when is_binary(value) -> Map.put(node, field, value)
          _not_typed -> node
        end
      end)
    end)
  end

  # The catches with `field` set to the values typed into their fields, by
  # catch key.
  defp with_typed_parts(sections, field, values) do
    Enum.reduce(values, sections, fn
      {key, value}, acc when is_binary(value) ->
        if EditorTree.part?(acc, key),
          do: EditorTree.update_part(acc, key, &Map.put(&1, field, value)),
          else: acc

      _other, acc ->
        acc
    end)
  end

  # The caches with the settings typed into their fields, by cache key.
  defp with_typed_cache(sections, values) do
    Enum.reduce(values, sections, fn
      {key, %{} = fields}, acc ->
        EditorTree.update_node(acc, key, fn
          %{kind: :cache} = node -> Enum.reduce(fields, node, &put_typed_cache_field/2)
          node -> node
        end)

      _other, acc ->
        acc
    end)
  end

  # The throttles and breakers with the settings typed into their fields,
  # by node key.
  defp with_typed_guard(sections, values) do
    Enum.reduce(values, sections, fn
      {key, %{} = fields}, acc ->
        EditorTree.update_node(acc, key, fn
          %{kind: kind} = node when kind in [:throttle, :circuit_breaker] ->
            Enum.reduce(fields, node, fn
              {field, text}, node when is_binary(text) ->
                if field in guard_text_fields(kind), do: put_guard(node, field, text), else: node

              _other, node ->
                node
            end)

          node ->
            node
        end)

      _other, acc ->
        acc
    end)
  end

  # The settings a guard's panel takes as text: its name and numbers.
  defp guard_text_fields(kind), do: Guards.setting_keys(kind) -- ["on"]

  defp put_guard(node, field, value), do: %{node | guard: Map.put(node.guard, field, value)}

  defp put_typed_cache_field({field, text}, node)
       when field in @cache_fields and is_binary(text),
       do: put_cache_field(node, field, text)

  defp put_typed_cache_field(_field, node), do: node

  # One cache setting, as typed: a limit into `limits`, the key into
  # `cache_key` (the node's `key` is the editor's own).
  defp put_cache_field(node, "key", text), do: %{node | cache_key: text}

  defp put_cache_field(node, "statuses", text),
    do: %{node | response: Map.put(node.response, "statuses", text)}

  defp put_cache_field(node, field, text) when field in ["ttl", "store", "wait_ms"],
    do: Map.put(node, String.to_existing_atom(field), text)

  defp put_cache_field(node, limit, text),
    do: %{node | limits: Map.put(node.limits, limit, text)}

  # The fields `param` of a submitted form (`<param>[<node key>]`).
  defp submitted(params, param) do
    case Map.get(params, param) do
      %{} = values -> values
      _none -> %{}
    end
  end

  # A renamed input or inner parameter takes the pipeline's own reads along
  # (`RenamePlan.own_renames/2`, `EditorTree.rename/5`), when the new name
  # is read nowhere yet: the pipelines that pass or fill it follow at save.
  defp put_parameters(socket, rows) do
    before = Map.get(socket.assigns.pipeline, :parameters) || []

    socket
    |> rename_own(:input, RenamePlan.own_renames(before, rows))
    |> assign(:pipeline, Map.put(socket.assigns.pipeline, :parameters, rows))
    |> assign(:parameter_errors, [])
    # The preview binds a call by the declaration (and lists its fields).
    |> PreviewRuntime.refresh_preview()
  end

  defp rename_own(socket, _kind, []), do: socket

  defp rename_own(socket, kind, renames) do
    sections = socket.assigns.sections
    used = sections |> Refs.sites(kind) |> Refs.names()

    renamed =
      Enum.reduce(renames, sections, fn {old, new}, acc ->
        if new in used, do: acc, else: EditorTree.rename(acc, kind, old, new)
      end)

    if renamed == sections, do: socket, else: Editor.put_sections(socket, renamed)
  end

  # A renamed context name takes the pipeline's own reads and writes along
  # (`RenamePlan.context_renames/2`), as a parameter does.
  defp put_context(socket, rows) do
    before = Map.get(socket.assigns.pipeline, :context) || []

    socket
    |> rename_own(:context, RenamePlan.context_renames(before, rows))
    |> assign(:pipeline, Map.put(socket.assigns.pipeline, :context, rows))
    |> assign(:context_errors, [])
    # The preview's steps write by the declaration.
    |> PreviewRuntime.refresh_preview()
  end

  # The fields the form posts for both declarations, on top of the rows:
  # a submitted form carries them all (`DeclarationRows`).
  defp put_submitted_rows(pipeline, params) do
    pipeline
    |> Map.put(
      :parameters,
      DeclarationRows.put_submitted_parameters(
        Map.get(pipeline, :parameters) || [],
        Map.get(params, "parameters")
      )
    )
    |> Map.put(
      :context,
      DeclarationRows.put_submitted_context(
        Map.get(pipeline, :context) || [],
        Map.get(params, "context")
      )
    )
  end

  defp any_host_pattern?(value), do: HostPatternField.any_host_pattern?(value)

  # A checkbox as the form changeset casts it ("on" is what a browser
  # sends for a checked box without a value).
  defp checkbox(value) when value in ["on", "true", true], do: "true"
  defp checkbox(nil), do: nil
  defp checkbox(_value), do: "false"
end
