defmodule Alternera.Specs.Changes.DropProvingTests do
  @moduledoc """
  When a pipeline is unlinked from a spec, takes the pipeline's tests off
  the spec's scenarios (`Specs.ScenarioTest`), in the same transaction: a
  scenario's tests are always tests of the spec's pipelines.

  The scenarios lose that proof, so whoever unlinks is shown which ones
  first: `Specs.Library.unlink_effect/5` lists them, and the page and the
  tool ask before they go on.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Specs.ScenarioTest

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case changeset.data do
        %{kind: :pipeline} = link -> drop(changeset, link)
        _other -> changeset
      end
    end)
  end

  defp drop(changeset, link) do
    result =
      ScenarioTest
      |> Ash.Query.filter(
        scenario.spec_id == ^link.spec_id and pipeline_test.pipeline_id == ^link.target_id
      )
      |> Ash.bulk_destroy(:destroy, %{},
        tenant: link.tenant_id,
        authorize?: false,
        strategy: [:atomic, :stream],
        return_errors?: true
      )

    case result do
      %Ash.BulkResult{status: :success} ->
        changeset

      %Ash.BulkResult{errors: errors} ->
        Logger.error(
          "Specs: failed to take the tests of pipeline #{link.target_id} off the scenarios " <>
            "of spec #{link.spec_id}: #{inspect(errors)}"
        )

        Ash.Changeset.add_error(changeset,
          field: :target_id,
          message: "its tests could not be taken off the scenarios"
        )
    end
  end
end
