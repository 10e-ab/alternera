defmodule Alternera.Alerts.Mail do
  @moduledoc """
  Mail about an alert to the people told (plan 072 phase 8), with or
  without a login, as each chose (`Landscape.PersonMail`): an alert that
  opens on a system they decide about or look after (`:alert_decided`, and
  for someone a rule names), on one they are told about (`:alert_told`),
  and an alert that is over (`:alert_over`). Each goes at once, in the
  morning summary, or not by mail.

  It is gated: mail to a person other than the administrator is the
  licensed feature `:people_mail`, and needs the installation's mail on.
  Without either nothing is sent, and the alert's timeline says so once
  for the people who have no login (the others see it when they sign in).

  The inbound address of the first system the alert is about is the
  Reply-To when the installation receives mail, so that an answer lands in
  that system's conversation (`Conversations.Inbound`). Sending runs in a
  task after the alert is raised or ended, so a pipeline or the watcher
  never waits on SMTP (`config :alternera, Alternera.Alerts.Mail, async:
  false` sends inline, for tests). The result for each person is an event
  on the alert.
  """

  require Logger

  alias Alternera.Alerts.{About, Alert, AlertEvent}
  alias Alternera.Landscape.{ExternalSystem, People, PersonMail}
  alias Alternera.MailAddresses
  alias Alternera.SystemActor

  @doc "Mails the people in `told` (`Book.told_for/3`) that `alert` opened."
  def tell(%Alert{} = alert, told), do: run(alert, :opened, told)

  @doc "Mails the people the alert told that it is over."
  def over(%Alert{urgency: :low}), do: :ok
  def over(%Alert{} = alert), do: run(alert, :over, alert.told || [])

  defp run(alert, what, told) do
    case Enum.filter(told, &(&1["person_id"] && &1["how"] != "Not told")) do
      [] ->
        :ok

      people ->
        work = fn -> send_all(alert, what, people) end

        if Application.get_env(:alternera, __MODULE__, [])[:async] == false,
          do: work.(),
          else: Task.start(work)

        :ok
    end
  end

  defp send_all(alert, what, people) do
    case PersonMail.gate() do
      {:ok, settings} -> send_each(alert, what, people, settings)
      {:error, reason} -> not_mailed(alert, what, people, reason)
    end
  rescue
    error ->
      Logger.error(
        "Alert #{alert.id}: mailing the people told failed: #{Exception.message(error)}"
      )
  end

  # Said once, when the alert opens, of the people who have no login.
  defp not_mailed(alert, :opened, people, reason) do
    case Enum.filter(people, &(&1["how"] == "Mail")) do
      [] -> :ok
      by_mail -> event(alert, "Not mailed to #{names(by_mail)}: #{why(reason)}")
    end
  end

  defp not_mailed(_alert, :over, _people, _reason), do: :ok

  defp why(:not_licensed),
    do:
      "mail to people other than the administrator needs licensing. They see it when they sign in."

  defp why(:mail_off), do: "this installation sends no mail. They see it when they sign in."

  defp names(told), do: Enum.map_join(told, ", ", & &1["name"])

  defp send_each(alert, what, people, settings) do
    item = item(alert, reply_system(alert), what)

    no_address =
      for told <- people,
          result = send_one(alert, what, told, item, settings),
          result == :no_address,
          do: told["name"]

    if no_address != [],
      do: event(alert, "No mail address for #{Enum.join(no_address, ", ")}, so not mailed.")

    :ok
  end

  defp send_one(alert, what, told, item, settings) do
    case People.get(alert.tenant_id, SystemActor.new(), told["person_id"]) do
      {:ok, %{} = person} ->
        person
        |> PersonMail.tell(kind(what, told), item, settings: settings)
        |> record(alert, person)

      {:ok, nil} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Alert #{alert.id}: reading #{told["name"]} to mail failed: #{inspect(error)}"
        )

        event(alert, "The mail to #{told["name"]} could not be sent.")
    end
  end

  defp kind(:over, _told), do: :alert_over
  defp kind(:opened, %{"part" => "is_told"}), do: :alert_told
  defp kind(:opened, _told), do: :alert_decided

  defp record(:sent, alert, person), do: event(alert, "Mailed #{person.name} at #{person.email}.")

  defp record(:queued, alert, person),
    do: event(alert, "Kept for #{person.name}'s morning summary.")

  defp record({:not_sent, :no_address}, _alert, _person), do: :no_address

  defp record({:not_sent, :failed}, alert, person),
    do: event(alert, "The mail to #{person.name} could not be sent.")

  defp record(_result, _alert, _person), do: :ok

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

  @doc false
  def item(alert, system, what) do
    reply_to = system && MailAddresses.for_system(alert.tenant_id, system)

    %{
      subject: subject(alert, what),
      text: text(alert, system, reply_to, what),
      path: system && "/guest/systems/#{system.key}",
      reply_to: reply_to
    }
  end

  defp subject(alert, :opened),
    do: "Alert ALR-#{alert.number} about #{About.words(alert.about)}: #{alert.title}"

  defp subject(alert, :over),
    do: "Over: alert ALR-#{alert.number} about #{About.words(alert.about)}: #{alert.title}"

  defp text(alert, system, reply_to, what) do
    [
      what == :over && "It is over#{if alert.ended_how, do: ": #{alert.ended_how}", else: "."}",
      what == :opened && alert.summary,
      what == :opened && alert.closes_when && "It closes when: #{alert.closes_when}",
      "You are told because of your part in #{About.words(alert.about)}.",
      reply_to &&
        "Reply to this mail and your answer goes to #{system.name}'s conversation in Alternera."
    ]
    |> Enum.reject(&(&1 in [nil, false, ""]))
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
