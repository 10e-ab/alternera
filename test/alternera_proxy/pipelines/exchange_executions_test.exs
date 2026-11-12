defmodule AlterneraProxy.Pipelines.ExchangeExecutionsTest do
  @moduledoc """
  What the Pipeline Executions modal reads for an exchange: the exchange as
  the viewer may read it and its executions in chain order, and the
  refusals of a value from the URL.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_user: 1]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.HttpExchange

  setup do
    tenant = create_tenant(%{})

    user =
      create_user(%{
        email: "exchangeexecutions#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok,
     tenant: tenant, user: user, pipeline: insert_pipeline(%{tenant_id: tenant.id, name: "Outer"})}
  end

  defp exchange(tenant) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://exchange-executions.example.test/",
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1",
      upstream_protocol: "HTTP/1.1",
      direction: :forward,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_body_size: 0,
      response_body_size: 0,
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp execution(tenant, pipeline, exchange, order) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{"steps" => [], "pipeline_order" => order},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  describe "load/3" do
    test "the exchange and its executions in the order the pipelines ran", ctx do
      ex = exchange(ctx.tenant)
      inner = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Inner"})
      second = execution(ctx.tenant, inner, ex, 1)
      first = execution(ctx.tenant, ctx.pipeline, ex, 0)

      assert {:ok, %{exchange_id: id, exchange: %HttpExchange{id: id}, executions: executions}} =
               ExchangeExecutions.load(ex.id, ctx.user, ctx.tenant.id)

      assert id == ex.id
      assert Enum.map(executions, & &1.id) == [first.id, second.id]
      assert Enum.map(executions, & &1.pipeline.name) == ["Outer", "Inner"]
    end

    test "leaves out the rows of the pipelines a step called", ctx do
      ex = exchange(ctx.tenant)
      matched = execution(ctx.tenant, ctx.pipeline, ex, 0)
      callee = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Callee"})

      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        pipeline_id: callee.id,
        exchange_id: ex.id,
        conditions_matched: true,
        summary: %{
          "steps" => [],
          "pipeline_order" => 0,
          "called_by" => %{"pipeline_id" => ctx.pipeline.id, "path" => "implementation/0"}
        },
        success: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

      assert {:ok, %{executions: executions}} =
               ExchangeExecutions.load(ex.id, ctx.user, ctx.tenant.id)

      assert Enum.map(executions, & &1.id) == [matched.id]
    end

    test "an exchange no longer stored still lists its executions", ctx do
      ex = exchange(ctx.tenant)
      execution(ctx.tenant, ctx.pipeline, ex, 0)
      Ash.destroy!(ex, authorize?: false, tenant: ctx.tenant.id)

      assert {:ok, %{exchange: :gone, executions: [_]}} =
               ExchangeExecutions.load(ex.id, ctx.user, ctx.tenant.id)
    end
  end

  describe "load_from_param/3" do
    test "opens a stored exchange with executions", ctx do
      ex = exchange(ctx.tenant)
      execution(ctx.tenant, ctx.pipeline, ex, 0)

      assert {:ok, %{exchange: %HttpExchange{}, executions: [_]}} =
               ExchangeExecutions.load_from_param(ex.id, ctx.user, ctx.tenant.id)
    end

    test "refuses what opens nothing, saying why", ctx do
      without = exchange(ctx.tenant)
      other_tenant = create_tenant(%{})
      elsewhere = exchange(other_tenant)
      execution(other_tenant, insert_pipeline(%{tenant_id: other_tenant.id}), elsewhere, 0)

      for {value, reason} <- [
            {"not-an-id", "not an exchange id"},
            {Uniq.UUID.uuid7(), "not readable"},
            {elsewhere.id, "not readable"},
            {without.id, "no pipeline ran"}
          ] do
        assert {:refused, message} =
                 ExchangeExecutions.load_from_param(value, ctx.user, ctx.tenant.id)

        assert message =~ reason, "#{value}: #{message}"
      end
    end
  end

  test "in_chain_order/1 sorts by the summary's pipeline_order, string keys or atoms" do
    a = %{id: "a", summary: %{"pipeline_order" => 0}}
    b = %{id: "b", summary: %{pipeline_order: 1}}
    c = %{id: "c", summary: nil}

    assert ExchangeExecutions.in_chain_order([b, a, c]) == [a, c, b]
  end
end
