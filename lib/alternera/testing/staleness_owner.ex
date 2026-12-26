defmodule Alternera.Testing.StalenessOwner do
  @moduledoc """
  Who an update candidate belongs to: a mock (`Testing.Test`, the
  candidate's `test_id`) or a pipeline test's stub (`Testing.StubView`,
  `pipeline_test_stub_id`, spec 067 S7). The staleness check, the
  candidate sweeper and the dismissal memory read and write through this,
  so they work the same for both.
  """

  require Logger

  alias Alternera.SystemActor
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestStub
  alias Alternera.Testing.StubView
  alias Alternera.Testing.Test

  @doc "The candidate column that names the owner."
  @spec field(map()) :: :test_id | :pipeline_test_stub_id
  def field(%StubView{}), do: :pipeline_test_stub_id
  def field(%Test{}), do: :test_id

  @doc "The candidate's `test_id` for `owner`: nil for a stub."
  def test_id(%StubView{}), do: nil
  def test_id(%Test{id: id}), do: id

  @doc "The candidate's `pipeline_test_stub_id` for `owner`: nil for a mock."
  def stub_id(%StubView{id: id}), do: id
  def stub_id(%Test{}), do: nil

  @doc "The candidate attributes that name the owner."
  @spec attrs(map()) :: map()
  def attrs(owner), do: %{field(owner) => owner.id}

  @doc "The owner as stored now, or `{:error, reason}` (logged)."
  @spec reload(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def reload(%StubView{} = view, tenant_id) do
    with {:ok, stub} <- get(PipelineTestStub, view.id, tenant_id),
         {:ok, test} <- get(PipelineTest, stub.pipeline_test_id, tenant_id, action: :any) do
      {:ok, StubView.new(stub, test)}
    end
  end

  def reload(%{id: id}, tenant_id), do: get(Test, id, tenant_id)

  @doc "Writes the staleness bookkeeping (`last_staleness_check_at`, `update_available`)."
  @spec record_state(map(), map(), String.t()) :: {:ok, term()} | {:error, term()}
  def record_state(%StubView{} = view, attrs, tenant_id) do
    with {:ok, stub} <- get(PipelineTestStub, view.id, tenant_id) do
      PipelineTestStub.record_staleness_state(stub, attrs,
        tenant: tenant_id,
        actor: SystemActor.new()
      )
    end
  end

  def record_state(test, attrs, tenant_id),
    do: Test.record_staleness_state(test, attrs, tenant: tenant_id, actor: SystemActor.new())

  defp get(resource, id, tenant_id, opts \\ []) do
    case Ash.get(resource, id, [tenant: tenant_id, actor: SystemActor.new()] ++ opts) do
      {:ok, record} ->
        {:ok, record}

      {:error, error} = failed ->
        Logger.error(
          "[StalenessOwner] Could not read #{inspect(resource)} #{id}: #{inspect(error)}"
        )

        failed
    end
  end
end
