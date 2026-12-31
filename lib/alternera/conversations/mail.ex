defmodule Alternera.Conversations.Mail do
  @moduledoc """
  Mail to the people in a conversation that someone wrote in it, as each
  chose (`Landscape.PersonMail`, `:conversation`).

  The people in a conversation are:

    * on a system: those who decide about it or look after it (who see its
      conversation);
    * on a request: those who decide about or look after a system it
      names, and the person who asked for it, while their login is in the
      tenant;
    * on either: everyone in People who wrote in it before and still
      belongs: a member of the tenant, or someone with any part in the
      system (in a system the request names). Whoever lost their part hears
      no more of it;
    * on a comment on a task: also the person the task is given to, whom
      the caller names (`written/2`'s `tell`, ids in People), since a
      conversation knows nothing of tasks; `about` names the task.

  A mail about what a member wrote down in someone else's name, or
  forwarded, says so, and names the member first. Mails at once are limited
  an hour, for the writer and for each address (`MailLimits`); past a limit
  a mail waits for the person's morning summary.

  The one who wrote it is never told; a conversation about a person tells
  nobody. `Changes.MailPeople` calls `written/1` after a message is
  committed; the mail runs in a task (`config :alternera,
  Alternera.Conversations.Mail, async: false` sends inline, for tests).
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.{GuestLogins, UserTenantMembership}
  alias Alternera.Conversations.{MailLimits, Message}
  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.{ExternalSystem, Person, PersonMail, SystemRole}
  alias Alternera.MailAddresses
  alias Alternera.SystemActor

  @in_it [:decides, :looks_after]

  @doc """
  Tells the people in the conversation of `message` that it was written;
  `extra` may name more people in People to tell (`tell`) and what in
  the conversation it is about (`about`, put before its subject), or say
  that nobody is to be told (`nobody`: a mail no person wrote, whose answer
  by another automatic mailbox would come back here). For a mail that
  arrived, `from` is the address that sent it and `from_user_id` the
  member's with that address: they are not told, and it counts for them.
  """
  def written(message, extra \\ %{})

  def written(%Message{} = message, %{nobody: true}) do
    Logger.info("Conversation mail: nobody told of message #{message.id}: no person wrote it")
    :ok
  end

  def written(%Message{} = message, extra) do
    if message.system_id || message.intake_id do
      work = fn -> tell(message, extra) end

      if Application.get_env(:alternera, __MODULE__, [])[:async] == false,
        do: work.(),
        else: Task.start(work)
    end

    :ok
  end

  defp tell(message, extra) do
    with {:ok, about, path, reply_to, people, system_ids} <- subject(message),
         {:ok, settings} <- PersonMail.gate() do
      item = %{
        subject: "#{headline(message)}#{extra[:about]}#{about}",
        text: excerpt(message.body),
        path: path,
        about: if(message.system_id, do: :system, else: :request),
        reply_to: reply_to,
        # Their photo goes inline in a mail at once (`PersonMail`), when
        # they wrote it themselves.
        from_person_id: if(own_word?(message), do: message.author_person_id)
      }

      people
      |> Kernel.++(writers(message, system_ids))
      |> Kernel.++(also(message.tenant_id, List.wrap(extra[:tell])))
      |> Enum.uniq_by(& &1.id)
      |> Enum.reject(&(author?(&1, message) or sender?(&1, extra)))
      |> Enum.each(&tell_one(&1, item, writer(message, extra), settings))
    else
      :none ->
        :ok

      {:error, reason} ->
        Logger.info("Conversation mail: nobody told of message #{message.id}: #{reason}")
    end
  rescue
    error ->
      Logger.error("Conversation mail: message #{message.id} failed: #{Exception.message(error)}")
  end

  # A person's address counts only for a mail that would go at once.
  defp tell_one(%Person{email: email} = person, item, writer, settings)
       when is_binary(email) and email != "" do
    if PersonMail.timing(person, :conversation, item.about) == :at_once,
      do: tell_at_once(person, item, writer, settings),
      else: PersonMail.tell(person, :conversation, item, settings: settings)
  end

  defp tell_one(person, item, _writer, settings),
    do: PersonMail.tell(person, :conversation, item, settings: settings)

  defp tell_at_once(person, item, writer, settings) do
    case MailLimits.take(told_by_writer: writer, told_to_address: person.email) do
      {:ok, taken} ->
        result = PersonMail.tell(person, :conversation, item, settings: settings)
        if result != :sent, do: MailLimits.give_back(taken)

      {:error, limit} ->
        Logger.warning(
          "Conversation mail: one to #{person.id} waits for their summary: #{limit} reached"
        )

        PersonMail.tell(person, :conversation, item, settings: settings, at_once?: false)
    end
  end

  # An address or a name is somebody only in its own tenant. Of a mail that
  # arrived only the sending address is sure, not the name beside it nor an
  # author its text names.
  defp writer(message, %{from: from}) when is_binary(from), do: "#{message.tenant_id} #{from}"

  defp writer(message, _extra) do
    message.author_user_id || message.author_person_id ||
      "#{message.tenant_id} #{message.author_name}"
  end

  defp subject(%Message{system_id: id, tenant_id: tenant_id}) when is_binary(id) do
    case Ash.get(ExternalSystem, id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, system} ->
        {:ok, system.name, "/guest/systems/#{system.key}",
         MailAddresses.for_system(tenant_id, system), parts(tenant_id, [id]), [id]}

      {:error, error} ->
        Logger.error("Conversation mail: reading system #{id} failed: #{inspect(error)}")
        :none
    end
  end

  defp subject(%Message{intake_id: id, tenant_id: tenant_id}) when is_binary(id) do
    case Ash.get(Intake, id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, intake} ->
        ids = for %{"id" => id} <- intake.systems || [], is_binary(id), do: id

        {:ok, "the request #{intake.title}", "/guest/requests/#{intake.id}",
         MailAddresses.for_request(tenant_id, intake),
         parts(tenant_id, ids) ++ requester(tenant_id, intake), ids}

      {:error, error} ->
        Logger.error("Conversation mail: reading request #{id} failed: #{inspect(error)}")
        :none
    end
  end

  defp parts(_tenant_id, []), do: []

  defp parts(tenant_id, ids) do
    SystemRole
    |> Ash.Query.filter(external_system_id in ^ids and part in ^@in_it)
    |> Ash.Query.load(:person)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, roles} ->
        Enum.map(roles, & &1.person)

      {:error, error} ->
        Logger.error(
          "Conversation mail: reading the people of #{inspect(ids)} failed: #{inspect(error)}"
        )

        []
    end
  end

  defp requester(_tenant_id, %Intake{requester_id: nil}), do: []

  defp requester(tenant_id, intake) do
    people = read_people(tenant_id, Ash.Query.filter(Person, user_id == ^intake.requester_id))
    members = members(people, tenant_id)
    Enum.filter(people, &(MapSet.member?(members, &1.user_id) or guest?(&1)))
  end

  # Everyone in People who wrote in the conversation before and still
  # belongs in it.
  defp writers(message, system_ids) do
    query =
      if message.system_id,
        do: Ash.Query.filter(Message, system_id == ^message.system_id),
        else: Ash.Query.filter(Message, intake_id == ^message.intake_id)

    query
    |> Ash.Query.filter(not is_nil(author_person_id))
    |> Ash.Query.select([:author_person_id])
    |> Ash.read(actor: SystemActor.new(), tenant: message.tenant_id)
    |> case do
      {:ok, messages} ->
        ids = messages |> Enum.map(& &1.author_person_id) |> Enum.uniq()

        message.tenant_id
        |> read_people(Ash.Query.filter(Person, id in ^ids))
        |> still_in(message.tenant_id, system_ids)

      {:error, error} ->
        Logger.error(
          "Conversation mail: reading who wrote before #{message.id} failed: #{inspect(error)}"
        )

        []
    end
  end

  defp still_in([], _tenant_id, _system_ids), do: []

  defp still_in(people, tenant_id, system_ids) do
    with_part = with_part(people, tenant_id, system_ids)
    # A guest's login says no more than their parts do.
    members = members(people, tenant_id)

    Enum.filter(
      people,
      &(MapSet.member?(with_part, &1.id) or MapSet.member?(members, &1.user_id))
    )
  end

  defp with_part(people, tenant_id, system_ids) do
    ids = Enum.map(people, & &1.id)

    SystemRole
    |> Ash.Query.filter(external_system_id in ^system_ids and person_id in ^ids)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> ids_of(:person_id)
  end

  # The logins of the people who are members. A guest's is not among them:
  # reads of memberships leave guests out.
  defp members(people, tenant_id) do
    ids = for %{user_id: id} when is_binary(id) <- people, do: id

    UserTenantMembership
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and user_id in ^ids and disabled == false and user.disabled == false
    )
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> ids_of(:user_id)
  end

  defp guest?(person) do
    case GuestLogins.guest_memberships(person.user_id) do
      {:ok, memberships} -> Enum.any?(memberships, &(&1.tenant_id == person.tenant_id))
      # Logged by `GuestLogins`.
      {:error, _error} -> false
    end
  end

  defp ids_of({:ok, rows}, field), do: MapSet.new(rows, &Map.fetch!(&1, field))

  defp ids_of({:error, error}, field) do
    Logger.error(
      "Conversation mail: reading who still belongs (#{field}) failed: #{inspect(error)}"
    )

    MapSet.new()
  end

  defp also(_tenant_id, []), do: []

  defp also(tenant_id, ids), do: read_people(tenant_id, Ash.Query.filter(Person, id in ^ids))

  defp read_people(tenant_id, query) do
    case Ash.read(query, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, people} ->
        people

      {:error, error} ->
        Logger.error("Conversation mail: reading people failed: #{inspect(error)}")
        []
    end
  end

  defp author?(person, message) do
    person.id == message.author_person_id or
      (person.user_id != nil and person.user_id == message.author_user_id)
  end

  # Who did what, the one who did it first: a name someone else typed is
  # never given as the writer's.
  defp headline(%Message{recorded_by: by} = message) when is_binary(by) and by != "",
    do: "#{by} wrote down what #{who(message)} said about "

  defp headline(%Message{forwarded_by: by} = message) when is_binary(by) and by != "",
    do: "#{by} forwarded what #{who(message)} wrote about "

  defp headline(%Message{kind: :not_working} = message),
    do: "#{who(message)} says it doesn't work: "

  defp headline(message), do: "#{who(message)} wrote about "

  defp own_word?(message),
    do: message.recorded_by in [nil, ""] and message.forwarded_by in [nil, ""]

  # Who forwarded a mail is not its author, and knows of it.
  defp sender?(person, %{from: from} = extra) when is_binary(from) do
    String.downcase(person.email || "") == from or
      (person.user_id != nil and person.user_id == extra[:from_user_id])
  end

  defp sender?(_person, _extra), do: false

  defp who(%Message{author_name: name}) when is_binary(name) and name != "", do: name
  defp who(_message), do: "Someone"

  defp excerpt(nil), do: nil

  defp excerpt(body) do
    if String.length(body) > 600, do: String.slice(body, 0, 600) <> "…", else: body
  end
end
