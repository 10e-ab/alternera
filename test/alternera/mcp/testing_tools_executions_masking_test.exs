defmodule Alternera.Mcp.TestingToolsExecutionsMaskingTest do
  @moduledoc """
  What a test execution holds of the traffic it judged, as the MCP tool
  `list_test_executions` and the JSON:API `test-executions` routes answer it
  to a member who may not see the tenant's recorded values.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import AlterneraWeb.TestsListTabHelpers, only: [create_test_execution: 3]

  alias Alternera.DataMasker
  alias Alternera.Mcp.TestingTools
  alias Alternera.Testing.Test

  @mask DataMasker.mask_value()

  setup do
    tenant = create_tenant(masking())
    %{tenant: tenant, execution: create_execution(tenant)}
  end

  defp masking do
    %{
      mask_headers: ["x-customer-ref"],
      mask_query_params: ["token"],
      mask_body_patterns: [~s("card":\\s*"[^"]*")]
    }
  end

  defp create_execution(tenant) do
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    spy =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Spy",
        type: :spy,
        status_code: 200,
        assertions: %{
          "assertions" => [
            %{
              "id" => "a-1",
              "type" => "request_header",
              "header_name" => "X-Customer-Ref",
              "operator" => "equals",
              "value" => "want"
            }
          ]
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    reason = "Header 'X-Customer-Ref' has value 'h-SEKRIT' but expected 'want'"

    create_test_execution(tenant, spy, %{
      execution_type: :spy,
      execution_result: :failure,
      failure_reason: reason,
      matched_conditions: %{
        "url" => %{"pattern" => "*", "actual" => "https://a.test/p?token=q-SEKRIT"},
        "request_body" => %{"operator" => "contains", "expected" => ~s({"card": "b-SEKRIT"})}
      },
      assertion_results: %{
        "assertions" => [
          %{
            "assertion_id" => "a-1",
            "assertion_type" => "request_header",
            "passed" => false,
            "expected" => "want",
            "actual" => "h-SEKRIT",
            "reason" => reason
          }
        ]
      }
    })
  end

  defp list(actor, tenant_id, args \\ %{}) do
    {:ok, %{executions: executions}} =
      TestingTools
      |> Ash.ActionInput.for_action(:list_test_executions, args, actor: actor, tenant: tenant_id)
      |> Ash.run_action()

    executions
  end

  defp text(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  test "a member without unmasked access reads the values masked", %{tenant: tenant} do
    assert [execution] = list(member_with_key(tenant, :developer), tenant.id)

    refute text(execution) =~ "SEKRIT"
    assert execution.matched_conditions["url"]["actual"] == "https://a.test/p?token=#{@mask}"
    assert [%{"actual" => @mask, "passed" => false}] = execution.assertion_results["assertions"]
    assert execution.failure_reason =~ "X-Customer-Ref"
    assert execution.execution_result == "failure"
  end

  test "a tenant admin reads them as they were recorded", ctx do
    assert [execution] = list(member_with_key(ctx.tenant, :tenant_admin), ctx.tenant.id)

    assert execution.matched_conditions == ctx.execution.matched_conditions
    assert execution.assertion_results == ctx.execution.assertion_results
    assert execution.failure_reason == ctx.execution.failure_reason
  end

  test "the executions of one test are listed, by its id", ctx do
    actor = member_with_key(ctx.tenant, :developer)

    assert [%{id: id}] = list(actor, ctx.tenant.id, %{test_id: ctx.execution.test_id})
    assert id == ctx.execution.id
    assert [] = list(actor, ctx.tenant.id, %{test_id: Uniq.UUID.uuid7()})
  end

  test "the JSON:API gives none of these values, to anyone", ctx do
    for role <- [:developer, :tenant_admin],
        path <- ["", "/#{ctx.execution.id}"],
        params <- ["", "?fields[test_execution]=failure_reason,assertion_results"] do
      user = create_user(%{})
      create_membership(user, ctx.tenant, to_string(role))
      key = create_api_key(user, ctx.tenant, %{role: role}).__metadata__[:plaintext_api_key]

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{key}")
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{ctx.tenant.id}/test-executions#{path}#{params}")

      refute conn.resp_body =~ "SEKRIT"

      if params == "" do
        body = json_response(conn, 200)
        assert [%{"id" => id, "attributes" => attributes}] = List.wrap(body["data"])
        assert id == ctx.execution.id
        assert Map.keys(attributes) -- ["inserted_at", "tenant_id"] == []
      end
    end
  end

  # A filter on a value would tell a reader what it is.
  test "the JSON:API neither filters nor sorts by these values", ctx do
    key =
      ctx.tenant |> member_with_plain_key(:developer) |> Map.fetch!(:plaintext_api_key)

    for query <- ["filter[failure_reason]=x", "sort=failure_reason", "include=test"] do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{key}")
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{ctx.tenant.id}/test-executions?#{query}")

      assert conn.status == 400
    end
  end

  defp member_with_plain_key(tenant, role) do
    user = create_user(%{})
    create_membership(user, tenant, to_string(role))
    create_api_key(user, tenant, %{role: role}).__metadata__
  end
end
