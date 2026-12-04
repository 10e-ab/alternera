defmodule Alternera.Application.TestingHooks do
  @moduledoc """
  The implementation of `Alternera.Testing.Hooks`: what `Workers` does for
  `Testing`. It sits in the composition root because `Testing` may not name
  `Workers`.
  """

  @behaviour Alternera.Testing.Hooks

  alias Alternera.Workers.CandidateSweepWorker
  alias Alternera.Workers.TestStalenessChecker

  @impl true
  def enqueue_tenant_sweep(tenant_id), do: CandidateSweepWorker.enqueue_tenant(tenant_id)

  @impl true
  def enqueue_test_sweep(tenant_id, test_id),
    do: CandidateSweepWorker.enqueue_test(tenant_id, test_id)

  @impl true
  defdelegate check_pipeline_test(test_id, tenant_id), to: TestStalenessChecker
end
