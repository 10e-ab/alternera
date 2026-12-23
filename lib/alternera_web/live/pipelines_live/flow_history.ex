defmodule AlterneraWeb.PipelinesLive.FlowHistory do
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

  The versions come 20 a page (`history_page`, in the flow page's address
  as `pipelines_history_page`). What was ticked is held by revision, so
  ticks stay across pages and two on different pages compare; the version
  drawn may be off the page, and is read by itself for the panel
  (`off_page`).

  The flow keeps the revision it was opened at (`home`): the Workbench tab
  keeps its key while History draws other revisions, and leaving History
  draws that revision again (`leave/2`).
  """

  require Ash.Expr
  require Ash.Query
  require Logger

  alias Alternera.ExportImport.Exporter
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Revisions
  alias Alternera.Work.PipelineChanges
  alias AlterneraWeb.DiffHelper
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelineWriteAccess

  @per_page 20
  @page_param "pipelines_history_page"

  @meta_fields ~w(name description priority enabled deadline_ms body_max_bytes over_limit
                  failure_log_level request_body_index response_body_index access_groups
                  access_clients access_scopes labels parameters context)a

  # A version saved before the access block existed has none: the same as
  # an empty one.
  @access_fields ~w(access_groups access_clients access_scopes)a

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
          has_next?: boolean(),
          off_page: version() | nil,
          picked: pos_integer() | nil,
          compare: [pos_integer()],
          diff: map() | nil,
          text?: boolean(),
          text: [map()] | nil,
          tasks: %{pos_integer() => [Alternera.Work.PipelineChange.t()]},
          task_choices: [Alternera.Work.Task.t()] | nil
        }

  @doc "The rows of a page."
  @spec per_page() :: pos_integer()
  def per_page, do: @per_page

  @doc "The address's parameter for the page; `\"\"` for the first, which it drops."
  @spec url_params(FlowState.t()) :: %{String.t() => String.t()}
  def url_params(%{history_page: page}),
    do: %{@page_param => if(page > 1, do: to_string(page), else: "")}

  @doc "The page the address names, on the flow page."
  @spec put_params(FlowState.t(), map()) :: FlowState.t()
  def put_params(state, params),
    do: change_page(state, FlowExecutions.parse_page(params[@page_param]))

  @doc """
  Shows `page`: the versions read again when History is open and the page
  is another. What is ticked, picked and drawn stays.
  """
  @spec change_page(FlowState.t(), pos_integer()) :: FlowState.t()
  def change_page(%{history_page: page} = state, page), do: state

  def change_page(%{history: %{} = history} = state, page) do
    {versions, has_next?, page} = versions(state, page)

    with_drawn(%{
      state
      | history_page: page,
        history: %{history | versions: versions, has_next?: has_next?}
    })
  end

  def change_page(state, page), do: %{state | history_page: page}

  @doc "The version of revision `drawn`: on the page, or read by itself (`off_page`)."
  @spec drawn_version(t(), pos_integer() | nil) :: version() | nil
  def drawn_version(history, drawn) do
    Enum.find(history.versions, &(&1.revision == drawn)) ||
      if(match?(%{revision: ^drawn}, history.off_page), do: history.off_page)
  end

  @doc """
  Opens History: the versions read, nothing picked; the flow as it is
  drawn. Whether `user` may restore is read once here: a flow drawn at an
  earlier revision is read only, and writes nothing else.
  """
  @spec enter(FlowState.t(), term()) :: FlowState.t()
  def enter(%{history: %{}} = state, _user), do: %{state | details_tab: :history, selected: nil}

  def enter(state, user) do
    {versions, has_next?, page} = versions(state, state.history_page)

    history = %{
      home: home(state),
      panel: :selection,
      can_restore?:
        PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, state.tenant_id)),
      versions: versions,
      has_next?: has_next?,
      off_page: nil,
      picked: drawn_revision(state),
      compare: [],
      diff: nil,
      text?: false,
      text: nil,
      tasks: PipelineChanges.for_pipeline(state.tenant_id, to_string(state.pipeline.id), user),
      task_choices: nil
    }

    with_drawn(%{
      state
      | details_tab: :history,
        selected: nil,
        history: history,
        history_page: page
    })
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
        |> with_drawn()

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
      |> with_drawn()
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
        %{state | history: %{history | text: text_diff(old, new)}}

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
        {versions, has_next?, page} = versions(state, 1)
        history = %{history | versions: versions, has_next?: has_next?, home: nil}
        {:ok, pick(%{state | history: history, history_page: page}, restored.revision, user)}

      {:error, _logged} ->
        {:error, state}
    end
  end

  @doc """
  Links the drawn `revision` to `task_id`, as `user`, and reads the links
  again; a failure is logged and said in the edit notice.
  """
  @spec link_task(FlowState.t(), pos_integer(), String.t(), term()) :: FlowState.t()
  def link_task(%{history: %{}} = state, revision, task_id, user) do
    attrs = %{task_id: task_id, pipeline_id: to_string(state.pipeline.id), revision: revision}

    case PipelineChanges.link(state.tenant_id, attrs, user) do
      {:ok, _link} -> reload_tasks(state, user)
      {:error, _logged} -> %{state | edit_notice: {:error, "The task could not be linked."}}
    end
  end

  def link_task(state, _revision, _task_id, _user), do: state

  @doc "Takes link `id` away, as `user`, and reads the links again."
  @spec unlink_task(FlowState.t(), String.t(), term()) :: FlowState.t()
  def unlink_task(%{history: %{}} = state, id, user) do
    case PipelineChanges.unlink(state.tenant_id, id, user) do
      :ok -> reload_tasks(state, user)
      {:error, _logged} -> %{state | edit_notice: {:error, "The link could not be taken away."}}
    end
  end

  def unlink_task(state, _id, _user), do: state

  @doc "Opens the picker of tasks to link the drawn revision to (read once)."
  @spec choose_task(FlowState.t(), term()) :: FlowState.t()
  def choose_task(%{history: %{task_choices: nil} = history} = state, user) do
    choices = PipelineChanges.choices(state.tenant_id, to_string(state.pipeline.id), user)
    %{state | history: %{history | task_choices: choices}}
  end

  def choose_task(state, _user), do: state

  @doc "Closes the picker of tasks without linking one."
  @spec cancel_task(FlowState.t()) :: FlowState.t()
  def cancel_task(%{history: %{} = history} = state),
    do: %{state | history: %{history | task_choices: nil}}

  def cancel_task(state), do: state

  defp reload_tasks(%{history: history} = state, user) do
    tasks = PipelineChanges.for_pipeline(state.tenant_id, to_string(state.pipeline.id), user)
    %{state | history: %{history | tasks: tasks, task_choices: nil}}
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

    marked =
      for {id, {node, parent}} <- now,
          mark = mark(Map.get(before, id), node, parent),
          do: {node, mark, what_changed(Map.get(before, id), node, mark)}

    nodes = Map.new(marked, fn {node, mark, _what} -> {node.path, mark} end)

    steps =
      marked
      |> Enum.map(fn {node, mark, what} ->
        %{path: node.path, name: node_name(node), mark: mark, what: what}
      end)
      |> Enum.sort_by(& &1.path)

    removed =
      for {id, {node, _parent}} <- before, not Map.has_key?(now, id) do
        %{id: id, name: Map.get(node, :name) || to_string(node.kind)}
      end

    %{
      nodes: nodes,
      steps: steps,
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

  # What changed in a changed node, in words: its own fields, and for a
  # step each top-level setting that differs (a Request step's `retry`,
  # `headers`), as the export names it.
  defp what_changed({old, _parent}, node, :changed) do
    old_print = fingerprint(old)
    new_print = fingerprint(node)

    fields =
      for key <- Map.keys(new_print),
          key not in [:settings, :lanes],
          Map.get(old_print, key) != Map.get(new_print, key),
          do: field_words(key)

    settings = setting_keys(Map.get(old_print, :settings), Map.get(new_print, :settings))

    lanes =
      if Map.get(old_print, :lanes) != Map.get(new_print, :lanes), do: ["branches"], else: []

    Enum.sort(fields) ++ settings ++ lanes
  end

  defp what_changed(_old, _node, _mark), do: []

  defp setting_keys(old, new) when is_map(old) and is_map(new) do
    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(old, &1) != Map.get(new, &1)))
    |> Enum.map(&to_string/1)
    |> Enum.sort()
  end

  defp setting_keys(old, new) when old == new, do: []
  defp setting_keys(_old, _new), do: ["settings"]

  defp field_words(:plugin), do: "plugin"
  defp field_words(:disabled?), do: "enabled"
  defp field_words(:description), do: "description"
  defp field_words(:on_error), do: "error policy"
  defp field_words(:timeout_ms), do: "timeout"
  defp field_words(:kind), do: "kind"
  defp field_words(:summary), do: "settings"
  defp field_words(key), do: to_string(key)

  defp node_name(node) do
    case {Map.get(node, :name), node.step_id} do
      {name, id} when is_binary(name) and is_binary(id) and name != id -> "#{name} (#{id})"
      {_name, id} when is_binary(id) -> id
      {name, _id} -> name || to_string(node.kind)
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

  defp field(map, key) when key in @access_fields, do: Map.get(map, key) || []
  defp field(map, key), do: Map.get(map, key)

  @doc """
  The line diff (`DiffHelper.numbered_diff/2`) of two pipelines as the
  export writes them, without their tests: they are not part of a version.
  An empty list when they read the same. A step's client and the
  access block's carry their display names as the export writes them,
  read once for both.
  """
  @spec text_diff(map(), map()) :: [map()]
  def text_diff(old, new) do
    users = Exporter.client_names_of([old, new])
    DiffHelper.numbered_diff(yaml(old, users), yaml(new, users))
  end

  defp yaml(pipeline, users) do
    pipeline
    |> Exporter.export_pipeline(%{}, users)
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

  @doc "The path of the step `step_id` in `flow`, nil when it holds none."
  @spec step_path(FlowGraph.t(), String.t()) :: String.t() | nil
  def step_path(flow, step_id), do: path_of(flow, step_id)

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
             hidden_wrappers: Map.get(state, :hidden_wrappers) || MapSet.new(),
             show_calls?: state.show_calls?,
             show_result?: state.show_result?,
             layout: state.layout,
             parallel: state.parallel,
             executions_window: state.executions_window,
             history_page: state.history_page,
             tests_page: state.tests_page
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

  @doc """
  Whether the flow was opened at an earlier revision: judged by the one it
  goes back to, as a version picked in History draws one only until the
  flow leaves History (`leave/2`).
  """
  @spec opened_earlier?(FlowState.t()) :: boolean()
  def opened_earlier?(%{history: %{home: home}} = state), do: home not in [nil, current(state)]
  # Executions draws another revision only for a flow opened as it is.
  def opened_earlier?(%{executions: %{home: %{}}}), do: false
  def opened_earlier?(state), do: FlowState.historical?(state)

  @doc "The revision the flow was opened at, while History draws others (nil: as it is)."
  @spec home_revision(FlowState.t()) :: {:ok, pos_integer() | nil} | :none
  def home_revision(%{history: %{home: home}}), do: {:ok, home}
  # Executions draws other revisions of a flow opened as it is
  # (`FlowExecutionMode`).
  def home_revision(%{executions: %{home: %{}}}), do: {:ok, nil}
  def home_revision(_state), do: :none

  @doc """
  The revisions the pipeline's versions hold, newest first, with when each
  was saved: what Executions' Preview against offers (`FlowExecutionMode`).
  At most `limit`; a revision saved twice (a restore) is listed once. Empty
  when they cannot be read (logged).
  """
  @spec revisions(FlowState.t(), pos_integer()) :: [%{revision: pos_integer(), at: DateTime.t()}]
  def revisions(state, limit) do
    # The revision alone out of each snapshot (`changes`), not the snapshot.
    query =
      state
      |> versions_query()
      |> Ash.Query.filter(version_action_type != :destroy)
      |> Ash.Query.select([:version_inserted_at])
      |> Ash.Query.calculate(
        :revision,
        :integer,
        Ash.Expr.expr(fragment("(?->>'revision')::bigint", changes))
      )
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
      |> Ash.Query.limit(limit)

    case Ash.read(query, authorize?: false, tenant: state.tenant_id) do
      {:ok, rows} ->
        rows
        |> Enum.map(
          &%{revision: positive(&1.calculations[:revision]), at: &1.version_inserted_at}
        )
        |> Enum.reject(&is_nil(&1.revision))
        |> Enum.uniq_by(& &1.revision)
        |> Enum.sort_by(& &1.revision, :desc)

      {:error, error} ->
        Logger.error(
          "Pipeline flow: the revisions of pipeline #{state.pipeline.id} not read: " <>
            inspect(error)
        )

        []
    end
  end

  defp positive(revision) when is_integer(revision) and revision > 0, do: revision
  defp positive(_none), do: nil

  # A page of the versions, newest first, each with the fields it changed
  # from the one before it, and the page it turned out to be: past the end,
  # the last one holding a row. The row past the page is both the one its
  # last row compares with and the sign of a next page.
  defp versions(state, page) do
    id = to_string(state.pipeline.id)

    query =
      state
      |> versions_query()
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
      |> Ash.Query.offset((page - 1) * @per_page)
      |> Ash.Query.limit(@per_page + 1)

    case Ash.read(query, authorize?: false, tenant: state.tenant_id) do
      {:ok, []} when page > 1 ->
        versions(state, min(last_page(state), page - 1))

      {:ok, rows} ->
        previous = Enum.drop(rows, 1) ++ [nil]

        versions =
          rows
          |> Enum.take(@per_page)
          |> Enum.zip(previous)
          |> Enum.map(fn {version, before} -> row(version, before) end)

        {versions, length(rows) > @per_page, page}

      {:error, error} ->
        Logger.error("Pipeline flow: the versions of pipeline #{id} not read: #{inspect(error)}")
        {[], false, page}
    end
  end

  defp versions_query(state) do
    id = to_string(state.pipeline.id)
    Ash.Query.filter(Pipeline.Version, version_source_id == ^id)
  end

  defp last_page(state) do
    case Ash.count(versions_query(state), authorize?: false, tenant: state.tenant_id) do
      {:ok, count} ->
        max(div(count + @per_page - 1, @per_page), 1)

      {:error, error} ->
        Logger.error(
          "Pipeline flow: the versions of pipeline #{state.pipeline.id} not counted: " <>
            inspect(error)
        )

        1
    end
  end

  defp row(version, before) do
    changes = version.changes || %{}

    %{
      id: version.id,
      revision: revision_of(changes),
      action: version.version_action_type,
      at: version.version_inserted_at,
      fields: changed_fields(changes, before && before.changes)
    }
  end

  # The drawn revision's version for the panel, read when it is not on the
  # page; kept while the same one stays drawn.
  defp with_drawn(%{history: history} = state) do
    drawn = drawn_revision(state)

    off_page =
      cond do
        is_nil(drawn) or Enum.any?(history.versions, &(&1.revision == drawn)) -> nil
        match?(%{revision: ^drawn}, history.off_page) -> history.off_page
        true -> read_version(state, drawn)
      end

    %{state | history: %{history | off_page: off_page}}
  end

  # As `Revisions.fetch/3` finds a revision: its oldest version that is no
  # destroy; with the one before it, for what changed.
  defp read_version(state, revision) do
    query =
      state
      |> versions_query()
      |> Ash.Query.filter(
        version_action_type != :destroy and
          fragment("(?->>'revision')::bigint = ?", changes, ^revision)
      )
      |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)
      |> Ash.Query.limit(1)

    with {:ok, [version]} <- Ash.read(query, authorize?: false, tenant: state.tenant_id),
         {:ok, before} <- read_before(state, version) do
      row(version, before)
    else
      {:ok, []} ->
        Logger.warning(
          "Pipeline flow: no version of revision #{revision} of #{state.pipeline.id}"
        )

        nil

      {:error, error} ->
        Logger.error(
          "Pipeline flow: revision #{revision} of #{state.pipeline.id} not read: #{inspect(error)}"
        )

        nil
    end
  end

  defp read_before(state, %{version_inserted_at: at, id: id}) do
    query =
      state
      |> versions_query()
      |> Ash.Query.filter(version_inserted_at < ^at or (version_inserted_at == ^at and id < ^id))
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
      |> Ash.Query.limit(1)

    with {:ok, rows} <- Ash.read(query, authorize?: false, tenant: state.tenant_id) do
      {:ok, List.first(rows)}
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
