defmodule AlterneraProxy.Testing.Validations.ExpectedUpdatedAt do
  @moduledoc """
  The stale-write guard of `Test`'s `:update`, and of `PipelineTest`'s
  `:update` and `:accept_result` (spec 067): when the caller names the
  `updated_at` it last read (`expected_updated_at`) and the stored one has
  moved, the write is refused with a `StaleTest` error on
  `expected_updated_at` carrying the current `updated_at` (ISO 8601) and `by`, the display name
  of the latest version's author ("someone" when no version names one).

  Without the argument nothing is checked.

  This check reads the record before the update's transaction and is the
  early, cheap refusal; `AlterneraProxy.Editing.RecheckUpdatedAt` repeats it
  under a row lock inside the transaction.

  The version is read with `authorize?: false`: version reads are gated by
  the version-history licence (`Test.Version`), and a refusal must name
  its cause on every tier.
  """
  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias AlterneraProxy.Testing.Errors.StaleTest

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

  @doc """
  The `StaleTest` for `changeset`'s record, naming `current_updated_at` and the
  latest version's author. Shared by `validate/3` and
  `AlterneraProxy.Editing.RecheckUpdatedAt`, so both refusals are identical.
  """
  def stale_error(changeset, %DateTime{} = current_updated_at) do
    StaleTest.exception(
      updated_at: DateTime.to_iso8601(current_updated_at),
      by: last_editor(changeset.resource, changeset.data.id, changeset.tenant)
    )
  end

  @impl true
  def describe(_opts) do
    [message: "the test changed after it was read", vars: []]
  end

  # The resource's paper-trail versions: `Test.Version`, `PipelineTest.Version`.
  defp last_editor(resource, test_id, tenant) do
    query =
      Module.concat(resource, Version)
      |> Ash.Query.filter(version_source_id == ^test_id)
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
      |> Ash.Query.limit(1)
      |> Ash.Query.load(:user)

    case Ash.read(query, authorize?: false, tenant: tenant) do
      {:ok, [%{user: %{} = user}]} ->
        display_name(user)

      {:ok, _} ->
        "someone"

      {:error, error} ->
        Logger.error("Failed to read the latest version of test #{test_id}: #{inspect(error)}")

        "someone"
    end
  end

  defp display_name(user) do
    [Map.get(user, :name), Map.get(user, :email)]
    |> Enum.map(&(&1 && to_string(&1)))
    |> Enum.find("someone", &(&1 not in [nil, ""]))
  end
end
