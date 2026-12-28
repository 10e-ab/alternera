defmodule Alternera.Work.ChangedNotifier do
  @moduledoc """
  Announces a change of a request's task, or of its comments, recorded time
  or pipeline changes, to the request's open pages (`Intakes.LiveChanges`).
  """

  use Ash.Notifier

  require Logger

  alias Alternera.Intakes.LiveChanges
  alias Alternera.Work.Task

  @impl true
  def notify(%{resource: Task, data: now, changeset: changeset} = notification) do
    # A task moved to another request is gone from the one it was on.
    before = Map.get(changeset.data, :intake_id)

    if before not in [nil, now.intake_id],
      do: LiveChanges.announce(before, [:tasks], notification)

    LiveChanges.announce(now.intake_id, [:tasks], notification)
  end

  # An import writes a task's entries with the task, which is announced.
  def notify(%{action: %{name: :import}}), do: :ok

  # The task is loaded by its relationship: named here, `Task` would be in a
  # compile-time cycle with the notifier it lists.
  def notify(%{data: %{task_id: task_id, tenant_id: tenant_id} = entry} = notification) do
    case Ash.load(entry, :task, tenant: tenant_id, authorize?: false) do
      {:ok, %{task: %{intake_id: id}}} ->
        LiveChanges.announce(id, [:tasks], notification)

      {:ok, %{task: nil}} ->
        :ok

      {:error, error} ->
        Logger.error("Work: the request of task #{task_id} was not read: #{inspect(error)}")
    end
  end
end
