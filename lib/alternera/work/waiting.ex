defmodule Alternera.Work.Waiting do
  @moduledoc """
  What waits on the people in People, and when they were last heard from
  (plan 072, `people-page.html`): the People list's "Waiting on them" and
  "Last heard from" columns, and on a person's page the "Last heard from"
  chip and the "Waiting on <name>" rail card.

  Something waits on a person when
    * a task not done is given to them, or to their login (`:task`; late
      when its due day has passed);
    * a request past its draft names a system they decide about, and that
      system has no yes to its newest version that changed the decision
      (`:yes`, as `Intakes.Owners.asks/1` reads it);
    * a request they asked for has a Question in its conversation they
      have not answered: no message of theirs since (`:answer`);
    * a draft change their login started on a request has not been
      touched for two weeks (`:draft`), so it is saved or
      thrown away rather than forgotten (`Intakes.Versions.stale_draft_days/0`).

  They were last heard from at the newest message they said: written by
  them in People (`author_person_id`), or typed here by their login
  (`author_user_id`). How (`:mail`, `:call`, ...) is the message's kind.

  Everything is read as `actor`, so a reader sees only what they may, and
  only for the people asked about: their open tasks, the requests their
  logins asked for, and the requests waiting for a yes only when one of
  them decides about a system.
  """

  require Logger

  alias Alternera.Conversations.Message
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeDraftChange
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.People
  alias Alternera.Work.Task

  require Ash.Query

  # Requests that ask for a yes, and requests whose questions wait.
  @asking [:submitted, :approved, :in_progress, :built]
  @open [:submitted, :approved, :in_progress, :built, :draft]

  @type item :: %{
          kind: :task | :yes | :answer | :draft,
          title: String.t(),
          path: String.t() | nil,
          late: boolean()
        }

  @doc """
  What waits on each of `people`: `%{person_id => [item]}`, a person with
  nothing left out. Items are tasks first (by due day), then requests.
  """
  @spec on(String.t(), term(), [map()]) :: %{String.t() => [item()]}
  def on(_tenant_id, _actor, []), do: %{}

  def on(tenant_id, actor, people) do
    by_user =
      for %{user_id: user_id, id: id} <- people, user_id != nil, into: %{}, do: {user_id, id}

    ids = MapSet.new(people, & &1.id)
    today = Date.utc_today()

    (tasks(tenant_id, actor, ids, by_user, today) ++ requests(tenant_id, actor, ids, by_user))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # The open tasks given to these people or to their logins, and no other.
  defp tasks(tenant_id, actor, ids, by_user, today) do
    person_ids = MapSet.to_list(ids)
    user_ids = Map.keys(by_user)

    Task
    |> Ash.Query.filter(state != :done)
    |> Ash.Query.filter(assignee_person_id in ^person_ids or assignee_user_id in ^user_ids)
    |> Ash.Query.select([:title, :due_on, :assignee_person_id, :assignee_user_id])
    |> Ash.Query.sort(due_on: :asc_nils_last, inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, tasks} ->
        for task <- tasks,
            person_id = task_person(task, ids, by_user),
            person_id != nil do
          {person_id,
           %{
             kind: :task,
             title: task.title,
             path: nil,
             late: task.due_on != nil and Date.before?(task.due_on, today)
           }}
        end

      {:error, error} ->
        Logger.error("People: failed to read the open tasks of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  # A task is given to one of a person or a login (`Changes.OneAssignee`).
  defp task_person(%{assignee_person_id: person_id}, ids, _by_user) when person_id != nil,
    do: if(MapSet.member?(ids, person_id), do: person_id)

  defp task_person(%{assignee_user_id: user_id}, _ids, by_user) when user_id != nil,
    do: Map.get(by_user, user_id)

  defp task_person(_task, _ids, _by_user), do: nil

  defp requests(tenant_id, actor, ids, by_user),
    do:
      yeses(tenant_id, actor, ids) ++
        answers(tenant_id, actor, by_user) ++ drafts(tenant_id, actor, by_user)

  # A draft change nobody touched for two weeks waits on whoever started it.
  defp drafts(_tenant_id, _actor, by_user) when by_user == %{}, do: []

  defp drafts(tenant_id, actor, by_user) do
    before = DateTime.add(DateTime.utc_now(), -Versions.stale_draft_days(), :day)
    user_ids = Map.keys(by_user)

    IntakeDraftChange
    |> Ash.Query.filter(started_by_id in ^user_ids and updated_at < ^before)
    |> Ash.Query.load(intake: [:title])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, drafts} ->
        for %{intake: %Intake{} = intake} = draft <- drafts,
            person_id = Map.get(by_user, draft.started_by_id),
            person_id != nil do
          {person_id, request_item(:draft, intake)}
        end

      {:error, error} ->
        Logger.error(
          "People: failed to read the draft changes of #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  # A request waits on the decider of each system it names whose yes does
  # not count for it (as `Intakes.Owners` reads it). The deciders are read
  # once, and only requests are read when one of these people decides about
  # a system.
  defp yeses(tenant_id, actor, ids) do
    case People.deciders(tenant_id, actor) do
      {:ok, deciders} ->
        decides =
          for {system_id, %{id: person_id}} <- deciders,
              MapSet.member?(ids, person_id),
              into: %{},
              do: {system_id, person_id}

        if decides == %{} do
          []
        else
          for intake <- read_requests(tenant_id, actor, @asking, nil),
              %{"id" => system_id} <- intake.systems || [],
              person_id = Map.get(decides, system_id),
              person_id != nil,
              not Owners.holds?(intake, Map.get(intake.yeses || %{}, system_id)),
              uniq: true do
            {person_id, request_item(:yes, intake)}
          end
        end

      {:error, error} ->
        Logger.error("People: failed to read the deciders of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  # A question on a request waits on its requester until they write on
  # the request after it.
  defp answers(_tenant_id, _actor, by_user) when by_user == %{}, do: []

  defp answers(tenant_id, actor, by_user) do
    intakes = read_requests(tenant_id, actor, @open, Map.keys(by_user))
    ids = Enum.map(intakes, & &1.id)

    case ids do
      [] ->
        []

      ids ->
        Message
        |> Ash.Query.filter(intake_id in ^ids)
        |> Ash.Query.select([:intake_id, :kind, :author_user_id, :said_at])
        |> Ash.read(actor: actor, tenant: tenant_id)
        |> case do
          {:ok, messages} ->
            by_intake = Enum.group_by(messages, & &1.intake_id)

            for intake <- intakes,
                person_id = Map.get(by_user, intake.requester_id),
                person_id != nil,
                unanswered?(Map.get(by_intake, intake.id, []), intake.requester_id) do
              {person_id, request_item(:answer, intake)}
            end

          {:error, error} ->
            Logger.error(
              "People: failed to read the questions on requests of #{tenant_id}: #{inspect(error)}"
            )

            []
        end
    end
  end

  # The newest question is newer than the requester's newest message, by
  # when each was said (a mail imported later keeps its own date).
  defp unanswered?(messages, requester_id) do
    asked = newest(Enum.filter(messages, &(&1.kind == :question)))

    answered =
      newest(Enum.filter(messages, &(&1.author_user_id == requester_id and &1.kind != :question)))

    asked != nil and (answered == nil or DateTime.before?(answered, asked))
  end

  defp newest([]), do: nil

  defp newest(messages),
    do: messages |> Enum.map(& &1.said_at) |> Enum.max(DateTime)

  defp request_item(kind, intake),
    do: %{kind: kind, title: intake.title, path: "/requests/#{intake.id}", late: false}

  # The requests in `status`, with only what the items need; those asked
  # for by `requester_ids` when given.
  defp read_requests(tenant_id, actor, statuses, requester_ids) do
    Intake
    |> Ash.Query.filter(status in ^statuses)
    |> then(fn query ->
      if requester_ids,
        do: Ash.Query.filter(query, requester_id in ^requester_ids),
        else: query
    end)
    |> Ash.Query.select([:title, :systems, :yeses, :requester_id, :decision_version])
    |> Ash.Query.sort(submitted_at: :asc_nils_last, inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, intakes} ->
        intakes

      {:error, error} ->
        Logger.error(
          "People: failed to read the #{inspect(statuses)} requests of #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc """
  The People list's words for what waits on someone: "Nothing", "1 task",
  "2 tasks, late", "1 task, 1 yes", "1 question".
  """
  @spec words([item()]) :: String.t()
  def words([]), do: "Nothing"

  def words(items) do
    tasks = Enum.count(items, &(&1.kind == :task))
    yeses = Enum.count(items, &(&1.kind == :yes))
    answers = Enum.count(items, &(&1.kind == :answer))
    drafts = Enum.count(items, &(&1.kind == :draft))

    [
      tasks > 0 && count(tasks, "task", "tasks"),
      yeses > 0 && count(yeses, "yes", "yeses"),
      answers > 0 && count(answers, "question", "questions"),
      drafts > 0 && count(drafts, "draft change", "draft changes"),
      Enum.any?(items, & &1.late) && "late"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp count(1, one, _many), do: "1 #{one}"
  defp count(n, _one, many), do: "#{n} #{many}"

  @doc "One item as the rail card says it: a task's title, or a yes or an answer on a request."
  @spec line(item()) :: String.t()
  def line(%{kind: :task, title: title}), do: title
  def line(%{kind: :yes, title: title}), do: "A yes to \"#{title}\""
  def line(%{kind: :answer, title: title}), do: "An answer on \"#{title}\""

  def line(%{kind: :draft, title: title}),
    do: "A draft change to \"#{title}\", untouched for #{Versions.stale_draft_days()} days"

  @doc """
  The newest message each of `people` said: `%{person_id => %{at, kind}}`,
  someone never heard from left out.
  """
  @spec last_heard(String.t(), term(), [map()]) :: %{
          String.t() => %{at: DateTime.t(), kind: atom()}
        }
  def last_heard(_tenant_id, _actor, []), do: %{}

  def last_heard(tenant_id, actor, people) do
    person_ids = Enum.map(people, & &1.id)

    by_user =
      for %{user_id: user_id, id: id} <- people, user_id != nil, into: %{}, do: {user_id, id}

    user_ids = Map.keys(by_user)

    Message
    |> Ash.Query.filter(author_person_id in ^person_ids or author_user_id in ^user_ids)
    |> Ash.Query.filter(kind != :assistant)
    # The newest per author, picked in the database (DISTINCT ON), so a long
    # history reads one row per author rather than all of it.
    |> Ash.Query.distinct([:author_person_id, :author_user_id])
    |> Ash.Query.distinct_sort(said_at: :desc)
    |> Ash.Query.select([:author_person_id, :author_user_id, :said_at, :kind])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, messages} ->
        messages
        |> Enum.map(&{&1.author_person_id || Map.get(by_user, &1.author_user_id), &1})
        |> Enum.reject(fn {id, _} -> is_nil(id) end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {id, messages} ->
          newest = Enum.max_by(messages, & &1.said_at, DateTime)
          {id, %{at: newest.said_at, kind: newest.kind}}
        end)

      {:error, error} ->
        Logger.error(
          "People: failed to read who was heard from in #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  @doc """
  When and how someone was last heard from, as the page says it: "Today,
  in Alternera", "10 Dec, by mail", counted from `today`.
  """
  @spec heard_words(%{at: DateTime.t(), kind: atom()}, Date.t()) :: String.t()
  def heard_words(%{at: at, kind: kind}, today) do
    day = DateTime.to_date(at)

    when_ =
      cond do
        day == today -> "Today"
        day == Date.add(today, -1) -> "Yesterday"
        day.year == today.year -> Calendar.strftime(day, "%-d %b")
        true -> Calendar.strftime(day, "%-d %b %Y")
      end

    "#{when_}, #{how(kind)}"
  end

  defp how(:mail), do: "by mail"
  defp how(:call), do: "on a call"
  defp how(:meeting), do: "in a meeting"
  defp how(:chat), do: "in a chat"
  defp how(_kind), do: "in Alternera"
end
