defmodule Alternera.Workers.MorningMailWorker do
  @moduledoc """
  The morning's mail to the people in People (`Landscape.PersonMail`): at
  07:00 on a working day, Monday to Friday, in the mail time zone
  (`config :alternera, :mail_time_zone`, `ALTERNERA_MAIL_TIME_ZONE`, UTC
  when unset), first the reminders of what has waited three days
  (`Intakes.Mail.send_reminders/1`), then each person's summary of what
  they take in it (`PersonMail.send_summaries/0`).

  The cron runs it every hour, so that the zone decides the hour; outside
  07:00 on a working day it only deletes the counts of the hourly mail
  limits that are over an hour old (`Conversations.MailLimits`). Running twice in the hour sends
  nothing twice: a summary marks what it held sent, and a reminder waits
  three days.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 3000, states: :incomplete]

  require Logger

  alias Alternera.Conversations.MailLimits
  alias Alternera.Intakes
  alias Alternera.Landscape.PersonMail

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    MailLimits.prune()
    now = DateTime.utc_now()

    if args["now"] == true or PersonMail.morning?(now) do
      reminders = Intakes.Mail.send_reminders(now)
      summaries = PersonMail.send_summaries()

      Logger.info(
        "Morning mail: #{reminders} reminded, #{summaries} summaries sent (#{PersonMail.time_zone()})"
      )
    end

    :ok
  end
end
