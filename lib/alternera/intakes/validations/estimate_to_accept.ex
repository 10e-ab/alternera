defmodule Alternera.Intakes.Validations.EstimateToAccept do
  @moduledoc """
  `:accept_estimate` is the requester's word on the builder's estimate, so
  it is taken only when there is one, and only before the request is
  built: from submitted until it is in progress.
  """

  use Ash.Resource.Validation

  alias Alternera.Intakes.Estimate

  @statuses [:submitted, :approved, :in_progress]

  @doc "The statuses in which an estimate is accepted."
  def statuses, do: @statuses

  @impl true
  def validate(changeset, _opts, _context) do
    cond do
      changeset.data.status not in @statuses ->
        {:error,
         field: :status, message: "an estimate is accepted between the submit and the build"}

      not Estimate.given?(changeset.data.estimate) ->
        {:error, field: :estimate, message: "there is no estimate to accept yet"}

      true ->
        :ok
    end
  end

  @impl true
  def describe(_opts), do: [message: "there is no estimate to accept", vars: []]
end
