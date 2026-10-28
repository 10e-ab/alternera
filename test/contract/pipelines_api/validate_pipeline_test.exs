defmodule AlterneraProxy.Contract.PipelinesApi.ValidatePipelineTest do
  @moduledoc """
  `POST /api/tenants/:tenant_id/pipelines/validate` checks a pipeline as a
  save would and writes nothing: `valid`, `errors` keyed by field, section
  and node, and `before`, `implementation`, `after` and `on_error` as save
  would store them. Any member of the
  tenant may call it, a log viewer included; a stranger may not.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  require Ash.Query

  alias AlterneraProxy.Pipelines.Pipeline

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  defp api_key(user, role) do
    {:ok, key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "validate key",
          role: role,
          expires_at: DateTime.utc_now() |> DateTime.add(1, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    key.__metadata__[:plaintext_api_key]
  end

  defp member(tenant, role) do
    user = AlterneraProxy.TestHelpers.create_user()
    AlterneraProxy.TestHelpers.create_membership(user, tenant, Atom.to_string(role))
    user
  end

  defp post_validate(conn, key, tenant_id, data) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/vnd.api+json")
    |> post("/api/tenants/#{tenant_id}/pipelines/validate", Jason.encode!(%{data: data}))
  end

  defp count(tenant_id) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.count!(authorize?: false, tenant: tenant_id)
  end

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant: tenant}
  end

  test "a valid pipeline: valid, the sections with ids, nothing written", %{
    conn: conn,
    tenant: tenant
  } do
    key = api_key(member(tenant, :tenant_admin), :tenant_admin)

    conn =
      post_validate(conn, key, tenant.id, %{
        name: "checked",
        host_pattern: "api.example.com",
        implementation: [@header]
      })

    # The sections and On error come back as save would store them (no `flow`).
    assert %{
             "valid" => true,
             "errors" => [],
             "before" => [],
             "implementation" => implementation,
             "after" => [],
             "on_error" => []
           } = json = json_response(conn, 201)

    refute Map.has_key?(json, "flow")
    assert [%{"id" => "rewrite-1", "plugin" => "rewrite"}] = implementation
    assert count(tenant.id) == 0
  end

  test "an invalid step: the error names its section and node", %{conn: conn, tenant: tenant} do
    key = api_key(member(tenant, :tenant_admin), :tenant_admin)
    bad = %{"id" => "broken", "plugin" => "rewrite", "settings" => %{"rewrites" => "nope"}}

    conn =
      post_validate(conn, key, tenant.id, %{
        name: "checked",
        host_pattern: "api.example.com",
        implementation: [bad]
      })

    assert %{"valid" => false, "errors" => [error]} = json_response(conn, 201)
    assert error["field"] == "implementation"
    assert error["section"] == "implementation"
    assert error["node"] == "broken"
    assert is_binary(error["message"])
  end

  test "with pipeline_id: an update check against the stored pipeline", %{
    conn: conn,
    tenant: tenant
  } do
    key = api_key(member(tenant, :tenant_admin), :tenant_admin)

    {:ok, pipeline} =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "stored",
        host_pattern: "api.example.com"
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    # Only Before is given: no name needed, as for an update.
    conn = post_validate(conn, key, tenant.id, %{pipeline_id: pipeline.id, before: [@header]})
    assert %{"valid" => true} = json_response(conn, 201)
  end

  test "an unknown pipeline_id is 404", %{conn: conn, tenant: tenant} do
    key = api_key(member(tenant, :tenant_admin), :tenant_admin)
    conn = post_validate(conn, key, tenant.id, %{pipeline_id: Ecto.UUID.generate()})
    assert conn.status == 404
  end

  test "a log viewer may validate", %{conn: conn, tenant: tenant} do
    key = api_key(member(tenant, :log_viewer), :log_viewer)
    conn = post_validate(conn, key, tenant.id, %{name: "v", host_pattern: "a.example.com"})
    assert %{"valid" => true} = json_response(conn, 201)
  end

  test "a user of another tenant may not", %{conn: conn, tenant: tenant} do
    other = AlterneraProxy.TestHelpers.create_tenant()
    key = api_key(member(other, :tenant_admin), :tenant_admin)
    conn = post_validate(conn, key, tenant.id, %{name: "v", host_pattern: "a.example.com"})
    assert conn.status == 403
  end
end
