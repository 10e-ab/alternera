defmodule Alternera.Contract.PipelinesApi.CreatePipelineFromExchangeTest do
  @moduledoc """
  `POST /api/tenants/:tenant_id/pipelines/from-exchange` through the real
  router with a real API key: it creates the pipeline the editor's **Create
  Pipeline** opens on (`Pipelines.PipelineFromExchange`), needs
  `tenant_admin` like every pipeline write, and finds exchanges only in the
  route's tenant.
  """
  use AlterneraWeb.ConnCase, async: true

  alias Alternera.Accounts.ApiKey
  alias Alternera.TestHelpers

  setup %{conn: conn} do
    {:ok, conn: conn, tenant: TestHelpers.create_tenant()}
  end

  defp key_for(tenant, role) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, Atom.to_string(role))

    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          name: "pipeline-from-exchange-#{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end

  defp exchange!(tenant, attrs \\ %{}) do
    Alternera.Proxy.HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "PUT",
          url: "https://api.example.com/users/1?verbose=1",
          status_code: 200,
          request_headers: %{"host" => "api.example.com"},
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp post_from_exchange(conn, tenant, key, attributes) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/vnd.api+json")
    |> post("/api/tenants/#{tenant.id}/pipelines/from-exchange", %{
      "data" => %{"type" => "pipeline", "attributes" => attributes}
    })
  end

  test "an exchange a pipeline rewrote seeds from the request the client sent", %{
    conn: conn,
    tenant: tenant
  } do
    exchange =
      exchange!(tenant, %{
        url: "https://backend.internal/v2/users/1",
        original_request: %{
          "method" => "PATCH",
          "url" => "https://api.example.com/users/1?verbose=1",
          "headers" => %{"host" => "api.example.com"}
        }
      })

    conn =
      post_from_exchange(conn, tenant, key_for(tenant, :tenant_admin), %{
        "exchange_id" => exchange.id
      })

    assert %{"data" => %{"attributes" => attributes}} = json_response(conn, 201)
    assert attributes["name"] == "PATCH api.example.com/users/1"
    assert attributes["host_pattern"] == "api.example.com"

    assert attributes["conditions"] == [
             %{"type" => "method", "value" => "PATCH"},
             %{"type" => "path", "pattern" => "/users/1", "operator" => "equals"}
           ]
  end

  test "creates a pipeline matching the exchange's host, method and path", %{
    conn: conn,
    tenant: tenant
  } do
    exchange = exchange!(tenant)

    conn =
      post_from_exchange(conn, tenant, key_for(tenant, :tenant_admin), %{
        "exchange_id" => exchange.id
      })

    assert %{"data" => %{"attributes" => attributes}} = json_response(conn, 201)
    assert attributes["name"] == "PUT api.example.com/users/1"
    assert attributes["host_pattern"] == "api.example.com"
    assert attributes["enabled"] == true

    assert attributes["conditions"] == [
             %{"type" => "method", "value" => "PUT"},
             %{"type" => "path", "pattern" => "/users/1", "operator" => "equals"}
           ]

    # The default sections: a forward-proxy exchange gets an Upstream
    # Implementation (the forward proxy's default is Upstream now, not Continue).
    assert attributes["before"] == []
    assert [%{"id" => "upstream", "type" => "upstream"}] = attributes["implementation"]
    assert attributes["after"] == []
    assert attributes["on_error"] == []
    assert attributes["source_exchange_id"] == exchange.id
  end

  test "name, enabled and priority replace the seed's", %{conn: conn, tenant: tenant} do
    exchange = exchange!(tenant)

    conn =
      post_from_exchange(conn, tenant, key_for(tenant, :tenant_admin), %{
        "exchange_id" => exchange.id,
        "name" => "Users write",
        "enabled" => false,
        "priority" => 7
      })

    assert %{"data" => %{"attributes" => attributes}} = json_response(conn, 201)
    assert %{"name" => "Users write", "enabled" => false, "priority" => 7} = attributes
  end

  test "an exchange without a response is a source too", %{conn: conn, tenant: tenant} do
    exchange = exchange!(tenant, %{status_code: nil})

    conn =
      post_from_exchange(conn, tenant, key_for(tenant, :tenant_admin), %{
        "exchange_id" => exchange.id
      })

    assert json_response(conn, 201)
  end

  test "an exchange of another tenant is not found", %{conn: conn, tenant: tenant} do
    other = exchange!(TestHelpers.create_tenant())

    conn =
      post_from_exchange(conn, tenant, key_for(tenant, :tenant_admin), %{
        "exchange_id" => other.id
      })

    assert %{"errors" => errors} = json_response(conn, 400)
    assert Enum.any?(errors, &(&1["detail"] =~ "Exchange not found")), inspect(errors)
  end

  test "a role below developer is refused", %{conn: conn, tenant: tenant} do
    exchange = exchange!(tenant)

    conn =
      post_from_exchange(conn, tenant, key_for(tenant, :log_viewer), %{
        "exchange_id" => exchange.id
      })

    assert json_response(conn, 403)

    conn =
      post_from_exchange(build_conn(), tenant, key_for(tenant, :developer), %{
        "exchange_id" => exchange.id
      })

    assert json_response(conn, 201)
  end
end
