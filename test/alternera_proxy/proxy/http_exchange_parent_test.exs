defmodule AlterneraProxy.Proxy.HttpExchangeParentTest do
  @moduledoc """
  `http_exchanges.parent_exchange_id`: the exchange whose pipeline's Request
  step made this call. It is written by the recording path from the ctx key
  of the same name (nil when the ctx has none), and read back through the
  MCP `search_http_proxy_logs` tool, the JSON:API exchange index and
  `Proxy.ExchangeCalls`.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0, member_with_key: 2]

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Mcp.ProxyTools
  alias AlterneraProxy.Proxy.ExchangeCalls
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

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

  describe "recorded from the ctx" do
    defp record(tenant_id, ctx_extra) do
      Recording.start_stream(
        request_headers: [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "api.example.test"},
          {":path", "/call"}
        ],
        on_overflow: :truncate,
        tenant_id: tenant_id,
        url: "https://api.example.test/call"
      )
      |> Recording.capture_response_headers([{":status", "200"}])
      |> Recording.capture_response_data("ok")
      |> Recording.emit(
        Map.merge(
          %{tenant_id: tenant_id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"},
          ctx_extra
        )
      )
    end

    defp wait_for_parent(record_id, attempts \\ 100) do
      case TrafficRepo.query(
             "SELECT parent_exchange_id FROM http_exchanges WHERE id = $1",
             [Ecto.UUID.dump!(record_id)]
           ) do
        {:ok, %{rows: [[parent]]}} ->
          parent && Ecto.UUID.load!(parent)

        _ when attempts > 0 ->
          Process.sleep(20)
          wait_for_parent(record_id, attempts - 1)

        other ->
          flunk("no row for #{record_id}: #{inspect(other)}")
      end
    end

    test "the ctx's parent_exchange_id is stored on the row" do
      tenant = create_tenant()
      parent_id = Uniq.UUID.uuid7()

      assert {:ok, view} = record(tenant.id, %{parent_exchange_id: parent_id})
      assert wait_for_parent(view.id) == parent_id
    end

    test "a ctx without one stores nil" do
      tenant = create_tenant()

      assert {:ok, view} = record(tenant.id, %{})
      assert wait_for_parent(view.id) == nil
    end
  end

  describe "search" do
    setup %{conn: conn} do
      tenant = create_tenant()
      admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

      parent = seed(tenant, %{url: "https://api.example.com/parent"})
      other = seed(tenant, %{url: "https://api.example.com/other-parent"})
      call_a = seed(tenant, %{parent_exchange_id: parent.id})
      call_b = seed(tenant, %{parent_exchange_id: parent.id})
      other_call = seed(tenant, %{parent_exchange_id: other.id})

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
        |> put_req_header("content-type", "application/vnd.api+json")

      %{
        conn: conn,
        tenant: tenant,
        parent: parent,
        other: other,
        calls: [call_a, call_b],
        other_call: other_call
      }
    end

    test "a row that is not a call has no parent", ctx do
      assert Ash.get!(HttpExchange, ctx.parent.id, authorize?: false, tenant: ctx.tenant.id).parent_exchange_id ==
               nil
    end

    test "MCP search_http_proxy_logs filters by parent_exchange_id and reports it", ctx do
      actor = member_with_key(ctx.tenant, :tenant_admin)

      assert {:ok, %{logs: logs}} =
               ProxyTools
               |> Ash.ActionInput.for_action(
                 :search_http_proxy_logs,
                 %{hours: 1, parent_exchange_id: ctx.parent.id},
                 actor: actor,
                 tenant: ctx.tenant.id
               )
               |> Ash.run_action()

      assert Enum.sort(Enum.map(logs, & &1.id)) == Enum.sort(Enum.map(ctx.calls, & &1.id))
      assert Enum.all?(logs, &(&1.parent_exchange_id == ctx.parent.id))
    end

    test "MCP search without the filter returns every row, calls included", ctx do
      actor = member_with_key(ctx.tenant, :tenant_admin)

      assert {:ok, %{logs: logs}} =
               ProxyTools
               |> Ash.ActionInput.for_action(:search_http_proxy_logs, %{hours: 1},
                 actor: actor,
                 tenant: ctx.tenant.id
               )
               |> Ash.run_action()

      assert length(logs) == 5

      assert Enum.find(logs, &(&1.id == ctx.parent.id)) |> Map.has_key?(:parent_exchange_id) ==
               false
    end

    test "the JSON:API index filters by parent_exchange_id and returns the attribute", ctx do
      base = "/api/json/tenants/#{ctx.tenant.id}/http-exchanges"

      json =
        ctx.conn
        |> get("#{base}?parent_exchange_id=#{ctx.parent.id}")
        |> json_response(200)

      assert json["data"] |> Enum.map(& &1["id"]) |> Enum.sort() ==
               ctx.calls |> Enum.map(& &1.id) |> Enum.sort()

      assert Enum.all?(
               json["data"],
               &(&1["attributes"]["parent_exchange_id"] == ctx.parent.id)
             )
    end

    test "ExchangeCalls counts the calls per parent and builds the child query", ctx do
      assert ExchangeCalls.count_calls(ctx.tenant.id, [ctx.parent.id, ctx.other.id]) ==
               %{ctx.parent.id => 2, ctx.other.id => 1}

      assert ExchangeCalls.count_calls_of(ctx.tenant.id, ctx.parent.id) == 2
      assert ExchangeCalls.count_calls_of(ctx.tenant.id, ctx.other_call.id) == 0
      assert ExchangeCalls.count_calls(ctx.tenant.id, []) == %{}

      children =
        ctx.tenant.id
        |> ExchangeCalls.calls_query(ctx.parent.id)
        |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)

      assert Enum.sort(Enum.map(children, & &1.id)) == Enum.sort(Enum.map(ctx.calls, & &1.id))
    end

    test "another tenant's calls are not counted", ctx do
      other_tenant = create_tenant()
      assert ExchangeCalls.count_calls(other_tenant.id, [ctx.parent.id]) == %{}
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
