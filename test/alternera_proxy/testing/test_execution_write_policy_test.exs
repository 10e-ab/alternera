defmodule AlterneraProxy.Testing.TestExecutionWritePolicyTest do
  @moduledoc """
  An execution is a record of what a test run did; only the executors and the
  cleanup jobs write them, both as the system actor. The create and destroy
  policies said `authorize_if always()` ("handled by multitenancy"), which let
  any signed-in user, of any tenant and any role, invent or delete another
  tenant's execution history.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.TestExecution

  setup do
    tenant = create_tenant()
    stranger = create_user(%{})

    test_record =
      AlterneraProxy.Testing.Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "probe",
        type: :mock,
        status_code: 200
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    attrs = %{
      test_id: test_record.id,
      tenant_id: tenant.id,
      execution_result: :success,
      match_type: :conditions,
      execution_type: :mock
    }

    %{tenant: tenant, stranger: stranger, attrs: attrs}
  end

  test "a user may not create an execution", ctx do
    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.create(TestExecution, ctx.attrs, actor: ctx.stranger, tenant: ctx.tenant.id)
  end

  test "a user may not destroy one", ctx do
    execution =
      Ash.create!(TestExecution, ctx.attrs,
        actor: AlterneraProxy.SystemActor.new(),
        tenant: ctx.tenant.id
      )

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.destroy(execution, actor: ctx.stranger, tenant: ctx.tenant.id)
  end

  test "the system actor writes them", ctx do
    assert {:ok, _} =
             Ash.create(TestExecution, ctx.attrs,
               actor: AlterneraProxy.SystemActor.new(),
               tenant: ctx.tenant.id
             )
  end

  # Recorded traffic is written by the system; these creates also said
  # `authorize_if always()`.
  test "a user may not create recorded traffic", ctx do
    attrs = %{
      tenant_id: ctx.tenant.id,
      method: "GET",
      url: "https://example.com/",
      status_code: 200,
      request_headers: %{},
      response_headers: %{},
      response_time_us: 1,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.create(AlterneraProxy.Proxy.HttpExchange, attrs,
               actor: ctx.stranger,
               tenant: ctx.tenant.id
             )
  end
end
