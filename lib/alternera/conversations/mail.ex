defmodule Alternera.Conversations.Mail do
  @moduledoc """
  Mail to the people in a conversation that someone wrote in it, as each
  chose (`Landscape.PersonMail`, `:conversation`).

  The people in a conversation are:

    * on a system: those who decide about it or look after it (who see its
      conversation);
    * on a request: those who decide about or look after a system it
      names, and the person who asked for it;
    * on either: everyone in People who wrote in it before;
    * on a comment on a task: also the person the task is given to, whom
      the caller names (`written/2`'s `tell`, ids in People), since a
      conversation knows nothing of tasks; `about` names the task.

  The one who wrote it is never told; a conversation about a person tells
  nobody. `Changes.MailPeople` calls `written/1` after a message is
  committed; the mail runs in a task (`config :alternera,
  Alternera.Conversations.Mail, async: false` sends inline, for tests).
  """

  require Ash.Query
  require Logger

  alias Alternera.Conversations.Message
  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.{ExternalSystem, Person, PersonMail, SystemRole}
  alias Alternera.MailAddresses
  alias Alternera.SystemActor

  @in_it [:decides, :looks_after]

  @doc """
  Tells the people in the conversation of `message` that it was written;
  `extra` may name more people in People to tell (`tell`) and what in
  the conversation it is about (`about`, put before its subject).
  """
  def written(%Message{} = message, extra \\ %{}) do
    if message.system_id || message.intake_id do
      work = fn -> tell(message, extra) end

      if Application.get_env(:alternera, __MODULE__, [])[:async] == false,
        do: work.(),
        else: Task.start(work)
    end

    :ok
  end

  defp tell(message, extra) do
    case subject(message) do
      {:ok, about, path, reply_to, people} ->
        item = %{
          subject: "#{who(message)} wrote about #{extra[:about]}#{about}",
          text: excerpt(message.body),
          path: path,
          about: if(message.system_id, do: :system, else: :request),
          reply_to: reply_to,
          # Their photo goes inline in a mail at once (`PersonMail`).
          from_person_id: message.author_person_id
        }

        people
        |> Kernel.++(writers(message))
        |> Kernel.++(also(message.tenant_id, List.wrap(extra[:tell])))
        |> Enum.uniq_by(& &1.id)
        |> Enum.reject(&author?(&1, message))
        |> Enum.each(&PersonMail.tell(&1, :conversation, item))

      :none ->
        :ok
    end
  rescue
    error ->
      Logger.error("Conversation mail: message #{message.id} failed: #{Exception.message(error)}")
  end

  defp subject(%Message{system_id: id, tenant_id: tenant_id}) when is_binary(id) do
    case Ash.get(ExternalSystem, id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, system} ->
        {:ok, system.name, "/guest/systems/#{system.key}",
         MailAddresses.for_system(tenant_id, system), parts(tenant_id, [id])}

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
         parts(tenant_id, ids) ++ requester(tenant_id, intake)}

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
    read_people(tenant_id, Ash.Query.filter(Person, user_id == ^intake.requester_id))
  end

  # Everyone in People who wrote in the conversation before.
  defp writers(message) do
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
        read_people(message.tenant_id, Ash.Query.filter(Person, id in ^ids))

      {:error, error} ->
        Logger.error(
          "Conversation mail: reading who wrote before #{message.id} failed: #{inspect(error)}"
        )

        []
    end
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

  defp who(%Message{author_name: name}) when is_binary(name) and name != "", do: name
  defp who(_message), do: "Someone"

  defp excerpt(nil), do: nil

  defp excerpt(body) do
    if String.length(body) > 600, do: String.slice(body, 0, 600) <> "…", else: body
  end
end
