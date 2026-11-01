defmodule AlterneraProxy.Testing.Hooks do
  @moduledoc """
  What `Testing` asks of `Workers`, which sits above it: the contract, and the
  calls that go to it.

  The two workers do `Testing`'s own work, but they keep their namespace: Oban
  stores a job's worker by module name, and `config/runtime.exs` names the
  staleness checker in its cron table, so a rename would strand the jobs already
  queued. Each call goes to the implementation `config/config.exs` names under
  `:testing_hooks` (`AlterneraProxy.Application.TestingHooks`), looked up when
  the hook runs.

  What a hook raises reaches its caller.
  """

  @doc "`Workers.CandidateSweepWorker.enqueue_tenant/1`."
  @callback enqueue_tenant_sweep(tenant_id :: String.t()) :: term()

  @doc "`Workers.CandidateSweepWorker.enqueue_test/2`."
  @callback enqueue_test_sweep(tenant_id :: String.t(), test_id :: String.t()) :: term()

  @doc "`Workers.TestStalenessChecker.check_pipeline_test/2`."
  @callback check_pipeline_test(test_id :: String.t(), tenant_id :: String.t()) :: map()

  @doc "See `c:enqueue_tenant_sweep/1`."
  def enqueue_tenant_sweep(tenant_id), do: impl().enqueue_tenant_sweep(tenant_id)

  @doc "See `c:enqueue_test_sweep/2`."
  def enqueue_test_sweep(tenant_id, test_id), do: impl().enqueue_test_sweep(tenant_id, test_id)

  @doc "See `c:check_pipeline_test/2`."
  def check_pipeline_test(test_id, tenant_id), do: impl().check_pipeline_test(test_id, tenant_id)

  defp impl, do: Application.fetch_env!(:alternera_proxy, :testing_hooks)
end
