defmodule AlterneraWeb.PipelinesLive.FlowEditing do
  @moduledoc """
  The flow view as an editor (`PipelinesLive.FlowState`): Configuration is
  edit mode for whoever may write the pipeline (`settle/2`), where changes go
  into its draft, the same one the editor works on (`Editing.Session`), as
  the session's operations (`Editing.Document`). The status line shows what the
  draft holds (its changes, its save check) with **Save** and **Discard**;
  another tab leaves edit mode and stays joined to the draft (`stand_down/1`),
  so the flow goes on drawing it and closing still asks about it. **Edit**
  stays for an edit mode that could not start.

  The flow writes as a participant of the session: the user's own editor's
  participant when one is open (`Session.participant_of/3`, as a step's Save in the
  details always did), else one it joins itself, `quiet` (it is sent no
  session messages) on the first change. It learns of every change, its
  own too, as the session's observer and draws the draft again
  (`FlowState.follow_draft/2`); after its own change it draws at once. The
  participant it joined is left when a Workbench tab is no longer drawn, and with
  the process; a tab shown again joins again (`rejoin/2`).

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

  require Ash.Query
  require Logger

  alias Alternera.Editing.Document
  alias Alternera.Editing.RenamePlan
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.StepRename
  alias Alternera.Pipelines.ConfiguredBy
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Guards
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Refs
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.SharedNames
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepEditing
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Plugin.Editor.TemplateSuggestions
  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.PipelinesLive.DeclarationRows
  alias AlterneraWeb.PipelinesLive.Editor.Draft
  alias AlterneraWeb.PipelinesLive.Editor.Sections
  alias AlterneraWeb.PipelinesLive.EditorTree
  alias AlterneraWeb.PipelinesLive.ExchangePairs
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.GuardText
  alias AlterneraWeb.PipelinesLive.NewStep
  alias AlterneraWeb.PipelinesLive.OnErrorRaises
  alias AlterneraWeb.PipelinesLive.RenameWizard

  # How long a call to the draft's session waits: 5 s, read at runtime from
  # `:flow_draft_call_ms` (through `ScopedEnv`, so an async test of a busy
  # session can wait less in its own process tree).
  defp call_ms, do: Alternera.ScopedEnv.get(:flow_draft_call_ms, 5_000)

  @doc "Whether the flow offers Edit: a pipeline the user may write, as it is now."
  @spec can_edit?(FlowState.t()) :: boolean()
  def can_edit?(state),
    do:
      state.can_write? and not state.deleted? and not FlowState.historical?(state) and
        not FlowState.view_only?(state)

  @doc """
  Puts the flow in edit mode, with a participant in the pipeline's editing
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

  @doc """
  Edit mode for a link that asks for it (the pipelines list's pen), on
  Configuration. Nothing for a member who may not edit, and nothing while
  Parallel or Text edits the draft or a test is being edited.
  """
  @spec open_to_edit(FlowState.t(), term()) :: FlowState.t()
  # Executions drawing a revision read only (`FlowExecutionMode`): the flow
  # as opened first, which is what edit mode edits.
  def open_to_edit(%{executions: %{home: %{}}} = state, user),
    do: state |> FlowState.show_details_tab("configuration", user) |> open_to_edit(user)

  def open_to_edit(state, user) do
    if can_edit?(state) and not FlowParallel.parallel?(state) and
         not FlowTestEditing.open?(state) do
      state |> FlowState.show_details_tab("configuration", user) |> start(user)
    else
      state
    end
  end

  @doc """
  Edit mode on Configuration, where it is the only way to show it: for
  whoever may write the pipeline, as it is now, with the canvas drawn and no
  test open. Any other state is left as it is.
  """
  @spec settle(FlowState.t(), term()) :: FlowState.t()
  def settle(%{details_tab: :configuration, editing?: false} = state, user) do
    if can_edit?(state) and not FlowParallel.parallel?(state) and
         not FlowTestEditing.open?(state),
       do: start(state, user),
       else: state
  end

  def settle(state, _user), do: state

  @doc """
  Whether the draft has unsaved changes the user could lose here, on any tab,
  or in the pipeline's Parallel or Text unless only watching.
  """
  @spec unsaved?(FlowState.t()) :: boolean()
  def unsaved?(state) do
    cond do
      not can_edit?(state) -> false
      FlowParallel.parallel?(state) -> FlowParallel.can_edit?(state) and state.parallel.host.dirty
      true -> match?(%{dirty?: true}, state.draft)
    end
  end

  @doc """
  The Workbench's tab closing: `:close`, or `{:ask, state}` with the question
  the pipeline editor's tab asks, in the footer (`FlowComponents.close_question/1`).
  """
  @spec request_close(FlowState.t()) :: :close | {:ask, FlowState.t()}
  def request_close(state),
    do: if(unsaved?(state), do: {:ask, %{state | close_warning: true}}, else: :close)

  @doc "Keep editing: the question goes."
  @spec stay(FlowState.t()) :: FlowState.t()
  def stay(state), do: %{state | close_warning: false}

  @doc """
  A Workbench tab shown again: joins the draft it held before it was hidden
  (`leave/1`), so that the read that follows still finds it.
  """
  @spec rejoin(FlowState.t(), term()) :: FlowState.t()
  def rejoin(state, user) do
    if can_edit?(state) and not FlowParallel.parallel?(state) and
         (state.editing? or match?(%{dirty?: true}, state.draft)) do
      case ensure_client(state, user) do
        {:ok, state} -> state
        {:error, message} -> %{state | edit_notice: {:error, message}}
      end
    else
      state
    end
  end

  @doc """
  The draft drawn again once its changes stop coming
  (`FlowState.follow_scheduled/2`). A flow that draws it as a participant of
  the same user's other page or tab joins it first when that one has left:
  without a participant the saved pipeline would be drawn, as if the unsaved
  changes were gone.
  """
  @spec follow_scheduled(FlowState.t(), term()) :: FlowState.t()
  def follow_scheduled(%{draft: nil} = state, user), do: FlowState.follow_scheduled(state, user)

  def follow_scheduled(state, user),
    do: state |> rejoin(user) |> FlowState.follow_scheduled(user)

  @doc "Leaves edit mode. The draft stays, for the editor or Configuration."
  @spec stop(FlowState.t()) :: FlowState.t()
  def stop(state) do
    state
    |> leave()
    |> Map.merge(%{editing?: false, edit_notice: nil})
  end

  @doc """
  Leaves edit mode and stays joined to the draft, unlike `stop/1`: the other
  tabs edit no pipeline, but show the draft drawn, Tests runs on it, and its
  changes are still asked about on closing. Configuration takes the same
  participant up again (`settle/2`).
  """
  @spec stand_down(FlowState.t()) :: FlowState.t()
  def stand_down(state), do: %{state | editing?: false, edit_notice: nil}

  @doc """
  The pipeline's editing session went down (`Editing.SessionWatch`: an
  `{:editing_observed_down, key, {:session_down, pid, reason}}`). When it
  was the one the flow draws and the flow had its own participant in it, in
  edit mode, the flow joins the draft again (a fresh session from the
  draft row); otherwise it reads the draft again once a participant (the
  user's editor) has joined it again (`FlowState.schedule_follow/1`),
  observing the new session (`FlowState.follow_draft/2`).
  """
  @spec session_down(FlowState.t(), pid(), term(), term()) :: FlowState.t()
  def session_down(state, pid, reason, user) do
    if match?(%{session: ^pid}, state.draft) do
      Logger.warning(
        "Pipeline flow: the editing session of #{state.pipeline.id} went down " <>
          "(#{inspect(reason)})"
      )

      rejoin_after_down(%{state | own_client: nil}, state.own_client, user)
    else
      state
    end
  end

  defp rejoin_after_down(%{editing?: true} = state, own, user) when is_binary(own) do
    case ensure_client(state, user) do
      {:ok, state} -> state
      {:error, message} -> FlowState.schedule_follow(%{state | edit_notice: {:error, message}})
    end
  end

  defp rejoin_after_down(state, _own, _user), do: FlowState.schedule_follow(state)

  @doc """
  Lets go of the participant the flow joined (not the editor's), keeping edit
  mode: the next change joins again. A Workbench tab no longer drawn.
  """
  @spec leave(FlowState.t()) :: FlowState.t()
  def leave(%{own_client: nil} = state), do: state

  def leave(%{own_client: participant_id} = state) do
    case Sessions.lookup(FlowState.draft_key(state)) do
      nil -> :ok
      pid -> Session.leave(pid, participant_id)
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
  session refuses stops the rest and says why in the status line.
  """
  @spec apply_ops(FlowState.t(), [map()], term()) :: FlowState.t()
  def apply_ops(state, ops, user) do
    {_result, state} = try_ops(state, fn _state, _doc -> {:ok, ops} end, user)
    state
  end

  # Applies the operations `build` makes from the state and the draft's
  # document as it is now (its editing ids, which the drawn flow has not):
  # `{:ok, state}` drawn again, or `{:error, state}` with the reason in the
  # status line, drawn again too.
  defp try_ops(%{editing?: false} = state, _build, _user) do
    Logger.warning("Pipeline flow: a change to #{state.pipeline.id} outside edit mode, dropped")
    {:error, state}
  end

  defp try_ops(state, build, user) do
    with {:ok, state} <- ensure_client(state, user),
         doc = document(state),
         {:ok, ops} <- build.(state, doc),
         {:ok, ops} <- paired(doc, ops),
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

  defp document(%{draft: %{session: pid}}), do: Session.snapshot(pid, call_ms()).document

  # The operations with what keeps every opener and its Close paired
  # (`ExchangePairs`): an add brings its Close, a removal takes its other
  # half, a rename or a move in Before carries the Close along.
  @pair_ops ~w(insert_node remove_node move_node set_node remove_branch remove_catch remove_otherwise)

  defp paired(doc, ops) do
    if Enum.any?(ops, &(&1["type"] in @pair_ops)) do
      case ExchangePairs.pair_ops(doc, ops) do
        {:ok, ops} ->
          {:ok, ops}

        {:error, message} ->
          Logger.warning("Pipeline flow: refused an edit that breaks a pair: #{message}")
          {:error, message}
      end
    else
      {:ok, ops}
    end
  end

  @doc """
  On error's list's button (`OnErrorRaises.ops/1`): a choice with a branch
  per error not handled yet at the end of On error, or those branches
  added to the choice there that already switches on error types; with a
  `type`, that type's branch alone (a row's + branch button).
  """
  @spec add_error_switch(FlowState.t(), term(), String.t() | nil) :: FlowState.t()
  def add_error_switch(state, user, type \\ nil) do
    {_result, state} = try_ops(state, fn _state, doc -> OnErrorRaises.ops(doc, type) end, user)
    state
  end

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
  container (`"container:choice"`, `"container:try"`, `"container:cache"`,
  `"container:throttle"`, `"container:circuit_breaker"`).
  The new node's details open.
  """
  @spec add(FlowState.t(), String.t(), term()) :: FlowState.t()
  def add(%{selected: %{kind: :add, list: list, index: index}} = state, picked, user) do
    result =
      try_ops(
        state,
        fn _state, doc ->
          with {:ok, side} <- place(state, list),
               {:ok, node} <- new_node_at(state, doc, picked, side, list),
               {:ok, path} <- list_path(doc, list) do
            {:ok, [%{"type" => "insert_node", "list" => path, "index" => index, "node" => node}]}
          end
        end,
        user
      )

    case result do
      # A plugin with a starter gets the one of its input once the dry run
      # reaches it (`FlowStepEditor`).
      {:ok, state} ->
        path = "#{list}/#{index}"
        state = FlowState.select(state, path, user)
        if StepEditing.starter?(picked), do: %{state | starter_due: path}, else: state

      {:error, state} ->
        state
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
  read, else the status line says why. nil clears the link. The Preview follows.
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

  @doc """
  `link_exchange/3` from outside edit mode: the Executions tab, which edits
  nothing, still connects through the draft. The participant that writes it
  stays in the session, so the flow goes on drawing the draft that holds
  the link; edit mode does not start.
  """
  @spec link_exchange_in_draft(FlowState.t(), String.t(), term()) :: FlowState.t()
  def link_exchange_in_draft(state, exchange_id, user) do
    %{state | editing?: true}
    |> link_exchange(exchange_id, user)
    |> Map.put(:editing?, false)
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
  Changes a condition with `fun`, on the condition as the draft holds it
  now: one of the match's or a branch's or catch's by its editing id
  (`replace_condition`), or one of a cache's two lists by its
  `cache_condition_key/3` (the list set whole, `set_cache`).
  """
  @spec change_condition(FlowState.t(), String.t(), (map() -> map()), term()) :: FlowState.t()
  def change_condition(state, key, fun, user) do
    {_result, state} =
      try_ops(
        state,
        fn _state, doc ->
          case cache_condition(key) do
            {path, list, index} ->
              change_cache_list(doc, state, path, list, &List.update_at(&1, index, fun))

            nil ->
              case find_condition(doc, key) do
                nil ->
                  {:error, "That condition was removed meanwhile."}

                condition ->
                  {:ok,
                   [%{"type" => "replace_condition", "id" => key, "condition" => fun.(condition)}]}
              end
          end
        end,
        user
      )

    state
  end

  @doc "Removes a condition, named as `change_condition/4` names it."
  @spec remove_condition(FlowState.t(), String.t(), term()) :: FlowState.t()
  def remove_condition(state, key, user) do
    case cache_condition(key) do
      {path, list, index} ->
        {_result, state} =
          try_ops(
            state,
            fn state, doc ->
              change_cache_list(doc, state, path, list, &List.delete_at(&1, index))
            end,
            user
          )

        state

      nil ->
        apply_ops(state, [%{"type" => "remove_condition", "id" => key}], user)
    end
  end

  @doc """
  Adds a condition of `type` to a branch or catch (`owner`, its editing
  id) or to a cache's list (`owner`, `cache_condition_key/2`), of a type
  that may stand on the container's side.
  """
  @spec add_part_condition(FlowState.t(), String.t(), String.t(), String.t(), term()) ::
          FlowState.t()
  def add_part_condition(state, path, owner, type, user) do
    side = with %{} = node <- FlowGraph.find(state.flow, path), do: Map.get(node, :side)

    if Enum.any?(ConditionEditor.node_types(side || "request"), &(elem(&1, 1) == type)) do
      condition = ConditionEditor.default_condition(type)

      {_result, state} =
        try_ops(
          state,
          fn state, doc ->
            case cache_condition(owner <> "|0") do
              {path, list, _index} ->
                change_cache_list(doc, state, path, list, &(&1 ++ [condition]))

              nil ->
                {:ok, [%{"type" => "add_condition", "owner" => owner, "condition" => condition}]}
            end
          end,
          user
        )

      state
    else
      Logger.warning("Pipeline flow: #{inspect(type)} may not stand in #{path}")
      state
    end
  end

  @doc """
  The owner a part's condition picker names (`node_condition_type[<owner>]`):
  a branch's or catch's `"part|<path>|<editing id>"`, a cache list's
  `cache_condition_key/3`; both carry the container's path, as the picker
  sends itself alone.
  """
  @spec part_owner(String.t(), String.t()) :: String.t()
  def part_owner(path, eid), do: "part|#{path}|#{eid}"

  @doc """
  A picker's owner read back: `{path, owner}`, the owner as
  `add_part_condition/5` takes it (a part's editing id, or the cache
  list's key); nil for one that names neither.
  """
  @spec picker_owner(String.t()) :: {String.t(), String.t()} | nil
  def picker_owner("part|" <> rest) do
    case String.split(rest, "|") do
      [path, eid] -> {path, eid}
      _other -> nil
    end
  end

  def picker_owner("cache|" <> rest = owner) do
    case String.split(rest, "|") do
      [path, list] when list in ["skip_lookup_when", "store_when"] -> {path, owner}
      _other -> nil
    end
  end

  def picker_owner(_owner), do: nil

  @doc """
  The name a cache's condition goes by in the flow (a cache's two lists
  hold no editing ids): `"cache|<path>|<list>"` for the list, with
  `"|<index>"` for one condition in it.
  """
  @spec cache_condition_key(String.t(), String.t(), non_neg_integer() | nil) :: String.t()
  def cache_condition_key(path, list, nil), do: "cache|#{path}|#{list}"
  def cache_condition_key(path, list, index), do: "cache|#{path}|#{list}|#{index}"

  defp cache_condition("cache|" <> rest) do
    with [path, list, index] when list in ["skip_lookup_when", "store_when"] <-
           String.split(rest, "|"),
         {index, ""} <- Integer.parse(index) do
      {path, list, index}
    else
      _other -> nil
    end
  end

  defp cache_condition(_key), do: nil

  defp change_cache_list(doc, state, path, list, fun) do
    with {:ok, node} <- doc_container(doc, state, path, "cache") do
      {:ok, [cache_op(node, list, node |> Map.get(list) |> List.wrap() |> fun.())]}
    end
  end

  defp cache_op(node, field, value),
    do: %{"type" => "set_cache", "id" => node["id"], "field" => field, "value" => value}

  # A condition anywhere in the document, by its editing id.
  defp find_condition(term, eid) when is_list(term),
    do: Enum.find_value(term, &find_condition(&1, eid))

  defp find_condition(%{"_eid" => eid, "type" => _type} = condition, eid), do: condition

  defp find_condition(%{} = map, eid),
    do: map |> Map.values() |> Enum.find_value(&find_condition(&1, eid))

  defp find_condition(_other, _eid), do: nil

  # ── containers ──────────────────────────────────────────────────────────

  @doc """
  A change to the choice, try or cache at `path`: `what` is
  `:add_branch`, `{:remove_branch, eid}`, `{:set_branch, eid, field,
  value}`, `:toggle_otherwise`, `:add_catch`, `{:remove_catch, eid}`,
  `{:set_catch, eid, field, value}`, `{:set_cache, field, value}` (a
  setting, a limit, the statuses kept or a response rule as typed) or
  `{:set_guard, field, value}` (a throttle's or circuit breaker's setting:
  text as typed, `on` a breaker's outcome turned on or off).
  """
  @spec change_container(FlowState.t(), String.t(), term(), term()) :: FlowState.t()
  def change_container(state, path, what, user) do
    {_result, state} =
      try_ops(
        state,
        fn state, doc ->
          with {:ok, node} <- doc_container(doc, state, path, container_type(what, state, path)) do
            container_ops(node, what)
          end
        end,
        user
      )

    state
  end

  defp container_type(what, _state, _path) when what in [:add_branch, :toggle_otherwise],
    do: "choice"

  defp container_type(:add_catch, _state, _path), do: "try"
  defp container_type({op, _eid}, _state, _path) when op in [:remove_branch], do: "choice"
  defp container_type({:remove_catch, _eid}, _state, _path), do: "try"
  defp container_type({:set_branch, _eid, _field, _value}, _state, _path), do: "choice"
  defp container_type({:set_catch, _eid, _field, _value}, _state, _path), do: "try"
  defp container_type({:set_cache, _field, _value}, _state, _path), do: "cache"

  # A guard's own kind, as the canvas draws it; "throttle" for anything
  # else, which `doc_container/4` then refuses.
  defp container_type({:set_guard, _field, _value}, state, path) do
    case FlowGraph.find(state.flow, path) do
      %{kind: :circuit_breaker} -> "circuit_breaker"
      _other -> "throttle"
    end
  end

  defp container_ops(%{"id" => id}, :add_branch),
    do: {:ok, [%{"type" => "add_branch", "id" => id}]}

  defp container_ops(%{"id" => id} = node, :toggle_otherwise) do
    type = if is_list(node["otherwise"]), do: "remove_otherwise", else: "add_otherwise"
    {:ok, [%{"type" => type, "id" => id}]}
  end

  defp container_ops(%{"id" => id} = node, {:remove_branch, eid}) do
    if length(List.wrap(node["branches"])) > 1,
      do: {:ok, [%{"type" => "remove_branch", "id" => id, "branch" => eid}]},
      else: {:error, "A choice needs a branch."}
  end

  defp container_ops(%{"id" => id}, {:set_branch, eid, field, value})
       when field in ["step_id", "description"] do
    value =
      if field == "description" and String.trim(value) == "", do: nil, else: String.trim(value)

    {:ok,
     [%{"type" => "set_branch", "id" => id, "branch" => eid, "field" => field, "value" => value}]}
  end

  defp container_ops(%{"id" => id}, :add_catch), do: {:ok, [%{"type" => "add_catch", "id" => id}]}

  defp container_ops(%{"id" => id} = node, {:remove_catch, eid}) do
    if length(List.wrap(node["catches"])) > 1,
      do: {:ok, [%{"type" => "remove_catch", "id" => id, "catch" => eid}]},
      else: {:error, "A try needs a catch."}
  end

  defp container_ops(%{"id" => id}, {:set_catch, eid, field, value})
       when field in ["errors", "then"],
       do:
         {:ok,
          [
            %{
              "type" => "set_catch",
              "id" => id,
              "catch" => eid,
              "field" => field,
              "value" => value
            }
          ]}

  defp container_ops(node, {:set_cache, field, value})
       when field in ["key", "store", "ttl", "wait_ms"],
       do: {:ok, [cache_op(node, field, value)]}

  defp container_ops(node, {:set_cache, field, value})
       when field in ["max_entries", "max_value_bytes", "max_bytes"] do
    limits = node |> Map.get("limits") |> map_or_empty() |> put_number(field, value)
    {:ok, [cache_op(node, "limits", limits)]}
  end

  defp container_ops(node, {:set_cache, "statuses", value}) do
    statuses =
      value
      |> String.split(~r/[\s,]+/, trim: true)
      |> Enum.map(fn status ->
        case Integer.parse(status) do
          {integer, ""} -> integer
          _ -> status
        end
      end)

    response = node |> Map.get("response") |> map_or_empty()

    response =
      if statuses == [],
        do: Map.delete(response, "statuses"),
        else: Map.put(response, "statuses", statuses)

    {:ok, [cache_op(node, "response", response)]}
  end

  defp container_ops(node, {:set_cache, rule, value})
       when rule in ["cache_authorized", "allow_set_cookie", "status_header"] do
    response = node |> Map.get("response") |> map_or_empty()

    response =
      if value in ["true", true],
        do: Map.put(response, rule, true),
        else: Map.delete(response, rule)

    {:ok, [cache_op(node, "response", response)]}
  end

  defp container_ops(%{"id" => id} = node, {:set_guard, field, value}) do
    kind = Node.type(node)

    if field in Guards.setting_keys(kind) do
      {:ok,
       [
         %{
           "type" => "set_guard",
           "id" => id,
           "field" => field,
           "value" => guard_value(node, field, value)
         }
       ]}
    else
      Logger.warning("Pipeline flow: ignored a #{kind} change of #{inspect(field)}")
      {:ok, []}
    end
  end

  defp container_ops(_node, what) do
    Logger.warning("Pipeline flow: ignored a container change #{inspect(what)}")
    {:ok, []}
  end

  # A guard's setting as `set_guard` takes it: `on` a breaker's outcome
  # turned on or off (`"<outcome>:true"`), never none; text as typed,
  # which the document turns into a number, blank removing it.
  defp guard_value(node, "on", value) when is_binary(value) do
    on_now = Node.settings(node)["on"]
    counted = GuardText.failures_counted(on_now)

    counted =
      case String.split(value, ":") do
        [outcome, "true"] -> [outcome | counted]
        [outcome, "false"] -> counted -- [outcome]
        _other -> counted
      end

    case Enum.filter(Guards.failure_kinds(), &(&1 in counted)) do
      [] -> on_now || []
      on -> on
    end
  end

  defp guard_value(_node, _field, value) when is_binary(value), do: value
  defp guard_value(_node, _field, _value), do: ""

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_none), do: %{}

  # A typed number as the document keeps it: whole numbers as numbers,
  # anything else as typed (the save refuses it by name), blank removed.
  defp put_number(map, key, value) do
    case String.trim(value) do
      "" ->
        Map.delete(map, key)

      trimmed ->
        case Integer.parse(trimmed) do
          {integer, ""} -> Map.put(map, key, integer)
          _ -> Map.put(map, key, trimmed)
        end
    end
  end

  @doc """
  The earlier steps of `pipeline` whose outputs the node with `step_id`
  may read (`EditorTree.steps_before/2`), as `%{id, outputs}`
  (`Sections.readable_step/3`), as the pipeline editor offers them to the
  location picker and the `step` condition. The node is a plugin step or a
  container (a choice's branches, a try's catches and a cache's lists read
  the steps before it). `[]` for a node without an id or not in `pipeline`.
  It walks the whole pipeline.
  """
  @spec steps_before(map() | nil, String.t() | nil) :: [map()]
  def steps_before(%{} = pipeline, step_id) when is_binary(step_id) and step_id != "" do
    sections = EditorTree.from_pipeline(pipeline)

    case Enum.find(EditorTree.walk(sections), fn {node, _list, _index} ->
           Map.get(node, :step_id) == step_id
         end) do
      {node, _list, _index} ->
        sections
        |> EditorTree.steps_before(node.key)
        |> Enum.flat_map(&List.wrap(Sections.readable_step(&1.step_id, &1.plugin, &1.settings)))

      nil ->
        []
    end
  end

  def steps_before(_pipeline, _step_id), do: []

  @doc """
  The names steps share state under in the tenant's pipelines other than
  `pipeline_id` (`SharedNames.by_plugin/1`, as `user` may read them), for
  the flow's step editor and container panel to suggest; `%{}`, logged,
  when they cannot be read.
  """
  @spec other_shared_names(String.t(), term(), String.t() | nil) :: map()
  def other_shared_names(tenant_id, user, pipeline_id) do
    Pipeline
    |> other_pipelines(pipeline_id)
    |> Ash.Query.select([:id, :name] ++ Flow.keys())
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        SharedNames.by_plugin(pipelines)

      {:error, error} ->
        Logger.error(
          "PipelinesLive.FlowEditing: the names other pipelines share were not read: " <>
            inspect(error)
        )

        %{}
    end
  end

  @doc """
  What the Configuration steps of the tenant's pipelines other than
  `pipeline_id` set, as stored (`Pipelines.ConfiguredBy.by_plugin/1`).
  """
  @spec other_configured_by(String.t(), term(), String.t() | nil) :: map()
  def other_configured_by(tenant_id, user, pipeline_id) do
    Pipeline
    |> other_pipelines(pipeline_id)
    |> Ash.Query.select(
      [:id, :name, :host_pattern, :priority, :enabled, :private, :conditions] ++ Flow.keys()
    )
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        ConfiguredBy.by_plugin(pipelines)

      {:error, error} ->
        Logger.error(
          "PipelinesLive.FlowEditing: the Configuration steps of other pipelines were not " <>
            "read: " <> inspect(error)
        )

        %{}
    end
  end

  defp other_pipelines(query, "new:" <> _uuid), do: query
  defp other_pipelines(query, nil), do: query
  defp other_pipelines(query, id), do: Ash.Query.filter(query, id != ^id)

  @doc """
  `name_hints` with the handled error's fields (`:error`,
  `TemplateSuggestions.error_hints/0`) when the node with `step_id` runs
  while an error is handled, inside a Try's catch or On error
  (`EditorTree.error_handling_keys/1`), as the pipeline editor gives them.
  """
  @spec with_error_hints(map(), map() | nil, String.t() | nil) :: map()
  def with_error_hints(name_hints, %{} = pipeline, step_id)
      when is_binary(step_id) and step_id != "" do
    sections = EditorTree.from_pipeline(pipeline)
    handling = EditorTree.error_handling_keys(sections)

    if Enum.any?(EditorTree.walk(sections), fn {node, _list, _index} ->
         Map.get(node, :step_id) == step_id and MapSet.member?(handling, node.key)
       end),
       do: Map.put(name_hints, :error, TemplateSuggestions.error_hints()),
       else: name_hints
  end

  def with_error_hints(name_hints, _pipeline, _step_id), do: name_hints

  @doc """
  The container at `path` as the draft's session holds it, its parts'
  editing ids on them (`FlowState`'s `draft.containers`), else nil.
  """
  @spec doc_container(FlowState.t(), String.t()) :: map() | nil
  def doc_container(%{draft: %{containers: containers}} = state, path) do
    case FlowGraph.find(state.flow, path) do
      %{step_id: id} when is_binary(id) -> Map.get(containers, id)
      _none -> nil
    end
  end

  def doc_container(_state, _path), do: nil

  defp doc_container(doc, state, path, type) do
    with %{step_id: id} when is_binary(id) <- FlowGraph.find(state.flow, path),
         %{} = node <- find_node(doc, id),
         true <- container_name(node) == type do
      {:ok, node}
    else
      _gone -> {:error, "That #{type} is no longer in the flow."}
    end
  end

  # A container's kind as the flow names it: an around by what it holds
  # (`"cache"`, `"throttle"`, `"circuit_breaker"`).
  defp container_name(%{"type" => "around"} = node), do: Atom.to_string(Node.type(node))
  defp container_name(node), do: node["type"]

  # A node anywhere in the document, by its id.
  defp find_node(term, id) when is_list(term), do: Enum.find_value(term, &find_node(&1, id))

  defp find_node(%{"id" => id} = node, id)
       when is_map_key(node, "type") or is_map_key(node, "plugin"),
       do: node

  defp find_node(%{} = map, id), do: map |> Map.values() |> Enum.find_value(&find_node(&1, id))
  defp find_node(_other, _id), do: nil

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
  Whether the details offer Remove for the node at `path`: in edit mode, a
  node of this pipeline, the step the response comes from included (it
  cannot move, but it can go: `remove/3`).
  """
  @spec removable?(FlowState.t(), String.t()) :: boolean()
  def removable?(%{editing?: true} = state, path) do
    match?({nil, _local}, FlowState.split_scope(path)) and
      match?({:ok, _id}, removable_id(state, path))
  end

  def removable?(_state, _path), do: false

  # The id `remove/3` removes: any node `node_id/2` gives, and the step
  # the response comes from. An Upstream in a response cache takes the
  # cache along: the cache's response rules exist for that Upstream alone,
  # and an emptied one would take own steps in their place.
  defp removable_id(state, path) do
    case FlowGraph.find(state.flow, path) do
      %{pivot?: true, kind: :step, step_id: id} when is_binary(id) ->
        case response_cache_of(state, path) do
          %{step_id: cache_id} when is_binary(cache_id) -> {:ok, cache_id}
          _alone -> {:ok, id}
        end

      _other ->
        node_id(state, path)
    end
  end

  @doc """
  The response cache the step at `path` stands in, when that step is the
  pivot Upstream inside it (`remove/3` takes the cache along), else nil.
  """
  @spec response_cache_of(FlowState.t(), String.t()) :: map() | nil
  def response_cache_of(state, path) do
    with {list, _index} <- parent(path),
         true <- String.ends_with?(list, "/cache"),
         %{kind: :cache, pivot?: true} = cache <-
           FlowGraph.find(state.flow, String.replace_suffix(list, "/cache", "")) do
      cache
    else
      _no -> nil
    end
  end

  @pivot_ids ~w(continue upstream)

  @doc """
  The pivots (`"continue"`, `"upstream"`) the picker offers at the list
  `list` (`FlowGraph`'s): those `EditorTree.pivot_fits?/3` allows at the
  place the editor would offer them (`EditorTree.pivot_place/1`), drawn
  as the flow names it. Reads the site the host pattern reaches
  (`SiteUpstream.site/3`) only when `list` is that place.
  """
  @spec offered_pivots(FlowState.t(), String.t()) :: [String.t()]
  def offered_pivots(state, list) do
    sections =
      EditorTree.from_pipeline(%{"implementation" => Flow.get(drawn(state), :implementation)})

    with key when is_binary(key) <- EditorTree.pivot_place(sections),
         ^list <- flow_list(sections, key) do
      site = SiteUpstream.site(state.tenant_id, drawn_host(state))
      Enum.filter(@pivot_ids, &EditorTree.pivot_fits?(&1, site, key))
    else
      _elsewhere -> []
    end
  end

  # What the flow draws: the draft's document (string keys), else the
  # saved pipeline (a struct), as `FlowContainerPanel` reads it.
  defp drawn(state), do: Map.get(state, :drawn_from) || state.pipeline

  defp drawn_host(state) do
    drawn = drawn(state)
    Map.get(drawn, "host_pattern", Map.get(drawn, :host_pattern))
  end

  # The flow's list for the editor's pivot place `key`
  # (`EditorTree.pivot_place/1`): Implementation itself, the Try that is
  # its only node, or the cache that is that node or the Try's only step.
  defp flow_list(_sections, "implementation"), do: "implementation"

  defp flow_list(sections, key) do
    [%{key: first} | _] = Map.fetch!(sections, "implementation")

    cond do
      String.ends_with?(key, "/try") -> "implementation/0/try"
      key == first <> "/cache" -> "implementation/0/cache"
      true -> "implementation/0/try/0/cache"
    end
  end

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

  @doc """
  Removes the node at `path` (a container with all it holds); its details
  close. The step the response comes from goes too: Implementation is then
  empty, or the Try or cache around it, and its picker offers Continue,
  Upstream and the pipeline's own steps (`offered_pivots/2`). An Upstream
  inside a response cache goes with the cache (`response_cache_of/2`).
  """
  @spec remove(FlowState.t(), String.t(), term()) :: FlowState.t()
  def remove(state, path, user) do
    case try_ops(
           state,
           fn state, _doc ->
             with {:ok, id} <- removable_id(state, path),
                  do: {:ok, [%{"type" => "remove_node", "id" => id}]}
           end,
           user
         ) do
      {:ok, state} -> FlowState.deselect(state)
      {:error, state} -> state
    end
  end

  @doc """
  Enables or disables the node at `path` (`set_node`'s `enabled`): a
  disabled step, or a container with all it holds, is skipped when the
  pipeline runs. Not the step the response comes from.
  """
  @spec set_enabled(FlowState.t(), String.t(), boolean(), term()) :: FlowState.t()
  def set_enabled(state, path, enabled, user) do
    {_result, state} =
      try_ops(
        state,
        fn state, _doc ->
          with {:ok, id} <- node_id(state, path),
               do:
                 {:ok,
                  [%{"type" => "set_node", "id" => id, "field" => "enabled", "value" => enabled}]}
        end,
        user
      )

    state
  end

  @doc """
  Changes the pipeline's declared `:parameters` or `:context` rows (the
  editor panels' form, `Editor.Draft.parameter_rows/1`) with `fun`, and
  sends them to the draft whole (`set_parameters`, `set_context`), at
  most `DeclarationRows.max/1` of them.
  """
  @spec change_rows(FlowState.t(), :parameters | :context, (list() -> list()), term()) ::
          FlowState.t()
  def change_rows(state, what, fun, user) do
    {_result, state} =
      try_ops(
        state,
        fn _state, doc ->
          rows = current_rows(doc, what)
          changed = rows |> fun.() |> Enum.take(DeclarationRows.max(what))

          cond do
            changed == rows ->
              {:ok, []}

            what == :parameters ->
              {:ok,
               [%{"type" => "set_parameters", "parameters" => changed}] ++
                 input_ops(doc, rows, changed)}

            true ->
              {:ok,
               [%{"type" => "set_context", "context" => changed}] ++
                 context_ops(doc, rows, changed)}
          end
        end,
        user
      )

    state
  end

  # A renamed input or inner parameter takes the pipeline's own reads along
  # (`RenamePlan.own_renames/2`, `StepRename.input_ops/3`), when the new
  # name is read nowhere yet: the pipelines that pass or fill it follow at
  # save.
  defp input_ops(doc, rows, changed) do
    rows
    |> RenamePlan.own_renames(changed)
    |> follow(doc, :input, &StepRename.input_ops/3)
  end

  # A renamed context name takes the pipeline's own reads and writes along
  # (`RenamePlan.context_renames/2`, `StepRename.context_ops/3`), when the
  # new name is used nowhere yet: the pipelines inside follow at save.
  defp context_ops(doc, rows, changed) do
    rows
    |> RenamePlan.context_renames(changed)
    |> follow(doc, :context, &StepRename.context_ops/3)
  end

  defp follow(renames, doc, kind, ops_of) do
    lists = Map.new(Flow.names(), &{&1, List.wrap(doc[&1])})
    used = lists |> Refs.sites(kind) |> Refs.names()

    {ops, _doc} =
      renames
      |> Enum.reject(fn {_old, new} -> new in used end)
      |> Enum.reduce({[], doc}, fn {old, new}, {ops, doc} ->
        more = ops_of.(doc, old, new)
        {ops ++ more, apply_ops(doc, more)}
      end)

    ops
  end

  # The document as `ops` leave it, for the next rename to read.
  defp apply_ops(doc, []), do: doc

  defp apply_ops(doc, ops) do
    Enum.reduce(ops, doc, fn op, doc ->
      case Document.apply(doc, op) do
        {:ok, doc, _applied} -> doc
        {:error, _refused} -> doc
      end
    end)
  end

  @doc "The declared `:parameters` or `:context` rows of a pipeline or draft document."
  @spec current_rows(map(), :parameters | :context) :: list()
  def current_rows(doc, :parameters), do: Draft.parameter_rows(stored(doc, "parameters"))
  def current_rows(doc, :context), do: Draft.context_rows(stored(doc, "context"))

  defp stored(doc, key), do: Map.get(doc, key) || Map.get(doc, String.to_existing_atom(key)) || []

  @doc """
  Whether a node's id and description are fields in its details: in edit
  mode, on a node of this pipeline that has an id (the step the response
  comes from included).
  """
  @spec node_fields?(FlowState.t(), map()) :: boolean()
  def node_fields?(%{editing?: true, draft: %{}} = state, %{pipeline_id: pipeline_id, step_id: id})
      when is_binary(id),
      do: pipeline_id == to_string(state.pipeline.id)

  def node_fields?(_state, _node), do: false

  @doc """
  What the draft's save check says about a node of the flow's own
  pipeline (`draft.errors`, by step id), once a save was refused
  (`save_tried?`), as the name's errors show: the canvas marks the step
  and its details say what and where. Empty otherwise, and empty again as
  each is fixed.
  """
  @spec save_errors(FlowState.t(), map()) :: [String.t()]
  def save_errors(state, node), do: state |> save_errors() |> node_save_errors(node)

  @doc "The draft's save check by step id once a save was refused (`save_errors/2`), else none."
  @spec save_errors(FlowState.t()) :: %{String.t() => [String.t()]}
  def save_errors(%{save_tried?: true, editing?: true, draft: %{errors: %{} = errors}}),
    do: errors

  def save_errors(_state), do: %{}

  @doc "A node's messages in `save_errors/1`'s map."
  @spec node_save_errors(map(), map()) :: [String.t()]
  def node_save_errors(errors, %{path: path, step_id: id})
      when is_binary(id) and map_size(errors) > 0 do
    # A wrapper's or a callee's node carries a scope in its path
    # (`FlowGraph.build/2`): it is not in this draft.
    case FlowState.split_scope(path) do
      {nil, _local} -> Map.get(errors, id, [])
      _scoped -> []
    end
  end

  def node_save_errors(_errors, _node), do: []

  @doc """
  Sets a node's `"step_id"`, `"description"`, `"on_error"` or
  `"timeout_ms"` (`set_node`), by its path in the flow: a value the draft
  refuses (an id taken, or not one) stays in its field, which says why
  (`field_refusal`), until the field takes a value; an empty
  description is none, an empty timeout the default one. A new id keeps
  the node picked.
  """
  @spec set_node(FlowState.t(), String.t(), String.t(), String.t(), term()) :: FlowState.t()
  def set_node(state, path, field, typed, user)
      when field in ["step_id", "description", "on_error", "timeout_ms"] do
    value =
      case {field, String.trim(typed)} do
        {"description", ""} -> nil
        {"description", _text} -> typed
        # An empty timeout is the default one.
        {"timeout_ms", ""} -> nil
        {"timeout_ms", typed} -> timeout(typed)
        {_field, trimmed} -> trimmed
      end

    if value == :invalid,
      do:
        refuse_field(
          state,
          path,
          field,
          typed,
          "A timeout is a whole number of milliseconds, over 0."
        ),
      else: put_node(state, path, field, value, typed, user)
  end

  # The typed value stays in its field with the reason under it, and the
  # notice row says nothing: the field is where the user is looking.
  defp refuse_field(state, path, field, typed, message) do
    %{
      state
      | edit_notice: nil,
        field_refusal: %{
          path: path,
          field: field,
          value: typed,
          message: message,
          gen: state.edit_gen
        }
    }
  end

  @doc """
  The message and the typed value of a node field the draft refused
  (`set_node/5`), when that field is the one drawn (same node, same
  `edit_gen`); nil otherwise.
  """
  @spec field_refusal(FlowState.t(), String.t(), String.t()) :: map() | nil
  def field_refusal(
        %{field_refusal: %{path: path, field: field, gen: gen} = refusal, edit_gen: gen},
        path,
        field
      ),
      do: refusal

  def field_refusal(_state, _path, _field), do: nil

  defp timeout(typed) do
    case Integer.parse(typed) do
      {ms, ""} when ms > 0 -> ms
      _other -> :invalid
    end
  end

  # Draws the fields anew (the form is keyed by `edit_gen`), so they show
  # what the draft holds.
  defp redraw_fields(state), do: %{state | edit_gen: state.edit_gen + 1}

  # A field that took its value drops its refusal; another field's stays,
  # with its typed value.
  defp settle_field(%{field_refusal: %{path: path, field: field}} = state, path, field),
    do: %{state | field_refusal: nil}

  defp settle_field(state, _path, _field), do: state

  defp put_node(state, path, field, value, typed, user) do
    {result, state} =
      try_ops(
        state,
        fn state, doc ->
          case FlowGraph.find(state.flow, path) do
            %{step_id: id} when is_binary(id) ->
              set = %{"type" => "set_node", "id" => id, "field" => field, "value" => value}

              # A new step id takes what reads the step along, in the same
              # change. The id goes first, so a refused id changes nothing;
              # the rest are applied one by one after it (`apply_each/2`).
              if field == "step_id" and is_binary(value),
                do: {:ok, [set | StepRename.ops(doc, id, value)]},
                else: {:ok, [set]}

            _gone ->
              {:error, "That step is no longer in the flow."}
          end
        end,
        user
      )

    case {result, state.edit_notice} do
      {:ok, _notice} ->
        settle_field(state, path, field)

      {:error, {:error, message}} ->
        Logger.warning("Pipeline flow: refused #{field} #{inspect(typed)}: #{message}")
        refuse_field(state, path, field, typed, message)

      {:error, _notice} ->
        redraw_fields(state)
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

  defp list_side(list), do: EditorTree.path_side(list, section_side(list))

  defp section_side("before" <> _rest), do: "request"
  defp section_side("implementation" <> _rest), do: "answer"
  defp section_side("after" <> _rest), do: "response"
  defp section_side("on_error" <> _rest), do: "on_error"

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

  # A pivot is added only where `offered_pivots/2` offers it, with its
  # kind as its id (`continue`, `upstream`) as a pipeline created with
  # one gets (`Flow.default_implementation/1`), unless a step has it.
  defp new_node_at(state, doc, picked, _side, list) when picked in @pivot_ids do
    if picked in offered_pivots(state, list) do
      attrs = if Document.find(doc, picked), do: %{}, else: %{"id" => picked}
      {:ok, Node.new_step(picked, %{}, attrs)}
    else
      Logger.warning("Pipeline flow: #{inspect(picked)} is not offered at #{list}")
      {:error, "That cannot be added here."}
    end
  end

  defp new_node_at(_state, _doc, picked, side, list), do: new_node(picked, side, list)

  defp new_node("container:" <> type, _side, _list)
       when type in ~w(choice try cache throttle circuit_breaker),
       do: {:ok, NewStep.container(type)}

  defp new_node(plugin_id, side, list) when is_binary(plugin_id) do
    with {:ok, plugin} <- StepKinds.fetch(plugin_id),
         true <- plugin_offered?(plugin, side, list) do
      # A new step starts with its plugin's policy (`Step.initial_policy/1`),
      # stored as any other: go on for a Set step.
      {:ok,
       plugin_id
       |> Node.new_step(NewStep.initial_settings(plugin_id, side, []))
       |> put_initial_policy(plugin_id)}
    else
      _not_offered ->
        Logger.warning("Pipeline flow: #{inspect(plugin_id)} is not offered on #{side}")
        {:error, "That plugin cannot be added here."}
    end
  end

  defp new_node(picked, _side, _list) do
    Logger.warning("Pipeline flow: #{inspect(picked)} is not a step to add")
    {:error, "That cannot be added here."}
  end

  defp put_initial_policy(node, plugin_id) do
    case Step.initial_policy(plugin_id) do
      "continue" -> Map.put(node, "on_error", "continue")
      _fail -> node
    end
  end

  @doc """
  The plugins the picker offers on `side` at the list `list`: installed,
  on for the tenant (`StepKinds.offered/1`), allowed there, never Continue or Upstream (`offered_pivots/2`
  offers those where they may stand), never Close (it comes with its opener),
  an opener of the rest of the exchange only where it may stand
  (`ExchangePairs.opener_place?/1`), by name.
  """
  @spec offered_plugins(String.t(), String.t(), String.t() | nil) :: [module()]
  def offered_plugins(side, list, tenant_id) do
    tenant_id
    |> StepKinds.offered()
    |> Enum.filter(&plugin_offered?(&1, side, list))
    |> Enum.sort_by(&StepKinds.meta(&1).name)
  end

  defp plugin_offered?(plugin, side, list) do
    id = StepKinds.meta(plugin).id

    :pivot not in plugin.sides() and not ExchangePairs.close?(id) and
      StepKinds.allowed_in?(plugin, if(side == "answer", do: "request", else: side)) and
      (not ExchangePairs.opener?(id) or ExchangePairs.opener_place?(list))
  end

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

  defp lane(node, id, lane)
       when lane in ["try", "cache", "throttle", "circuit_breaker", "each", "async"],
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
    %{session: pid, participant_id: participant_id} = state.draft

    Enum.reduce_while(ops, :ok, fn op, :ok ->
      case Session.apply(pid, participant_id, op) do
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
  elsewhere since the draft began, says so in the status line.
  """
  @spec save(FlowState.t(), term()) :: FlowState.t()
  def save(state, user) do
    with :ok <- no_refused_field(state),
         {:ok, state} <- ensure_client(state, user),
         {:none, state} <- ask_renames(state, user) do
      commit_and_finish(state, user, [])
    else
      {:open, wizard, state} ->
        %{state | rename_wizard: wizard}

      {:error, message} ->
        state
        |> Map.put(:overwrite?, false)
        |> Map.merge(%{edit_notice: {:error, message}, save_tried?: true})
    end
  end

  # A field that shows a value the draft refused (`field_refusal/3`) would
  # be saved as the draft holds it, not as it shows: the save waits until
  # the field takes a value.
  defp no_refused_field(%{field_refusal: %{gen: gen} = refusal, edit_gen: gen}) do
    Logger.info(
      "Pipeline flow: save held, #{refusal.field} #{inspect(refusal.value)} was refused"
    )

    {:error,
     "Not saved: #{field_label(refusal.field)} #{inspect(refusal.value)} was refused " <>
       "(#{String.trim_trailing(refusal.message, ".")}). Correct it, or put back what it held, then save."}
  end

  defp no_refused_field(_state), do: :ok

  defp field_label("step_id"), do: "the id"
  defp field_label("timeout_ms"), do: "the timeout"
  defp field_label(field), do: "the #{field}"

  # Save asks first when the draft renames an input other pipelines pass.
  defp ask_renames(state, user) do
    case RenameWizard.prepare(state.draft.session, state.tenant_id, user) do
      :none -> {:none, state}
      {:open, wizard} -> {:open, wizard, state}
      {:error, message} -> {:error, message}
    end
  end

  @doc """
  The state after one of the rename wizard's events (`RenameWizard.events/0`):
  its next step, or the save it asks for, with the writes to the pipelines
  said Yes to, or the edited pipeline alone.
  """
  @spec rename_wizard(FlowState.t(), String.t(), map(), term()) :: FlowState.t()
  def rename_wizard(%{rename_wizard: nil} = state, event, _params, _user) do
    Logger.warning("Pipeline flow: #{event} with no rename wizard open")
    state
  end

  def rename_wizard(%{rename_wizard: wizard} = state, event, params, user) do
    case RenameWizard.event(wizard, event, params) do
      {:ok, wizard} ->
        %{state | rename_wizard: wizard}

      :cancel ->
        %{state | rename_wizard: nil} |> Map.put(:overwrite?, false)

      :save_only ->
        commit_and_finish(%{state | rename_wizard: nil}, user, [])

      :save ->
        case RenameWizard.final(wizard, user) do
          {:ok, writes} -> commit_and_finish(state, user, writes)
          {:moved, wizard} -> %{state | rename_wizard: wizard}
          {:error, message} -> %{state | rename_wizard: %{wizard | notice: message}}
        end
    end
  end

  # An Overwrite (`resolve/3`) is this save with `force: true`; it ends
  # with the save, whichever way.
  defp commit_and_finish(state, user, writes) do
    result = commit(state, writes)
    state = if match?({:with, _, _}, result), do: state, else: Map.put(state, :overwrite?, false)

    case result do
      {:ok, info} ->
        save_done(
          %{state | rename_wizard: nil},
          RenameWizard.settled(state.rename_wizard, info),
          user
        )

      {:with, index, reason} ->
        %{state | rename_wizard: RenameWizard.failed(state.rename_wizard, index, reason)}

      {:error, message} ->
        %{state | edit_notice: {:error, message}, save_tried?: true, rename_wizard: nil}
    end
  end

  @doc """
  What the draft's save check says is wrong, one sentence each, as the
  edit bar and a refused save show it.
  """
  @spec problems(map() | nil) :: [String.t()]
  def problems(nil), do: []

  def problems(%{errors: errors}) do
    errors |> Map.values() |> List.flatten() |> Enum.map(&problem_text/1)
  end

  # Ash's wording for a required attribute names the attribute.
  defp problem_text("attribute " <> rest = message) do
    case String.split(rest, " is required") do
      [name, ""] -> String.capitalize(String.replace(name, "_", " ")) <> " is required"
      _other -> message
    end
  end

  defp problem_text(message), do: message

  # A new pipeline is created: the host opens the flow of the pipeline it
  # became (`created`), the draft it was is gone.
  defp save_done(state, %{created: true, pipeline_id: id}, _user) do
    Alternera.Pipelines.clear_cache(state.tenant_id)

    %{state | created: to_string(id), own_client: nil, edit_notice: {:info, "Created."}}
  end

  defp save_done(state, info, user) do
    saved =
      FlowRequestDraft.saved_message(state) || "Saved." <> Releases.save_note(state.tenant_id)

    # A save the checks warned about says so as a warning, on the edit
    # bar's line (`FlowComponents.edit_bar/1`), one sentence per warning.
    notice =
      case Map.get(info, :warnings, []) do
        [] -> {:info, saved}
        warnings -> {:warning, Enum.join(warnings, "\n")}
      end

    Alternera.Pipelines.clear_cache(state.tenant_id)

    state
    |> FlowState.refresh(user)
    |> Map.merge(%{edit_notice: notice, edit_gen: state.edit_gen + 1, save_tried?: false})
    |> FlowTests.ensure(user)
    |> FlowTestActions.run_after_save()
  end

  defp commit(state, writes) do
    opts = [with: writes, force: Map.get(state, :overwrite?, false)]

    case Session.commit(state.draft.session, state.draft.participant_id, opts) do
      {:ok, info} ->
        {:ok, info}

      {:error, {:with, index, reason}} when state.rename_wizard != nil ->
        {:with, index, reason}

      {:error, {:base_moved, _info}} ->
        Logger.warning(
          "Pipeline flow: save of #{state.pipeline.id} refused: saved elsewhere meanwhile"
        )

        {:error,
         "The #{saved_thing(state)} was saved elsewhere since this draft began: take theirs or overwrite."}

      {:error, error} ->
        Logger.warning("Pipeline flow: save of #{state.pipeline.id} refused: #{inspect(error)}")

        case problems(state.draft) do
          [] -> {:error, "Not saved: " <> Alternera.ErrorMessage.human(error)}
          problems -> {:error, "Not saved: " <> Enum.join(problems, "; ")}
        end
    end
  catch
    :exit, reason ->
      Logger.error("Pipeline flow: save of #{state.pipeline.id} failed: #{inspect(reason)}")
      {:error, "The save did not answer. Try again."}
  end

  defp saved_thing(state),
    do: if(FlowRequestDraft.draft?(state), do: "request's draft", else: "pipeline")

  @doc """
  The divergence row's question (`DivergenceChoice`): `choice`
  `"take_theirs"` or `"overwrite"` turns its buttons into a sentence and a
  Yes/Cancel pair, `"cancel"` back. In the page, not `data-confirm`, which
  a browser that suppresses dialogs cancels at once. A state from before
  the key existed (a hot reload, a deploy) takes it with `Map.put/3`.
  """
  @spec confirm_resolve(FlowState.t(), String.t()) :: FlowState.t()
  def confirm_resolve(state, choice) when choice in ["take_theirs", "overwrite"],
    do: Map.put(state, :resolve_confirm, String.to_existing_atom(choice))

  def confirm_resolve(state, "cancel"), do: Map.put(state, :resolve_confirm, nil)

  def confirm_resolve(state, choice) do
    Logger.warning("Pipeline flow: ignored resolve choice #{inspect(choice)}")
    state
  end

  @doc """
  Answers a draft the pipeline was saved under elsewhere, on the canvas
  as in the editor's callout; the layout stays as it is.

    * `:take_theirs` drops the unsaved edits for the saved pipeline
      (`Session.resolve_divergence/3`), which the flow already holds
      (`FlowState.follow_saved/4`), and draws the draft again.
    * `:overwrite` is Save with `force: true` (what the session's own
      overwrite is): the rename question, the refusal marking the steps,
      and the end of a save, as `save/2` has them.
  """
  @spec resolve(FlowState.t(), :take_theirs | :overwrite, term()) :: FlowState.t()
  def resolve(state, :overwrite, user) do
    state
    |> Map.put(:resolve_confirm, nil)
    |> Map.put(:overwrite?, true)
    |> save(user)
  end

  def resolve(state, :take_theirs, user) do
    state = Map.put(state, :resolve_confirm, nil)

    with {:ok, state} <- ensure_client(state, user),
         :ok <- take_theirs(state) do
      state
      |> Map.merge(%{
        edit_notice: {:info, "Took the saved pipeline; your changes are gone."},
        edit_gen: state.edit_gen + 1,
        save_tried?: false,
        typed_host: nil
      })
      |> FlowState.follow_draft(user)
    else
      {:error, message} -> %{state | edit_notice: {:error, message}}
    end
  end

  defp take_theirs(state) do
    case Session.resolve_divergence(state.draft.session, state.draft.participant_id, :take_theirs) do
      {:ok, _snapshot} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "Pipeline flow: take theirs on #{state.pipeline.id} refused: #{inspect(error)}"
        )

        {:error, "The saved pipeline could not be loaded: try again."}
    end
  catch
    :exit, reason ->
      Logger.error(
        "Pipeline flow: take theirs on #{state.pipeline.id} failed: #{inspect(reason)}"
      )

      {:error, "The draft did not answer. Try again."}
  end

  @doc "Drops the draft's changes (`Session.discard/2`): the saved pipeline is drawn."
  @spec discard(FlowState.t(), term()) :: FlowState.t()
  def discard(state, user) do
    with {:ok, state} <- ensure_client(state, user),
         :ok <- do_discard(state) do
      state
      |> Map.merge(%{
        edit_notice: {:info, "Changes discarded."},
        edit_gen: state.edit_gen + 1,
        save_tried?: false,
        typed_host: nil
      })
      |> FlowState.follow_draft(user)
    else
      {:error, message} -> %{state | edit_notice: {:error, message}}
    end
  end

  defp do_discard(state) do
    case Session.discard(state.draft.session, state.draft.participant_id) do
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

  @doc "Clears the status line's notice."
  @spec dismiss_notice(FlowState.t()) :: FlowState.t()
  def dismiss_notice(state), do: %{state | edit_notice: nil}

  # A participant to write with: the one the flow has while its session runs,
  # the user's editor's, or one joined now. The session's draft is drawn,
  # and observed, from then on. A session that idles out as it is joined
  # is opened again (`Sessions.with_session/3`).
  defp ensure_client(state, user) do
    key = FlowState.draft_key(state)

    case Sessions.with_session(key, FlowState.draft_open_opts(state), fn pid ->
           with {:ok, participant_id, own} <- participant(pid, state, user),
                do: {:ok, pid, participant_id, own}
         end) do
      {:ok, pid, participant_id, own} ->
        FlowState.observe(state, pid)

        state = %{state | own_client: own}

        state =
          if match?(%{session: ^pid, participant_id: ^participant_id}, state.draft),
            do: state,
            else: FlowState.follow_draft(state, user)

        case state.draft do
          %{session: ^pid, participant_id: ^participant_id} ->
            {:ok, state}

          other ->
            Logger.error(
              "Pipeline flow: joined the draft of #{state.pipeline.id} as #{participant_id} but " <>
                "drew #{inspect(other && Map.take(other, [:participant_id]))}"
            )

            {:error, "Could not open the draft."}
        end

      # Ended unseen (a tab that did not observe it): the host follows it as
      # if told, and the key is not opened again.
      {:error, {:draft_ended, info}} ->
        Logger.warning("Pipeline flow: the draft #{state.pipeline.id} ended: #{inspect(info)}")
        send(self(), {:editing_observed_ended, key, info})
        {:error, FlowParallel.ended_message(state, info)}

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

  # The flow's own participant while it is in the session; else the user's
  # editor's; else a quiet one joined now (`own`: the one to leave).
  defp participant(pid, state, user) do
    own = state.own_client

    cond do
      own && Session.held_by?(pid, own, user) ->
        {:ok, own, own}

      editor = Session.participant_of(pid, user, call_ms()) ->
        {:ok, editor, nil}

      true ->
        case Session.join(pid, user, mode: :edit, quiet: true) do
          {:ok, participant_id, _snapshot} -> {:ok, participant_id, participant_id}
          {:error, reason} -> {:error, reason}
        end
    end
  end
end
