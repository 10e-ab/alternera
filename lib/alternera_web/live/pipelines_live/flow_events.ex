defmodule AlterneraWeb.PipelinesLive.FlowEvents do
  @moduledoc """
  The flow's editing events, for both of its hosts: the flow page
  (`PipelinesLive.Flow`) and the Workbench's flow tab
  (`Workbench.PipelineFlowItem`). Each host hands an event named in
  `events/0` to `handle/4` with its `FlowState` and keeps the state that
  comes back.

    * `flow_layout` (`layout`: `parallel`, `text`, or `canvas` from
      Horizontal and Vertical): the Parallel and Text layouts
      (`FlowParallel`).
    * `flow_edit`, `flow_save`, `flow_discard`,
      `flow_dismiss_notice`: edit mode and the draft (`FlowEditing`);
      `flow_confirm_resolve` (`choice`), `flow_take_theirs` and
      `flow_overwrite` answer a draft the pipeline was saved under elsewhere.
    * `flow_put_into_pipeline`: the request's draft shown goes into its
      pipeline (`FlowRequestDraft.put_into_pipeline/3`; `read`: its
      `updated_at` as drawn).
    * `flow_set_meta`: the settings form changed one of the pipeline's
      fields (`_target` names it), a `set_meta` operation; the access
      block's fields too.
    * `flow_add_label`, `flow_set_label`, `flow_remove_label`: the labels;
      `flow_add_path_label` adds the path label a new pipeline is offered.
    * `flow_add_at` (a **+** on the canvas: `list`, `index`), then
      `flow_add_filter` and `flow_add` (`picked`) in the picker;
      `flow_add_error_switch`: On error's Add a Choice per error (with a
      `type`, a row's + branch: that error's branch alone)
      (`OnErrorRaises`); `flow_move`
      (`path`, `list`, `index`: a step dropped on a place, from the
      `FlowCanvas` hook), `flow_move_by` (`path`, `step` -1 or 1) and
      `flow_remove` (`path`) and `flow_toggle_enabled` (`path`, `enabled`:
      what it is now) from a step's details; `flow_move_branch`
      (`path` of the choice, `from`, `to`: a branch's lane dragged onto
      another, or its arrows).
    * `editing_mark_seen` (`keys`): the page's user has seen what an agent
      changed (`FlowState.marks_seen/2`).
    * `run_preview`: the Refresh of the pipeline's preview on the Response
      end (`PreviewPanel.panel/1`'s), the dry run again.
    * `preview_inputs_change` (`inputs[…]`), `preview_inputs_reset`,
      `preview_context_add`, `preview_context_remove` (`index`): the
      Request end's Inputs (`PreviewPanel.inputs/1`);
      `preview_request_change` (`request[…]`), `preview_request_header_add`,
      `preview_request_header_remove` (`index`): the Request end's request
      (`FlowRequest`); `preview_sampling` (`sampling[…]`) and
      `preview_full_body`: the Response end's sampling (`FlowInputs`). Each
      runs the dry run again.
    * `preview_open_inputs`: the bar's Inputs button, the Request end
      selected whatever was, as a click on it does.
    * `flow_ignore_cache` and `flow_clear_caches`: the bar's Ignore cached
      entries switch and Clear cached responses, shown when the pipeline
      has a response cache (`FlowState.toggle_ignore_cache/1`,
      `FlowState.clear_response_caches/1`); each runs the dry run again.
    * `flow_pipeline_panel` (`tab`): Configuration's Pipeline tab beside a
      pick (`FlowState.show_pipeline_panel/3`).
    * `flow_test_pick` (`id`), `flow_test_panel` (`tab`) and
      `flow_tests_run`: the Tests mode (`FlowTests`); the host starts the
      run.
    * `flow_execution_pick`, `flow_execution_connect` and
      `flow_execution_replay` (`exchange`; for the last, none is the heading's
      Send request, `FlowExecutions.replay/3`, or `flow_send_through`
      (`pipeline`, `FlowExecutions.send_through/3`), whose chooser sends
      `replay_picker_close`, `replay_picker_pick` (`exchange`),
      `replay_picker_example` (`example`) and `replay_picker_new`),
      `flow_execution_panel` (`tab`), `flow_execution_range` (`time_range`),
      `flow_execution_step` (`dir`), `flow_execution_dates` (`date_from`,
      `date_to`), `flow_execution_page` (`page`) and
      `flow_execution_refresh`: the Executions mode (`FlowExecutions`);
      `flow_execution_mode` (`mode`: `recorded` or `preview`) and
      `flow_execution_preview` (`revision`: `draft`, `current` or a number):
      As recorded or Preview against a revision (`FlowExecutionMode`).
    * `flow_history_page` and `flow_tests_page` (`page`): the page of
      History's versions (`FlowHistory`) and of the tests (`FlowTests`).
    * `flow_link_exchange` (`exchange_id`, pasted), `flow_link_last_match`,
      `flow_link_opened` and `flow_clear_link`: the pipeline's linked
      exchange (`FlowEditing.link_exchange/3`).
    * `flow_set_host` and `set_host_mode` (`any`, `pattern`) set the match's host
      pattern (`FlowMatchPanel`), and the condition editor's
      own events (`ConditionEditor`: `add_condition`, `update_condition`,
      `update_condition_operator`, `update_condition_field`,
      `remove_condition`) change its conditions, each named by its
      editing id.
  """

  require Logger

  alias Alternera.Editing.Document
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.PathLabel
  alias Alternera.Pipelines.Private
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.HostPatternField
  alias AlterneraWeb.PipelinesLive.DeclarationRows
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.PipelinesLive.FlowAlerts
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowExecutionMode
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowInputs
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowRuns
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTestProves
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.RenameWizard

  @events ~w(editing_mark_seen flow_edit flow_close_stay flow_save flow_discard flow_put_into_pipeline flow_confirm_resolve flow_take_theirs flow_overwrite flow_dismiss_notice flow_noop flow_layout
             flow_set_meta flow_add_label flow_add_path_label flow_set_label flow_remove_label flow_add_at
             flow_add_filter flow_add flow_add_error_switch flow_move flow_move_by flow_remove flow_move_branch
             flow_test_pick flow_test_edit flow_test_new flow_test_edit_close flow_test_edit_stay
             flow_test_edit_discard run_preview flow_toggle_result flow_toggle_enabled flow_set_node
             flow_history_pick flow_history_compare flow_history_text flow_history_clear
             flow_history_restore flow_history_panel flow_history_link flow_history_unlink flow_history_choose_task flow_history_cancel_task flow_execution_pick flow_execution_connect flow_execution_replay flow_execution_panel
             flow_execution_range flow_execution_step flow_execution_dates flow_execution_page flow_execution_refresh
             flow_execution_mode flow_execution_preview
             flow_send_through replay_picker_close replay_picker_pick replay_picker_example replay_picker_new
             flow_history_page flow_tests_page flow_test_panel flow_pipeline_panel
             add_parameter remove_parameter
             declare_parameters parameter_change add_context remove_context context_change
             add_node_condition flow_container flow_set_part flow_set_cache flow_set_guard
             run_step use_recorded_call forget_step_output
             preview_inputs_change preview_inputs_reset preview_context_add
             preview_context_remove preview_request_change preview_request_header_add
             preview_request_header_remove preview_open_inputs preview_sampling preview_full_body
             reveal_masked_value hide_masked_value override_masked_value discard_masked_override
             flow_connect_previewed
             flow_ignore_cache flow_clear_caches
             flow_test_accept flow_test_fix_accept flow_test_fix_ignore flow_test_delete flow_test_history flow_test_staleness
             flow_test_prove flow_test_prove_open
             flow_tests_run_saved flow_tests_save_preview flow_execution_save_test flow_tests_dismiss
             flow_tests_schedule flow_tests_schedule_change flow_tests_schedule_save
             flow_tests_run flow_set_host set_host_mode flow_link_exchange flow_link_last_match flow_link_opened
             flow_clear_link add_condition update_condition
             update_condition_operator update_condition_field remove_condition)

  # The fields the settings form edits, and how their posted text is read.
  @integers ~w(priority deadline_ms body_max_bytes)
  @access_fields ~w(access_groups access_clients access_scopes)
  @optional ~w(description body_max_bytes)

  @doc "The events `handle/4` takes."
  @spec events() :: [String.t()]
  def events, do: @events ++ RenameWizard.events()

  @doc "The state after `event`, with `params`, as `user`."
  @spec handle(String.t(), map(), FlowState.t(), term()) :: FlowState.t()
  # History, Executions and Alerts edit nothing (`FlowState.show_details_tab/3`).
  def handle("flow_edit", _params, %{details_tab: tab} = state, _user)
      when tab in [:history, :executions, :tests, :alerts],
      do: state

  # A rule picked in the Alerts panel: the steps it watches lit (`FlowAlerts`).
  def handle("flow_alerts_light", %{"key" => key}, state, _user), do: FlowAlerts.light(state, key)

  # Nothing done to a test reaches the pipeline (`FlowTestEditing`).
  def handle("flow_edit", _params, state, user) do
    if FlowTestEditing.open?(state), do: state, else: FlowEditing.start(state, user)
  end

  def handle("flow_close_stay", _params, state, _user), do: FlowEditing.stay(state)
  def handle("flow_toggle_result", _params, state, _user), do: FlowState.toggle_result(state)
  def handle("flow_save", _params, state, user), do: FlowEditing.save(state, user)
  def handle("flow_discard", _params, state, user), do: FlowEditing.discard(state, user)

  def handle("flow_put_into_pipeline", params, state, user) do
    if FlowEditing.can_edit?(state) and FlowRequestDraft.ready?(state),
      do: FlowRequestDraft.put_into_pipeline(state, params["read"], user),
      else: state
  end

  def handle("flow_confirm_resolve", %{"choice" => choice}, state, _user),
    do: FlowEditing.confirm_resolve(state, choice)

  def handle("flow_take_theirs", _params, state, user),
    do: FlowEditing.resolve(state, :take_theirs, user)

  def handle("flow_overwrite", _params, state, user),
    do: FlowEditing.resolve(state, :overwrite, user)

  def handle("rename_wizard_" <> _ = event, params, state, user),
    do: FlowEditing.rename_wizard(state, event, params, user)

  def handle("flow_dismiss_notice", _params, state, _user), do: FlowEditing.dismiss_notice(state)
  # Enter in one of the flow's forms: their fields send their own changes.
  def handle("flow_noop", _params, state, _user), do: state

  # What an agent changed, seen on the canvas: joined by "|" from the mark's
  # Seen, a list from the `FlowCanvas` hook (seen on an earlier visit).
  def handle("editing_mark_seen", %{"keys" => keys}, state, _user) when is_binary(keys),
    do: FlowState.marks_seen(state, String.split(keys, "|", trim: true))

  def handle("editing_mark_seen", %{"keys" => keys}, state, _user) when is_list(keys),
    do: FlowState.marks_seen(state, Enum.filter(keys, &is_binary/1))

  # The layout switch: Parallel (the editor's cards), Text (its text), or
  # back to the canvas from Horizontal or Vertical (`FlowParallel`). The
  # step goes after `settle/2`, which joins the draft it may only be in.
  def handle("flow_layout", %{"layout" => layout}, state, user) when is_binary(layout) do
    state
    |> FlowTestEditing.set_layout(layout, user)
    |> FlowEditing.settle(user)
    |> FlowParallel.select_step(user)
  end

  def handle(
        "flow_set_meta",
        %{"_target" => ["pipeline", field], "pipeline" => posted},
        state,
        user
      )
      when is_map(posted) do
    cond do
      field not in Document.meta_fields() or not Map.has_key?(posted, field) ->
        Logger.warning("Pipeline flow: #{inspect(field)} is not a field the flow sets")
        state

      field in @access_fields ->
        set_access(state, field, posted[field], user)

      true ->
        op = %{"type" => "set_meta", "field" => field, "value" => cast(field, posted[field])}
        FlowEditing.apply_ops(state, [op], user)
    end
  end

  def handle("flow_add_label", %{"label" => %{"key" => key, "value" => value}}, state, user) do
    case String.trim(key) do
      "" ->
        %{state | edit_notice: {:error, "A label needs a key."}}

      key ->
        op = %{"type" => "set_label", "key" => key, "value" => String.trim(value)}
        FlowEditing.apply_ops(state, [op], user)
    end
  end

  def handle("flow_set_label", %{"key" => key, "value" => value}, state, user)
      when is_binary(key) and is_binary(value) do
    FlowEditing.apply_ops(state, [%{"type" => "set_label", "key" => key, "value" => value}], user)
  end

  # The suggested path label's chip (`FlowPipelinePanel`). Not
  # `flow_set_label`: a clicked button sends its own (empty) `value`.
  def handle("flow_add_path_label", %{"path" => path}, state, user) when is_binary(path) do
    op = %{"type" => "set_label", "key" => PathLabel.key(), "value" => path}
    FlowEditing.apply_ops(state, [op], user)
  end

  def handle("flow_remove_label", %{"key" => key}, state, user) when is_binary(key),
    do: FlowEditing.apply_ops(state, [%{"type" => "remove_label", "key" => key}], user)

  def handle("flow_add_at", %{"list" => list, "index" => index}, state, _user)
      when is_binary(list) do
    case integer(index) do
      {:ok, index} -> FlowEditing.pick_place(state, list, index)
      :error -> odd("flow_add_at", index, state)
    end
  end

  def handle("flow_add_filter", %{"filter" => filter}, %{selected: %{kind: :add}} = state, _user)
      when is_binary(filter),
      do: put_in(state.selected[:filter], String.slice(filter, 0, 100))

  def handle("flow_add", %{"picked" => picked}, state, user) when is_binary(picked),
    do: FlowEditing.add(state, picked, user)

  def handle("flow_add_error_switch", %{"type" => type}, state, user)
      when is_binary(type) and type != "",
      do: FlowEditing.add_error_switch(state, user, type)

  def handle("flow_add_error_switch", _params, state, user),
    do: FlowEditing.add_error_switch(state, user)

  def handle("flow_move", %{"path" => path, "list" => list, "index" => index}, state, user)
      when is_binary(path) and is_binary(list) do
    case integer(index) do
      {:ok, index} -> FlowEditing.move(state, path, list, index, user)
      :error -> odd("flow_move", index, state)
    end
  end

  def handle("flow_move_by", %{"path" => path, "step" => step}, state, user)
      when is_binary(path) and step in ["-1", "1"],
      do: FlowEditing.move_by(state, path, String.to_integer(step), user)

  def handle("flow_move_branch", %{"path" => path, "from" => from, "to" => to}, state, user)
      when is_binary(path) do
    with {:ok, from} <- integer(from),
         {:ok, to} <- integer(to) do
      FlowEditing.move_branch(state, path, from, to, user)
    else
      :error -> odd("flow_move_branch", {from, to}, state)
    end
  end

  def handle("flow_remove", %{"path" => path}, state, user) when is_binary(path),
    do: FlowEditing.remove(state, path, user)

  # History (`FlowHistory`): a version drawn, two compared, the comparison
  # as text, a revision restored.
  def handle("flow_history_pick", %{"revision" => revision}, state, user),
    do: with_revision(revision, state, &FlowHistory.pick(state, &1, user))

  def handle("flow_history_compare", %{"revision" => revision}, state, user),
    do: with_revision(revision, state, &FlowHistory.toggle_compare(state, &1, user))

  def handle("flow_history_text", _params, state, _user), do: FlowHistory.toggle_text(state)
  def handle("flow_history_clear", _params, state, _user), do: FlowHistory.clear(state)

  def handle("flow_history_panel", %{"tab" => panel}, state, _user),
    do: FlowHistory.show_panel(state, panel)

  def handle("flow_history_restore", %{"revision" => revision}, state, user)
      when revision != "draft" do
    with_revision(revision, state, fn number ->
      case FlowHistory.restore(state, number, user) do
        {:ok, restored} ->
          %{restored | edit_notice: {:info, "Revision #{number} restored as the pipeline."}}

        {:error, state} ->
          %{state | edit_notice: {:error, "Revision #{number} could not be restored."}}
      end
    end)
  end

  # The task a revision was made for (`Work.PipelineChanges`): linked,
  # taken away, the picker of tasks opened.
  def handle("flow_history_choose_task", _params, state, user),
    do: FlowHistory.choose_task(state, user)

  def handle("flow_history_cancel_task", _params, state, _user),
    do: FlowHistory.cancel_task(state)

  def handle("flow_history_link", %{"revision" => revision, "task_id" => task_id}, state, user)
      when task_id != "" and revision != "draft",
      do: with_revision(revision, state, &FlowHistory.link_task(state, &1, task_id, user))

  def handle("flow_history_link", _params, state, _user), do: state

  def handle("flow_history_unlink", %{"id" => id}, state, user) when is_binary(id),
    do: FlowHistory.unlink_task(state, id, user)

  # Executions (`FlowExecutions`): an execution's exchange previewed, the
  # pipeline connected to it.
  def handle("flow_execution_pick", %{"exchange" => id}, state, user) when is_binary(id),
    do: FlowExecutions.pick(state, id, user)

  def handle("flow_execution_connect", %{"exchange" => id}, state, user) when is_binary(id),
    do: FlowExecutions.connect(state, id, user)

  # The host opens the dialog (`FlowExecutions.take_replay/1`).
  def handle("flow_execution_replay", %{"exchange" => id}, state, user) when is_binary(id),
    do: FlowExecutions.replay(state, id, user)

  def handle("flow_execution_replay", _params, state, user),
    do: FlowExecutions.replay(state, nil, user)

  # A private pipeline, or a request's draft of it, sent through a main flow.
  def handle("flow_send_through", %{"pipeline" => id}, state, user) when is_binary(id),
    do: FlowExecutions.send_through(state, id, user)

  # The chooser Send request opens with no execution picked
  # (`PipelinesLive.ReplayPicker`, the pipelines list's).
  def handle("replay_picker_close", _params, state, _user),
    do: FlowExecutions.close_replay_picker(state)

  def handle("replay_picker_pick", %{"exchange" => id}, state, user),
    do: FlowExecutions.replay_pick(state, {:exchange, id}, user)

  def handle("replay_picker_example", %{"example" => id}, state, user),
    do: FlowExecutions.replay_pick(state, {:example, id}, user)

  def handle("replay_picker_new", _params, state, user),
    do: FlowExecutions.replay_pick(state, :new, user)

  def handle("flow_execution_panel", %{"tab" => panel}, state, _user),
    do: FlowExecutions.show_panel(state, panel)

  def handle("flow_execution_range", %{"time_range" => range}, state, user)
      when is_binary(range),
      do: FlowExecutions.change_range(state, range, user)

  def handle("flow_execution_step", %{"dir" => dir}, state, user),
    do: FlowExecutions.step_range(state, dir, user)

  def handle("flow_execution_dates", %{"date_from" => from, "date_to" => to}, state, user)
      when is_binary(from) and is_binary(to),
      do: FlowExecutions.change_dates(state, from, to, user)

  def handle("flow_execution_page", %{"page" => page}, state, user) when is_binary(page),
    do: FlowExecutions.change_page(state, page, user)

  def handle("flow_execution_refresh", _params, state, user),
    do: FlowExecutions.refresh(state, user)

  def handle("flow_execution_mode", %{"mode" => mode}, state, user) when is_binary(mode),
    do: FlowExecutionMode.set_mode(state, mode, user)

  def handle("flow_execution_preview", %{"revision" => revision}, state, user)
      when is_binary(revision),
      do: FlowExecutionMode.set_preview(state, revision, user)

  def handle("flow_history_page", %{"page" => page}, state, _user) when is_binary(page),
    do: FlowHistory.change_page(state, FlowExecutions.parse_page(page))

  def handle("flow_tests_page", %{"page" => page}, state, _user) when is_binary(page),
    do: FlowTests.change_page(state, FlowExecutions.parse_page(page))

  # The declared parameters and context (`DeclarationRows`, the editor's
  # panels), sent to the draft whole.
  def handle("add_parameter", _params, state, user),
    do:
      FlowEditing.change_rows(
        state,
        :parameters,
        &(&1 ++ [DeclarationRows.new_parameter("")]),
        user
      )

  def handle("add_context", _params, state, user),
    do: FlowEditing.change_rows(state, :context, &(&1 ++ [DeclarationRows.new_context("")]), user)

  def handle("remove_parameter", %{"index" => index}, state, user),
    do: FlowEditing.change_rows(state, :parameters, &remove_row(&1, index), user)

  def handle("remove_context", %{"index" => index}, state, user),
    do: FlowEditing.change_rows(state, :context, &remove_row(&1, index), user)

  def handle("parameter_change", %{"parameters" => submitted}, state, user),
    do:
      FlowEditing.change_rows(
        state,
        :parameters,
        &DeclarationRows.put_submitted_parameters(&1, submitted),
        user
      )

  def handle("context_change", %{"context" => submitted}, state, user),
    do:
      FlowEditing.change_rows(
        state,
        :context,
        &DeclarationRows.put_submitted_context(&1, submitted),
        user
      )

  def handle("declare_parameters", _params, state, user) do
    lists = state.drawn_from

    FlowEditing.change_rows(
      state,
      :parameters,
      &DeclarationRows.declare_from_steps(lists, &1),
      user
    )
  end

  def handle(event, params, state, _user)
      when event in ~w(remove_parameter remove_context parameter_change context_change) do
    Logger.warning("Pipeline flow: ignored #{event} #{inspect(Map.keys(params))}")
    state
  end

  # The tests' actions (`FlowTestActions`): a test's Accept, Delete,
  # History and Check staleness; Run and save, Save as test, the schedule.
  def handle("flow_test_accept", %{"id" => id}, state, user),
    do: state |> FlowTestActions.accept(id, user) |> FlowTestEditing.reread(id, user)

  def handle("flow_test_delete", %{"id" => id}, state, user),
    do: FlowTestActions.delete(state, id, user)

  def handle("flow_test_history", %{"id" => id}, state, _user),
    do: FlowTestActions.toggle_history(state, id)

  def handle("flow_test_staleness", %{"id" => id}, state, user),
    do: FlowTestActions.check_staleness(state, id, user)

  # The scenarios a test proves (`FlowTestProves`).
  def handle("flow_test_prove", %{"test" => id, "scenario" => scenario}, state, user)
      when is_binary(scenario) and scenario != "",
      do: FlowTestActions.prove(state, id, scenario, user)

  # Add pressed with no scenario chosen.
  def handle("flow_test_prove", _params, state, _user), do: state

  def handle("flow_test_prove_open", %{"id" => id}, state, _user),
    do: FlowTestProves.toggle(state, id)

  def handle("flow_tests_run_saved", _params, state, _user), do: FlowTestActions.run_saved(state)

  def handle("flow_tests_save_preview", _params, state, user),
    do: FlowTestActions.save_from_preview(state, user)

  # A failed expectation's Accept and Ignore, outside the editor
  # (`FlowTestActions.fix_accept/4`, `fix_ignore/6`).
  def handle("flow_test_fix_accept", %{"test" => test, "failure" => failure}, state, user),
    do: FlowTestActions.fix_accept(state, test, failure, user)

  def handle(
        "flow_test_fix_ignore",
        %{"test" => test, "failure" => failure, "kind" => kind, "name" => name},
        state,
        user
      ),
      do: FlowTestActions.fix_ignore(state, test, failure, kind, name, user)

  def handle("flow_execution_save_test", %{"exchange" => id}, state, user) when is_binary(id),
    do: FlowTestActions.save_execution(state, id, user)

  def handle("flow_tests_dismiss", _params, state, _user), do: FlowTestActions.dismiss(state)

  def handle("flow_tests_schedule", %{"do" => what}, state, user)
      when what in ~w(edit cancel toggle remove),
      do: FlowTestActions.schedule(state, String.to_existing_atom(what), %{}, user)

  # The form's Enabled switch and Cancel (`TestSchedule.schedule_form/1`),
  # which send no `do` of their own.
  def handle("flow_tests_schedule_toggle", _params, state, user),
    do: FlowTestActions.schedule(state, :toggle, %{}, user)

  def handle("flow_tests_schedule_cancel", _params, state, user),
    do: FlowTestActions.schedule(state, :cancel, %{}, user)

  def handle("flow_tests_schedule_change", %{"schedule" => params}, state, user),
    do: FlowTestActions.schedule(state, :change, params, user)

  def handle("flow_tests_schedule_save", %{"schedule" => params}, state, user),
    do: FlowTestActions.schedule(state, :save, params, user)

  def handle(event, params, state, _user)
      when event in ~w(flow_test_accept flow_test_delete flow_test_history flow_test_staleness
                       flow_tests_schedule flow_tests_schedule_change flow_tests_schedule_save),
      do: odd(event, params, state)

  # The preview's calls (`FlowRuns`): Run (and Call upstream now, the
  # Upstream's key), Use the recorded call, Forget.
  def handle("run_step", %{"step-id" => step_id}, state, _user) when is_binary(step_id),
    do: FlowRuns.request(state, step_id)

  def handle("use_recorded_call", %{"step-id" => step_id}, state, user) when is_binary(step_id),
    do: FlowRuns.use_recorded(state, step_id, user)

  def handle("forget_step_output", %{"step-id" => step_id}, state, user) when is_binary(step_id),
    do: FlowRuns.forget(state, step_id, user)

  def handle(event, params, state, _user)
      when event in ~w(run_step use_recorded_call forget_step_output),
      do: odd(event, params, state)

  def handle("preview_inputs_change", %{"inputs" => %{} = params}, state, user),
    do:
      state
      |> FlowInputs.change(params)
      |> FlowInputs.settle(FlowState.preview_pipeline(state), user)
      |> FlowState.dry_run_again()

  def handle("preview_inputs_reset", _params, state, _user),
    do: state |> FlowInputs.reset() |> FlowState.dry_run_again()

  def handle("preview_context_add", _params, state, user),
    do:
      state
      |> FlowInputs.add_context(FlowState.preview_pipeline(state), user)
      |> FlowState.dry_run_again()

  def handle("preview_context_remove", %{"index" => index} = params, state, user) do
    case FlowInputs.remove_context(state, index, FlowState.preview_pipeline(state), user) do
      {:ok, state} ->
        state
        |> FlowInputs.settle(FlowState.preview_pipeline(state), user)
        |> FlowState.dry_run_again()

      :error ->
        odd("preview_context_remove", params, state)
    end
  end

  def handle("preview_request_change", %{"request" => %{} = params}, state, _user),
    do: state |> FlowInputs.change_request(params) |> FlowState.dry_run_again()

  def handle("preview_request_header_add", _params, state, _user),
    do: state |> FlowInputs.add_request_header() |> FlowState.dry_run_again()

  def handle("preview_request_header_remove", %{"index" => index} = params, state, _user) do
    case FlowInputs.remove_request_header(state, index) do
      {:ok, state} -> FlowState.dry_run_again(state)
      :error -> odd("preview_request_header_remove", params, state)
    end
  end

  # A masked header of the Request form (`Components.MaskedValue`): the eye
  # reveals it, asking `MaskingAccess` again; the pencil opens an override
  # for a viewer who may not; hiding or discarding puts the token back, so
  # the recorded value runs.
  def handle("reveal_masked_value", %{"row" => ref} = params, state, user) do
    if MaskingAccess.unmasked?(user, state.tenant_id),
      do: masked_header(state, ref, true, params, "reveal_masked_value"),
      else: odd("reveal_masked_value", params, state)
  end

  def handle("override_masked_value", %{"row" => ref} = params, state, _user),
    do: masked_header(state, ref, true, params, "override_masked_value")

  def handle(event, %{"row" => ref} = params, state, _user)
      when event in ["hide_masked_value", "discard_masked_override"],
      do: masked_header(state, ref, false, params, event)

  def handle("preview_open_inputs", _params, state, user),
    do: FlowState.select(state, "request", user)

  def handle("flow_ignore_cache", _params, state, _user), do: FlowState.toggle_ignore_cache(state)

  def handle("flow_clear_caches", _params, state, _user),
    do: FlowState.clear_response_caches(state)

  def handle("preview_sampling", %{"sampling" => %{} = params}, state, _user),
    do: state |> FlowInputs.set_sampling(params) |> FlowState.dry_run_again()

  def handle("preview_full_body", _params, state, _user),
    do: state |> FlowInputs.full_body() |> FlowState.dry_run_again()

  def handle(event, params, state, _user)
      when event in ~w(preview_inputs_change preview_context_remove preview_request_change
                       preview_request_header_remove preview_sampling),
      do: odd(event, params, state)

  # A branch's, catch's or cache list's condition picker
  # (`node_condition_type[<owner>]`, the owner naming its container's path:
  # a picker with a `phx-change` of its own sends itself alone).
  def handle(
        "add_node_condition",
        %{"_target" => ["node_condition_type", owner], "node_condition_type" => picked},
        state,
        user
      )
      when is_map(picked) do
    case {Map.get(picked, owner), FlowEditing.picker_owner(owner)} do
      {type, {path, owner}} when type not in [nil, ""] ->
        FlowEditing.add_part_condition(state, path, owner, type, user)

      _none ->
        state
    end
  end

  # A container's buttons: Add branch, Otherwise, Add catch, a part's
  # Remove (`part`, its editing id).
  def handle("flow_container", %{"path" => path, "do" => what} = params, state, user)
      when is_binary(path) do
    case {what, params["part"]} do
      {"add_branch", _} ->
        FlowEditing.change_container(state, path, :add_branch, user)

      {"toggle_otherwise", _} ->
        FlowEditing.change_container(state, path, :toggle_otherwise, user)

      {"add_catch", _} ->
        FlowEditing.change_container(state, path, :add_catch, user)

      {"remove_branch", eid} when is_binary(eid) ->
        FlowEditing.change_container(state, path, {:remove_branch, eid}, user)

      {"remove_catch", eid} when is_binary(eid) ->
        FlowEditing.change_container(state, path, {:remove_catch, eid}, user)

      _other ->
        odd("flow_container", params, state)
    end
  end

  # A branch's Id or Description, a catch's Errors or Then: the field the
  # change came from, on the part `part`.
  def handle(
        "flow_set_part",
        %{"_target" => [field], "path" => path, "part" => eid} = params,
        state,
        user
      )
      when is_binary(path) and is_binary(eid) do
    value = Map.get(params, field, "")

    case field do
      field when field in ["step_id", "description"] ->
        FlowEditing.change_container(state, path, {:set_branch, eid, field, value}, user)

      field when field in ["errors", "then"] ->
        FlowEditing.change_container(state, path, {:set_catch, eid, field, value}, user)

      _other ->
        odd("flow_set_part", params, state)
    end
  end

  # A cache's setting, limit, statuses or rule: the field the change came
  # from.
  def handle("flow_set_cache", %{"_target" => [field], "path" => path} = params, state, user)
      when is_binary(path),
      do:
        FlowEditing.change_container(
          state,
          path,
          {:set_cache, field, Map.get(params, field, "")},
          user
        )

  # A throttle's or circuit breaker's setting: the field the change came
  # from; a breaker's outcome checkbox (`on[<outcome>]`) says which one
  # it turns on or off.
  def handle(
        "flow_set_guard",
        %{"_target" => ["on", outcome], "path" => path} = params,
        state,
        user
      )
      when is_binary(path) do
    value = get_in(params, ["on", outcome])
    FlowEditing.change_container(state, path, {:set_guard, "on", "#{outcome}:#{value}"}, user)
  end

  def handle("flow_set_guard", %{"_target" => [field], "path" => path} = params, state, user)
      when is_binary(path) and field != "path",
      do:
        FlowEditing.change_container(
          state,
          path,
          {:set_guard, field, Map.get(params, field, "")},
          user
        )

  def handle(event, params, state, _user)
      when event in ~w(add_node_condition flow_container flow_set_part flow_set_cache flow_set_guard) do
    odd(event, params, state)
  end

  # A node's Id, Description, On error or Timeout field, the one the
  # change came from.
  def handle("flow_set_node", %{"_target" => [field], "path" => path} = params, state, user)
      when field in ["step_id", "description", "on_error", "timeout_ms"] and is_binary(path),
      do: FlowEditing.set_node(state, path, field, Map.get(params, field, ""), user)

  def handle("flow_set_node", params, state, _user) do
    Logger.warning("Pipeline flow: ignored a node field change #{inspect(Map.keys(params))}")
    state
  end

  # A step's Enabled switch: it flips what the step is now.
  def handle("flow_toggle_enabled", %{"path" => path, "enabled" => enabled}, state, user)
      when is_binary(path),
      do: FlowEditing.set_enabled(state, path, enabled != "true", user)

  def handle("run_preview", _params, %{preview_choice: choice} = state, user)
      when choice in [:opened, :selected, :source, :last],
      do: FlowState.set_preview_source(state, Atom.to_string(choice), user)

  def handle("run_preview", _params, state, _user), do: state

  def handle("flow_pipeline_panel", %{"tab" => panel}, state, user),
    do: FlowState.show_pipeline_panel(state, panel, user)

  def handle("flow_test_panel", %{"tab" => panel}, state, _user),
    do: FlowTests.show_panel(state, panel)

  def handle("flow_test_pick", %{"id" => id}, state, user) when is_binary(id),
    do: FlowTestEditing.pick(state, id, user)

  # The test being edited (`FlowTestEditing`).
  def handle("flow_test_edit", %{"id" => id}, state, user) when is_binary(id),
    do: FlowTestEditing.open(state, id, user)

  def handle("flow_test_new", _params, state, user), do: FlowTestEditing.new(state, user)
  def handle("flow_test_edit_close", _params, state, user), do: FlowTestEditing.close(state, user)
  def handle("flow_test_edit_stay", _params, state, _user), do: FlowTestEditing.stay(state)

  def handle("flow_test_edit_discard", _params, state, user),
    do: FlowTestEditing.discard(state, user)

  def handle("flow_tests_run", _params, state, user),
    do: state |> FlowTests.reload(user) |> FlowTests.run_again()

  def handle("flow_link_exchange", %{"exchange_id" => typed}, state, user) when is_binary(typed),
    do: FlowEditing.link_exchange(state, typed, user)

  # Connect on the Request and Response ends: the exchange the preview
  # shows, as the server holds it (`FlowExecutions.connect_exchange/3`).
  def handle("flow_connect_previewed", params, state, user) do
    case state.preview do
      %{exchange_id: id} when is_binary(id) -> FlowExecutions.connect_exchange(state, id, user)
      _none -> odd("flow_connect_previewed", params, state)
    end
  end

  def handle("flow_link_last_match", _params, state, user) do
    case state.last_match do
      {:ok, %{exchange_id: id}} when is_binary(id) ->
        link(state, id, user)

      other ->
        Logger.warning("Pipeline flow: no last match to link (#{inspect(other)})")
        %{state | edit_notice: {:error, "No match in the last day to link."}}
    end
  end

  def handle("flow_link_opened", _params, %{opened_exchange_id: id} = state, user)
      when is_binary(id),
      do: link(state, id, user)

  def handle("flow_clear_link", _params, state, user),
    do: FlowEditing.link_exchange(state, nil, user)

  def handle("flow_set_host", %{"host_pattern" => host}, state, user) when is_binary(host) do
    set_host(state, if(String.trim(host) == "", do: nil, else: String.trim(host)), user)
  end

  # The host field's two choices (`HostPatternField`), as the editor's:
  # Any host stores `*`, which `HostPattern` reads as any host, and keeps
  # the host in the field; Specific hosts puts that back, else the saved
  # pipeline's host, or an empty field to type.
  def handle("set_host_mode", %{"mode" => "any"}, state, user) do
    host = field(state.drawn_from, "host_pattern")

    if HostPatternField.any_host_pattern?(host),
      do: state,
      else: set_host(%{state | typed_host: host}, "*", user)
  end

  def handle("set_host_mode", %{"mode" => "pattern"}, state, user) do
    if HostPatternField.any_host_pattern?(field(state.drawn_from, "host_pattern")) do
      saved = field(state.pipeline, "host_pattern")
      saved = if HostPatternField.any_host_pattern?(saved), do: nil, else: saved
      set_host(state, state.typed_host || saved, user)
    else
      state
    end
  end

  # The Match box's Private switch (`Pipelines.Private`): it flips what the
  # flow draws, which is the draft while editing. Switching it on sets the
  # path label to `[private]` once; the user may change it after.
  def handle("flow_toggle_private", _params, state, user) do
    private? = Private.private?(state.drawn_from)

    path =
      if private?,
        do: [],
        else: [
          %{"type" => "set_label", "key" => PathLabel.key(), "value" => Private.path_label()}
        ]

    FlowEditing.apply_ops(
      state,
      [%{"type" => "set_meta", "field" => "private", "value" => not private?} | path],
      user
    )
  end

  def handle("add_condition", %{"condition_type" => type}, state, user) when type != "",
    do: FlowEditing.add_condition(state, type, user)

  def handle("add_condition", _no_pick, state, _user), do: state

  def handle("remove_condition", %{"key" => eid}, state, user) when is_binary(eid),
    do: FlowEditing.remove_condition(state, eid, user)

  # The client select names itself after its condition.
  def handle("update_condition", %{"client_condition" => _} = params, state, user) do
    {eid, value} = ClientCondition.changed(params)
    FlowEditing.change_condition(state, eid, &Map.put(&1, "value", value), user)
  end

  def handle("update_condition", %{"key" => eid, "field" => field, "value" => value}, state, user)
      when is_binary(eid) and is_binary(field),
      do: FlowEditing.change_condition(state, eid, &Map.put(&1, field, value), user)

  def handle("update_condition_operator", params, state, user) do
    case Enum.find(params, fn {name, _value} -> String.starts_with?(name, "operator_") end) do
      {"operator_" <> eid, value} when is_binary(value) ->
        FlowEditing.change_condition(state, eid, &Map.put(&1, "operator", value), user)

      _none ->
        odd("update_condition_operator", params, state)
    end
  end

  # A field of a variable, step, response or error condition
  # (`condition[<eid>][<field>]`). A `step` condition's step picked anew
  # drops the old step's output and key, as the editor does.
  def handle(
        "update_condition_field",
        %{"_target" => ["condition", eid, field]} = params,
        state,
        user
      )
      when field in [
             "name",
             "path",
             "operator",
             "value",
             "key",
             "id",
             "output",
             "field",
             "negate"
           ] do
    case get_in(params, ["condition", eid, field]) do
      value when is_binary(value) ->
        FlowEditing.change_condition(state, eid, &set_condition_field(&1, field, value), user)

      _none ->
        odd("update_condition_field", params, state)
    end
  end

  # The match form's own change from a field that reports on blur or
  # click instead (`ConditionEditor`'s text inputs): taken there.
  def handle("update_condition_field", params, state, _user) do
    Logger.debug(
      "Pipeline flow: update_condition_field left to its field: #{inspect(params["_target"])}"
    )

    state
  end

  def handle(event, params, state, _user) do
    Logger.warning("Pipeline flow: #{event} with #{inspect(params)} not understood")
    state
  end

  defp masked_header(state, ref, open?, params, event) do
    case FlowInputs.set_request_header_open(state, ref, open?) do
      {:ok, state} -> FlowState.dry_run_again(state)
      :error -> odd(event, params, state)
    end
  end

  # Connects an exchange the flow names: through the draft in edit mode,
  # as the Pipeline panel's Update does; outside it as the Executions
  # tab's Connect does (`FlowExecutions.connect_exchange/3`).
  defp link(%{editing?: true} = state, id, user), do: FlowEditing.link_exchange(state, id, user)
  defp link(state, id, user), do: FlowExecutions.connect_exchange(state, id, user)

  defp integer(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number >= 0 -> {:ok, number}
      _other -> :error
    end
  end

  defp integer(_value), do: :error

  defp set_condition_field(condition, field, value) do
    cond do
      Map.get(condition, field) == value ->
        condition

      field == "id" ->
        condition |> Map.merge(%{"id" => value, "output" => ""}) |> Map.delete("key")

      field == "output" ->
        condition |> Map.put("output", value) |> Map.delete("key")

      # A key exchange row's is / is not, stored as the boolean the
      # changeset and the JSON:API carry.
      field == "negate" ->
        Map.put(condition, "negate", value == "true")

      true ->
        Map.put(condition, field, value)
    end
  end

  defp odd(event, index, state) do
    Logger.warning("Pipeline flow: #{event} with index #{inspect(index)} not understood")
    state
  end

  # Posted text as the field's value: a number for the numeric fields (as
  # typed when it is not one, so the save check names it), nil for an
  # optional field left empty, a boolean for the switch.
  defp cast("enabled", value), do: value in ["true", true, "on"]

  defp cast(field, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" and field in @optional ->
        nil

      field in @integers ->
        case Integer.parse(trimmed) do
          {number, ""} -> number
          _other -> trimmed
        end

      true ->
        value
    end
  end

  defp cast(_field, value), do: value

  # The access fields as they post: the groups' and the clients' picker
  # values after a blank (the clients kept in the order the draft has
  # them), the scopes as space- or comma-separated text.
  defp set_access(state, name, posted, user) do
    value =
      case name do
        "access_groups" ->
          AccessFields.parse_groups(posted)

        "access_clients" ->
          AccessFields.parse_ids(posted, List.wrap(field(state.drawn_from, name)))

        "access_scopes" ->
          AccessFields.parse_scopes(posted)
      end

    FlowEditing.apply_ops(
      state,
      [%{"type" => "set_meta", "field" => name, "value" => value}],
      user
    )
  end

  defp set_host(state, value, user) do
    FlowEditing.apply_ops(
      state,
      [%{"type" => "set_meta", "field" => "host_pattern", "value" => value}],
      user
    )
  end

  # A field of the saved pipeline (atom keys) or of the draft (string keys).
  defp field(map, key), do: Map.get(map, String.to_existing_atom(key)) || Map.get(map, key)

  # The request's draft is a version in its own History (`FlowHistory`).
  defp with_revision("draft" = shown, state, fun) do
    if FlowRequestDraft.draft?(state) do
      fun.(:draft)
    else
      Logger.warning("Pipeline flow: ignored a History event for #{shown}: no request's draft")
      state
    end
  end

  defp with_revision(revision, state, fun) do
    case Integer.parse(to_string(revision)) do
      {number, ""} when number > 0 ->
        fun.(number)

      _other ->
        Logger.warning("Pipeline flow: ignored a History event for revision #{inspect(revision)}")
        state
    end
  end

  defp remove_row(rows, index) do
    case DeclarationRows.index(index, rows) do
      {:ok, at} -> List.delete_at(rows, at)
      :error -> rows
    end
  end
end
