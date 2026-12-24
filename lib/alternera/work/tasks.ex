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

  ## Comments and activity

  Each change made through this module is recorded on the task as a
  `Work.TaskEntry` in words (added, given to someone, a new due date, a
  new state, a reminder). An entry that cannot be written is logged and
  leaves the change itself standing.

  A comment (`comment/4`) is a message in the conversation the task
  belongs to (`home/1`: its request's, else its system's) that names the
  task (`task_id`), so it is read where people already talk about the
  work; the conversation's mail tells the person the task is given to
  (`Conversations.Mail`). A task with neither keeps its comments as
  entries and passes each to the conversation of the person it is given
  to. `details/3` gives the task's thread: its comments, wherever they
  are, and its activity, oldest first.

  ## Estimates

  `suggest_estimate/3` reads the finished requests that named any of the
  same systems and gives their agent and people time, which the builder's
  estimate starts from.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Conversations.Message
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Work.PipelineChanges
  alias Alternera.Work.Task
  alias Alternera.Work.TaskEntry
  alias Alternera.Work.TimeEntry

  @loads [
    :intake,
    :system,
    :alert,
    :assignee_user,
    :assignee_person,
    :created_by,
    :time_entries
  ]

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

  @doc """
  One task with what its page shows: its comments and activity
  (`entries`), the tasks it waits on and the tasks that wait on it
  (`%{task:, waits_on: [Task], blocks: [Task], pipelines: [range]}`, the
  pipeline revisions made for it as `Work.PipelineChanges.for_task/2`
  gives them), or `{:ok, nil}`.
  """
  @spec details(String.t(), term(), String.t()) :: {:ok, map() | nil} | {:error, term()}
  def details(tenant_id, actor, id) do
    with {:ok, %Task{} = task} <- get(tenant_id, actor, id),
         {:ok, task} <- Ash.load(task, [entries: :user], actor: actor),
         {:ok, comments} <- comments(task, actor),
         {:ok, waits_on} <- by_ids(tenant_id, actor, task.waits_on_ids),
         {:ok, blocks} <- blocked_by(tenant_id, actor, task.id) do
      {:ok,
       %{
         task: task,
         thread: thread(task.entries, comments),
         waits_on: waits_on,
         blocks: blocks,
         pipelines: PipelineChanges.for_task(task, actor)
       }}
    end
  end

  # The comments on a task in its conversation, oldest first.
  defp comments(task, actor) do
    Message
    |> Ash.Query.filter(task_id == ^task.id)
    |> Ash.Query.sort(said_at: :asc)
    |> Ash.read(actor: actor, tenant: task.tenant_id)
  end

  # Activity and comments as one list, oldest first: `%{id, kind, text,
  # author_name, at, parent_id, user_id}`, a comment's kind `:comment`.
  defp thread(entries, comments) do
    from_entries =
      Enum.map(entries, fn entry ->
        %{
          id: entry.id,
          kind: entry.kind,
          text: entry.text,
          author_name: entry.author_name,
          at: entry.inserted_at,
          parent_id: entry.parent_id,
          user_id: entry.user_id
        }
      end)

    from_messages =
      Enum.map(comments, fn message ->
        %{
          id: message.id,
          kind: :comment,
          text: message.body,
          author_name: message.author_name,
          at: message.said_at,
          parent_id: message.reply_to_id,
          user_id: message.author_user_id
        }
      end)

    Enum.sort_by(from_entries ++ from_messages, & &1.at, DateTime)
  end

  @doc """
  The conversation a task's comments go into: its request's, else its
  system's; nil for a task with neither.
  """
  @spec home(Task.t()) :: Threads.subject() | nil
  def home(%{intake_id: id}) when is_binary(id), do: {:intake, id}
  def home(%{system_id: id}) when is_binary(id), do: {:system, id}
  def home(_task), do: nil

  defp by_ids(_tenant_id, _actor, []), do: {:ok, []}

  defp by_ids(tenant_id, actor, ids) do
    Task
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  defp blocked_by(tenant_id, actor, id) do
    Task
    |> Ash.Query.filter(fragment("? = ANY(?)", type(^id, :uuid), waits_on_ids))
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  @doc "Adds a task, and records on it who added it."
  @spec add(String.t(), term(), map()) :: {:ok, Task.t()} | {:error, term()}
  def add(tenant_id, actor, attrs) do
    Task
    |> Ash.Changeset.for_create(:add, attrs, actor: actor, tenant: tenant_id)
    |> Ash.create()
    |> tap(fn
      {:ok, task} -> record(task, actor, :added, "added it" <> given_words(task, actor))
      _error -> :ok
    end)
  end

  @doc """
  Changes what a task says (`Task`'s `:edit`), and records a new owner or
  due date on it.
  """
  @spec edit(Task.t(), term(), map()) :: {:ok, Task.t()} | {:error, term()}
  def edit(%Task{} = task, actor, attrs) do
    task
    |> Ash.Changeset.for_update(:edit, attrs, actor: actor)
    |> Ash.update()
    |> tap(fn
      {:ok, new} -> record_edit(task, new, actor)
      _error -> :ok
    end)
  end

  defp record_edit(old, new, actor) do
    if who_of(old) != who_of(new) do
      # The updated task may still carry the old assignee as loaded; name
      # the new one from its id.
      new_who = %{
        new
        | assignee_user: %Ash.NotLoaded{type: :relationship, field: :assignee_user},
          assignee_person: %Ash.NotLoaded{type: :relationship, field: :assignee_person}
      }

      record(new, actor, :given, "gave it to " <> who_name(new_who, actor))
    end

    if old.due_on != new.due_on do
      record(new, actor, :due, due_words(new.due_on))
    end

    :ok
  end

  defp who_of(task), do: {task.for_assistant, task.assignee_user_id, task.assignee_person_id}

  defp given_words(%{for_assistant: false, assignee_user_id: nil, assignee_person_id: nil}, _),
    do: ""

  defp given_words(task, actor), do: ", given to " <> who_name(task, actor)

  @doc "Who a task is given to, in words."
  @spec who_name(Task.t(), term()) :: String.t()
  def who_name(task, actor \\ nil)
  def who_name(%{for_assistant: true}, _actor), do: "the assistant"

  def who_name(%{assignee_user_id: id} = task, actor) when is_binary(id),
    do: Submissions.user_name(loaded(task, :assignee_user, actor))

  def who_name(%{assignee_person_id: id} = task, actor) when is_binary(id) do
    case loaded(task, :assignee_person, actor) do
      %{name: name} -> name
      _ -> "someone in People"
    end
  end

  def who_name(_task, _actor), do: "nobody yet"

  defp loaded(task, field, actor) do
    case Map.get(task, field) do
      %Ash.NotLoaded{} ->
        case Ash.load(task, field, actor: actor) do
          {:ok, task} ->
            Map.get(task, field)

          {:error, error} ->
            Logger.error("Work: failed to load #{field} of task #{task.id}: #{inspect(error)}")
            nil
        end

      value ->
        value
    end
  end

  defp due_words(nil), do: "took the due date away"
  defp due_words(date), do: "set it due " <> Calendar.strftime(date, "%-d %b %Y")

  @doc "Moves a task to `state`, and records it on the task."
  @spec set_state(Task.t(), term(), atom(), String.t() | nil) ::
          {:ok, Task.t()} | {:error, term()}
  def set_state(%Task{} = task, actor, state, result \\ nil) do
    attrs = if result, do: %{state: state, result: result}, else: %{state: state}

    task
    |> Ash.Changeset.for_update(:set_state, attrs, actor: actor)
    |> Ash.update()
    |> tap(fn
      {:ok, new} when new.state != task.state ->
        record(new, actor, :state, state_words(task.state, new.state))

      _same_or_error ->
        :ok
    end)
  end

  defp state_words(:done, _new), do: "opened it again"
  defp state_words(_old, :done), do: "marked it done"
  defp state_words(_old, :working), do: "started it"
  defp state_words(_old, :waiting), do: "marked it waiting for an answer"
  defp state_words(_old, :not_started), do: "moved it back to not started"

  @doc """
  Writes a comment on `task`, or a reply to one of its comments
  (`reply_to`, a comment's id: a reply answers a comment, not a reply).
  It goes into the conversation the task belongs to (`home/1`), naming
  the task; a reply to a comment still kept on the task (written before
  comments went into the conversation) stays there with it. A task with
  no request or system keeps it as an entry and passes it on to the
  conversation of the person the task is given to when that is not the
  writer.
  """
  @spec comment(Task.t(), term(), String.t(), String.t() | nil) ::
          {:ok, Message.t() | TaskEntry.t()} | {:error, term()}
  def comment(%Task{} = task, actor, text, reply_to \\ nil) do
    case home(task) do
      nil ->
        with {:ok, parent_id} <- reply_target(task, actor, reply_to),
             {:ok, entry} <- write_entry(task, actor, :comment, text, parent_id) do
          notify(task, actor, "A comment on the task \"#{task.title}\": " <> String.trim(text))
          {:ok, entry}
        end

      home ->
        case message_reply_target(task, actor, reply_to) do
          {:ok, reply_to_id} ->
            Threads.add_message(
              task.tenant_id,
              actor,
              home,
              %{kind: :note, body: text, task_id: task.id, reply_to_id: reply_to_id},
              mail: %{about: "the task \"#{task.title}\" on ", tell: told(task, actor)}
            )

          # A comment kept on the task itself (written before comments
          # went into the conversation, or imported from a version 25
          # file) keeps its replies with it.
          {:error, :not_a_message} ->
            with {:ok, parent_id} <- reply_target(task, actor, reply_to) do
              write_entry(task, actor, :comment, text, parent_id)
            end

          error ->
            error
        end
    end
  end

  defp message_reply_target(_task, _actor, nil), do: {:ok, nil}

  defp message_reply_target(task, actor, id) do
    Message
    |> Ash.Query.filter(id == ^id and task_id == ^task.id)
    |> Ash.read_one(actor: actor, tenant: task.tenant_id)
    |> case do
      {:ok, %{reply_to_id: nil} = comment} ->
        {:ok, comment.id}

      {:ok, %{reply_to_id: root}} ->
        {:ok, root}

      {:ok, nil} ->
        {:error, :not_a_message}

      {:error, error} ->
        Logger.error("Work: failed to read comment #{id} of task #{task.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Sends a reminder about `task` to the conversation of the person it is
  given to (someone in People, or the People entry of a login), and
  records it on the task. `{:error, :no_person}` when there is nobody in
  People to remind.
  """
  @spec remind(Task.t(), term()) :: :ok | {:error, term()}
  def remind(%Task{} = task, actor) do
    body =
      "A reminder about the task \"#{task.title}\"" <>
        if(task.due_on, do: ", due #{Calendar.strftime(task.due_on, "%-d %b")}.", else: ".")

    with {:ok, person_id} <- person_of(task, actor),
         {:ok, _message} <-
           Threads.add_message(task.tenant_id, actor, {:person, person_id}, %{
             kind: :note,
             body: body
           }) do
      record(task, actor, :reminded, "reminded " <> who_name(task, actor))
    end
  end

  defp reply_target(_task, _actor, nil), do: {:ok, nil}

  defp reply_target(task, actor, id) do
    TaskEntry
    |> Ash.Query.filter(id == ^id and task_id == ^task.id and kind == :comment)
    |> Ash.read_one(actor: actor, tenant: task.tenant_id)
    |> case do
      {:ok, %{parent_id: nil} = comment} ->
        {:ok, comment.id}

      {:ok, %{parent_id: parent_id}} ->
        {:ok, parent_id}

      {:ok, nil} ->
        {:error, "the comment to reply to is not on this task"}

      {:error, error} ->
        Logger.error("Work: failed to read entry #{id} of task #{task.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # A comment is passed on only to someone other than its writer; a task
  # given to nobody, or to the assistant, has nobody to tell.
  defp notify(%{assignee_user_id: id}, %{id: id}, _body) when is_binary(id), do: :ok

  defp notify(task, actor, body) do
    with {:ok, person_id} <- person_of(task, actor),
         {:ok, _message} <-
           Threads.add_message(task.tenant_id, actor, {:person, person_id}, %{
             kind: :note,
             body: body
           }) do
      :ok
    else
      {:error, :no_person} ->
        :ok

      {:error, error} ->
        Logger.error("Work: failed to pass a comment on task #{task.id} on: #{inspect(error)}")
        :ok
    end
  end

  # Whom a comment's mail tells besides the conversation's people: the
  # person the task is given to (the mail leaves out its writer).
  defp told(task, actor) do
    case person_of(task, actor) do
      {:ok, id} -> [id]
      {:error, _none} -> []
    end
  end

  defp person_of(%{assignee_person_id: id}, _actor) when is_binary(id), do: {:ok, id}

  defp person_of(%{assignee_user_id: user_id} = task, actor) when is_binary(user_id) do
    case People.list(task.tenant_id, actor) do
      {:ok, people} ->
        case Enum.find(people, &(&1.user_id == user_id)) do
          nil -> {:error, :no_person}
          person -> {:ok, person.id}
        end

      error ->
        error
    end
  end

  defp person_of(_task, _actor), do: {:error, :no_person}

  defp record(task, actor, kind, text) do
    case write_entry(task, actor, kind, text) do
      {:ok, _entry} ->
        :ok

      {:error, error} ->
        Logger.error("Work: failed to record #{kind} on task #{task.id}: #{inspect(error)}")
        :ok
    end
  end

  defp write_entry(task, actor, kind, text, parent_id \\ nil) do
    TaskEntry
    |> Ash.Changeset.for_create(
      :record,
      %{
        task_id: task.id,
        kind: kind,
        text: text,
        author_name: actor_name(actor),
        parent_id: parent_id
      },
      actor: actor,
      tenant: task.tenant_id
    )
    |> Ash.create()
  end

  @doc "Who did something, as an entry names them: the assistant for its key, else the user's name."
  @spec actor_name(term()) :: String.t() | nil
  def actor_name(actor) do
    cond do
      conversation_of(actor) -> "The assistant"
      match?(%{email: _}, actor) -> Submissions.user_name(actor)
      true -> nil
    end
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
        |> tap(fn
          {:ok, new} -> record(new, actor, :state, "started it")
          _error -> :ok
        end)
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
          "It comes from request #{task.intake_id}: read it first with get_request (format brief), and its conversation and documents."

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

  @doc """
  Minutes from what someone wrote: `"90"`, `"2 h"`, `"1 h 30"`, `"1h30m"`,
  `"1.5 h"`, `"45 min"`. `{:ok, nil}` for nothing written, `:error` when
  it cannot be read.
  """
  # Hours (`2`, `1.5`, then `h`, `hr`, `hours`), then minutes (`30`,
  # `30 m`, `30 min`); either may be left out.
  @minutes ~r/^(?:(\d+(?:\.\d+)?)\s*h(?:ours?|rs?)?)?\s*(?:(\d+)\s*(?:m|mins?|minutes?)?)?$/

  @spec parse_minutes(String.t() | nil) :: {:ok, non_neg_integer() | nil} | :error
  def parse_minutes(nil), do: {:ok, nil}

  def parse_minutes(text) when is_binary(text) do
    text = text |> String.downcase() |> String.replace(",", ".") |> String.trim()

    case Regex.run(@minutes, text) do
      _ when text == "" -> {:ok, nil}
      [_all, hours] -> {:ok, hours_minutes(hours)}
      [_all, hours, minutes] -> {:ok, hours_minutes(hours) + String.to_integer(minutes)}
      nil -> :error
    end
  end

  defp hours_minutes(""), do: 0

  defp hours_minutes(hours) do
    {value, ""} = Float.parse(hours)
    round(value * 60)
  end

  @doc ~s[Minutes as the pages say them: "45 min", "3 h 10 min".]
  @spec say_minutes(non_neg_integer()) :: String.t()
  def say_minutes(minutes) when minutes < 60, do: "#{minutes} min"
  def say_minutes(minutes) when rem(minutes, 60) == 0, do: "#{div(minutes, 60)} h"
  def say_minutes(minutes), do: "#{div(minutes, 60)} h #{rem(minutes, 60)} min"
end
