defmodule Alternera.Intakes.Changes.SendBack do
  @moduledoc """
  `:send_back` moves a built request back to in progress because it does not
  work as asked. Only while it is built and nobody confirmed it: once it is
  confirmed, a change is asked for instead. The request is locked and read
  again before the write, so of two answers given at once the second is
  refused.

  Its entry in the history is the move, with what was said as the note (cut
  at the note's length; the whole of it is the message in the conversation)
  and `"sent_back"`, the number of the build that did not work
  (`Changes.RecordEvent`).
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Changes.RequestOpen
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    case refusal(changeset.data) do
      nil ->
        changeset
        |> Ash.Changeset.force_change_attribute(:status, :in_progress)
        |> Ash.Changeset.before_action(&check_again/1)

      message ->
        refuse(changeset, message)
    end
  end

  defp check_again(changeset) do
    %{id: id, tenant_id: tenant_id} = changeset.data

    with {:ok, _status} <- RequestOpen.lock(id, tenant_id),
         {:ok, request} <- Ash.get(Intake, id, tenant: tenant_id, authorize?: false) do
      case refusal(request) do
        nil -> changeset
        message -> refuse(changeset, message)
      end
    else
      {:error, error} ->
        Logger.error("Intakes: #{id} was not sent back, it could not be read: #{inspect(error)}")
        refuse(changeset, "the request could not be read; try again")
    end
  end

  defp refusal(request) do
    cond do
      request.status != :built -> "only a built request is sent back"
      Submissions.confirmed(request) != nil -> "it was confirmed that this version works"
      true -> nil
    end
  end

  defp refuse(changeset, message),
    do: Ash.Changeset.add_error(changeset, field: :status, message: message)
end
