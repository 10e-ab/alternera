defmodule AlterneraProxy.Workers.CandidateSweepWorker do
  @moduledoc """
  Re-applies ignore rules to the update candidates already on record.

  Enqueued whenever `ignored_diff_patterns` changes on a test (sweeps that
  test) or on a tenant (sweeps every test in the tenant that advertises an
  update), so a rule written during review immediately retires the candidates
  it covers instead of leaving them to resolve themselves one open at a time.

  See `AlterneraProxy.Testing.CandidateSweeper` for the actual work.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 60, states: :incomplete]

  require Logger

  alias AlterneraProxy.Testing.CandidateSweeper

  @doc "Enqueues a sweep of one test's candidates."
  def enqueue_test(tenant_id, test_id) do
    insert(%{tenant_id: to_string(tenant_id), test_id: to_string(test_id)})
  end

  @doc "Enqueues a sweep of every test in the tenant that advertises an update."
  def enqueue_tenant(tenant_id) do
    insert(%{tenant_id: to_string(tenant_id)})
  end

  # Enqueued from an `after_transaction` hook on a rule write, so a sweep that
  # cannot be scheduled must never take the write down with it — the next
  # staleness check sweeps the same candidates anyway.
  defp insert(args) do
    case args |> __MODULE__.new() |> Oban.insert() do
      {:ok, job} ->
        {:ok, job}

      {:error, error} ->
        Logger.error(
          "[CandidateSweepWorker] Failed to enqueue #{inspect(args)}: #{inspect(error)}"
        )

        {:error, error}
    end
  rescue
    error ->
      Logger.error(
        "[CandidateSweepWorker] Failed to enqueue #{inspect(args)}: #{Exception.message(error)}"
      )

      {:error, error}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id, "test_id" => test_id}})
      when is_binary(tenant_id) and is_binary(test_id) do
    {:ok, count} = CandidateSweeper.sweep_test(test_id, tenant_id)
    {:ok, %{dismissed: count}}
  end

  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id}}) when is_binary(tenant_id) do
    {:ok, count} = CandidateSweeper.sweep_tenant(tenant_id)
    {:ok, %{dismissed: count}}
  end
end
