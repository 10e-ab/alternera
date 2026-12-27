defmodule Alternera.Intakes.Changes.EndDraftTokens do
  @moduledoc """
  Ends the draft tokens (`Pipelines.DraftToken`) of a request that is built
  or declined, in the transaction that closes it. The end is written on the
  tokens and not read from the request's status, so opening the request
  again does not bring them back.
  """

  use Ash.Resource.Change

  require Ash.Query

  alias Alternera.Intakes.Flow
  alias Alternera.Pipelines.Changes.MakeDraftToken
  alias Alternera.Pipelines.DraftToken

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn _changeset, request ->
      if request.status not in Flow.open() do
        DraftToken
        |> Ash.Query.filter(intake_id == ^request.id and is_nil(ended_at))
        |> MakeDraftToken.end_all(request.tenant_id, :request_closed, person(context.actor))
      end

      {:ok, request}
    end)
  end

  defp person(%Alternera.Accounts.User{id: id}), do: id
  defp person(_actor), do: nil
end
