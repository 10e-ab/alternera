defmodule AlterneraProxyWeb.JsonApi.HttpExchangesDerivedFieldsTest do
  @moduledoc """
  JSON:API contract for the three exchange fields that are calculations
  rather than columns (`user_agent`, `pipelines_applied`, `test_executed`):
  `/api/json/tenants/:tenant_id/http-exchanges` still returns them, with the
  values their source columns give.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.TestHelpers

  test "the derived fields are returned with their values", %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://api.example.com/derived",
        status_code: 200,
        request_headers: %{"Host" => "api.example.com", "User-Agent" => "curl/8.7.1"},
        response_headers: %{},
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now(),
        applied_pipeline_ids: [Ecto.UUID.generate()]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    json =
      conn
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
      |> put_req_header("content-type", "application/vnd.api+json")
      |> get("/api/json/tenants/#{tenant.id}/http-exchanges")
      |> json_response(200)

    attributes = Enum.find(json["data"], &(&1["id"] == exchange.id))["attributes"]

    assert attributes["user_agent"] == "curl/8.7.1"
    assert attributes["pipelines_applied"] == true
    assert attributes["test_executed"] == false
  end

  defp mint_api_key(user, role) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "test key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key] || api_key.__metadata__[:api_key] ||
      raise "api key plaintext not in metadata: #{inspect(Map.keys(api_key.__metadata__ || %{}))}"
  end
end
