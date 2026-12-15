defmodule Alternera.Intakes.Validations.ExpectedUpdatedAt do
  @moduledoc """
  The stale-write guard of an intake's `:edit` and `:submit`, as the other
  editors have it (`Pipelines.Validations.ExpectedUpdatedAt`): when the
  caller names the `updated_at` it last read and the stored one has moved,
  the write is refused, "the intake changed since you opened it".
  `Editing.RecheckUpdatedAt` repeats the check under a row lock.
  """

  alias Ash.Error.Changes.InvalidArgument

  use Ash.Resource.Validation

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

  @doc "The refusal, shared with `Editing.RecheckUpdatedAt`."
  def stale_error(_changeset, %DateTime{} = current) do
    InvalidArgument.exception(
      field: :expected_updated_at,
      message:
        "stale: the intake changed since you opened it (saved at #{DateTime.to_iso8601(current)})"
    )
  end

  @impl true
  def describe(_opts), do: [message: "the intake changed after it was read", vars: []]
end
