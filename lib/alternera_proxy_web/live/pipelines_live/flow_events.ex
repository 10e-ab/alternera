defmodule AlterneraProxyWeb.PipelinesLive.FlowEvents do
  @moduledoc """
  The flow's editing events, for both of its hosts: the flow page
  (`PipelinesLive.Flow`) and the Workbench's flow tab
  (`Workbench.PipelineFlowItem`). Each host hands an event named in
  `events/0` to `handle/4` with its `FlowState` and keeps the state that
  comes back.

    * `flow_edit`, `flow_edit_done`, `flow_save`, `flow_discard`,
      `flow_dismiss_notice`: edit mode and the draft (`FlowEditing`).
    * `flow_set_meta`: the settings form changed one of the pipeline's
      fields (`_target` names it), a `set_meta` operation.
    * `flow_add_label`, `flow_set_label`, `flow_remove_label`: the labels.
    * `flow_add_at` (a **+** on the canvas: `list`, `index`), then
      `flow_add_filter` and `flow_add` (`picked`) in the picker; `flow_move`
      (`path`, `list`, `index`: a step dropped on a place, from the
      `FlowCanvas` hook), `flow_move_by` (`path`, `step` -1 or 1) and
      `flow_remove` (`path`) from a step's details; `flow_move_branch`
      (`path` of the choice, `from`, `to`: a branch's lane dragged onto
      another, or its arrows).
    * `run_preview`: the Refresh of the pipeline's preview on the Response
      end (`PreviewPanel.panel/1`'s), the dry run again.
    * `flow_test_pick` (`id`, empty for none) and `flow_tests_run`: the
      Tests mode (`FlowTests`); the host starts the run.
    * `flow_link_exchange` (`exchange_id`, pasted), `flow_link_last_match`,
      `flow_link_opened` and `flow_clear_link`: the pipeline's linked
      exchange (`FlowEditing.link_exchange/3`).
    * `flow_set_host` sets the match's host pattern (`FlowMatchPanel`), and the condition editor's
      own events (`ConditionEditor`: `add_condition`, `update_condition`,
      `update_condition_operator`, `update_condition_field`,
      `remove_condition`) change its conditions, each named by its
      editing id.
  """

  require Logger

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxyWeb.Components.ProxyUserCondition
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.FlowTests

  @events ~w(flow_edit flow_edit_done flow_save flow_discard flow_dismiss_notice
             flow_set_meta flow_add_label flow_set_label flow_remove_label flow_add_at
             flow_add_filter flow_add flow_move flow_move_by flow_remove flow_move_branch
             flow_test_pick run_preview
             flow_tests_run flow_set_host flow_link_exchange flow_link_last_match flow_link_opened
             flow_clear_link add_condition update_condition
             update_condition_operator update_condition_field remove_condition)

  # The fields the settings form edits, and how their posted text is read.
  @integers ~w(priority deadline_ms body_max_bytes)
  @optional ~w(description body_max_bytes)

  @doc "The events `handle/4` takes."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The state after `event`, with `params`, as `user`."
  @spec handle(String.t(), map(), FlowState.t(), term()) :: FlowState.t()
  def handle("flow_edit", _params, state, user), do: FlowEditing.start(state, user)
  def handle("flow_edit_done", _params, state, _user), do: FlowEditing.stop(state)
  def handle("flow_save", _params, state, user), do: FlowEditing.save(state, user)
  def handle("flow_discard", _params, state, user), do: FlowEditing.discard(state, user)
  def handle("flow_dismiss_notice", _params, state, _user), do: FlowEditing.dismiss_notice(state)

  def handle(
        "flow_set_meta",
        %{"_target" => ["pipeline", field], "pipeline" => posted},
        state,
        user
      )
      when is_map(posted) do
    if field in Document.meta_fields() and Map.has_key?(posted, field) do
      op = %{"type" => "set_meta", "field" => field, "value" => cast(field, posted[field])}
      FlowEditing.apply_ops(state, [op], user)
    else
      Logger.warning("Pipeline flow: #{inspect(field)} is not a field the flow sets")
      state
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

  def handle("run_preview", _params, %{preview_choice: choice} = state, user)
      when choice in [:opened, :source, :last],
      do: FlowState.set_preview_source(state, Atom.to_string(choice), user)

  def handle("run_preview", _params, state, _user), do: state

  def handle("flow_test_pick", %{"id" => id}, state, _user) when is_binary(id),
    do: FlowTests.pick(state, if(id == "", do: nil, else: id))

  def handle("flow_tests_run", _params, state, user),
    do: state |> FlowTests.reload(user) |> FlowTests.run_again()

  def handle("flow_link_exchange", %{"exchange_id" => typed}, state, user) when is_binary(typed),
    do: FlowEditing.link_exchange(state, typed, user)

  def handle("flow_link_last_match", _params, state, user) do
    case state.last_match do
      {:ok, %{exchange_id: id}} when is_binary(id) ->
        FlowEditing.link_exchange(state, id, user)

      other ->
        Logger.warning("Pipeline flow: no last match to link (#{inspect(other)})")
        %{state | edit_notice: {:error, "No match in the last day to link."}}
    end
  end

  def handle("flow_link_opened", _params, %{opened_exchange_id: id} = state, user)
      when is_binary(id),
      do: FlowEditing.link_exchange(state, id, user)

  def handle("flow_clear_link", _params, state, user),
    do: FlowEditing.link_exchange(state, nil, user)

  def handle("flow_set_host", %{"host_pattern" => host}, state, user) when is_binary(host) do
    value = if String.trim(host) == "", do: nil, else: String.trim(host)

    FlowEditing.apply_ops(
      state,
      [%{"type" => "set_meta", "field" => "host_pattern", "value" => value}],
      user
    )
  end

  def handle("add_condition", %{"condition_type" => type}, state, user) when type != "",
    do: FlowEditing.add_condition(state, type, user)

  def handle("add_condition", _no_pick, state, _user), do: state

  def handle("remove_condition", %{"key" => eid}, state, user) when is_binary(eid),
    do: FlowEditing.remove_condition(state, eid, user)

  # The proxy user select names itself after its condition.
  def handle("update_condition", %{"proxy_user_condition" => _} = params, state, user) do
    {eid, value} = ProxyUserCondition.changed(params)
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
      when field in ["name", "path", "operator", "value", "key", "id", "output"] do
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
end
