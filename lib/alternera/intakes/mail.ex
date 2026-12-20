defmodule Alternera.Intakes.Mail do
  @moduledoc """
  Mail to the people in People about a request, as each chose
  (`Landscape.PersonMail`):

    * submitted: each person asked for a yes who has not said it is told
      that it waits for them (`:waiting`);
    * a saved version that changes what they decided about: each decider
      whose yes no longer counts is told that it waits for their yes again
      (`yes_asked_again/1`, `:waiting`);
    * built: the people who decide about, look after or are told about a
      system it names, and the person who asked for it (`:request_done`).

  `Changes.MailPeople` calls `status_changed/2` after a request is
  submitted (or asked for by a guest) or moved, once committed. The mail runs in a task, so the action never waits on SMTP
  (`config :alternera, Alternera.Intakes.Mail, async: false` sends inline,
  for tests).

  `waiting_since/1` is what the morning's reminders read.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.{Intake, Owners}
  alias Alternera.Landscape.{Person, PersonMail, SystemRole}
  alias Alternera.MailAddresses
  alias Alternera.Repo
  alias Alternera.SystemActor

  # A request waits for a yes in these statuses (a draft is not asked yet,
  # a declined one no longer).
  @waiting [:submitted, :approved, :in_progress, :built]
  @told_when_done [:decides, :looks_after, :is_told]

  @doc "Tells the people the move of `intake` from `from` concerns."
  def status_changed(%Intake{status: status} = intake, from) when status != from do
    work = fn -> tell(intake) end

    if Application.get_env(:alternera, __MODULE__, [])[:async] == false,
      do: work.(),
      else: Task.start(work)

    :ok
  end

  def status_changed(_intake, _from), do: :ok

  defp tell(%Intake{status: :submitted} = intake) do
    item = %{
      subject: "Waiting for your yes: #{intake.title}",
      text:
        "#{requester_words(intake)} asks for it. Your yes is asked for the systems you decide about.",
      path: "/guest/requests/#{intake.id}",
      reply_to: MailAddresses.for_request(intake.tenant_id, intake)
    }

    # Whoever asked for it is not asked to say yes to their own request.
    intake
    |> asked()
    |> Enum.reject(&(&1.user_id != nil and &1.user_id == intake.requester_id))
    |> Enum.each(&PersonMail.tell(&1, :waiting, item))
  end

  defp tell(%Intake{status: :built} = intake) do
    item = %{
      subject: "Built: #{intake.title}",
      text: "The request is built, as of version #{intake.built_version || intake.version}.",
      path: "/guest/requests/#{intake.id}"
    }

    (parts(intake) ++ List.wrap(requester(intake)))
    |> Enum.uniq_by(& &1.id)
    |> Enum.each(&PersonMail.tell(&1, :request_done, item))
  end

  defp tell(_intake), do: :ok

  @doc """
  Tells each decider whose yes no longer counts, after a saved version
  changed what they decided about, that the request waits for their yes
  again. Runs like `status_changed/2`: in a task, never failing the save.
  """
  def yes_asked_again(%Intake{} = intake) do
    work = fn ->
      item = %{
        subject: "Waiting for your yes again: #{intake.title}",
        text:
          "Version #{intake.version} changes what you said yes to. The changes are on the request.",
        path: "/guest/requests/#{intake.id}",
        reply_to: MailAddresses.for_request(intake.tenant_id, intake)
      }

      intake
      |> asked()
      |> Enum.reject(&(&1.user_id != nil and &1.user_id == intake.requester_id))
      |> Enum.each(&PersonMail.tell(&1, :waiting, item))
    end

    if Application.get_env(:alternera, __MODULE__, [])[:async] == false,
      do: work.(),
      else: Task.start(work)

    :ok
  end

  # The people asked for a yes on `intake` who have not said it.
  defp asked(intake) do
    case Owners.asks(intake) do
      {:ok, asks} ->
        asks
        |> Enum.filter(&is_nil(&1.yes))
        |> Enum.map(& &1.decider_id)
        |> Enum.uniq()
        |> people(intake.tenant_id)

      {:error, error} ->
        Logger.error(
          "Request mail: reading who is asked on #{intake.id} failed: #{inspect(error)}"
        )

        []
    end
  end

  # The people with a part in a system the request names.
  defp parts(intake) do
    ids = for %{"id" => id} <- intake.systems || [], is_binary(id), do: id

    SystemRole
    |> Ash.Query.filter(external_system_id in ^ids and part in ^@told_when_done)
    |> Ash.Query.load(:person)
    |> Ash.read(actor: SystemActor.new(), tenant: intake.tenant_id)
    |> case do
      {:ok, roles} ->
        Enum.map(roles, & &1.person)

      {:error, error} ->
        Logger.error("Request mail: reading the people of #{intake.id} failed: #{inspect(error)}")
        []
    end
  end

  # The person in People who asked for it, when there is one.
  defp requester(%Intake{requester_id: nil}), do: nil

  defp requester(intake) do
    Person
    |> Ash.Query.filter(user_id == ^intake.requester_id)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: SystemActor.new(), tenant: intake.tenant_id)
    |> case do
      {:ok, person} ->
        person

      {:error, error} ->
        Logger.error("Request mail: reading who asked for #{intake.id} failed: #{inspect(error)}")
        nil
    end
  end

  defp requester_words(intake) do
    case Ash.load(intake, :requester, actor: SystemActor.new(), tenant: intake.tenant_id) do
      {:ok, %{requester: %{} = user}} -> user.name || to_string(user.email)
      _ -> "Someone"
    end
  end

  defp people([], _tenant_id), do: []

  defp people(ids, tenant_id) do
    Person
    |> Ash.Query.filter(id in ^ids)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, people} ->
        people

      {:error, error} ->
        Logger.error("Request mail: reading people #{inspect(ids)} failed: #{inspect(error)}")
        []
    end
  end

  @doc """
  Reminds each person of what has waited for them at least
  `PersonMail.reminder_days/0` days, unless they were reminded since
  (`PersonMail.remind/3`). Answers how many were reminded, by mail now or
  in the morning summary.
  """
  def send_reminders(now \\ DateTime.utc_now()) do
    before = DateTime.add(now, -PersonMail.reminder_days() * 86_400, :second)

    before
    |> waiting_since()
    |> Enum.count(fn {person, requests} ->
      PersonMail.remind(person, requests, before) in [:sent, :queued]
    end)
  end

  @doc """
  What has waited for someone since before `before`, in every tenant:
  `[{person, [request]}]`. A request waits for each person asked for a yes
  who has not said it (to its newest version that changed their decision)
  since the deciders were last asked (`decision_changed_at`).
  """
  @spec waiting_since(DateTime.t()) :: [{Person.t(), [Intake.t()]}]
  def waiting_since(before) do
    before
    |> tenants_waiting()
    |> Enum.flat_map(&waiting_in(&1, before))
    |> Enum.group_by(fn {person, _intake} -> person.id end)
    |> Enum.map(fn {_id, [{person, _} | _] = pairs} ->
      {person, Enum.map(pairs, &elem(&1, 1))}
    end)
  end

  defp tenants_waiting(before) do
    sql = """
    SELECT DISTINCT tenant_id FROM intakes
    WHERE status = ANY($1) AND decision_changed_at < $2
    """

    case Repo.query(sql, [Enum.map(@waiting, &to_string/1), before]) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)

      {:error, error} ->
        Logger.error(
          "Request mail: reading the tenants with waiting requests failed: #{inspect(error)}"
        )

        []
    end
  end

  defp waiting_in(tenant_id, before) do
    Intake
    |> Ash.Query.filter(status in ^@waiting and decision_changed_at < ^before)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, intakes} ->
        Enum.flat_map(intakes, fn intake -> Enum.map(waiting_for(intake), &{&1, intake}) end)

      {:error, error} ->
        Logger.error(
          "Request mail: reading the waiting requests of #{tenant_id} failed: #{inspect(error)}"
        )

        []
    end
  end

  defp waiting_for(intake),
    do: Enum.reject(asked(intake), &(&1.user_id != nil and &1.user_id == intake.requester_id))
end
