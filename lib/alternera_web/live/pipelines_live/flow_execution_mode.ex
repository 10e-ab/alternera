defmodule AlterneraWeb.PipelinesLive.FlowExecutionMode do
  @moduledoc """
  What the diagram shows of the execution picked in the flow's
  **Executions** mode (`FlowExecutions`), held in its `executions` map:

    * **As recorded** (`mode: :recorded`, the default): the pipeline drawn
      read only at the revision the execution ran on (the flow as opened
      when that is its current revision, drawn on the canvas, no draft), with what the
      recording holds and nothing run again: the steps' outcomes and times,
      the wrappers' and the called pipelines' runs, the match as matched (an
      execution keeps no condition's result), the exchange's status on the
      Response end, each step's recorded writes in its box and its recorded
      entry in its details (`FlowState.recorded_view?/1` switches each of
      them). The draft, if one is open, is neither drawn nor touched: the
      revision is read with `read_only: true` (`FlowState.build/3`), which
      draws no draft and follows none.
    * **Preview** (`mode: {:preview, :draft | :current | revision}`): the
      exchange run through that revision as Configuration previews it (a
      dry run: nothing sent, nothing stored), with the Inputs and the
      response cache switches. The draft and the current revision are the
      flow as it was opened (`:home`), unless a draft is drawn there and the
      current revision is asked for, which is then read read only too. An
      earlier revision is read from its version (`FlowState.read_revision/5`).

  The mode holds for every execution picked (`FlowExecutions.pick/3`) and
  across leaving the tab and entering it again (`enter/2`, `reenter/3`),
  a draft preview turning into the current revision's once the draft has
  no unsaved changes; As recorded is the first. `set_mode/3` and
  `set_preview/3` are the toggle and the revision picked. The choice is in
  the address as `?execution_preview=` (`url_params/1`, `put_params/3`),
  on any tab: `draft`, `current` or a revision, none for As recorded.

  A revision other than the flow's own replaces the state, as History draws
  one, keeping the viewer's switches and the tab's list; `home` remembers
  the revision and layout the flow had, and `go_home/2` draws that again,
  which any other tab does first (`FlowState.show_details_tab/3`). Parallel
  and Text draw the editor, so the drawn revision is shown on the canvas.

  An execution with no revision (recorded before revisions) or one no
  version holds is drawn on the current pipeline, read only, with its
  outcomes laid over it; `gap/1` names the recorded steps the drawing has
  no place for.
  """

  require Logger

  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState

  @param "execution_preview"
  # The earlier revisions Preview against lists.
  @revisions 50

  @type mode :: :recorded | {:preview, :draft | :current | pos_integer()}

  @doc "What Executions shows first: As recorded, or in a request's draft that draft's preview."
  @spec default_mode(FlowState.t()) :: mode()
  def default_mode(state),
    do: if(FlowRequestDraft.draft?(state), do: {:preview, :draft}, else: :recorded)

  @doc """
  The tab entered (`FlowExecutions.enter/2` has picked an execution): As
  recorded, what the flow draws now (its draft, the current revision) and
  the revisions Preview against offers read once.
  """
  @spec enter(FlowState.t(), term()) :: FlowState.t()
  def enter(%{executions: %{} = executions} = state, user) do
    request_draft? = FlowRequestDraft.draft?(state)

    executions =
      Map.merge(executions, %{
        mode: still_offered(Map.get(executions, :mode) || default_mode(state), state),
        home: nil,
        drawn: nil,
        current: Map.get(state.pipeline, :revision),
        # The flow draws a draft (the user's own, open in their editor);
        # one with unsaved changes is offered to preview against.
        home_draft?: request_draft? or state.draft != nil,
        draft?: request_draft? or (state.draft != nil and state.draft.dirty? == true),
        # Read when Preview is first chosen (`with_revisions/2`).
        revisions: nil
      })

    executions =
      if match?({:preview, _which}, executions.mode),
        do: with_revisions(executions, state),
        else: executions

    apply_mode(%{state | executions: executions}, user)
  end

  def enter(state, _user), do: state

  # The mode kept from before: a preview of a draft that has no unsaved
  # changes any more previews the current revision.
  defp still_offered({:preview, :draft}, %{draft: %{dirty?: true}}), do: {:preview, :draft}

  defp still_offered({:preview, :draft}, state),
    do: if(FlowRequestDraft.draft?(state), do: {:preview, :draft}, else: {:preview, :current})

  defp still_offered(mode, _state), do: mode

  @doc """
  The tab entered again while it draws a revision of its own (`held`, the
  `executions` map before `FlowExecutions.enter/2` read the list again):
  what it knew of the flow as opened stays, and so does the mode; the
  pick is drawn again only when it needs another revision.
  """
  @spec reenter(FlowState.t(), map(), term()) :: FlowState.t()
  def reenter(%{executions: %{} = executions} = state, held, user) do
    kept = Map.take(held, [:home, :drawn, :current, :home_draft?, :draft?, :revisions])
    executions = executions |> Map.merge(kept) |> Map.put(:mode, Map.get(held, :mode, :recorded))
    apply_mode(%{state | executions: executions}, user)
  end

  def reenter(state, _held, _user), do: state

  @doc """
  The draft followed (`FlowState.follow_draft/2`) while As recorded draws
  the flow as opened: a draft opened since is not the recorded revision,
  which is then read read only instead.
  """
  @spec draft_followed(FlowState.t(), term()) :: FlowState.t()
  def draft_followed(
        %{
          details_tab: :executions,
          draft: %{},
          executions: %{mode: :recorded, home: nil, home_draft?: false} = executions
        } = state,
        user
      ) do
    executions = %{executions | home_draft?: true, draft?: state.draft.dirty? == true}
    apply_mode(%{state | executions: executions}, user)
  end

  def draft_followed(state, _user), do: state

  # The revisions Preview against lists, read once (`FlowHistory.revisions/2`).
  defp with_revisions(%{revisions: nil} = executions, state) do
    revisions =
      if FlowState.history?(), do: FlowHistory.revisions(state, @revisions), else: []

    %{executions | revisions: revisions}
  end

  defp with_revisions(executions, _state), do: executions

  @doc "The toggle: `recorded`, or `preview` (the draft when one is offered, else the current revision)."
  @spec set_mode(FlowState.t(), String.t(), term()) :: FlowState.t()
  def set_mode(%{executions: %{mode: _} = executions} = state, "recorded", user),
    do: apply_mode(%{state | executions: %{executions | mode: :recorded}}, user)

  def set_mode(%{executions: %{mode: {:preview, _}}} = state, "preview", _user), do: state

  def set_mode(%{executions: %{mode: _} = executions} = state, "preview", user) do
    executions = with_revisions(executions, state)
    which = if executions.draft?, do: :draft, else: :current
    apply_mode(%{state | executions: %{executions | mode: {:preview, which}}}, user)
  end

  def set_mode(state, mode, _user) do
    Logger.warning("Pipeline flow: ignored the execution mode #{inspect(mode)}")
    state
  end

  @doc """
  The revision Preview against picked: `draft`, `current` or a revision
  number, as sent; one not offered is ignored (it came from the browser).
  """
  @spec set_preview(FlowState.t(), String.t(), term()) :: FlowState.t()
  def set_preview(%{executions: %{mode: _} = executions} = state, value, user) do
    executions = with_revisions(executions, state)

    case parse(value, executions) do
      {:preview, _which} = mode ->
        apply_mode(%{state | executions: %{executions | mode: mode}}, user)

      _not_offered ->
        Logger.warning("Pipeline flow: ignored the preview revision #{inspect(value)}")
        state
    end
  end

  def set_preview(state, _value, _user), do: state

  @doc "Whether the diagram previews (`{:preview, _}`) rather than shows the recording."
  @spec preview?(FlowState.t()) :: boolean()
  def preview?(%{details_tab: :executions, executions: %{mode: {:preview, _}}}), do: true
  def preview?(_state), do: false

  @doc "The mode, `:recorded` outside Executions."
  @spec mode(FlowState.t()) :: mode()
  def mode(%{details_tab: :executions, executions: %{mode: mode}}), do: mode
  def mode(_state), do: :recorded

  # A choice as the browser or the address names it, when offered.
  defp parse("recorded", _executions), do: :recorded
  defp parse("draft", %{draft?: true}), do: {:preview, :draft}
  defp parse("current", _executions), do: {:preview, :current}

  defp parse(value, executions) when is_binary(value) do
    with {number, ""} when number > 0 <- Integer.parse(value),
         true <- number == executions.current or offered?(executions, number) do
      {:preview, if(number == executions.current, do: :current, else: number)}
    else
      _other -> nil
    end
  end

  defp parse(_value, _executions), do: nil

  defp offered?(executions, number),
    do: Enum.any?(executions.revisions || [], &(&1.revision == number))

  @doc """
  The address's parameter for the mode, on any tab, so it is remembered
  when Executions is left and shown again: `""` for As recorded, which it
  drops.
  """
  @spec url_params(FlowState.t()) :: %{String.t() => String.t()}
  def url_params(state) do
    default = default_mode(state)

    value =
      case state do
        %{executions: %{mode: ^default}} -> ""
        %{executions: %{mode: {:preview, which}}} -> to_string(which)
        %{executions: %{mode: :recorded}} -> "recorded"
        _none -> ""
      end

    %{@param => value}
  end

  @doc "The mode the address names, in Executions; nothing else changes."
  @spec put_params(FlowState.t(), map(), term()) :: FlowState.t()
  def put_params(
        %{details_tab: :executions, executions: %{mode: _} = executions} = state,
        params,
        user
      ) do
    {wanted, executions} =
      case params[@param] do
        value when value in [nil, ""] ->
          {default_mode(state), executions}

        value ->
          executions = with_revisions(executions, state)
          {parse(value, executions) || default_mode(state), executions}
      end

    if wanted == executions.mode,
      do: state,
      else: apply_mode(%{state | executions: %{executions | mode: wanted}}, user)
  end

  def put_params(state, _params, _user), do: state

  @doc """
  Draws what the mode asks for the execution picked, unless it is drawn
  already. With nothing picked the flow stays as it is.
  """
  @spec apply_mode(FlowState.t(), term()) :: FlowState.t()
  def apply_mode(%{executions: %{mode: mode, drawn: drawn} = executions} = state, user) do
    target = target(state)
    key = {target, mode}

    cond do
      key == drawn and (target != :home or executions.home == nil) ->
        state

      target == :home ->
        state
        |> go_home(user)
        |> mark_drawn(key)
        |> FlowState.ensure_preview(user)
        |> home_preview(mode)

      true ->
        draw(state, target, user, key)
    end
  end

  def apply_mode(state, _user), do: state

  # The flow as opened shows As recorded without a dry run's result, and
  # a preview with one: run again (off the host's process) when it has none.
  defp home_preview(%{preview: %{} = preview} = state, :recorded),
    do: %{state | preview: FlowState.without_dry(preview)}

  defp home_preview(%{preview: %{dry: {:ok, _result}}} = state, {:preview, _which}), do: state
  defp home_preview(state, {:preview, _which}), do: FlowState.dry_run_again(state)
  defp home_preview(state, _mode), do: state

  defp mark_drawn(%{executions: %{} = executions} = state, key),
    do: %{state | executions: %{executions | drawn: key}}

  defp mark_drawn(state, _key), do: state

  # What to draw: the flow as opened (`:home`), else `{:read, revision |
  # nil, read_only?}`, nil being the current revision.
  defp target(%{executions: %{picked: nil}}), do: :home

  # As recorded on the current revision of a flow drawn as it is, on the
  # canvas, with no draft: that is the flow as opened, not read again.
  # Parallel and Text draw the editor instead, so they are left for a read.
  defp target(%{executions: %{mode: :recorded} = executions} = state) do
    revision = recorded_revision(state)

    if is_integer(revision) and revision == executions.current and
         not executions.home_draft? and home_layout(state) == :canvas,
       do: :home,
       else: {:read, revision, true}
  end

  defp target(%{executions: %{mode: {:preview, which}} = executions}) do
    cond do
      which == :draft and executions.draft? -> :home
      which in [:draft, :current] or which == executions.current -> current_target(executions)
      true -> {:read, which, false}
    end
  end

  defp home_layout(%{executions: %{home: %{layout: layout}}}), do: layout
  defp home_layout(state), do: state.layout

  # The current revision: the flow as opened, unless it draws a draft.
  defp current_target(%{home_draft?: true, current: current}), do: {:read, current, true}
  defp current_target(_executions), do: :home

  @doc "The revision the execution picked ran on, nil when it recorded none."
  @spec recorded_revision(FlowState.t()) :: pos_integer() | nil
  def recorded_revision(state) do
    case FlowExecutions.shown(state) do
      %{revision: revision} when is_integer(revision) -> revision
      _none -> nil
    end
  end

  # The flow at the target's revision, read only for As recorded, keeping
  # the viewer's switches and the tab's list. Parallel and Text are left
  # for the canvas first: they draw the editor, on the draft.
  defp draw(state, {:read, revision, read_only?}, user, key) do
    state = leave_editor(state, user)

    home =
      state.executions.home ||
        %{
          revision: state.revision,
          layout: state.layout,
          linked: FlowState.linked_exchange_id(state)
        }

    preview =
      if state.executions.mode == :recorded, do: FlowState.without_dry(state.preview), else: nil

    opts = [
      exchange: state.opened_exchange_id,
      read_only: read_only?,
      preview: preview,
      beside_draft: FlowRequestDraft.request_id(state)
    ]

    case read(state, revision, user, opts) do
      {:ok, fresh} ->
        fresh
        |> carry(state, %{state.executions | home: home, drawn: key})
        # Connect and the linked exchange stay offered, and the row naming
        # the pipeline's save; editing is off on a read-only drawing all the
        # same (`FlowEditing.can_edit?/1`).
        |> Map.merge(%{can_write?: state.can_write?, saved: Map.get(state, :saved)})
        |> reselect(state, user)
        |> FlowState.ensure_preview(user)

      :error ->
        %{state | edit_notice: {:error, "That revision could not be drawn."}}
    end
  end

  defp leave_editor(%{executions: %{home: nil}, layout: layout} = state, user)
       when layout in [:parallel, :text],
       do: FlowParallel.set_layout(state, "canvas", user)

  defp leave_editor(state, _user), do: state

  @doc """
  Draws the flow as it was opened again (its draft, its revision, its
  layout), when Executions drew another; its preview is read again.
  """
  @spec go_home(FlowState.t(), term()) :: FlowState.t()
  def go_home(
        %{executions: %{home: %{revision: marker, layout: layout}} = executions} = state,
        user
      ) do
    revision = marker && marker.number

    opts = [
      exchange: state.opened_exchange_id,
      preview: nil,
      request_draft: FlowRequestDraft.request_id(state)
    ]

    case read(state, revision, user, opts) do
      {:ok, fresh} ->
        fresh
        |> carry(state, %{executions | home: nil, drawn: nil})
        |> Map.put(:layout, :canvas)
        |> reselect(state, user)
        |> restore_layout(layout, user)

      :error ->
        %{state | edit_notice: {:error, "The pipeline could not be drawn again."}}
    end
  end

  def go_home(state, _user), do: state

  defp restore_layout(state, layout, user) when layout in [:parallel, :text],
    do: FlowParallel.set_layout(state, to_string(layout), user)

  defp restore_layout(state, _canvas, _user), do: state

  defp read(state, revision, user, opts) do
    id = to_string(state.pipeline.id)

    result =
      if is_integer(revision),
        do: FlowState.read_revision(id, revision, user, state.tenant_id, opts),
        else: FlowState.read(id, user, state.tenant_id, opts)

    case result do
      {:ok, fresh} ->
        {:ok, fresh}

      {:error, error} ->
        Logger.error(
          "Pipeline flow: revision #{inspect(revision)} of pipeline #{id} not drawn for " <>
            "Executions: #{inspect(error)}"
        )

        :error
    end
  end

  # What the viewer chose and the tab holds, onto a state read again.
  defp carry(fresh, state, executions) do
    %{
      fresh
      | show_wrappers?: state.show_wrappers?,
        hidden_wrappers: Map.get(state, :hidden_wrappers) || MapSet.new(),
        show_calls?: state.show_calls?,
        call_overrides: state.call_overrides,
        show_result?: state.show_result?,
        ignore_cache?: FlowState.ignore_cache?(state),
        layout: :canvas,
        parallel: state.parallel,
        details_tab: :executions,
        executions: executions,
        executions_window: state.executions_window,
        history_page: state.history_page,
        tests_page: state.tests_page,
        tests: state.tests,
        last_match: state.last_match,
        preview_choice: state.preview_choice,
        can_replay?: Map.get(state, :can_replay?, false),
        edit_notice: state.edit_notice,
        marks_seen: state.marks_seen,
        follow_timer: state.follow_timer
    }
  end

  # What was picked, picked again in the revision drawn: a step by its id,
  # an end, the match or the pipeline as they are; the column's tab stays.
  defp reselect(fresh, %{selected: nil}, _user), do: fresh

  defp reselect(fresh, %{selected: selected} = before, user) do
    path =
      case selected do
        %{kind: kind, path: path} when kind in [:terminal, :match, :pipeline] -> path
        %{step_id: id} when is_binary(id) -> FlowHistory.step_path(fresh.flow, id)
        _other -> nil
      end

    case {path, fresh.executions, before.executions} do
      {nil, _fresh, _before} ->
        fresh

      {path, %{} = executions, %{panel: panel}} ->
        selected = FlowState.select(fresh, path, user)
        %{selected | executions: %{(selected.executions || executions) | panel: panel}}

      {path, _fresh, _before} ->
        FlowState.select(fresh, path, user)
    end
  end

  @doc """
  The heading of what the diagram shows, for the bar: `{:recorded,
  revision, at}` or `{:preview, label, at}`, `at` when the exchange was
  recorded; nil outside Executions or with nothing picked.
  """
  @spec heading(FlowState.t()) ::
          {:recorded | :preview, pos_integer() | String.t() | nil, DateTime.t() | nil} | nil
  def heading(%{details_tab: :executions, executions: %{picked: id, mode: mode}} = state)
      when is_binary(id) do
    at = FlowExecutions.exchange_time(id)

    case mode do
      :recorded -> {:recorded, recorded_revision(state), at}
      {:preview, :draft} -> {:preview, String.downcase(draft_label(state)), at}
      {:preview, :current} -> {:preview, "rev #{state.executions.current}", at}
      {:preview, revision} -> {:preview, "rev #{revision}", at}
    end
  end

  def heading(_state), do: nil

  # A request's draft is everybody's; the pipeline's is the user's own.
  defp draft_label(state),
    do: if(FlowRequestDraft.draft?(state), do: "This draft", else: "Your draft")

  @doc """
  Preview against's options, `{value, label}`, in the order shown: the
  draft (when one is offered), the current revision, then the earlier
  revisions newest first; the one the execution ran on says so.
  """
  @spec options(FlowState.t()) :: [{String.t(), String.t()}]
  def options(%{executions: %{current: current} = executions} = state) do
    recorded = recorded_revision(state)
    mark = fn number -> if number == recorded, do: ", recorded", else: "" end

    draft = if executions.draft?, do: [{"draft", draft_label(state)}], else: []

    current_option =
      if is_integer(current),
        do: [{"current", "rev #{current} (current#{mark.(current)})"}],
        else: [{"current", "Current"}]

    earlier =
      for %{revision: number} <- executions.revisions || [], number != current do
        {to_string(number),
         "rev #{number}" <> if(number == recorded, do: " (recorded)", else: "")}
      end

    draft ++ current_option ++ earlier
  end

  def options(_state), do: []

  @doc "The value of the option picked, for the select."
  @spec selected_option(FlowState.t()) :: String.t() | nil
  def selected_option(%{executions: %{mode: {:preview, which}}}), do: to_string(which)
  def selected_option(_state), do: nil

  @doc """
  As recorded on a revision the flow cannot draw: `%{reason, revision,
  unplaced}`, `reason` `:draft` (a draft ran, `PipelineExecution.draft_run?/1`),
  `:no_revision` (the execution recorded none) or
  `:not_kept` (no version holds it), and the recorded steps the current
  pipeline has no place for, by id (else path). Nil otherwise.
  """
  @spec gap(FlowState.t()) ::
          %{
            reason: :draft | :no_revision | :not_kept,
            revision: pos_integer() | nil,
            unplaced: [String.t()]
          }
          | nil
  def gap(state) do
    if FlowState.recorded_view?(state) and state.executions.picked != nil do
      recorded = recorded_revision(state)

      reason =
        cond do
          recorded == nil and draft_run?(state) -> :draft
          recorded == nil -> :no_revision
          match?(%{missing?: true}, state.revision) -> :not_kept
          true -> nil
        end

      if reason, do: %{reason: reason, revision: recorded, unplaced: unplaced(state)}
    end
  end

  defp draft_run?(state), do: match?(%{draft_run?: true}, FlowExecutions.shown(state))

  # The recorded steps of this pipeline whose path holds no node of the
  # flow drawn, or one with another step id.
  defp unplaced(state) do
    nodes = nodes(state.flow)

    state
    |> FlowState.recorded_steps()
    |> FlowState.with_inline_steps()
    |> Enum.reject(fn step ->
      id = get(step, :id)

      case Map.fetch(nodes, to_string(get(step, :path))) do
        {:ok, node} -> is_nil(id) or is_nil(node.step_id) or node.step_id == id
        :error -> false
      end
    end)
    |> Enum.map(&to_string(get(&1, :id) || get(&1, :path)))
    |> Enum.uniq()
  end

  defp nodes(%{sections: sections, on_error: on_error}) do
    (sections ++ [on_error])
    |> Enum.flat_map(& &1.nodes)
    |> collect(%{})
  end

  defp collect(nodes, acc) do
    Enum.reduce(nodes, acc, fn node, acc ->
      acc = Map.put(acc, node.path, node)
      Enum.reduce(Map.get(node, :lanes) || [], acc, &collect(&1.nodes, &2))
    end)
  end

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  @doc """
  The revision callout the host draws: none while Executions draws a
  revision of its own (the bar says which), nor in a request's draft's
  History (its panel says which, and the callout's link leads out of the
  draft), else the flow's.
  """
  @spec callout_revision(FlowState.t()) :: FlowState.revision() | nil
  def callout_revision(%{executions: %{home: %{revision: marker}}}), do: marker

  def callout_revision(%{details_tab: :history} = state),
    do: if(FlowRequestDraft.draft?(state), do: nil, else: state.revision)

  def callout_revision(state), do: state.revision
end
