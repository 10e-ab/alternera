defmodule Alternera.Conversations.ChangedNotifier do
  @moduledoc """
  Announces a message or a document of a request to the request's open
  pages (`Intakes.LiveChanges`). One of a system or a person is on no
  request and says nothing.
  """

  use Ash.Notifier

  alias Alternera.Conversations.Document
  alias Alternera.Intakes.LiveChanges

  @impl true
  def notify(%{resource: Document, data: %{intake_id: id}} = notification),
    do: LiveChanges.announce(id, [:documents], notification)

  def notify(%{data: %{intake_id: id}} = notification),
    do: LiveChanges.announce(id, [:messages], notification)
end
