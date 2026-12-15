defmodule Alternera.Work.Changes.StampState do
  @moduledoc """
  Stamps `started_at` the first time a task leaves `:not_started`, and
  `done_at` when it becomes `:done` (cleared when it is opened again).
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    state = Ash.Changeset.get_attribute(changeset, :state)
    now = DateTime.utc_now()

    changeset =
      if state != :not_started and is_nil(changeset.data.started_at),
        do: Ash.Changeset.force_change_attribute(changeset, :started_at, now),
        else: changeset

    case state do
      :done when is_nil(changeset.data.done_at) ->
        Ash.Changeset.force_change_attribute(changeset, :done_at, now)

      :done ->
        changeset

      _ ->
        Ash.Changeset.force_change_attribute(changeset, :done_at, nil)
    end
  end
end
