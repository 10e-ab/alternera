defmodule Alternera.Specs.Validations.TestOfLinkedPipeline do
  @moduledoc """
  Refuses to link a test to a scenario unless both are the tenant's and
  the test belongs to a pipeline the scenario's spec links to
  (`Specs.Link`, kind `:pipeline`). The three reads run within the
  changeset's tenant, so nothing of another tenant can be linked.
  """

  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias Alternera.Specs.Link
  alias Alternera.Specs.Scenario
  alias Alternera.Testing.PipelineTest

  @impl true
  def validate(changeset, _opts, _context) do
    scenario_id = Ash.Changeset.get_attribute(changeset, :scenario_id)
    test_id = Ash.Changeset.get_attribute(changeset, :pipeline_test_id)

    if is_nil(scenario_id) or is_nil(test_id),
      do: :ok,
      else: check(scenario_id, test_id, changeset.tenant)
  end

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "the test is checked against the spec's pipelines"}

  defp check(scenario_id, test_id, tenant) do
    with {:ok, scenario} <- get(Scenario, scenario_id, tenant, :scenario_id, "scenario"),
         {:ok, test} <- get(PipelineTest, test_id, tenant, :pipeline_test_id, "pipeline test") do
      linked?(scenario.spec_id, test.pipeline_id, tenant)
    end
  end

  defp get(resource, id, tenant, field, word) do
    case Ash.get(resource, id, tenant: tenant, authorize?: false, not_found_error?: false) do
      {:ok, nil} ->
        {:error, field: field, message: "is not a #{word} of the tenant"}

      {:ok, record} ->
        {:ok, record}

      {:error, error} ->
        Logger.error("Specs: failed to read #{word} #{id} in #{tenant}: #{inspect(error)}")
        {:error, field: field, message: "could not be read"}
    end
  end

  defp linked?(spec_id, pipeline_id, tenant) do
    Link
    |> Ash.Query.filter(spec_id == ^spec_id and kind == :pipeline and target_id == ^pipeline_id)
    |> Ash.exists(tenant: tenant, authorize?: false)
    |> case do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        {:error,
         field: :pipeline_test_id,
         message: "is not a test of a pipeline linked to the spec: link the pipeline first"}

      {:error, error} ->
        Logger.error(
          "Specs: failed to read the pipelines of spec #{spec_id} in #{tenant}: #{inspect(error)}"
        )

        {:error, field: :pipeline_test_id, message: "could not be checked"}
    end
  end
end
