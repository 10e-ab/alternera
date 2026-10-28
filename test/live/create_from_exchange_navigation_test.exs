defmodule AlterneraProxyWeb.CreateFromExchangeNavigationTest do
  @moduledoc """
  "Create Mock/Spy/Probe" on a recorded exchange opens the test editor and
  writes nothing.

  The row menu used to create the test on the click and report it in a toast
  that faded after ten seconds, which left the operator with a test they had
  never seen and could not have changed. It now navigates to the editor on a
  test `TestFromExchange` seeded — the full form, every field visible — and the
  save there is what creates it.

  What the seeded test contains is pinned by
  `create_from_exchange_parity_test.exs` and `test_from_exchange_test.exs`.
  What is pinned here is the navigation itself: that both surfaces send the
  operator to the same place with the same parameters, that the editor arrives
  pre-filled, and that walking away creates nothing.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test
  alias AlterneraProxyWeb.ProxyMonitor.HttpTab

  @editor_form "#test-editor-form"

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

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The layout renders flashes as client-side toasts, so they never appear in the
  # server-rendered markup. Read the assign instead.
  defp flash_error(view) do
    view.pid
    |> :sys.get_state()
    |> then(& &1.socket.assigns.flash)
    |> Phoenix.Flash.get(:error)
  end

  defp read_tests(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    tests
  end

  defp monitor_socket(ctx) do
    socket = %Phoenix.LiveView.Socket{}
    socket = %{socket | assigns: Map.put(socket.assigns, :flash, %{})}

    socket
    |> Phoenix.Component.assign(:current_user, ctx.user)
    |> Phoenix.Component.assign(:tenant_id, ctx.tenant.id)
    |> Phoenix.Component.assign(:return_to, "/monitor?http_page=2")
  end

  describe "the monitor's HTTP tab" do
    for {event, type} <- [
          {"create_mock", "mock"},
          {"create_assertion", "spy"},
          {"create_probe", "probe"}
        ] do
      test "sends #{event} to the editor for a #{type}", ctx do
        if unquote(type) == "probe", do: set_feature_flag(:probes_enabled, true)
        exchange = create_exchange(ctx.tenant)

        assert {:noreply, socket} =
                 HttpTab.handle_event(
                   unquote(event),
                   %{"request_id" => exchange.id},
                   monitor_socket(ctx)
                 )

        assert {:live, :redirect, %{to: to}} = socket.redirected
        assert to =~ "/tests/new"
        assert to =~ "type=#{unquote(type)}"
        assert to =~ "from_exchange=#{exchange.id}"
        assert to =~ "return_to="
      end
    end

    test "refuses create_probe with the probes feature off", ctx do
      set_feature_flag(:probes_enabled, false)
      exchange = create_exchange(ctx.tenant)

      assert {:noreply, socket} =
               HttpTab.handle_event(
                 "create_probe",
                 %{"request_id" => exchange.id},
                 monitor_socket(ctx)
               )

      refute socket.redirected
      assert socket.assigns.flash["error"] =~ "Probes are not enabled"
      assert read_tests(ctx.tenant) == []
    end

    test "creates nothing on the click", ctx do
      exchange = create_exchange(ctx.tenant)

      HttpTab.handle_event("create_mock", %{"request_id" => exchange.id}, monitor_socket(ctx))

      assert read_tests(ctx.tenant) == []
    end

    test "carries the page the operator came from, so the editor can send them back", ctx do
      exchange = create_exchange(ctx.tenant)

      {:noreply, socket} =
        HttpTab.handle_event("create_mock", %{"request_id" => exchange.id}, monitor_socket(ctx))

      {:live, :redirect, %{to: to}} = socket.redirected
      assert to =~ URI.encode_www_form("/monitor?http_page=2")
    end
  end

  describe "Search" do
    test "sends the operator to the same editor", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)
      {:ok, view, _html} = live(conn, ~p"/search")

      assert {:error, {:live_redirect, %{to: to}}} =
               render_click(view, "create_mock", %{"request_id" => exchange.id})

      assert to =~ "/tests/new"
      assert to =~ "type=mock"
      assert to =~ "from_exchange=#{exchange.id}"
      assert read_tests(tenant) == []
    end

    test "refuses create_probe with the probes feature off", %{conn: conn, tenant: tenant} do
      set_feature_flag(:probes_enabled, false)
      exchange = create_exchange(tenant)
      {:ok, view, _html} = live(conn, ~p"/search")

      html = render_click(view, "create_probe", %{"request_id" => exchange.id})

      assert is_binary(html), "expected no redirect, got #{inspect(html)}"
      assert read_tests(tenant) == []
    end

    test "sends create_probe to the editor with the probes feature on", %{
      conn: conn,
      tenant: tenant
    } do
      set_feature_flag(:probes_enabled, true)
      exchange = create_exchange(tenant)
      {:ok, view, _html} = live(conn, ~p"/search")

      assert {:error, {:live_redirect, %{to: to}}} =
               render_click(view, "create_probe", %{"request_id" => exchange.id})

      assert to =~ "type=probe"
    end
  end

  describe "the editor it lands on" do
    test "opens pre-filled from the exchange and still creates nothing", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}&return_to=/monitor")

      html = render_async(view, 5_000)

      assert has_element?(view, @editor_form)
      assert html =~ "GET https://api.example.com/users/123"
      # The editor's "created from" panel, which only a seeded test renders.
      assert has_element?(view, "#copy-exchange-id-#{exchange.id}")

      assert read_tests(tenant) == []
    end

    test "saving is what creates the test", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}&return_to=/monitor")

      render_async(view, 5_000)

      view |> form(@editor_form, test: %{}) |> render_submit()

      assert [mock] = read_tests(tenant)
      assert mock.type == :mock
      assert mock.created_from_request_id == exchange.id
      assert mock.name == "GET https://api.example.com/users/123"
    end

    test "the toast links to the test that was just created", %{conn: conn, tenant: tenant} do
      # The save navigates back to wherever the operator came from, so a message
      # naming the new test without a way to reach it leaves them hunting for it.
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}&return_to=/monitor")

      render_async(view, 5_000)

      view |> form(@editor_form, test: %{}) |> render_submit()

      assert [mock] = read_tests(tenant)

      # An explicit ceiling: the 500 ms default was occasionally just missed
      # when the suite runs as parallel partitions.
      assert_push_event(
        view,
        "notification",
        %{message: message, link: link, link_text: link_text},
        2_000
      )

      assert message =~ "created"
      assert link =~ "/tests/#{mock.id}/edit"
      # Following it and cancelling lands back where they started.
      assert link =~ "return_to=" <> URI.encode_www_form("/monitor")
      assert link_text == "Edit mock"
    end

    test "the toast names the type it created", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live(conn, ~p"/tests/new?type=spy&from_exchange=#{exchange.id}&return_to=/monitor")

      render_async(view, 5_000)

      view |> form(@editor_form, test: %{}) |> render_submit()

      assert_push_event(view, "notification", %{link_text: "Edit spy"})
    end

    test "the operator's edits win over the seed", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        live(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}&return_to=/monitor")

      render_async(view, 5_000)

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
        live(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}&return_to=/monitor")

      render_async(view, 5_000)

      assert flash_error(view) =~ "no recorded response"
      # A blank editor rather than a half-seeded one.
      assert has_element?(view, @editor_form)
      refute has_element?(view, "#copy-exchange-id-#{exchange.id}")
    end

    test "a mock from a WebSocket handshake (101) is refused and seeds nothing", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = create_exchange(tenant, %{status_code: 101, response_text_body: nil})

      {:ok, view, _html} =
        live(conn, ~p"/tests/new?type=mock&from_exchange=#{exchange.id}&return_to=/monitor")

      assert flash_error(view) =~ "Exchange answered 101, not a final status (200..599)"
      assert has_element?(view, @editor_form)
      refute has_element?(view, "#copy-exchange-id-#{exchange.id}")
    end

    test "an exchange that does not exist says so rather than failing silently", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/tests/new?type=mock&from_exchange=#{Ash.UUID.generate()}&return_to=/monitor"
        )

      render_async(view, 5_000)

      assert flash_error(view) =~ "Request not found"
      assert has_element?(view, @editor_form)
      assert read_tests(tenant) == []
    end

    test "a plain new test is unaffected by the seeding path", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tests/new?type=mock")

      view
      |> form(@editor_form, test: %{"name" => "Hand-made", "status_code" => "200"})
      |> render_submit()

      assert [mock] = read_tests(tenant)
      assert mock.name == "Hand-made"
      refute mock.created_from_request_id
    end
  end
end
