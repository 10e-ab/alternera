defmodule Alternera.Intakes.Changes.AnnounceDrafts do
  @moduledoc """
  Tells the open flows of a request's drafts that the request was closed
  or opened again, as a save of the draft would
  (`Pipelines.Changes.AnnounceRequestDraft`): they become read only, or can
  be changed again, and the switcher of the pipeline follows.
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow

  @impl true
  def change(changeset, _opts, _context) do
    was_open? = changeset.data.status in Flow.open()

    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, request} ->
        if request.status in Flow.open() != was_open?, do: Drafts.announce(request)
        {:ok, request}

      _changeset, error ->
        error
    end)
  end
end
