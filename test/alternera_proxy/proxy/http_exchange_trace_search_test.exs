defmodule AlterneraProxy.Proxy.HttpExchangeTraceSearchTest do
  @moduledoc """
  A trace (`Proxy.TraceContext`) found and shown outside the monitor: the
  MCP `search_http_proxy_logs` tool's `trace_id` argument and result field,
  and the JSON:API index's `trace_id` filter and `effective_trace_id`
  attribute. Every surface shows the trace as 32 lowercase hex, the row's
  own id for an exchange that started one.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0, member_with_key: 2]

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Mcp.ProxyTools
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TraceContext
  alias AlterneraProxy.TestHelpers

  @adopted "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"
  @adopted_hex "4bf92f3577b34da6a3ce929d0e0e4736"

  defp seed(tenant, attrs) do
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

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    root = seed(tenant, %{url: "https://api.example.com/root"})
    call = seed(tenant, %{trace_id: root.id, parent_exchange_id: root.id})
    adopted = seed(tenant, %{trace_id: @adopted})
    _untraced = seed(tenant, %{})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
      |> put_req_header("content-type", "application/vnd.api+json")

    %{conn: conn, tenant: tenant, root: root, call: call, adopted: adopted}
  end

  defp search(ctx, args) do
    actor = member_with_key(ctx.tenant, :tenant_admin)

    {:ok, %{logs: logs}} =
      ProxyTools
      |> Ash.ActionInput.for_action(:search_http_proxy_logs, Map.put(args, :hours, 1),
        actor: actor,
        tenant: ctx.tenant.id
      )
      |> Ash.run_action()

    logs
  end

  describe "MCP search_http_proxy_logs" do
    test "trace_id finds the trace's root and calls", ctx do
      logs = search(ctx, %{trace_id: TraceContext.to_hex(ctx.root.id)})

      assert Enum.sort(Enum.map(logs, & &1.id)) == Enum.sort([ctx.root.id, ctx.call.id])
      assert Enum.all?(logs, &(&1.trace_id == TraceContext.to_hex(ctx.root.id)))
    end

    test "trace_id takes a whole traceparent", ctx do
      logs = search(ctx, %{trace_id: "00-#{@adopted_hex}-00f067aa0ba902b7-01"})
      assert Enum.map(logs, & &1.id) == [ctx.adopted.id]
    end

    test "every result carries its trace, its own id for an exchange that started one", ctx do
      logs = search(ctx, %{})

      assert length(logs) == 4

      for log <- logs do
        assert log.trace_id =~ ~r/\A[0-9a-f]{32}\z/
      end

      assert Enum.find(logs, &(&1.id == ctx.adopted.id)).trace_id == @adopted_hex
      assert Enum.find(logs, &(&1.id == ctx.root.id)).trace_id == TraceContext.to_hex(ctx.root.id)
    end
  end

  describe "the JSON:API index" do
    test "filters by trace_id and returns effective_trace_id", ctx do
      base = "/api/json/tenants/#{ctx.tenant.id}/http-exchanges"

      json =
        ctx.conn
        |> get("#{base}?trace_id=#{TraceContext.to_hex(ctx.root.id)}")
        |> json_response(200)

      assert json["data"] |> Enum.map(& &1["id"]) |> Enum.sort() ==
               Enum.sort([ctx.root.id, ctx.call.id])

      assert Enum.all?(
               json["data"],
               &(&1["attributes"]["effective_trace_id"] == TraceContext.to_hex(ctx.root.id))
             )
    end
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

    api_key.__metadata__[:plaintext_api_key]
  end
end
