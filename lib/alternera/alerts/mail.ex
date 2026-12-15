defmodule Alternera.Alerts.Mail do
  @moduledoc """
  Mail about an alert to the people told who have no login (plan 072
  phase 8). It is gated: mail to a person other than the administrator is
  the licensed feature `:people_mail`. Without it nothing is sent and the
  alert's timeline says so once.

  Each mail is sent through `Alternera.Email` (the installation's SMTP
  settings), from the installation's sender, with the inbound address of
  the first system the alert is about as Reply-To when the installation
  receives mail, so that an answer lands in that system's conversation
  (`Conversations.Inbound`).
  Sending runs in a task after the alert is raised, so a pipeline or the
  watcher never waits on SMTP (`config :alternera, Alternera.Alerts.Mail,
  async: false` sends inline, for tests). The result for each person is an
  event on the alert.
  """

  require Logger

  import Swoosh.Email

  alias Alternera.Alerts.{About, Alert, AlertEvent}
  alias Alternera.{Email, Licensing, MailAddresses, SystemActor, SystemSettings}
  alias Alternera.Landscape.{ExternalSystem, People}

  @doc "Sends the mail for `alert` to the people in `told` who are told by mail."
  def tell(%Alert{} = alert, told) do
    case Enum.filter(told, &(&1["how"] == "Mail")) do
      [] ->
        :ok

      by_mail ->
        work = fn -> send_all(alert, reply_system(alert), by_mail) end

        if Application.get_env(:alternera, __MODULE__, [])[:async] == false,
          do: work.(),
          else: Task.start(work)

        :ok
    end
  end

  defp send_all(alert, system, by_mail) do
    settings = Licensing.feature_enabled?(:people_mail) && SystemSettings.email()

    if settings && not mail_set_up?(settings) do
      names = Enum.map_join(by_mail, ", ", & &1["name"])

      event(
        alert,
        "Not mailed to #{names}: this installation sends no mail. They see it when they sign in."
      )
    else
      send_licensed(alert, system, by_mail, settings)
    end
  end

  # The first system the alert is about, whose conversation an answer goes to.
  defp reply_system(alert) do
    case About.first_system_id(alert.about) do
      nil ->
        nil

      id ->
        case Ash.get(ExternalSystem, id, actor: SystemActor.new(), tenant: alert.tenant_id) do
          {:ok, system} ->
            system

          {:error, error} ->
            Logger.error(
              "Alert #{alert.id}: reading system #{id} for its mail failed: #{inspect(error)}"
            )

            nil
        end
    end
  end

  # Mail on, and a sender address to send it from.
  defp mail_set_up?(settings) do
    SystemSettings.email_enabled?(settings) and
      match?({_name, address} when is_binary(address) and address != "", Email.sender(settings))
  end

  defp send_licensed(alert, system, by_mail, settings) do
    if settings do
      case by_mail
           |> Enum.map(&send_one(alert, system, &1, settings))
           |> Enum.reject(&(&1 == :ok)) do
        [] -> :ok
        names -> event(alert, "No mail address for #{Enum.join(names, ", ")}, so not mailed.")
      end
    else
      names = Enum.map_join(by_mail, ", ", & &1["name"])

      event(
        alert,
        "Not mailed to #{names}: mail to people other than the administrator needs licensing. They see it when they sign in."
      )
    end
  rescue
    error ->
      Logger.error(
        "Alert #{alert.id}: mailing the people told failed: #{Exception.message(error)}"
      )
  end

  defp send_one(alert, system, told, settings) do
    with {:ok, %{email: email} = person} when is_binary(email) and email != "" <-
           People.get(alert.tenant_id, SystemActor.new(), told["person_id"]),
         {sender_name, sender_address} <- Email.sender(settings),
         mail = build(alert, system, person, {sender_name, sender_address}),
         {:ok, _} <- Email.deliver(mail, settings) do
      event(alert, "Mailed #{person.name} at #{email}.")
      :ok
    else
      {:ok, person} ->
        person.name

      {:error, reason} ->
        Logger.error("Alert #{alert.id}: mailing #{told["name"]} failed: #{inspect(reason)}")
        event(alert, "The mail to #{told["name"]} could not be sent.")
        :ok
    end
  end

  @doc false
  def build(alert, system, person, from) do
    reply_to = system && MailAddresses.for_system(alert.tenant_id, system)

    new()
    |> from(from)
    |> to({person.name, person.email})
    |> subject("Alert ALR-#{alert.number} about #{About.words(alert.about)}: #{alert.title}")
    |> text_body(body(alert, system, reply_to))
    |> then(&if(reply_to, do: reply_to(&1, reply_to), else: &1))
  end

  defp body(alert, system, reply_to) do
    [
      "#{alert.title}",
      alert.summary,
      "About: #{About.words(alert.about)}",
      alert.closes_when && "It closes when: #{alert.closes_when}",
      "You are told because of your part in #{About.words(alert.about)}.",
      reply_to &&
        "Reply to this mail and your answer goes to #{system.name}'s conversation in Alternera."
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp event(alert, text) do
    AlertEvent
    |> Ash.Changeset.for_create(
      :add,
      %{alert_id: alert.id, kind: :told, text: text, at: DateTime.utc_now()},
      actor: SystemActor.new(),
      tenant: alert.tenant_id
    )
    |> Ash.create()
    |> case do
      {:ok, _} ->
        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
          "alerts:" <> alert.tenant_id,
          {:alert, alert.id}
        )

      {:error, error} ->
        Logger.error("Alert #{alert.id}: recording a mail event failed: #{inspect(error)}")
    end
  end
end
