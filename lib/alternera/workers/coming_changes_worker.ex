defmodule Alternera.Workers.ComingChangesWorker do
  @moduledoc """
  Makes the coming changes of requests current on their day
  (`Intakes.Versions.apply_due/1`): each becomes the next version of its
  request, and the builders get their task `Versions.ahead_days/0` days
  before a change that is still coming.

  The cron runs it every hour, so a change dated today becomes current
  within the hour after midnight UTC; running twice does nothing twice,
  since a change made current is no longer coming and a task ahead is made
  once (`IntakeVersion.task_made`).
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 3000, states: :incomplete]

  require Logger

  alias Alternera.Intakes.Versions

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case Versions.apply_due(Date.utc_today()) do
      0 -> :ok
      count -> Logger.info("Requests: #{count} coming changes made current")
    end

    :ok
  end
end
