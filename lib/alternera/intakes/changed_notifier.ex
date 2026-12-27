defmodule Alternera.Intakes.ChangedNotifier do
  @moduledoc """
  Announces a change of a request, its links and its history to the
  request's open pages (`Intakes.LiveChanges`).
  """

  use Ash.Notifier

  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.LiveChanges

  @impl true
  def notify(%{resource: Intake, action: %{type: :update}, data: now} = notification),
    do:
      LiveChanges.announce(
        now.id,
        LiveChanges.parts(notification.changeset.data, now),
        notification
      )

  def notify(%{resource: Intake, data: %{id: id}} = notification),
    do: LiveChanges.announce(id, [], notification)

  def notify(%{resource: IntakeLink, data: %{intake_id: id}} = notification),
    do: LiveChanges.announce(id, [:links], notification)

  # An entry of the history, or a change waiting for its day.
  def notify(%{data: %{intake_id: id}} = notification),
    do: LiveChanges.announce(id, [:history], notification)
end
