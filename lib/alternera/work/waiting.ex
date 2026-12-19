defmodule Alternera.Work.Waiting do
  @moduledoc """
  What waits on the people in People, and when they were last heard from
  (plan 072, `people-page.html`): the People list's "Waiting on them" and
  "Last heard from" columns, and on a person's page the "Last heard from"
  chip and the "Waiting on <name>" rail card.

  Something waits on a person when
    * a task not done is given to them, or to their login (`:task`; late
      when its due day has passed);
    * a submitted request asks them for a yes they have not given
      (`:yes`, `Intakes.Owners.asks/1`);
    * a request they asked for needs information from them (`:answer`).

  They were last heard from at the newest message they said: written by
  them in People (`author_person_id`), or typed here by their login
  (`author_user_id`). How (`:mail`, `:call`, ...) is the message's kind.

  Everything is read as `actor`, so a reader sees only what they may.
  """

  require Logger

  alias Alternera.Conversations.Message
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Submissions
  alias Alternera.Work.Tasks

  require Ash.Query

  @type item :: %{
          kind: :task | :yes | :answer,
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

  defp tasks(tenant_id, actor, ids, by_user, today) do
    case Tasks.list(tenant_id, actor, %{open: true}) do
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

  defp task_person(task, ids, by_user) do
    cond do
      task.assignee_person_id != nil and MapSet.member?(ids, task.assignee_person_id) ->
        task.assignee_person_id

      task.assignee_user_id != nil ->
        Map.get(by_user, task.assignee_user_id)

      true ->
        nil
    end
  end

  defp requests(tenant_id, actor, ids, by_user) do
    yeses =
      for intake <- read_requests(tenant_id, actor, "submitted"),
          ask <- asks(intake),
          is_nil(ask.yes),
          MapSet.member?(ids, ask.decider_id),
          uniq: true do
        {ask.decider_id, request_item(:yes, intake)}
      end

    answers =
      for intake <- read_requests(tenant_id, actor, "needs_information"),
          person_id = Map.get(by_user, intake.requester_id),
          person_id != nil do
        {person_id, request_item(:answer, intake)}
      end

    yeses ++ answers
  end

  defp request_item(kind, intake),
    do: %{kind: kind, title: intake.title, path: "/requests/#{intake.id}", late: false}

  defp read_requests(tenant_id, actor, status) do
    case Submissions.list(tenant_id, actor, %{status: status}) do
      {:ok, intakes} ->
        intakes

      {:error, error} ->
        Logger.error(
          "People: failed to read the #{status} requests of #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp asks(intake) do
    case Owners.asks(intake) do
      {:ok, asks} ->
        asks

      {:error, error} ->
        Logger.error("People: failed to read who is asked on #{intake.id}: #{inspect(error)}")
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

    [
      tasks > 0 && count(tasks, "task", "tasks"),
      yeses > 0 && count(yeses, "yes", "yeses"),
      answers > 0 && count(answers, "question", "questions"),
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
