defmodule ReactiveProxy.Pipelines.Validations.ExpectedUpdatedAt do
  @moduledoc """
  The stale-write guard of `Pipeline`'s `:update`: when the caller names the
  `updated_at` it last read (`expected_updated_at`) and the stored one has
  moved, the write is refused with a `StalePipeline` error on
  `expected_updated_at` carrying the current `updated_at` (ISO 8601) and `by`, the display name
  of the latest version's author ("someone" when no version names one).

  Without the argument nothing is checked.

  The version is read with `authorize?: false`: version reads are gated by
  the version-history licence (`Pipeline.Version`), and a refusal must name
  its cause on every tier.
  """
  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias ReactiveProxy.Pipelines.Errors.StalePipeline
  alias ReactiveProxy.Pipelines.Pipeline

  @impl true
  def validate(changeset, _opts, _context) do
    with %DateTime{} = expected <- Ash.Changeset.get_argument(changeset, :expected_updated_at),
         %DateTime{} = current <- changeset.data.updated_at,
         true <- DateTime.compare(expected, current) != :eq do
      updated_at = DateTime.to_iso8601(current)
      by = last_editor(changeset.data.id, changeset.tenant)

      {:error, StalePipeline.exception(updated_at: updated_at, by: by)}
    else
      _ -> :ok
    end
  end

  @impl true
  def describe(_opts) do
    [message: "the pipeline changed after it was read", vars: []]
  end

  defp last_editor(pipeline_id, tenant) do
    query =
      Pipeline.Version
      |> Ash.Query.filter(version_source_id == ^pipeline_id)
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
      |> Ash.Query.limit(1)
      |> Ash.Query.load(:user)

    case Ash.read(query, authorize?: false, tenant: tenant) do
      {:ok, [%{user: %{} = user}]} ->
        display_name(user)

      {:ok, _} ->
        "someone"

      {:error, error} ->
        Logger.error(
          "Failed to read the latest version of pipeline #{pipeline_id}: #{inspect(error)}"
        )

        "someone"
    end
  end

  defp display_name(user) do
    [Map.get(user, :email), Map.get(user, :name)]
    |> Enum.map(&(&1 && to_string(&1)))
    |> Enum.find("someone", &(&1 not in [nil, ""]))
  end
end
