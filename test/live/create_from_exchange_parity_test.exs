defmodule AlterneraProxyWeb.CreateFromExchangeParityTest do
  @moduledoc """
  The same exchange, created through all four surfaces, must produce the same
  test.

  The monitor's HTTP tab, Search, the `Test.create_from_exchange` action behind
  JSON:API and the MCP `create_test_from_exchange` tool each used to build their
  own attributes, so the same click produced materially different tests — some
  with no source snapshot, one with no probe target, three with different
  condition sets. They all build through `Testing.TestFromExchange` now, and this
  is what pins that together.

  The two UI surfaces have since stopped creating anything at all: both navigate
  to the test editor on a test `TestFromExchange` seeded, and saving there is
  what writes it. That makes their agreement with each other structural, but it
  puts a whole editor between the seed and the row — so what this pins now is
  that a click-through with nothing touched still lands the same test the
  JSON:API action and the MCP tool write directly.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CreateFromExchangeDriver
  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxyWeb.ProxyMonitor.HttpTab

  # Everything the four surfaces are expected to agree on. `name` and
  # `description` are in here deliberately: Search used to prefix the type and
  # the LiveViews left the description empty.
  @compared_fields [
    :response_content_encoding,
    :name,
    :description,
    :type,
    :enabled,
    :priority,
    :conditions,
    :assertions,
    :labels,
    :request_headers,
    :query_params,
    :status_code,
    :response_headers,
    :response_text_body,
    :response_content_type,
    :response_delay_ms,
    :target_url,
    :target_method,
    :client_ip,
    :user_agent
  ]

  @request_headers %{
    "host" => "api.example.com",
    "user-agent" => "curl/8.4.0",
    "alternera-proxy-test-id" => "cart-42",
    "ALTERNERA-PROXY-TEST-SEQ" => "3"
  }

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Parity User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    exchange =
      AlterneraProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://api.example.com/users/123?page=2",
        status_code: 200,
        request_headers: @request_headers,
        query_params: %{"page" => "2"},
        response_headers: %{"content-type" => "application/json", "content-length" => "13"},
        response_text_body: ~s({"ok": true}),
        response_content_type: "application/json",
        response_time_us: 50_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, user: user, exchange: exchange}
  end

  # Every surface writes into the same tenant from the same exchange, so a
  # created test is identified as the one that was not there before.
  defp creating(tenant, fun) do
    before = MapSet.new(read_tests(tenant), & &1.id)
    fun.()

    case Enum.reject(read_tests(tenant), &MapSet.member?(before, &1.id)) do
      [created] -> created
      other -> flunk("expected exactly one new test, got #{length(other)}")
    end
  end

  defp read_tests(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    tests
  end

  defp via_monitor(ctx, event) do
    socket = %Phoenix.LiveView.Socket{}
    socket = %{socket | assigns: Map.put(socket.assigns, :flash, %{})}

    socket =
      socket
      |> Phoenix.Component.assign(:current_user, ctx.user)
      |> Phoenix.Component.assign(:tenant_id, ctx.tenant.id)
      |> Phoenix.Component.assign(:return_to, "/monitor")

    path =
      HttpTab.handle_event(event, %{"request_id" => ctx.exchange.id}, socket)
      |> CreateFromExchangeDriver.editor_path()

    creating(ctx.tenant, fn ->
      CreateFromExchangeDriver.create_via_editor(log_in_user(ctx.conn, ctx.user), path)
    end)
  end

  defp via_search(ctx, event) do
    conn = log_in_user(ctx.conn, ctx.user)
    {:ok, view, _html} = live(conn, ~p"/search")

    path =
      view
      |> render_click(event, %{"request_id" => ctx.exchange.id})
      |> CreateFromExchangeDriver.editor_path()

    creating(ctx.tenant, fn ->
      CreateFromExchangeDriver.create_via_editor(conn, path)
    end)
  end

  defp via_action(ctx, type) do
    creating(ctx.tenant, fn ->
      Test
      |> Ash.Changeset.for_create(
        :create_from_exchange,
        %{exchange_id: ctx.exchange.id, type: type},
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
    end)
  end

  defp via_mcp(ctx, type) do
    creating(ctx.tenant, fn ->
      {:ok, _result} =
        TestingTools
        |> Ash.ActionInput.for_action(
          :create_test_from_exchange,
          %{exchange_id: ctx.exchange.id, type: Atom.to_string(type)},
          actor: AlterneraProxy.SystemActor.new(),
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()
    end)
  end

  defp comparable(test), do: Map.take(test, @compared_fields)

  describe "all four surfaces agree" do
    test "on a mock", ctx do
      monitor = via_monitor(ctx, "create_mock")

      assert comparable(via_search(ctx, "create_mock")) == comparable(monitor)
      assert comparable(via_action(ctx, :mock)) == comparable(monitor)
      assert comparable(via_mcp(ctx, :mock)) == comparable(monitor)

      # And the shared shape is the intended one, not merely consistent.
      assert monitor.type == :mock
      assert monitor.name == "GET https://api.example.com/users/123"
      assert monitor.conditions["2"]["value"] == "cart-42"
      assert monitor.request_headers == @request_headers
      assert monitor.response_headers == %{"content-type" => "application/json"}

      # The labels auto mode attaches, so a mock created by hand groups and
      # filters alongside one the proxy created from the same call.
      assert monitor.labels == %{
               "host" => "api.example.com",
               "path" => "/users/123",
               "method" => "GET",
               "test-id" => "cart-42",
               "test-seq" => "3"
             }
    end

    test "on a spy", ctx do
      monitor = via_monitor(ctx, "create_assertion")

      assert comparable(via_search(ctx, "create_assertion")) == comparable(monitor)
      assert comparable(via_action(ctx, :spy)) == comparable(monitor)
      assert comparable(via_mcp(ctx, :spy)) == comparable(monitor)

      assert monitor.type == :spy
      assert monitor.conditions["2"]["value"] == "cart-42"
      assert monitor.labels["test-id"] == "cart-42"
    end

    test "on a probe (MCP creates no probes)", ctx do
      set_feature_flag(:probes_enabled, true)
      monitor = via_monitor(ctx, "create_probe")

      assert comparable(via_search(ctx, "create_probe")) == comparable(monitor)
      assert comparable(via_action(ctx, :probe)) == comparable(monitor)

      assert monitor.type == :probe
      assert monitor.conditions == %{}
      assert monitor.target_url == "https://api.example.com/users/123?page=2"

      # A probe is addressed by no test id, so it carries no `test-id` label
      # rather than a blank one that filters as a value.
      assert monitor.labels == %{
               "host" => "api.example.com",
               "path" => "/users/123",
               "method" => "GET",
               "test-seq" => "3"
             }
    end
  end

  test "every surface records the source snapshot", ctx do
    for test_record <- [
          via_monitor(ctx, "create_mock"),
          via_search(ctx, "create_mock"),
          via_action(ctx, :mock),
          via_mcp(ctx, :mock)
        ] do
      assert test_record.source_exchange_snapshot
      assert test_record.source_exchange_snapshot_at
    end
  end
end
