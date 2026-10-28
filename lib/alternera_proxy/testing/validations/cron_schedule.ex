defmodule AlterneraProxy.Testing.Validations.CronSchedule do
  @moduledoc """
  A `cron_schedule` that `Crontab` parses, as the schedulers read it
  (spec 067, `Testing.PipelineTestSchedule`). An absent value is left to
  `allow_nil?`.
  """

  use Ash.Resource.Validation

  alias Crontab.CronExpression.Parser

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :cron_schedule) do
      nil ->
        :ok

      cron ->
        case Parser.parse(cron) do
          {:ok, _expression} ->
            :ok

          {:error, reason} ->
            {:error, field: :cron_schedule, message: "is not a cron expression: #{reason}"}
        end
    end
  end
end
