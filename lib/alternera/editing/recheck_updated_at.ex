defmodule Alternera.Editing.RecheckUpdatedAt do
  @moduledoc """
  Repeats the `expected_updated_at` stale-write check under a row lock,
  inside the update's transaction.

  The validations (`Pipelines.Validations.ExpectedUpdatedAt`,
  `Testing.Validations.ExpectedUpdatedAt`) compare the argument with
  `changeset.data.updated_at`, which was read before the transaction opened.
  The `:update` actions are `require_atomic? false` and take no lock, so two
  writers naming the same `expected_updated_at` can both pass that check and
  the later write silently overwrites the earlier one. This change closes
  that window: when the argument is a `DateTime`, a `before_action` hook
  (which runs inside the transaction) re-reads the row by primary key with
  `FOR UPDATE`. A concurrent writer blocks there until the first commits,
  then sees the moved `updated_at`.

  If the locked row's `updated_at` differs from the expected one, the hook
  returns the validation's `stale_error/2` as an error, which halts the
  action before the write and rolls the transaction back; the caller gets
  the same error class and field as from the validation. A failed re-read
  is logged and returned as an error. A row that no longer exists is left to
  the update itself to fail on. Without the argument the changeset is
  untouched.

  Option `validation:` is the validation module providing `stale_error/2`;
  `read:` the read action the row is read with, when the resource's primary
  one leaves some rows out.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  @impl true
  def change(changeset, opts, _context) do
    validation = Keyword.fetch!(opts, :validation)

    case Ash.Changeset.get_argument(changeset, :expected_updated_at) do
      %DateTime{} = expected ->
        Ash.Changeset.before_action(changeset, &recheck(&1, expected, validation, opts[:read]))

      _ ->
        changeset
    end
  end

  defp recheck(changeset, expected, validation, read) do
    resource = changeset.resource
    id = changeset.data.id

    query =
      resource
      |> then(&if(read, do: Ash.Query.for_read(&1, read), else: &1))
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.lock(:for_update)

    case Ash.read(query, authorize?: false, tenant: changeset.tenant) do
      {:ok, [%{updated_at: %DateTime{} = locked} | _]} ->
        if DateTime.compare(expected, locked) == :eq do
          changeset
        else
          {:error, validation.stale_error(changeset, locked)}
        end

      {:ok, _} ->
        changeset

      {:error, error} ->
        Logger.error(
          "Failed to lock #{inspect(resource)} #{id} for the stale-write recheck: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
