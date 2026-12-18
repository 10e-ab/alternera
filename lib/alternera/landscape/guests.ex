defmodule Alternera.Landscape.Guests do
  @moduledoc """
  A person's login as a guest (plan 072 phase 9), from the person's side:
  the invitation's text drafted from their parts, inviting them (which
  ties the person to the guest's user), sending the invitation again, and
  taking the login away (which unties them; their parts and what they
  wrote stay).

  The login itself, its user, its mail and its checks are
  `Alternera.Accounts.GuestLogins`.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.{GuestLogin, GuestLogins}
  alias Alternera.Landscape.{People, Person, PersonMail}

  @order [:decides, :looks_after, :is_told, :outside_contact]

  @doc """
  The invitation for `person`, drafted from their parts: `%{subject, text,
  finds}`. The admin changes anything before it is sent.
  """
  @spec draft(Person.t(), struct()) :: %{
          subject: String.t(),
          text: String.t(),
          finds: [String.t()]
        }
  def draft(%Person{} = person, actor) do
    first = person.name |> String.split() |> List.first() || person.name
    by_part = parts(person)

    {main, systems} =
      Enum.find(by_part, {nil, []}, fn {part, _} -> part in [:decides, :looks_after, :is_told] end)

    names = and_list(Enum.map(systems, & &1.name))
    reason = reason(main, names, length(systems) == 1)

    %{
      subject:
        "#{name_of(actor)} has given you a view " <>
          if(names == "", do: "in Alternera", else: "of #{names}"),
      text: "Hi #{first}, #{reason} You can keep answering by mail if you prefer.",
      finds: finds(by_part)
    }
  end

  defp reason(nil, _names, _one?),
    do:
      "I have given you a view in Alternera, where you can ask for an integration and follow your requests."

  defp reason(part, names, one?) do
    {it, is} = if one?, do: {"it", "it is"}, else: {"them", "they are"}
    view = "so I have given you a view of #{it} in Alternera"

    case part do
      :decides ->
        "you decide about #{names}, #{view}: how #{is} doing, what is being built against #{it}, and what is waiting for your yes."

      :looks_after ->
        "you look after #{names}, #{view}: how #{is} doing, #{if one?, do: "its", else: "their"} alerts and what is being built against #{it}."

      :is_told ->
        "you are told about #{names}, #{view}: #{if one?, do: "its page and its alerts", else: "their pages and their alerts"}."
    end
  end

  @doc """
  Invites `person` with what the admin settled: `email`, `sign_in_with`,
  `text`. Without mail, also the invitation's address to pass on.
  """
  @spec invite(Person.t(), struct(), map()) ::
          {:ok, GuestLogin.t()} | {:ok, GuestLogin.t(), String.t()} | {:error, String.t()}
  def invite(%Person{} = person, actor, params) do
    draft = draft(person, actor)

    invitation = %{
      person_id: person.id,
      name: person.name,
      email: params["email"] || person.email,
      sign_in_with: if(params["sign_in_with"] == "password", do: :password, else: :link),
      text: text(params["text"], draft.text),
      subject: draft.subject,
      finds: draft.finds
    }

    with {:ok, login, url} <- passed(GuestLogins.invite(person.tenant_id, actor, invitation)),
         {:ok, _person} <- tie(person, actor, login.user_id) do
      if url, do: {:ok, login, url}, else: {:ok, login}
    end
  end

  @doc "Sends the invitation of `login` again, as it was written."
  @spec send_again(Person.t(), GuestLogin.t(), struct()) ::
          {:ok, GuestLogin.t()} | {:ok, GuestLogin.t(), String.t()} | {:error, String.t()}
  def send_again(%Person{} = person, %GuestLogin{} = login, actor) do
    draft = draft(person, actor)

    GuestLogins.send_again(login, actor, %{
      person_id: person.id,
      name: person.name,
      email: person.email,
      sign_in_with: login.sign_in_with,
      text: login.invitation_text || draft.text,
      subject: draft.subject,
      finds: draft.finds
    })
  end

  defp passed({:ok, login}), do: {:ok, login, nil}
  defp passed(other), do: other

  @doc "Withdraws the invitation or takes the login away; the person keeps their parts."
  @spec take_away(Person.t(), GuestLogin.t(), struct()) :: :ok | {:error, String.t()}
  def take_away(%Person{} = person, %GuestLogin{} = login, actor) do
    with :ok <- GuestLogins.take_away(login, actor),
         {:ok, _person} <- tie(person, actor, nil) do
      # Mailed whatever they chose: the person is told their way in is gone.
      PersonMail.always_later(person, %{
        subject: "Your login to Alternera was taken away",
        text:
          "You can no longer sign in. Mail about your systems still reaches you as you chose. Ask whoever invited you if this is a mistake."
      })

      :ok
    end
  end

  @doc "The invitation mail as it would be sent, for \"See the mail\"."
  @spec mail(Person.t(), GuestLogin.t() | nil, struct()) :: Swoosh.Email.t()
  def mail(%Person{} = person, login, actor) do
    draft = draft(person, actor)

    GuestLogins.invitation_mail(
      actor,
      %{
        person_id: person.id,
        name: person.name,
        email: person.email || "",
        sign_in_with: (login && login.sign_in_with) || :link,
        text: (login && login.invitation_text) || draft.text,
        subject: draft.subject,
        finds: draft.finds
      },
      "(the link in the mail)"
    )
  end

  @doc """
  The person a guest login is for, with their parts and systems, read as
  the system: the guest has no membership to read it with.
  """
  @spec person_of(GuestLogin.t()) :: {:ok, Person.t()} | {:error, term()}
  def person_of(%GuestLogin{} = login) do
    Person
    |> Ash.Query.filter(id == ^login.person_id and tenant_id == ^login.tenant_id)
    |> Ash.Query.load(roles: [external_system: :endpoints])
    |> Ash.read_one(actor: Alternera.SystemActor.new(), tenant: login.tenant_id)
    |> case do
      {:ok, %Person{} = person} ->
        {:ok, person}

      {:ok, nil} ->
        Logger.warning("Guests: login #{login.id} names no person")
        {:error, :not_found}

      {:error, error} ->
        Logger.error("Guests: reading the person of login #{login.id} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  What the guest settled when they opened the invitation, on the person:
  the name others see, and what they are told by mail (`mail_choices/2`).
  """
  @spec settle(Person.t(), map()) :: {:ok, Person.t()} | {:error, String.t()}
  def settle(%Person{} = person, params) do
    name = String.trim(params["name"] || "")

    attrs =
      person
      |> mail_choices(params)
      |> then(&if(name == "", do: &1, else: Map.put(&1, :name, name)))

    case People.update(person, Alternera.SystemActor.new(), attrs) do
      {:ok, person} ->
        {:ok, person}

      {:error, error} ->
        Logger.warning("Guests: settling #{person.id} refused: #{inspect(error)}")
        {:error, People.refusal(error)}
    end
  end

  @alerts [:mail_alert_decided, :mail_alert_told, :mail_alert_over]
  @alert_defaults %{
    mail_alert_decided: :at_once,
    mail_alert_told: :summary,
    mail_alert_over: :summary
  }

  @doc """
  The three choices the welcome page offers, from what the admin chose for
  the person: `"alerts"` (any alert mail), `"waiting"` (what waits for their
  yes or answer) and `"summary"` (anything in the morning summary), each
  `"true"` or `"false"`.
  """
  def welcome_choices(%Person{} = person) do
    timings = Map.take(person, Person.mail_fields() -- [:mail_reminder])

    %{
      "alerts" => to_string(Enum.any?(@alerts, &(Map.fetch!(person, &1) != :off))),
      "waiting" => to_string(person.mail_waiting != :off),
      "summary" => to_string(Enum.any?(timings, fn {_, timing} -> timing == :summary end))
    }
  end

  @doc """
  The person's mail settings after the welcome page's three choices: an
  unticked one turns its mail off (the summary: everything that would go in
  it), a ticked one keeps what the admin chose, or gives the usual when it
  was off.
  """
  def mail_choices(%Person{} = person, params) do
    current = Map.take(person, Person.mail_fields())

    current
    |> then(fn attrs ->
      cond do
        params["alerts"] != "true" -> Map.merge(attrs, Map.new(@alerts, &{&1, :off}))
        Enum.all?(@alerts, &(attrs[&1] == :off)) -> Map.merge(attrs, @alert_defaults)
        true -> attrs
      end
    end)
    |> then(fn attrs ->
      cond do
        params["waiting"] != "true" -> %{attrs | mail_waiting: :off}
        attrs.mail_waiting == :off -> %{attrs | mail_waiting: :at_once}
        true -> attrs
      end
    end)
    |> then(fn attrs ->
      if params["summary"] == "true",
        do: attrs,
        else:
          Map.new(attrs, fn {key, value} ->
            {key, if(value == :summary, do: :off, else: value)}
          end)
    end)
  end

  # The person's systems by part, in the order the parts weigh.
  defp parts(person) do
    person.roles
    |> Enum.group_by(& &1.part, & &1.external_system)
    |> Enum.sort_by(fn {part, _} -> Enum.find_index(@order, &(&1 == part)) || 9 end)
    |> Enum.map(fn {part, systems} -> {part, Enum.sort_by(systems, & &1.name)} end)
  end

  defp finds(by_part) do
    Enum.flat_map(by_part, fn
      {:outside_contact, _} -> []
      {part, systems} -> ["#{and_list(Enum.map(systems, & &1.name))}, which you #{verb(part)}"]
    end)
  end

  defp verb(:decides), do: "decide about"
  defp verb(:looks_after), do: "look after"
  defp verb(:is_told), do: "are told about"

  defp and_list([]), do: ""
  defp and_list([one]), do: one
  defp and_list(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  defp text(text, draft) when is_binary(text) do
    if String.trim(text) == "", do: draft, else: String.trim(text)
  end

  defp text(_text, draft), do: draft

  defp tie(person, actor, user_id) do
    case People.update(person, actor, %{user_id: user_id}) do
      {:ok, person} ->
        {:ok, person}

      {:error, error} ->
        Logger.error(
          "Guests: tying #{person.id} to user #{inspect(user_id)} failed: #{inspect(error)}"
        )

        {:error, "The login was made, but the person could not be tied to it."}
    end
  end

  defp name_of(%{name: name}) when is_binary(name) and name != "", do: name
  defp name_of(%{email: email}), do: to_string(email)
end
