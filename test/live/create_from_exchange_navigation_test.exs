defmodule AlterneraWeb.CreateFromExchangeNavigationTest do
  @moduledoc """
  "Create Mock/Spy/Probe" on a recorded exchange opens the test editor and
  writes nothing.

  The row menu used to create the test on the click and report it in a toast
  that faded after ten seconds, which left the operator with a test they had
  never seen and could not have changed. It opens the editor as a Workbench tab
  on a test `TestFromExchange` seeded — the full form, every field visible — and
  the save there is what creates it.

  What the seeded test contains is pinned by
  `create_from_exchange_parity_test.exs` and `test_from_exchange_test.exs`.
  What is pinned here is the way there: that both surfaces ask for the same tab,
  that the editor arrives
  pre-filled, and that walking away creates nothing.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers, only: [asked_tab: 1, live_test_editor: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.CreateFromExchangeDriver
  alias Alternera.Testing.Test

  @editor_form "#p0-test-editor-form"
  @notice "#p0-wb-test-editor-notice"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Create From Exchange User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    %{tenant: tenant, user: user, conn: log_in_user(conn, user)}
  end

  defp create_exchange(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    Alternera.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp read_tests(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    tests
  end

  describe "the monitor's HTTP tab" do
    for {event, type} <- [
          {"create_mock", "mock"},
          {"create_assertion", "spy"},
          {"create_probe", "probe"}
        ] do
      test "sends #{event} to the editor for a #{type}, and creates nothing", ctx do
        if unquote(type) == "probe", do: set_feature_flag(:probes_enabled, true)
        exchange = create_exchange(ctx.tenant)

        assert CreateFromExchangeDriver.ask_in_monitor(ctx.conn, unquote(event), exchange) ==
                 "test:new?from_exchange=#{exchange.id}&type=#{unquote(type)}"

        assert read_tests(ctx.tenant) == []
      end
    end

    test "refuses create_probe with the probes feature off", ctx do
      set_feature_flag(:probes_enabled, false)
      exchange = create_exchange(ctx.tenant)
      {:ok, view, _html} = live(ctx.conn, "/monitor")

      view
      |> with_target("#http-tab")
      |> render_click("create_probe", %{"request_id" => exchange.id})

      assert_push_event(view, "notification", %{message: "Probes are not enabled"})
      refute_push_event(view, "workbench:open", %{})
      assert read_tests(ctx.tenant) == []
    end
  end

  describe "Search" do
    test "sends the operator to the same editor", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)
      {:ok, view, _html} = live(conn, ~p"/search")

      render_click(view, "create_mock", %{"request_id" => exchange.id})
      assert asked_tab(view) == "test:new?from_exchange=#{exchange.id}&type=mock"
      assert read_tests(tenant) == []
    end

    test "refuses create_probe with the probes feature off", %{conn: conn, tenant: tenant} do
      set_feature_flag(:probes_enabled, false)
      exchange = create_exchange(tenant)
      {:ok, view, _html} = live(conn, ~p"/search")

      render_click(view, "create_probe", %{"request_id" => exchange.id})
      refute_push_event(view, "workbench:open", %{})
      assert read_tests(tenant) == []
    end

    test "sends create_probe to the editor with the probes feature on", %{
      conn: conn,
      tenant: tenant
    } do
      set_feature_flag(:probes_enabled, true)
      exchange = create_exchange(tenant)
      {:ok, view, _html} = live(conn, ~p"/search")

      render_click(view, "create_probe", %{"request_id" => exchange.id})
      assert asked_tab(view) =~ "type=probe"
    end
  end

  describe "the editor it lands on" do
    test "opens pre-filled from the exchange and still creates nothing", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live_test_editor(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}")

      html = render(view)

      assert has_element?(view, @editor_form)
      assert html =~ "GET https://api.example.com/users/123"
      # The editor's "created from" panel, which only a seeded test renders.
      assert has_element?(view, "#p0-copy-exchange-id-#{exchange.id}")

      assert read_tests(tenant) == []
    end

    test "saving is what creates the test", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live_test_editor(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}")

      view |> form(@editor_form, test: %{}) |> render_submit()

      assert [mock] = read_tests(tenant)
      assert mock.type == :mock
      assert mock.created_from_request_id == exchange.id
      assert mock.name == "GET https://api.example.com/users/123"
    end

    test "the operator's edits win over the seed", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live_test_editor(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}")

      view
      |> form(@editor_form,
        test: %{"name" => "Renamed before saving", "priority" => "5", "enabled" => "false"}
      )
      |> render_submit()

      assert [mock] = read_tests(tenant)
      assert mock.name == "Renamed before saving"
      assert mock.priority == 5
      refute mock.enabled
    end

    test "an exchange with no recorded response says so and seeds nothing", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = create_exchange(tenant, %{status_code: nil})

      {:ok, view, _html} =
        live_test_editor(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}")

      assert has_element?(view, @notice, "no recorded response")
      # A blank editor rather than a half-seeded one.
      assert has_element?(view, @editor_form)
      refute has_element?(view, "#p0-copy-exchange-id-#{exchange.id}")
    end

    test "a mock from a WebSocket handshake (101) is refused and seeds nothing", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = create_exchange(tenant, %{status_code: 101, response_text_body: nil})

      {:ok, view, _html} =
        live_test_editor(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}")

      assert has_element?(view, @notice, "Exchange answered 101, not a final status (200..599)")
      assert has_element?(view, @editor_form)
      refute has_element?(view, "#p0-copy-exchange-id-#{exchange.id}")
    end

    test "an exchange that does not exist says so rather than failing silently", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} =
        live_test_editor(
          conn,
          ~p"/tests/new?type=mock&from_exchange=#{Ash.UUID.generate()}"
        )

      assert has_element?(view, @notice, "Request not found")
      assert has_element?(view, @editor_form)
      assert read_tests(tenant) == []
    end

    test "a plain new test is unaffected by the seeding path", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live_test_editor(conn, ~p"/tests/new?type=mock")

      view
      |> form(@editor_form, test: %{"name" => "Hand-made", "status_code" => "200"})
      |> render_submit()

      assert [mock] = read_tests(tenant)
      assert mock.name == "Hand-made"
      refute mock.created_from_request_id
    end
  end
end
