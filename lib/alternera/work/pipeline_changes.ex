defmodule Alternera.Work.PipelineChanges do
  @moduledoc """
  Which pipeline revisions were made for which task (`Work.PipelineChange`),
  read for a task, a request and a pipeline, and linked by a save or by a
  person afterwards.

  ## Which task a save is for

  `task_for_save/3`, called after a pipeline's create or a save that took
  a new revision (`Pipelines.Changes.LinkToTask`):

  1. The assistant: the task it is working on in this conversation (the
     conversation its key carries, kept on the task by `start_task`).
  2. A person: their one task that is working. With several, the one
     whose request has a flow run by this pipeline; still several, or
     none, and the save is not linked: a person links it afterwards
     (`link/3`).

  A task that is not working (not started, waiting, done) is never picked:
  saving a pipeline for a finished task is linked by hand.

  ## Revision ranges

  A task's links to one pipeline read as one range: from the revision
  before its first (what the task started from; nothing when it created
  the pipeline) to its last. `for_task/2` and `for_request/2` give them so.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Revisions
  alias Alternera.SystemActor
  alias Alternera.Work.PipelineChange
  alias Alternera.Work.Task

  @typedoc """
  A task's work on one pipeline: its revisions, the range they span and
  when the newest of them was saved (else linked).
  """
  @type range :: %{
          pipeline_id: String.t(),
          pipeline: Pipeline.t() | nil,
          task_id: String.t(),
          revisions: [pos_integer()],
          from: non_neg_integer(),
          to: pos_integer(),
          saved_at: DateTime.t(),
          links: [PipelineChange.t()]
        }

  @doc """
  Links `revision` of `pipeline` to the task the save was made for, as the
  system: the save's own link. Nothing when no task is found. A failed
  read or write is logged; it never undoes the save.
  """
  @spec record_save(Pipeline.t(), term()) :: :ok
  def record_save(%Pipeline{} = pipeline, actor) do
    case task_for_save(pipeline.tenant_id, pipeline.id, actor) do
      nil ->
        :ok

      task_id ->
        PipelineChange
        |> Ash.Changeset.for_create(
          :record_save,
          %{task_id: task_id, pipeline_id: pipeline.id, revision: pipeline.revision},
          actor: SystemActor.new(),
          tenant: pipeline.tenant_id
        )
        |> Ash.create()
        |> case do
          {:ok, _link} ->
            :ok

          {:error, error} ->
            Logger.error(
              "Work: failed to link revision #{pipeline.revision} of pipeline #{pipeline.id} " <>
                "to task #{task_id}: #{inspect(error)}"
            )

            :ok
        end
    end
  end

  @doc """
  The task a save of `pipeline_id` by `actor` was made for, or nil (the
  rule is in the moduledoc).
  """
  @spec task_for_save(String.t(), String.t(), term()) :: String.t() | nil
  def task_for_save(tenant_id, pipeline_id, actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: conversation_id} when is_binary(conversation_id) ->
        tenant_id
        |> working(conversation_id: conversation_id)
        |> only_one()

      _no_conversation ->
        case user_id(actor) do
          nil -> nil
          user_id -> tenant_id |> working(assignee_user_id: user_id) |> pick(pipeline_id)
        end
    end
  end

  defp user_id(%{id: id}) when is_binary(id), do: id
  defp user_id(_actor), do: nil

  defp working(tenant_id, by) do
    Task
    |> Ash.Query.filter(state == :working)
    |> Ash.Query.do_filter(by)
    |> Ash.Query.load(:intake)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, tasks} ->
        tasks

      {:error, error} ->
        Logger.error(
          "Work: failed to read the working tasks for a pipeline save: #{inspect(error)}"
        )

        []
    end
  end

  defp only_one([task]), do: task.id
  defp only_one(_none_or_several), do: nil

  defp pick([task], _pipeline_id), do: task.id

  defp pick(tasks, pipeline_id) do
    tasks
    |> Enum.filter(&runs_a_flow?(&1.intake, pipeline_id))
    |> only_one()
  end

  defp runs_a_flow?(%{flows: flows}, pipeline_id) when is_list(flows),
    do: Enum.any?(flows, &(is_map(&1) and &1["pipeline_id"] == pipeline_id))

  defp runs_a_flow?(_intake, _pipeline_id), do: false

  @doc "Links `revision` of `pipeline_id` to `task_id`, by `actor`, by hand."
  @spec link(String.t(), map(), term()) :: {:ok, PipelineChange.t()} | {:error, term()}
  def link(tenant_id, %{task_id: _, pipeline_id: _, revision: _} = attrs, actor) do
    PipelineChange
    |> Ash.Changeset.for_create(:link, attrs, actor: actor, tenant: tenant_id)
    |> Ash.create()
    |> tap(fn
      {:ok, _link} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Work: failed to link a pipeline revision #{inspect(attrs)}: #{inspect(error)}"
        )
    end)
  end

  @doc "Takes link `id` away, as `actor`."
  @spec unlink(String.t(), String.t(), term()) :: :ok | {:error, term()}
  def unlink(tenant_id, id, actor) do
    with {:ok, link} <- Ash.get(PipelineChange, id, actor: actor, tenant: tenant_id),
         :ok <- Ash.destroy(link, actor: actor, tenant: tenant_id) do
      :ok
    else
      {:error, error} ->
        Logger.error("Work: failed to unlink pipeline change #{id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  The links of `pipeline_id`, by revision: `%{revision => [link]}`, each
  with its task (and the task's request) and who linked it by hand.
  """
  @spec for_pipeline(String.t(), String.t(), term()) :: %{pos_integer() => [PipelineChange.t()]}
  def for_pipeline(tenant_id, pipeline_id, actor) do
    PipelineChange
    |> Ash.Query.filter(pipeline_id == ^pipeline_id)
    |> Ash.Query.load([:linked_by, task: [:intake]])
    |> read(tenant_id, actor)
    |> Enum.group_by(& &1.revision)
  end

  @doc """
  The tasks a revision of `pipeline_id` can be linked to by hand, with
  their requests: those of the requests whose flows the pipeline runs,
  working ones first; with none, every task not done. Done tasks of those
  requests are kept: a link is often fixed after the work.
  """
  @spec choices(String.t(), String.t(), term()) :: [Task.t()]
  def choices(tenant_id, pipeline_id, actor) do
    tasks =
      Task
      |> Ash.Query.load(:intake)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.read(actor: actor, tenant: tenant_id)
      |> case do
        {:ok, tasks} ->
          tasks

        {:error, error} ->
          Logger.error("Work: failed to read the tasks to link a pipeline to: #{inspect(error)}")
          []
      end

    case Enum.filter(tasks, &runs_a_flow?(&1.intake, pipeline_id)) do
      [] -> Enum.reject(tasks, &(&1.state == :done))
      runs -> Enum.sort_by(runs, &(&1.state != :working))
    end
  end

  @doc "A task's pipeline work, one range per pipeline (see the moduledoc)."
  @spec for_task(Task.t(), term()) :: [range()]
  def for_task(%Task{} = task, actor) do
    links =
      PipelineChange
      |> Ash.Query.filter(task_id == ^task.id)
      |> Ash.Query.load([:pipeline, :linked_by])
      |> read(task.tenant_id, actor)

    ranges(links, saved_at(task.tenant_id, links))
  end

  @doc """
  The pipeline work of a request's tasks, grouped by the build it went
  into: `[%{build: n | nil, ranges: [range]}]`, newest first. A revision
  belongs to the first build of `builds` (the request's moves to Built,
  `{at, number}`, oldest first) that came after it was saved; one saved
  after the latest is in the `nil` group, not built yet. A range is one
  task's revisions of one pipeline within a group, with its `task`.
  """
  @spec for_request(String.t(), [String.t()], term(), [{DateTime.t(), pos_integer()}]) ::
          [map()]
  def for_request(tenant_id, task_ids, actor, builds \\ [])
  def for_request(_tenant_id, [], _actor, _builds), do: []

  def for_request(tenant_id, task_ids, actor, builds) do
    links =
      PipelineChange
      |> Ash.Query.filter(task_id in ^task_ids)
      |> Ash.Query.load([:pipeline, :linked_by, :task])
      |> read(tenant_id, actor)

    saved = saved_at(tenant_id, links)

    links
    |> Enum.group_by(fn link ->
      at = at(saved, link)

      Enum.find_value(builds, fn {built_at, n} ->
        if DateTime.compare(at, built_at) != :gt, do: n
      end)
    end)
    |> Enum.map(fn {build, links} ->
      ranges =
        links
        |> Enum.group_by(& &1.task_id)
        |> Enum.flat_map(fn {_task_id, links} ->
          Enum.map(ranges(links, saved), &Map.put(&1, :task, hd(&1.links).task))
        end)
        |> Enum.sort_by(&{(&1.pipeline && &1.pipeline.name) || "", &1.from})

      %{build: build, ranges: ranges}
    end)
    |> Enum.sort_by(&(&1.build || :infinity), :desc)
  end

  defp read(query, tenant_id, actor) do
    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, links} ->
        links

      {:error, error} ->
        Logger.error("Work: failed to read pipeline changes: #{inspect(error)}")
        []
    end
  end

  defp saved_at(_tenant_id, []), do: %{}

  defp saved_at(tenant_id, links),
    do:
      Revisions.saved_at(tenant_id, links |> Enum.map(&to_string(&1.pipeline_id)) |> Enum.uniq())

  # When a linked revision was saved; a revision with no version kept
  # (pruned) falls back to when it was linked.
  defp at(saved, link),
    do: Map.get(saved, {to_string(link.pipeline_id), link.revision}, link.inserted_at)

  defp ranges(links, saved) do
    links
    |> Enum.group_by(& &1.pipeline_id)
    |> Enum.map(fn {pipeline_id, links} ->
      links = Enum.sort_by(links, & &1.revision)
      revisions = Enum.map(links, & &1.revision)
      first = hd(links)

      %{
        pipeline_id: pipeline_id,
        pipeline: first.pipeline,
        task_id: first.task_id,
        revisions: revisions,
        from: List.first(revisions) - 1,
        to: List.last(revisions),
        saved_at: at(saved, List.last(links)),
        links: links
      }
    end)
    |> Enum.sort_by(&((&1.pipeline && &1.pipeline.name) || ""))
  end
end
