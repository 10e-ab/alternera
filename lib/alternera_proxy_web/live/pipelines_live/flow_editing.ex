defmodule AlterneraProxyWeb.PipelinesLive.FlowEditing do
  @moduledoc """
  The flow view as an editor (`PipelinesLive.FlowState`): **Edit** in the
  toolbar puts it in edit mode, where its changes go into the pipeline's
  draft, the same one the editor works on (`Editing.Session`), as the
  session's operations (`Editing.Document`). The toolbar then shows what
  the draft holds (its changes, its save check) with **Save** and
  **Discard**; **Done** leaves edit mode and keeps the draft.

  The flow writes as a client of the session: the user's own editor's
  client when one is open (`Session.client_of/3`, as a step's Save in the
  details always did), else one it joins itself, `quiet` (it is sent no
  session messages) on the first change. It learns of every change, its
  own too, as the session's observer and draws the draft again
  (`FlowState.follow_draft/2`); after its own change it draws at once. The
  client it joined is left on **Done**, when a Workbench tab is no longer
  drawn, and with the process.

  After a Save or a Discard the settings form is drawn anew (`edit_gen`):
  a field that had the focus would otherwise keep the text the draft no
  longer holds.

  In edit mode the canvas offers a **+** at every place a step may go
  (`pick_place/3`, the picker in the details, `add/3`), a step can be
  dragged onto another place (`move/5`, the `FlowCanvas` hook) or moved
  one place with the details' buttons (`move_by/4`), and removed
  (`remove/3`). Places are named as the flow draws them (`FlowGraph`'s
  `list` and a place in it) and turned into the draft's list paths from
  the session's document as it is then. Nothing is added or dropped
  beside the step the response comes from, which itself stays put, nor
  in a wrapper's or a called pipeline's steps.

  Reading a pipeline at an earlier revision, a deleted one, or as a member
  who may not write pipelines, there is no edit mode.
  """

  require Logger

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Plugins
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.Components.ConditionEditor
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.NewStep

  @call_ms 5_000

  @doc "Whether the flow offers Edit: a pipeline the user may write, as it is now."
  @spec can_edit?(FlowState.t()) :: boolean()
  def can_edit?(state),
    do: state.can_write? and not state.deleted? and not FlowState.historical?(state)

  @doc """
  Puts the flow in edit mode, with a client in the pipeline's editing
  session: the draft is drawn from then on.
  """
  @spec start(FlowState.t(), term()) :: FlowState.t()
  def start(state, user) do
    if can_edit?(state) do
      case ensure_client(state, user) do
        {:ok, state} -> %{state | editing?: true, edit_notice: nil}
        {:error, message} -> %{state | edit_notice: {:error, message}}
      end
    else
      Logger.warning(
        "Pipeline flow: edit refused on pipeline #{state.pipeline.id}: not writable here"
      )

      %{state | edit_notice: {:error, "This pipeline cannot be edited here."}}
    end
  end

  @doc "Leaves edit mode. The draft stays, for the editor or a later Edit."
  @spec stop(FlowState.t()) :: FlowState.t()
  def stop(state) do
    state
    |> leave()
    |> Map.merge(%{editing?: false, edit_notice: nil})
  end

  @doc """
  Lets go of the client the flow joined (not the editor's), keeping edit
  mode: the next change joins again. A Workbench tab no longer drawn.
  """
  @spec leave(FlowState.t()) :: FlowState.t()
  def leave(%{own_client: nil} = state), do: state

  def leave(%{own_client: client_id} = state) do
    case Sessions.lookup(FlowState.draft_key(state)) do
      nil -> :ok
      pid -> Session.leave(pid, client_id)
    end

    %{state | own_client: nil}
  catch
    :exit, reason ->
      Logger.warning(
        "Pipeline flow: leaving the draft of #{state.pipeline.id} failed: #{inspect(reason)}"
      )

      %{state | own_client: nil}
  end

  @doc """
  Applies `ops` to the draft, in order, and draws it. An operation the
  session refuses stops the rest and says why in the toolbar.
  """
  @spec apply_ops(FlowState.t(), [map()], term()) :: FlowState.t()
  def apply_ops(state, ops, user) do
    {_result, state} = try_ops(state, fn _state, _doc -> {:ok, ops} end, user)
    state
  end

  # Applies the operations `build` makes from the state and the draft's
  # document as it is now (its editing ids, which the drawn flow has not):
  # `{:ok, state}` drawn again, or `{:error, state}` with the reason in the
  # toolbar, drawn again too.
  defp try_ops(%{editing?: false} = state, _build, _user) do
    Logger.warning("Pipeline flow: a change to #{state.pipeline.id} outside edit mode, dropped")
    {:error, state}
  end

  defp try_ops(state, build, user) do
    with {:ok, state} <- ensure_client(state, user),
         {:ok, ops} <- build.(state, document(state)),
         :ok <- apply_each(state, ops) do
      {:ok, state |> Map.put(:edit_notice, nil) |> FlowState.follow_draft(user)}
    else
      {:error, message} ->
        {:error,
         state
         |> Map.put(:edit_notice, {:error, message})
         |> FlowState.follow_draft(user)}
    end
  end

  defp document(%{draft: %{session: pid}}), do: Session.snapshot(pid, @call_ms).document

  @doc """
  Opens the step picker for the place `index` in the flow's list `list`
  (`FlowGraph`'s `list`): the details show the plugins that may stand
  there (`FlowState.select/3` with an `"add@…"` path).
  """
  @spec pick_place(FlowState.t(), String.t(), integer()) :: FlowState.t()
  def pick_place(state, list, index) do
    case place(state, list) do
      {:ok, _side} ->
        FlowState.select(state, "add@#{index}@#{list}")

      {:error, message} ->
        %{state | edit_notice: {:error, message}}
    end
  end

  @doc """
  Adds what the picker picked at its place: a step of plugin `picked`,
  starting with its plugin's settings (`NewStep.initial_settings/3`), or a
  container (`"container:choice"`, `"container:try"`, `"container:cache"`).
  The new node's details open.
  """
  @spec add(FlowState.t(), String.t(), term()) :: FlowState.t()
  def add(%{selected: %{kind: :add, list: list, index: index}} = state, picked, user) do
    result =
      try_ops(
        state,
        fn _state, doc ->
          with {:ok, side} <- place(state, list),
               {:ok, node} <- new_node(picked, side),
               {:ok, path} <- list_path(doc, list) do
            {:ok, [%{"type" => "insert_node", "list" => path, "index" => index, "node" => node}]}
          end
        end,
        user
      )

    case result do
      {:ok, state} -> FlowState.select(state, "#{list}/#{index}", user)
      {:error, state} -> state
    end
  end

  def add(state, picked, _user) do
    Logger.warning("Pipeline flow: #{inspect(picked)} picked with no place open")
    state
  end

  @doc """
  Moves the node at `path` to the place `index` of the list `list`, both
  as the flow draws them: `index` counts the list as drawn, the node still
  in it, as a drop point between two nodes does. Its details stay open.
  """
  @spec move(FlowState.t(), String.t(), String.t(), integer(), term()) :: FlowState.t()
  def move(state, path, list, index, user) do
    {from_list, from_index} = parent(path)
    # The draft takes the node out before it puts it back: a later place
    # in its own list is one less once it is out.
    to = if from_list == list and from_index < index, do: index - 1, else: index

    if from_list == list and to == from_index do
      state
    else
      result =
        try_ops(
          state,
          fn state, doc ->
            with {:ok, id} <- node_id(state, path),
                 {:ok, _side} <- place(state, list),
                 {:ok, target} <- list_path(doc, list) do
              {:ok, [%{"type" => "move_node", "id" => id, "list" => target, "index" => to}]}
            end
          end,
          user
        )

      case result do
        {:ok, state} -> FlowState.select(state, "#{list}/#{to}", user)
        {:error, state} -> state
      end
    end
  end

  @doc "Moves the node at `path` one place earlier (`-1`) or later (`1`) in its list."
  @spec move_by(FlowState.t(), String.t(), -1 | 1, term()) :: FlowState.t()
  def move_by(state, path, step, user) do
    {list, index} = parent(path)
    # A drop point counts the node itself: one later is two points on.
    move(state, path, list, if(step < 0, do: index - 1, else: index + 2), user)
  end

  @doc """
  Links the pipeline's draft to exchange `typed` (an id, as pasted), as the
  editor's Linked exchange box does: an exchange of the tenant the user may
  read, else the toolbar says why. nil clears the link. The Preview follows.
  """
  @spec link_exchange(FlowState.t(), String.t() | nil, term()) :: FlowState.t()
  def link_exchange(state, nil, user), do: relink(state, nil, user)

  def link_exchange(state, typed, user) when is_binary(typed) do
    typed = String.trim(typed)

    with {:ok, uuid} <- exchange_uuid(typed),
         {:ok, _exchange} <- readable_exchange(state, uuid, user) do
      relink(state, uuid, user)
    else
      {:error, message} -> %{state | edit_notice: {:error, message}}
    end
  end

  defp relink(state, exchange_id, user) do
    op = %{"type" => "set_linked_exchange", "exchange_id" => exchange_id}

    case try_ops(state, fn _state, _doc -> {:ok, [op]} end, user) do
      {:ok, state} -> FlowState.relink_preview(state, user)
      {:error, state} -> state
    end
  end

  defp exchange_uuid(""), do: {:error, "Paste an exchange id to link."}

  defp exchange_uuid(typed) do
    case Ecto.UUID.cast(typed) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("Pipeline flow: #{inspect(typed)} is not an exchange id")
        {:error, "#{typed} is not an exchange id."}
    end
  end

  defp readable_exchange(state, uuid, user) do
    case Ash.get(HttpExchange, uuid, actor: user, tenant: state.tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        Logger.warning(
          "Pipeline flow: exchange #{uuid} not found or not readable in tenant " <>
            "#{state.tenant_id}: #{inspect(error)}"
        )

        {:error, "No exchange with id #{uuid} is recorded for this tenant."}
    end
  end

  @doc """
  Adds a match condition of `type` (`ConditionEditor.default_condition/1`)
  to the draft.
  """
  @spec add_condition(FlowState.t(), String.t(), term()) :: FlowState.t()
  def add_condition(state, type, user) do
    if Enum.any?(ConditionEditor.match_types(), &(elem(&1, 1) == type)) do
      condition = ConditionEditor.default_condition(type)
      op = %{"type" => "add_condition", "owner" => "match", "condition" => condition}
      apply_ops(state, [op], user)
    else
      Logger.warning("Pipeline flow: #{inspect(type)} is not a match condition type")
      state
    end
  end

  @doc """
  Changes the match condition `eid` (its editing id) with `fun`, on the
  condition as the draft holds it now.
  """
  @spec change_condition(FlowState.t(), String.t(), (map() -> map()), term()) :: FlowState.t()
  def change_condition(state, eid, fun, user) do
    {_result, state} =
      try_ops(
        state,
        fn _state, doc ->
          case Enum.find(List.wrap(doc["conditions"]), &(&1["_eid"] == eid)) do
            nil ->
              {:error, "That condition was removed meanwhile."}

            condition ->
              {:ok,
               [%{"type" => "replace_condition", "id" => eid, "condition" => fun.(condition)}]}
          end
        end,
        user
      )

    state
  end

  @doc "Removes the match condition `eid`."
  @spec remove_condition(FlowState.t(), String.t(), term()) :: FlowState.t()
  def remove_condition(state, eid, user),
    do: apply_ops(state, [%{"type" => "remove_condition", "id" => eid}], user)

  @doc """
  Where the node at `path` stands, for the details' Move and Remove: its
  place and the length of its list, when the flow is in edit mode and the
  node can move (this pipeline's, not the response's source); else nil.
  """
  @spec position(FlowState.t(), String.t()) :: {non_neg_integer(), pos_integer()} | nil
  def position(%{editing?: true} = state, path) do
    with {:ok, _id} <- node_id(state, path),
         {list, index} <- parent(path),
         {nil, local} <- FlowState.split_scope(list),
         %{nodes: nodes} <- find_list(state.flow, local) do
      {index, length(nodes)}
    else
      _no -> nil
    end
  end

  def position(_state, _path), do: nil

  @doc """
  Moves branch `from` of the choice at `path` to place `to` among its
  branches (both counted as drawn, Otherwise not among them): the choice
  runs the first whose conditions hold. The choice's details stay open
  if they were.
  """
  @spec move_branch(FlowState.t(), String.t(), integer(), integer(), term()) :: FlowState.t()
  def move_branch(state, _path, same, same, _user) when is_integer(same), do: state

  def move_branch(state, path, from, to, user) do
    {_result, state} =
      try_ops(
        state,
        fn state, doc ->
          with {:ok, id} <- choice_id(state, path),
               %{} = choice <- Document.find(doc, id),
               %{"_eid" => eid} <- Enum.at(List.wrap(choice["branches"]), from) do
            {:ok, [%{"type" => "move_branch", "id" => id, "branch" => eid, "index" => to}]}
          else
            {:error, _message} = refused -> refused
            _gone -> {:error, "That branch is no longer in the draft."}
          end
        end,
        user
      )

    state
  end

  # The stored id of a choice of this pipeline.
  defp choice_id(state, path) do
    case FlowGraph.find(state.flow, path) do
      %{kind: :choice, step_id: id} when is_binary(id) -> {:ok, id}
      %{kind: :choice} -> {:error, "That choice has no id yet: open it in the editor."}
      _other -> {:error, "That choice is no longer in the flow."}
    end
  end

  @doc "Removes the node at `path` (a container with all it holds); its details close."
  @spec remove(FlowState.t(), String.t(), term()) :: FlowState.t()
  def remove(state, path, user) do
    case try_ops(
           state,
           fn state, _doc ->
             with {:ok, id} <- node_id(state, path),
                  do: {:ok, [%{"type" => "remove_node", "id" => id}]}
           end,
           user
         ) do
      {:ok, state} -> FlowState.deselect(state)
      {:error, state} -> state
    end
  end

  # The node's stored id, for a node of this pipeline (not a wrapper's or
  # a callee's) that is not where the response comes from.
  defp node_id(state, path) do
    case Enum.find_value([state.flow], &FlowGraph.find(&1, path)) do
      nil ->
        {:error, "That step is no longer in the flow."}

      %{pivot?: true, kind: :step} ->
        {:error, "The step the response comes from stays where it is."}

      %{step_id: id} when is_binary(id) ->
        {:ok, id}

      _no_id ->
        {:error, "That step has no id yet: open it in the editor."}
    end
  end

  @doc """
  The side a list's steps run on (`"request"`, `"answer"`, `"response"`,
  `"on_error"`), when the flow may add or drop there: a list of this
  pipeline that does not hold the step the response comes from.
  """
  @spec place(FlowState.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def place(state, list) do
    case FlowState.split_scope(list) do
      {nil, local} ->
        case find_list(state.flow, local) do
          nil ->
            {:error, "That place is no longer in the flow."}

          %{pivot_list?: true} ->
            {:error, "Nothing goes beside the step the response comes from."}

          _list ->
            {:ok, list_side(local)}
        end

      {_scope, _local} ->
        {:error, "Another pipeline's steps are changed in its own flow."}
    end
  end

  defp list_side("before" <> _rest), do: "request"
  defp list_side("implementation" <> _rest), do: "answer"
  defp list_side("after" <> _rest), do: "response"
  defp list_side("on_error" <> _rest), do: "on_error"

  # The section or lane drawn for `list`.
  defp find_list(%{sections: sections, on_error: on_error}, list),
    do: Enum.find_value([on_error | sections], &find_in_list(&1, list))

  defp find_in_list(%{list: list} = found, list), do: found

  defp find_in_list(%{nodes: nodes}, list) do
    Enum.find_value(nodes, fn node -> Enum.find_value(node.lanes, &find_in_list(&1, list)) end)
  end

  # The list a node at `path` stands in, and its place there.
  defp parent(path) do
    [index | rest] = path |> String.split("/") |> Enum.reverse()
    {rest |> Enum.reverse() |> Enum.join("/"), String.to_integer(index)}
  end

  defp new_node("container:" <> type, _side) when type in ~w(choice try cache),
    do: {:ok, NewStep.container(type)}

  defp new_node(plugin_id, side) when is_binary(plugin_id) do
    with {:ok, plugin} <- Plugins.fetch(plugin_id),
         true <- Plugins.licensed?(plugin),
         true <- plugin_offered?(plugin, side) do
      {:ok, %{"plugin" => plugin_id, "settings" => NewStep.initial_settings(plugin_id, side, [])}}
    else
      _not_offered ->
        Logger.warning("Pipeline flow: #{inspect(plugin_id)} is not offered on #{side}")
        {:error, "That plugin cannot be added here."}
    end
  end

  defp new_node(picked, _side) do
    Logger.warning("Pipeline flow: #{inspect(picked)} is not a step to add")
    {:error, "That cannot be added here."}
  end

  @doc """
  The plugins the picker offers on `side`: installed, licensed, allowed
  there, never Continue or Upstream (the response's source is set in the
  editor), by name.
  """
  @spec offered_plugins(String.t()) :: [module()]
  def offered_plugins(side) do
    Plugins.available()
    |> Enum.filter(&(Plugins.licensed?(&1) and plugin_offered?(&1, side)))
    |> Enum.sort_by(& &1.__plugin__().name)
  end

  defp plugin_offered?(plugin, side),
    do:
      :pivot not in plugin.sides() and
        Plugins.allowed_in?(plugin, if(side == "answer", do: "request", else: side))

  # The draft's list path (`Editing.Document`'s) for a list the flow draws:
  # a section's name, else the innermost container's id and the list in
  # it, with the branch's or catch's editing id.
  defp list_path(doc, list) do
    [section | rest] = String.split(list, "/")

    if section in Flow.names() do
      walk(List.wrap(doc[section]), section, rest)
    else
      {:error, "That place is no longer in the flow."}
    end
  end

  defp walk(_list, path, []), do: {:ok, path}

  defp walk(list, _path, [index, lane | rest]) do
    with {i, ""} <- Integer.parse(index),
         %{"id" => id} = node when is_binary(id) <- Enum.at(list, i),
         {:ok, inner, path} <- lane(node, id, lane) do
      walk(inner, path, rest)
    else
      _gone -> {:error, "That place is no longer in the draft."}
    end
  end

  defp walk(_list, _path, _odd), do: {:error, "That place is no longer in the draft."}

  defp lane(node, id, "branch:" <> n), do: part(node["branches"], n, id, "branches")
  defp lane(node, id, "catch:" <> n), do: part(node["catches"], n, id, "catches")
  defp lane(node, id, "otherwise"), do: {:ok, List.wrap(node["otherwise"]), "#{id}/otherwise"}

  defp lane(node, id, lane) when lane in ["try", "cache"],
    do: {:ok, List.wrap(node["steps"]), "#{id}/steps"}

  defp lane(_node, _id, _lane), do: :error

  defp part(parts, n, id, label) do
    with {i, ""} <- Integer.parse(n),
         %{"_eid" => eid} = part <- Enum.at(List.wrap(parts), i) do
      {:ok, List.wrap(part["steps"]), "#{id}/#{label}/#{eid}"}
    else
      _gone -> :error
    end
  end

  defp apply_each(state, ops) do
    %{session: pid, client_id: client_id} = state.draft

    Enum.reduce_while(ops, :ok, fn op, :ok ->
      case Session.apply(pid, client_id, op) do
        {:ok, _rev} ->
          {:cont, :ok}

        {:error, :gone} ->
          Logger.warning(
            "Pipeline flow: #{op["type"]} on #{state.pipeline.id} refused: its target is gone"
          )

          {:halt, {:error, "That part of the pipeline was removed meanwhile."}}

        {:error, reason} ->
          Logger.warning(
            "Pipeline flow: #{op["type"]} on #{state.pipeline.id} refused: #{inspect(reason)}"
          )

          {:halt, {:error, refusal(reason)}}
      end
    end)
  catch
    :exit, reason ->
      Logger.error(
        "Pipeline flow: the draft of #{state.pipeline.id} did not answer: #{inspect(reason)}"
      )

      {:error, "The draft did not answer. Try again."}
  end

  defp refusal({:invalid, message}) when is_binary(message), do: message
  defp refusal(:rate_limited), do: "Too many changes at once. Try again in a moment."
  defp refusal(reason), do: "The draft refused the change (#{inspect(reason)})."

  @doc """
  Saves the draft as the pipeline (`Session.commit/3`): the flow is read
  again. A save the pipeline's checks refuse, or a pipeline saved
  elsewhere since the draft began, says so in the toolbar.
  """
  @spec save(FlowState.t(), term()) :: FlowState.t()
  def save(state, user) do
    with {:ok, state} <- ensure_client(state, user),
         {:ok, info} <- commit(state) do
      save_done(state, info, user)
    else
      {:error, message} -> %{state | edit_notice: {:error, message}}
    end
  end

  # A new pipeline is created: the host opens the flow of the pipeline it
  # became (`created`), the draft it was is gone.
  defp save_done(state, %{created: true, pipeline_id: id}, _user) do
    AlterneraProxy.Pipelines.clear_cache(state.tenant_id)
    %{state | created: to_string(id), own_client: nil, edit_notice: {:info, "Created."}}
  end

  defp save_done(state, info, user) do
    notice =
      case Map.get(info, :warnings, []) do
        [] -> {:info, "Saved."}
        warnings -> {:info, "Saved. " <> Enum.join(warnings, " ")}
      end

    AlterneraProxy.Pipelines.clear_cache(state.tenant_id)

    state
    |> FlowState.refresh(user)
    |> Map.merge(%{edit_notice: notice, edit_gen: state.edit_gen + 1})
  end

  defp commit(state) do
    case Session.commit(state.draft.session, state.draft.client_id) do
      {:ok, info} ->
        {:ok, info}

      {:error, {:base_moved, _info}} ->
        Logger.warning(
          "Pipeline flow: save of #{state.pipeline.id} refused: saved elsewhere meanwhile"
        )

        {:error,
         "The pipeline was saved elsewhere since this draft began. Open it in the editor to take theirs or overwrite."}

      {:error, error} ->
        Logger.warning("Pipeline flow: save of #{state.pipeline.id} refused: #{inspect(error)}")
        {:error, "Not saved: " <> AlterneraProxy.ErrorMessage.human(error)}
    end
  catch
    :exit, reason ->
      Logger.error("Pipeline flow: save of #{state.pipeline.id} failed: #{inspect(reason)}")
      {:error, "The save did not answer. Try again."}
  end

  @doc "Drops the draft's changes (`Session.discard/2`): the saved pipeline is drawn."
  @spec discard(FlowState.t(), term()) :: FlowState.t()
  def discard(state, user) do
    with {:ok, state} <- ensure_client(state, user),
         :ok <- do_discard(state) do
      state
      |> Map.merge(%{edit_notice: {:info, "Changes discarded."}, edit_gen: state.edit_gen + 1})
      |> FlowState.follow_draft(user)
    else
      {:error, message} -> %{state | edit_notice: {:error, message}}
    end
  end

  defp do_discard(state) do
    case Session.discard(state.draft.session, state.draft.client_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning(
          "Pipeline flow: discard on #{state.pipeline.id} refused: #{inspect(error)}"
        )

        {:error, "Not discarded (#{inspect(error)})."}
    end
  catch
    :exit, reason ->
      Logger.error("Pipeline flow: discard on #{state.pipeline.id} failed: #{inspect(reason)}")
      {:error, "The draft did not answer. Try again."}
  end

  @doc "Clears the toolbar's notice."
  @spec dismiss_notice(FlowState.t()) :: FlowState.t()
  def dismiss_notice(state), do: %{state | edit_notice: nil}

  # A client to write with: the one the flow has while its session runs,
  # the user's editor's, or one joined now. The session's draft is drawn,
  # and observed, from then on.
  defp ensure_client(state, user) do
    key = FlowState.draft_key(state)

    with {:ok, pid} <- Sessions.open(key, seed: %{}),
         {:ok, client_id, own} <- client(pid, state, user) do
      Session.observe(pid)

      state = %{state | own_client: own}

      state =
        if match?(%{session: ^pid, client_id: ^client_id}, state.draft),
          do: state,
          else: FlowState.follow_draft(state, user)

      case state.draft do
        %{session: ^pid, client_id: ^client_id} ->
          {:ok, state}

        other ->
          Logger.error(
            "Pipeline flow: joined the draft of #{state.pipeline.id} as #{client_id} but " <>
              "drew #{inspect(other && Map.take(other, [:client_id]))}"
          )

          {:error, "Could not open the draft."}
      end
    else
      {:error, {:editor_cap, names}} ->
        Logger.warning(
          "Pipeline flow: #{Enum.join(names, ", ")} edits #{state.pipeline.id}, one editor allowed"
        )

        {:error, "#{Enum.join(names, ", ")} is editing this pipeline; one editor is allowed."}

      {:error, reason} ->
        Logger.error("Pipeline flow: no draft for #{state.pipeline.id}: #{inspect(reason)}")

        {:error, "Could not open the draft."}
    end
  catch
    :exit, reason ->
      Logger.error(
        "Pipeline flow: the draft of #{state.pipeline.id} did not answer: #{inspect(reason)}"
      )

      {:error, "The draft did not answer. Try again."}
  end

  # The flow's own client while it is in the session; else the user's
  # editor's; else a quiet one joined now (`own`: the one to leave).
  defp client(pid, state, user) do
    own = state.own_client

    cond do
      own && Session.held_by?(pid, own, user) ->
        {:ok, own, own}

      editor = Session.client_of(pid, user, @call_ms) ->
        {:ok, editor, nil}

      true ->
        case Session.join(pid, user, mode: :edit, quiet: true) do
          {:ok, client_id, _snapshot} -> {:ok, client_id, client_id}
          {:error, reason} -> {:error, reason}
        end
    end
  end
end
