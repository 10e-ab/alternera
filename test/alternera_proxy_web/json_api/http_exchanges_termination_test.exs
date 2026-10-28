defmodule AlterneraProxyWeb.JsonApi.HttpExchangesTerminationTest do
  @moduledoc """
  JSON:API contract for feature 038 on
  `/api/json/tenants/:tenant_id/http-exchanges`: the five termination
  attributes are returned, `status_code` may be null, and the `termination`
  / `termination_phase` arguments filter the index — "completed" including rows
  recorded before the feature (NULL termination).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
      |> put_req_header("content-type", "application/vnd.api+json")

    seed = fn attrs ->
      base = %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://api.example.com/#{System.unique_integer([:positive])}",
        status_code: 200,
        request_headers: %{"host" => "api.example.com"},
        response_headers: %{},
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      }

      HttpExchange
      |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    legacy = seed.(%{url: "https://api.example.com/legacy"})
    completed = seed.(%{url: "https://api.example.com/ok", termination: nil})

    aborted =
      seed.(%{
        url: "https://api.example.com/gone",
        status_code: nil,
        termination: :client_aborted,
        termination_phase: :awaiting_response_head,
        termination_reason: :inbound_closed,
        response_delivered_bytes: 0,
        response_advertised_bytes: 7_900_000
      })

    {:ok,
     conn: conn, tenant_id: tenant.id, legacy: legacy, completed: completed, aborted: aborted}
  end

  defp exchanges_path(tenant_id, query \\ ""),
    do: "/api/json/tenants/#{tenant_id}/http-exchanges#{query}"

  defp ids(json), do: json["data"] |> Enum.map(& &1["id"]) |> Enum.sort()

  test "the five attributes are returned and status_code may be null", ctx do
    json = ctx.conn |> get(exchanges_path(ctx.tenant_id)) |> json_response(200)
    assert length(json["data"]) == 3

    aborted = Enum.find(json["data"], &(&1["id"] == ctx.aborted.id))["attributes"]
    assert aborted["status_code"] == nil
    assert aborted["termination"] == "client_aborted"
    assert aborted["termination_phase"] == "awaiting_response_head"
    assert aborted["termination_reason"] == "inbound_closed"
    assert aborted["response_delivered_bytes"] == 0
    assert aborted["response_advertised_bytes"] == 7_900_000

    legacy = Enum.find(json["data"], &(&1["id"] == ctx.legacy.id))["attributes"]
    assert legacy["termination"] == nil
    assert legacy["termination_phase"] == nil
  end

  test "termination=completed includes pre-feature rows", ctx do
    json =
      ctx.conn
      |> get(exchanges_path(ctx.tenant_id, "?termination=completed"))
      |> json_response(200)

    assert ids(json) == Enum.sort([ctx.legacy.id, ctx.completed.id])
  end

  test "termination=terminated", ctx do
    json =
      ctx.conn
      |> get(exchanges_path(ctx.tenant_id, "?termination=terminated"))
      |> json_response(200)

    assert ids(json) == [ctx.aborted.id]
  end

  test "termination accepts a comma list", ctx do
    json =
      ctx.conn
      |> get(exchanges_path(ctx.tenant_id, "?termination=client_aborted,upstream_aborted"))
      |> json_response(200)

    assert ids(json) == [ctx.aborted.id]
  end

  test "termination_phase filters", ctx do
    json =
      ctx.conn
      |> get(exchanges_path(ctx.tenant_id, "?termination_phase=awaiting_response_head"))
      |> json_response(200)

    assert ids(json) == [ctx.aborted.id]

    json =
      ctx.conn
      |> get(exchanges_path(ctx.tenant_id, "?termination_phase=request_body"))
      |> json_response(200)

    assert ids(json) == []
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
