defmodule Alternera.Work.Tasks do
  @moduledoc """
  The task operations (plan 072 phase 5), shared by the Work page, the
  request, system and person pages, the MCP tools and the import. Each
  call runs as `actor` under the resources' policies; a failed write is
  returned for the caller to log and show.

  ## The assistant's tasks

  A task for the assistant is started from its page with **Give to the
  assistant**: the page opens a fresh assistant conversation with
  `brief/1` as its first message. The assistant calls `start_task`, which
  keeps that conversation on the task (`start_by_assistant/2`, the
  conversation read from the actor's key), and `finish_task` with what it
  did (`finish_by_assistant/3`). The time it worked is the sum of its
  conversation's turn durations (`agent_minutes/2`), read when shown, so a
  task the assistant is still working on shows its time so far.

  ## Estimates

  `suggest_estimate/3` reads the finished requests that named any of the
  same systems and gives their agent and people time, which the builder's
  estimate starts from.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Intakes.Submissions
  alias Alternera.Work.Task
  alias Alternera.Work.TimeEntry

  @loads [:intake, :system, :alert, :assignee_user, :assignee_person, :time_entries]

  @doc """
  The tenant's tasks, open ones first and then by due date. Filters:
  `intake_id`, `system_id`, `assignee_user_id`, `assignee_person_id`,
  `open: true` (not done), `person: {person_id, user_id | nil}` (the
  tasks given to someone in People, or to their login), and
  `about_system: system_id` (the system's own tasks and the tasks of the
  requests that name it, `Submissions.for_system/3`).
  """
  @spec list(String.t(), term(), map()) :: {:ok, [Task.t()]} | {:error, term()}
  def list(tenant_id, actor, filters \\ %{})

  def list(tenant_id, actor, %{person: {person_id, user_id}} = filters) do
    rest = Map.delete(filters, :person)

    with {:ok, given} <- list(tenant_id, actor, Map.put(rest, :assignee_person_id, person_id)),
         {:ok, theirs} <-
           if(user_id,
             do: list(tenant_id, actor, Map.put(rest, :assignee_user_id, user_id)),
             else: {:ok, []}
           ) do
      {:ok, (given ++ theirs) |> Enum.uniq_by(& &1.id) |> Enum.sort_by(&order/1)}
    end
  end

  def list(tenant_id, actor, %{about_system: system_id} = filters) do
    rest = Map.delete(filters, :about_system)

    with {:ok, own} <- list(tenant_id, actor, Map.put(rest, :system_id, system_id)),
         {:ok, requests} <- Submissions.for_system(tenant_id, actor, system_id),
         {:ok, of_requests} <-
           (case Enum.map(requests, & &1.id) do
              [] -> {:ok, []}
              ids -> list(tenant_id, actor, Map.put(rest, :intake_ids, ids))
            end) do
      {:ok, (own ++ of_requests) |> Enum.uniq_by(& &1.id) |> Enum.sort_by(&order/1)}
    end
  end

  def list(tenant_id, actor, filters) do
    Task
    |> filter(:intake_id, filters[:intake_id])
    |> then(fn query ->
      case filters[:intake_ids] do
        nil -> query
        ids -> Ash.Query.filter(query, intake_id in ^ids)
      end
    end)
    |> filter(:system_id, filters[:system_id])
    |> filter(:alert_id, filters[:alert_id])
    |> filter(:assignee_user_id, filters[:assignee_user_id])
    |> filter(:assignee_person_id, filters[:assignee_person_id])
    |> then(fn query ->
      if filters[:open], do: Ash.Query.filter(query, state != :done), else: query
    end)
    |> Ash.Query.load(@loads)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, tasks} -> {:ok, Enum.sort_by(tasks, &order/1)}
      error -> error
    end
  end

  defp filter(query, _field, nil), do: query
  defp filter(query, field, value), do: Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^value)

  defp order(task), do: {task.state == :done, task.due_on || ~D[9999-12-31], task.inserted_at}

  @doc "One task, or `{:ok, nil}`."
  @spec get(String.t(), term(), String.t()) :: {:ok, Task.t() | nil} | {:error, term()}
  def get(tenant_id, actor, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Task
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.load(@loads)
        |> Ash.read_one(actor: actor, tenant: tenant_id)

      :error ->
        {:ok, nil}
    end
  end

  @doc "Adds a task."
  @spec add(String.t(), term(), map()) :: {:ok, Task.t()} | {:error, term()}
  def add(tenant_id, actor, attrs) do
    Task
    |> Ash.Changeset.for_create(:add, attrs, actor: actor, tenant: tenant_id)
    |> Ash.create()
  end

  @doc "Changes a task's title, notes, due date or who it is given to."
  @spec edit(Task.t(), term(), map()) :: {:ok, Task.t()} | {:error, term()}
  def edit(%Task{} = task, actor, attrs),
    do: task |> Ash.Changeset.for_update(:edit, attrs, actor: actor) |> Ash.update()

  @doc "Moves a task to `state`."
  @spec set_state(Task.t(), term(), atom(), String.t() | nil) ::
          {:ok, Task.t()} | {:error, term()}
  def set_state(%Task{} = task, actor, state, result \\ nil) do
    attrs = if result, do: %{state: state, result: result}, else: %{state: state}
    task |> Ash.Changeset.for_update(:set_state, attrs, actor: actor) |> Ash.update()
  end

  @doc """
  Marks a task done and records the minutes the actor spent on it, when
  given (a person's time; the assistant's is read from its conversation).
  """
  @spec finish(Task.t(), term(), non_neg_integer() | nil) :: {:ok, Task.t()} | {:error, term()}
  def finish(%Task{} = task, actor, minutes) do
    Alternera.Repo.transaction(fn ->
      with {:ok, _entry} <- record_time(task, actor, minutes),
           {:ok, task} <- set_state(task, actor, :done) do
        task
      else
        {:error, error} -> Alternera.Repo.rollback(error)
      end
    end)
  end

  defp record_time(_task, _actor, minutes) when minutes in [nil, 0], do: {:ok, nil}

  defp record_time(task, actor, minutes) do
    TimeEntry
    |> Ash.Changeset.for_create(:record, %{task_id: task.id, minutes: minutes},
      actor: actor,
      tenant: task.tenant_id
    )
    |> Ash.create()
  end

  @doc "Deletes a task."
  @spec delete(Task.t(), term()) :: :ok | {:error, term()}
  def delete(%Task{} = task, actor), do: Ash.destroy(task, actor: actor)

  @doc """
  The assistant starts a task: its conversation (from the actor's key) is
  kept on the task, which becomes working. Refused to an actor that is not
  an assistant conversation, and to a task not given to the assistant.
  """
  @spec start_by_assistant(Task.t(), term()) :: {:ok, Task.t()} | {:error, term()}
  def start_by_assistant(%Task{for_assistant: true} = task, actor) do
    case conversation_of(actor) do
      nil ->
        {:error, "only the assistant starts a task given to it, from its conversation"}

      conversation_id ->
        task
        |> Ash.Changeset.for_update(:attach_conversation, %{conversation_id: conversation_id},
          actor: actor
        )
        |> Ash.update()
    end
  end

  def start_by_assistant(_task, _actor), do: {:error, "the task is not given to the assistant"}

  @doc "The assistant finishes its task with an account of what it did; `waiting` when it needs an answer."
  @spec finish_by_assistant(Task.t(), term(), String.t(), boolean()) ::
          {:ok, Task.t()} | {:error, term()}
  def finish_by_assistant(task, actor, result, waiting \\ false)

  def finish_by_assistant(%Task{for_assistant: true} = task, actor, result, waiting) do
    set_state(task, actor, if(waiting, do: :waiting, else: :done), result)
  end

  def finish_by_assistant(_task, _actor, _result, _waiting),
    do: {:error, "the task is not given to the assistant"}

  defp conversation_of(actor) do
    case ApiKey.from_actor(actor) do
      %{conversation_id: id} when is_binary(id) -> id
      _ -> nil
    end
  end

  @doc """
  The message that starts the assistant on `task`: what to do, where it
  comes from, and the tools that keep the task up to date.
  """
  @spec brief(Task.t()) :: String.t()
  def brief(%Task{} = task) do
    from =
      cond do
        task.intake_id ->
          "It comes from request #{task.intake_id}: read it first with get_intake (format brief), and its conversation and files."

        task.alert_id ->
          "It comes from alert ALR-#{task.alert && task.alert.number}: read it first with get_alert, which says what it is about" <>
            if(task.system_id, do: ", then system #{task.system_id} with get_system.", else: ".")

        task.system_id ->
          "It concerns system #{task.system_id}: read it first with get_system."

        true ->
          ""
      end

    """
    Work on task #{task.id}: #{task.title}
    #{if task.notes, do: "\n" <> task.notes <> "\n", else: ""}
    #{from} Call start_task with the task first. When you are done, call finish_task with a short account of what you did; if you need an answer from someone, finish it as waiting and ask in a message on the request.
    """
    |> String.trim()
  end

  # ---- Time --------------------------------------------------------------

  @doc """
  The assistant's minutes on each of `tasks` that has a conversation:
  `%{task_id => minutes}`, the sum of its conversation's turn durations,
  rounded up.
  """
  @spec agent_minutes(String.t(), [Task.t()]) :: %{String.t() => non_neg_integer()}
  def agent_minutes(tenant_id, tasks) do
    by_conversation =
      for %{conversation_id: id} = task <- tasks, is_binary(id), into: %{}, do: {id, task.id}

    if by_conversation == %{} do
      %{}
    else
      ids = Enum.map(Map.keys(by_conversation), &Ecto.UUID.dump!/1)

      # Read straight from the table: `Work` sits below `Assistant` in the
      # boundaries (the export reads both), so it does not call into it.
      sql = """
      SELECT conversation_id, COALESCE(SUM((stats->>'duration_ms')::bigint), 0)::bigint
      FROM assistant_messages
      WHERE kind = 'result' AND conversation_id = ANY($1)
      GROUP BY conversation_id
      """

      case Alternera.Repo.query(sql, [ids]) do
        {:ok, %{rows: rows}} ->
          Map.new(rows, fn [conversation_id, ms] ->
            {Map.fetch!(by_conversation, Ecto.UUID.load!(conversation_id)),
             ceil_minutes(max(ms, 0))}
          end)

        {:error, error} ->
          Logger.error(
            "Work: failed to read the assistant's time in #{tenant_id}: #{inspect(error)}"
          )

          %{}
      end
    end
  end

  defp ceil_minutes(0), do: 0
  defp ceil_minutes(ms), do: div(ms + 59_999, 60_000)

  @doc "The minutes people recorded on `task`."
  @spec person_minutes(Task.t()) :: non_neg_integer()
  def person_minutes(%Task{time_entries: entries}) when is_list(entries),
    do: entries |> Enum.map(& &1.minutes) |> Enum.sum()

  def person_minutes(_task), do: 0

  @doc "How many of the tasks `filters` picks are not done, or 0 when they cannot be read."
  @spec open_count(String.t(), term(), map()) :: non_neg_integer()
  def open_count(tenant_id, actor, filters) do
    case list(tenant_id, actor, Map.put(filters, :open, true)) do
      {:ok, tasks} ->
        length(tasks)

      {:error, error} ->
        Logger.error(
          "Work: failed to count the tasks #{inspect(filters)} in #{tenant_id}: #{inspect(error)}"
        )

        0
    end
  end

  @doc "Agent and people minutes over `tasks`: `%{agent: m, people: m}`."
  @spec totals(String.t(), [Task.t()]) :: %{agent: non_neg_integer(), people: non_neg_integer()}
  def totals(tenant_id, tasks) do
    %{
      agent: tenant_id |> agent_minutes(tasks) |> Map.values() |> Enum.sum(),
      people: tasks |> Enum.map(&person_minutes/1) |> Enum.sum()
    }
  end

  @doc """
  What finished requests against any of `system_ids` took: `[%{title,
  agent, people}]` (minutes), most recent first, at most five. Requests
  with no recorded time are left out.
  """
  @spec suggest_estimate(String.t(), term(), [String.t()]) :: [map()]
  def suggest_estimate(_tenant_id, _actor, []), do: []

  def suggest_estimate(tenant_id, actor, system_ids) do
    requests =
      system_ids
      |> Enum.flat_map(fn system_id ->
        case Submissions.list(tenant_id, actor, %{
               system_id: system_id,
               status: :built
             }) do
          {:ok, requests} ->
            requests

          {:error, error} ->
            Logger.error(
              "Work: failed to read finished requests for #{system_id}: #{inspect(error)}"
            )

            []
        end
      end)
      |> Enum.uniq_by(& &1.id)

    for request <- requests,
        {:ok, tasks} = list(tenant_id, actor, %{intake_id: request.id}),
        %{agent: agent, people: people} = totals(tenant_id, tasks),
        agent + people > 0 do
      %{id: request.id, title: request.title, agent: agent, people: people}
    end
    |> Enum.take(5)
  end

  @doc ~s[Minutes as the pages say them: "45 min", "3 h 10 min".]
  @spec say_minutes(non_neg_integer()) :: String.t()
  def say_minutes(minutes) when minutes < 60, do: "#{minutes} min"
  def say_minutes(minutes) when rem(minutes, 60) == 0, do: "#{div(minutes, 60)} h"
  def say_minutes(minutes), do: "#{div(minutes, 60)} h #{rem(minutes, 60)} min"
end
