defmodule AlterneraProxyWeb.PipelinesLive.FlowHistory do
  @moduledoc """
  The flow's **History** mode (`FlowState`'s `details_tab: :history`,
  its `history`): the pipeline's versions in a column left of the
  diagram (`FlowHistoryPanel`), and the diagram drawing what is picked.

    * A click on a version draws the pipeline at its revision
      (`FlowState.read_revision/5`, read only), the current one as it is.
    * Two versions ticked compare them: the diagram draws the newer one and
      marks what changed since the older (`diff/3`): steps added, changed
      or moved (by step id), the steps removed named above it, and the
      Pipeline and Match boxes when their settings changed.
    * **Text** shows the two as the export writes them (`Exporter`'s
      YAML, without the tests, which are not versioned) in a line diff
      instead of the diagram (`text_diff/1`). The Text layout
      (`FlowParallel`) has no diagram: there a comparison is always the
      text.
    * Restore saves a version's revision as the pipeline
      (`Revisions.restore/5`).

  The flow keeps the revision it was opened at (`home`): the Workbench tab
  keeps its key while History draws other revisions, and leaving History
  draws that revision again (`leave/2`).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxyWeb.DiffHelper
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelineWriteAccess

  @limit 50

  @meta_fields ~w(name description priority enabled deadline_ms body_max_bytes over_limit
                  failure_log_level labels parameters context)a

  @type version :: %{
          id: String.t(),
          revision: pos_integer() | nil,
          action: atom(),
          at: DateTime.t(),
          fields: [String.t()]
        }

  @type t :: %{
          home: pos_integer() | nil,
          panel: :selection | :revision,
          can_restore?: boolean(),
          versions: [version()],
          more?: boolean(),
          picked: pos_integer() | nil,
          compare: [pos_integer()],
          diff: map() | nil,
          text?: boolean(),
          text: [map()] | nil
        }

  @doc """
  Opens History: the versions read, nothing picked; the flow as it is
  drawn. Whether `user` may restore is read once here: a flow drawn at an
  earlier revision is read only, and writes nothing else.
  """
  @spec enter(FlowState.t(), term()) :: FlowState.t()
  def enter(%{history: %{}} = state, _user), do: %{state | details_tab: :history, selected: nil}

  def enter(state, user) do
    {versions, more?} = versions(state)

    history = %{
      home: home(state),
      panel: :selection,
      can_restore?:
        PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, state.tenant_id)),
      versions: versions,
      more?: more?,
      picked: drawn_revision(state),
      compare: [],
      diff: nil,
      text?: false,
      text: nil
    }

    %{state | details_tab: :history, selected: nil, history: history}
  end

  @doc """
  Leaves History for `tab`: the flow drawn at the revision it was opened
  at again (with its preview), when History drew another.
  """
  @spec leave(FlowState.t(), term()) :: FlowState.t()
  def leave(%{history: %{home: home}} = state, user) do
    if drawn_revision(state) == home and state.history.compare == [] do
      %{state | history: nil}
    else
      case draw(state, home, user, []) do
        {:ok, fresh} -> reselect(%{fresh | history: nil}, state, user)
        :error -> %{state | history: nil}
      end
    end
  end

  def leave(state, _user), do: state

  @doc "Draws the pipeline at `revision`; the comparison is dropped."
  @spec pick(FlowState.t(), pos_integer(), term()) :: FlowState.t()
  def pick(%{history: %{} = history} = state, revision, user) do
    case draw(state, revision, user, preview: :none) do
      {:ok, fresh} ->
        %{
          fresh
          | details_tab: :history,
            history: %{
              history
              | picked: revision,
                compare: [],
                diff: nil,
                text?: false,
                text: nil
            }
        }
        |> reselect(state, user)

      :error ->
        state
    end
  end

  @doc """
  Ticks or unticks a version for comparing. With two ticked the newer is
  drawn, marked with what changed since the older; a third tick drops the
  earliest ticked.
  """
  @spec toggle_compare(FlowState.t(), pos_integer(), term()) :: FlowState.t()
  def toggle_compare(%{history: %{compare: compare} = history} = state, revision, user) do
    compare =
      cond do
        revision in compare -> List.delete(compare, revision)
        length(compare) == 2 -> tl(compare) ++ [revision]
        true -> compare ++ [revision]
      end

    case compare do
      [_older, _newer] ->
        compare(%{state | history: %{history | compare: compare}}, user)

      _fewer ->
        %{state | history: %{history | compare: compare, diff: nil, text?: false, text: nil}}
    end
  end

  defp compare(%{history: history} = state, user) do
    [older, newer] = Enum.sort(history.compare)

    with {:ok, old_pipeline} <- fetch(state, older),
         {:ok, fresh} <- draw(state, newer, user, preview: :none) do
      diff = diff(old_pipeline, fresh.drawn_from, fresh.flow)

      %{
        fresh
        | details_tab: :history,
          history: %{
            history
            | picked: newer,
              diff: Map.put(diff, :from, older),
              text: nil,
              text?: history.text? or state.layout == :text
          }
      }
      |> reselect(state, user)
      |> with_text()
    else
      _failed -> %{state | history: %{history | diff: nil}}
    end
  end

  @doc """
  Shows the comparison as a text diff, or the diagram again. The Text
  layout has no diagram to mark: its comparison is always the text.
  """
  @spec toggle_text(FlowState.t()) :: FlowState.t()
  def toggle_text(%{layout: :text} = state), do: state

  def toggle_text(%{history: %{diff: %{}} = history} = state),
    do: with_text(%{state | history: %{history | text?: not history.text?}})

  def toggle_text(state), do: state

  @doc "The comparison as text, for the Text layout (`FlowParallel`); nothing without one."
  @spec as_text(FlowState.t()) :: FlowState.t()
  def as_text(%{history: %{diff: %{}} = history} = state),
    do: with_text(%{state | history: %{history | text?: true}})

  def as_text(state), do: state

  defp with_text(%{history: %{text?: true, text: nil, compare: compare} = history} = state) do
    [older, newer] = Enum.sort(compare)

    case {fetch(state, older), fetch(state, newer)} do
      {{:ok, old}, {:ok, new}} ->
        %{state | history: %{history | text: DiffHelper.numbered_diff(yaml(old), yaml(new))}}

      _failed ->
        %{state | history: %{history | text?: false}}
    end
  end

  defp with_text(state), do: state

  @doc """
  Which of the details column's two tabs shows while a step (or an end,
  the match, the pipeline) is picked in History: `:selection`, its
  details, or `:revision`, the revision's panel. A pick shows the
  selection (`show_selection/1`).
  """
  @spec show_panel(FlowState.t(), String.t()) :: FlowState.t()
  def show_panel(%{history: %{} = history} = state, panel)
      when panel in ["selection", "revision"],
      do: %{state | history: %{history | panel: String.to_existing_atom(panel)}}

  def show_panel(state, _panel), do: state

  @doc "A pick in History shows its details' tab."
  @spec show_selection(FlowState.t()) :: FlowState.t()
  def show_selection(%{history: %{} = history, selected: %{}} = state),
    do: %{state | history: %{history | panel: :selection}}

  def show_selection(state), do: state

  @doc "Clears the comparison; the version drawn stays."
  @spec clear(FlowState.t()) :: FlowState.t()
  def clear(%{history: %{} = history} = state),
    do: %{state | history: %{history | compare: [], diff: nil, text?: false, text: nil}}

  def clear(state), do: state

  @doc """
  Restores `revision` as the pipeline, as `user`: `{:ok, state}` with the
  versions read again and the restored pipeline drawn, or `{:error,
  state}` (the failure logged).
  """
  @spec restore(FlowState.t(), pos_integer(), term()) :: {:ok | :error, FlowState.t()}
  def restore(%{history: %{} = history} = state, revision, user) do
    case Revisions.restore(state.tenant_id, to_string(state.pipeline.id), revision, user, self()) do
      {:ok, restored} ->
        {versions, more?} = versions(state)
        history = %{history | versions: versions, more?: more?, home: nil}
        {:ok, pick(%{state | history: history}, restored.revision, user)}

      {:error, _logged} ->
        {:error, state}
    end
  end

  @doc """
  What changed from `old` to `new` (both pipelines as stored), on `flow`
  (`new` drawn): `nodes`, path => `:added`, `:changed` or `:moved`;
  `removed`, the steps `old` held that `new` does not; `meta`, the
  pipeline's settings that changed; `match?`, whether its host or
  conditions did. Steps are told apart by their ids; one without an id
  is not marked.
  """
  @spec diff(map(), map(), FlowGraph.t()) :: map()
  def diff(old, new, flow) do
    before = old |> FlowGraph.build() |> index()
    now = index(flow)

    nodes =
      for {id, {node, parent}} <- now,
          mark = mark(Map.get(before, id), node, parent),
          into: %{},
          do: {node.path, mark}

    removed =
      for {id, {node, _parent}} <- before, not Map.has_key?(now, id) do
        %{id: id, name: Map.get(node, :name) || to_string(node.kind)}
      end

    %{
      nodes: nodes,
      removed: Enum.sort_by(removed, & &1.id),
      meta: Enum.filter(@meta_fields, &(field(old, &1) != field(new, &1))),
      match?:
        field(old, :host_pattern) != field(new, :host_pattern) or
          field(old, :conditions) != field(new, :conditions)
    }
  end

  defp mark(nil, _node, _parent), do: :added

  defp mark({old, old_parent}, node, parent) do
    cond do
      fingerprint(old) != fingerprint(node) -> :changed
      old_parent != parent -> :moved
      true -> nil
    end
  end

  # What a node is, apart from where it is and what it holds: a step's
  # plugin and settings, a container's kind and its lanes' labels (a
  # branch's When is in its label).
  defp fingerprint(%{kind: :step} = node),
    do: Map.take(node, [:plugin, :settings, :disabled?, :description, :on_error, :timeout_ms])

  defp fingerprint(node) do
    node
    |> Map.take([:kind, :description, :disabled?, :summary])
    |> Map.put(:lanes, Enum.map(node.lanes, &Map.get(&1, :label)))
  end

  # Every node with an id, by id, with the list it is in (its path less
  # its index): a step moved to another list or lane reads as moved, one
  # that only shifted along its list does not.
  defp index(%{sections: sections, on_error: on_error}) do
    (sections ++ [on_error])
    |> Enum.flat_map(& &1.nodes)
    |> collect(%{})
  end

  defp collect(nodes, acc) do
    Enum.reduce(nodes, acc, fn node, acc ->
      acc =
        if is_binary(node.step_id),
          do: Map.put(acc, node.step_id, {node, parent(node.path)}),
          else: acc

      Enum.reduce(node.lanes, acc, &collect(&1.nodes, &2))
    end)
  end

  defp parent(path), do: path |> String.split("/") |> Enum.drop(-1) |> Enum.join("/")

  defp field(map, key), do: Map.get(map, key)

  # The pipeline as the export writes it, without its tests: they are not
  # part of a version.
  defp yaml(pipeline) do
    pipeline
    |> Exporter.export_pipeline(%{}, %{})
    |> Map.delete("tests")
    |> Exporter.to_yaml()
  end

  # What was picked before another revision was drawn, picked again in
  # it: a step by its id (it may sit elsewhere in this revision), an end,
  # the match or the pipeline as they are. A step this revision does not
  # hold leaves nothing picked. The tab History showed stays.
  defp reselect(fresh, %{selected: nil}, _user), do: fresh

  defp reselect(fresh, %{selected: selected} = before, user) do
    path =
      case selected do
        %{kind: kind, path: path} when kind in [:terminal, :match, :pipeline] -> path
        %{step_id: id} when is_binary(id) -> path_of(fresh.flow, id)
        _other -> nil
      end

    case path do
      nil ->
        fresh

      path ->
        fresh
        |> FlowState.select(path, user)
        |> keep_panel(before.history)
    end
  end

  defp keep_panel(%{history: %{} = history} = state, %{panel: panel}),
    do: %{state | history: %{history | panel: panel}}

  defp keep_panel(state, _before), do: state

  defp path_of(flow, step_id) do
    case Map.get(index(flow), step_id) do
      {node, _parent} -> node.path
      nil -> nil
    end
  end

  # The flow at `revision`: the current one (or nil, the flow opened as
  # it is) read as it is, an earlier one from its version.
  defp draw(state, revision, user, opts) do
    id = to_string(state.pipeline.id)
    opts = Keyword.put(opts, :exchange, state.opened_exchange_id)

    result =
      if revision in [nil, current(state)],
        do: FlowState.read(id, user, state.tenant_id, opts),
        else: FlowState.read_revision(id, revision, user, state.tenant_id, opts)

    case result do
      {:ok, fresh} ->
        {:ok,
         %{
           fresh
           | show_wrappers?: state.show_wrappers?,
             show_calls?: state.show_calls?,
             show_result?: state.show_result?,
             layout: state.layout,
             parallel: state.parallel
         }}

      {:error, error} ->
        Logger.error(
          "Pipeline flow: revision #{inspect(revision)} of pipeline #{id} not drawn: #{inspect(error)}"
        )

        :error
    end
  end

  defp fetch(state, revision) do
    id = to_string(state.pipeline.id)

    # The revision drawn is the state's pipeline (saved, or read from its
    # version): no read.
    if revision == drawn_revision(state) do
      {:ok, state.pipeline}
    else
      case Revisions.fetch(state.tenant_id, id, revision) do
        {:ok, pipeline, _saved_at} -> {:ok, pipeline}
        {:error, _logged} -> :error
      end
    end
  end

  # The revision the flow draws now, and the pipeline's current one.
  defp drawn_revision(%{revision: %{number: number}}), do: number
  defp drawn_revision(%{pipeline: pipeline}), do: Map.get(pipeline, :revision)

  defp current(%{revision: %{current: current}}), do: current
  defp current(%{pipeline: pipeline}), do: Map.get(pipeline, :revision)

  # The revision the flow was opened at: nil for the pipeline as it is.
  defp home(state), do: if(FlowState.historical?(state), do: state.revision.number)

  @doc "The revision the flow was opened at, while History draws others (nil: as it is)."
  @spec home_revision(FlowState.t()) :: {:ok, pos_integer() | nil} | :none
  def home_revision(%{history: %{home: home}}), do: {:ok, home}
  def home_revision(_state), do: :none

  # The newest versions, newest first, each with the fields it changed
  # from the one before it; whether there are more.
  defp versions(state) do
    id = to_string(state.pipeline.id)

    query =
      Pipeline.Version
      |> Ash.Query.filter(version_source_id == ^id)
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
      |> Ash.Query.limit(@limit + 1)

    case Ash.read(query, authorize?: false, tenant: state.tenant_id) do
      {:ok, rows} ->
        shown = Enum.take(rows, @limit)
        previous = Enum.drop(rows, 1) ++ [nil]

        versions =
          shown
          |> Enum.zip(previous)
          |> Enum.map(fn {version, before} ->
            changes = version.changes || %{}

            %{
              id: version.id,
              revision: revision_of(changes),
              action: version.version_action_type,
              at: version.version_inserted_at,
              fields: changed_fields(changes, before && before.changes)
            }
          end)

        {versions, length(rows) > @limit}

      {:error, error} ->
        Logger.error("Pipeline flow: the versions of pipeline #{id} not read: #{inspect(error)}")
        {[], false}
    end
  end

  defp revision_of(changes) do
    case Map.get(changes, "revision") do
      revision when is_integer(revision) and revision > 0 -> revision
      _none -> nil
    end
  end

  # The fields a snapshot holds that differ from the one before it, by
  # name, the bookkeeping ones left out; the first version set them all.
  @bookkeeping ~w(id tenant_id revision inserted_at updated_at)

  defp changed_fields(changes, previous) do
    changes
    |> Enum.filter(fn {key, value} ->
      key not in @bookkeeping and (previous == nil or Map.get(previous, key) != value)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end
end
