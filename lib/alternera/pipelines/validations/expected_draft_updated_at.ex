defmodule Alternera.Pipelines.Validations.ExpectedDraftUpdatedAt do
  @moduledoc """
  The stale-write guard of a request's draft (`Pipelines.RequestDraft`'s
  `:update`), as `Validations.ExpectedUpdatedAt` is the pipeline's: a write
  naming an `expected_updated_at` the draft has moved past is refused with
  `Errors.StaleRequestDraft`. `Editing.RecheckUpdatedAt` repeats it under a
  row lock. Without the argument nothing is checked.
  """
  use Ash.Resource.Validation

  alias Alternera.Pipelines.Errors.StaleRequestDraft

  @impl true
  def validate(changeset, _opts, _context) do
    with %DateTime{} = expected <- Ash.Changeset.get_argument(changeset, :expected_updated_at),
         %DateTime{} = current <- changeset.data.updated_at,
         true <- DateTime.compare(expected, current) != :eq do
      {:error, stale_error(changeset, current)}
    else
      _ -> :ok
    end
  end

  @doc "The refusal for `changeset`'s draft, naming its current `updated_at`."
  def stale_error(_changeset, %DateTime{} = current_updated_at),
    do: StaleRequestDraft.exception(updated_at: DateTime.to_iso8601(current_updated_at))

  @impl true
  def describe(_opts), do: [message: "the draft changed after it was read", vars: []]
end
