defmodule Alternera.Work.Changes.BringRequestUp do
  @moduledoc """
  A task to bring what was built from a request up to a version of it
  (`request_version`) that is done says that every linked object is now
  built against that version: `Intakes.Versions.built_up_to/3` marks the
  links still behind it, so the request's What was built no longer lists
  the change as still to do.
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Versions

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, task ->
      if done_now?(changeset, task),
        do:
          Versions.built_up_to(
            task.tenant_id,
            task.intake_id,
            task.request_version
          )

      {:ok, task}
    end)
  end

  defp done_now?(changeset, task) do
    task.state == :done and changeset.data.state != :done and
      is_integer(task.request_version) and not is_nil(task.intake_id)
  end
end
