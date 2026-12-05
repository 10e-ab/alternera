defmodule AlterneraWeb.ProxyMonitor.MaskingRevealTest do
  @moduledoc """
  The monitor shows recorded values masked to everyone. A viewer who may
  look at them (`Alternera.MaskingAccess`: an Administrator, or a member
  granted "May see masked values") gets a peek button beside each masked
  value on the HTTP, WebSocket Sessions and WebSocket Messages tabs, which
  shows that one value in place and hides it again. Nobody else is sent a
  button or a stored value, and the peek event is refused if their client
  sends it anyway.

  A body download follows the permission: the stored bytes for a permitted
  viewer, the masked body for everyone else.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to be in the global one.
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.SettingsCache
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.ReplayModal
  alias Ecto.Adapters.SQL.Sandbox

  @mask Alternera.Settings.default_mask_value()
  @bearer "Bearer http-sekrit"
  @param "tok-http-123"
  @card "4111-2222-3333"

  # The tenant and its members are built once, on one sandbox connection
  # each test joins behind a savepoint it rolls back to
  # (`DataCase.start_shared_sandbox/1`), so a test's exchanges and role
  # changes are gone before the next one starts.
  setup_all do
    shared = Alternera.DataCase.start_shared_sandbox()
    # The module runs alone, so the connection is shared for the global
    # settings cache's own read of the tenant (its active certificate).
    :ok = Sandbox.mode(Alternera.Repo, {:shared, shared.shared_sandbox})
    on_exit(fn -> Sandbox.mode(Alternera.Repo, :manual) end)

    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    # Into the application-wide cache the LiveView reads: from a process
    # without this one's isolated instance (`start_shared_sandbox/1`).
    :ok =
      Task.async(fn -> SettingsCache.update_tenant_settings_sync(tenant.id, tenant) end)
      |> Task.await()

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    viewer = MaskingFixtures.member(tenant, "log_viewer")
    # Replays take the test admin role, which may not see masked values either.
    tester = MaskingFixtures.member(tenant, "test_admin")

    Map.merge(shared, %{tenant: tenant, admin: admin, viewer: viewer, tester: tester})
  end

  defp exchange(tenant, attrs \\ %{}) do
    body = ~s({"card": "#{@card}", "note": "lunch"})

    ListFixtures.create_http_exchange(
      tenant,
      Map.merge(
        %{
          url: "https://reveal.example.test/pay?token=#{@param}",
          request_headers: %{"Authorization" => @bearer, "X-Visible" => "shown-header"},
          query_params: %{"token" => @param, "room" => "shown-param"},
          response_storage_type: :inline_text,
          response_text_body: body,
          response_body_size: byte_size(body),
          response_content_type: "application/json"
        },
        attrs
      )
    )
  end

  defp expand_exchange(view, id) do
    view
    |> element("[data-row-id='#{id}'] .main-row-content")
    |> render_click()
  end

  # A peek answers with events that change the value in place; the page the
  # server holds does not change (the row is in a stream, and is not
  # inserted again). `peek/2` presses the button as it is drawn, which stays
  # the eye until the row is drawn again, and returns what was pushed.
  defp peek(view, ref), do: press(view, ref, "reveal_masked_value", true)
  defp hide(view, ref), do: press(view, ref, "hide_masked_value", false)

  defp press(view, ref, event, shown) do
    button = element(view, "[data-peek][phx-value-row='#{ref}']")
    target = button |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute("phx-target")

    before = render(view)
    drop_row_events()

    # The page switches the button's event in place; the server is sent the
    # event the button carries at the time.
    view
    |> with_target("[data-phx-component='#{hd(target)}']")
    |> render_click(event, %{"row" => ref})

    assert_push_event(view, "peek_value", %{ref: ^ref, shown: ^shown} = pushed)

    body =
      if String.ends_with?(ref, ["_body", ":payload"]) do
        assert_push_event(view, "update_body_display", %{"swap_content" => true} = swap)
        swap["content"]
      end

    # Nothing else moved: the page is what it was, no row was inserted again.
    assert render(view) == before
    refute_push_event(view, "mark_row_expand_queued", %{}, 0)

    Enum.join(
      [pushed[:text], pushed[:html], pushed[:copy_text], body]
      |> Enum.reject(&is_nil/1),
      "\n"
    )
  end

  # The row events of what came before (the expansion of the row).
  defp drop_row_events do
    receive do
      {_ref, {:push_event, "mark_row_expand_queued", _payload}} -> drop_row_events()
    after
      0 -> :ok
    end
  end

  defp peekable?(view, ref), do: has_element?(view, "[data-peek][phx-value-row='#{ref}']")

  defp assigns_of(view, component_id) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {_module, ^component_id, assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  describe "HTTP tab" do
    test "a log viewer sees masked values, no button and no stored value", ctx do
      ex = exchange(ctx.tenant)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)

      html = expand_exchange(view, ex.id)
      refute has_element?(view, "[data-peek]")
      refute html =~ @bearer
      refute html =~ @param
      refute html =~ @card
      assert html =~ @mask
      assert html =~ "shown-header"
    end

    test "a peek pushed by hand is refused for a viewer without the permission", ctx do
      ex = exchange(ctx.tenant)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ex.id)

      for ref <- [
            MaskingFixtures.ref("http", ex, "request_header", "Authorization"),
            MaskingFixtures.ref("http", ex, "response_body")
          ] do
        html =
          view
          |> with_target("#http-tab")
          |> render_click("reveal_masked_value", %{"row" => ref})

        refute html =~ @bearer
        refute html =~ @card
        assert_push_event(view, "notification", %{type: "error", message: message})
        assert message =~ "not allowed"
      end

      assert assigns_of(view, "http-tab").peeked == %{}
      refute has_element?(view, "[data-peek]")
    end

    test "an Administrator peeks at one header, and only that one is shown", ctx do
      ex = exchange(ctx.tenant)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)

      html = expand_exchange(view, ex.id)
      refute html =~ @bearer
      refute html =~ @param
      refute html =~ @card
      assert html =~ @mask

      header = MaskingFixtures.ref("http", ex, "request_header", "Authorization")
      param = MaskingFixtures.ref("http", ex, "query_param", "token")
      body = MaskingFixtures.ref("http", ex, "response_body")

      # A button per masked value, none beside a value that is not masked.
      assert peekable?(view, header)
      assert peekable?(view, param)
      assert peekable?(view, body)
      refute peekable?(view, MaskingFixtures.ref("http", ex, "request_header", "X-Visible"))
      refute peekable?(view, MaskingFixtures.ref("http", ex, "query_param", "room"))

      assert has_element?(
               view,
               "[data-peek=show][phx-value-row='#{header}'][aria-label='Show value'][title='Show value']"
             )

      # What is sent is that one value, for the page to put in its cell.
      assert peek(view, header) == @bearer
      assert assigns_of(view, "http-tab").peeked == %{header => @bearer}

      assert peek(view, param) == @param
      assert assigns_of(view, "http-tab").peeked == %{header => @bearer, param => @param}

      # Hiding sends the mask back, and leaves the other value alone.
      assert hide(view, header) == @mask
      assert assigns_of(view, "http-tab").peeked == %{param => @param}

      assert hide(view, param) == @mask
      assert assigns_of(view, "http-tab").peeked == %{}
    end

    test "a row drawn again shows what is peeked at, with the button to hide it", ctx do
      ex = exchange(ctx.tenant)
      header = MaskingFixtures.ref("http", ex, "request_header", "Authorization")

      draw = fn values ->
        render_component(&HttpExchangeComponents.http_exchange_details/1,
          exchange: Map.put(ex, :expanded, true),
          tenant_id: ctx.tenant.id,
          masking_enabled: true,
          mask_headers: ["authorization"],
          mask_query_params: ["token"],
          peek: %{target: nil, values: values}
        )
      end

      masked = draw.(%{})
      refute masked =~ @bearer
      assert masked =~ ~s(data-peek="show")
      refute masked =~ ~s(data-peek="hide")

      shown = draw.(%{header => @bearer})
      assert shown =~ @bearer
      refute shown =~ @param
      assert shown =~ ~s(data-peek="hide")
      assert shown =~ ~s(aria-label="Hide value")
      assert shown =~ ~s(title="Hide value")

      # One button element in both states: the same attributes, switched.
      for html <- [masked, shown] do
        [{"button", _attrs, children}] =
          html
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("button[phx-value-row='#{header}']")
          |> LazyHTML.to_tree()

        assert [{"span", eye, []}, {"span", eye_slash, []}] = Enum.reject(children, &is_binary/1)
        assert List.keyfind(eye, "class", 0) |> elem(1) =~ "hero-eye "
        assert List.keyfind(eye_slash, "class", 0) |> elem(1) =~ "hero-eye-slash "
      end
    end

    test "a body with masked parts gets one button, which swaps it", ctx do
      ex = exchange(ctx.tenant)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ex.id)

      ref = MaskingFixtures.ref("http", ex, "response_body")

      raw = %{
        "body_id" => "body-response-#{ex.id}",
        "record_id" => ex.id,
        "record_type" => "response"
      }

      view |> with_target("#http-tab") |> render_click("show_raw_body", raw)
      assert_push_event(view, "update_body_display", %{"content" => masked})
      refute masked =~ @card

      html = peek(view, ref)
      assert html =~ @card
      refute html =~ @bearer

      # The body controls read what is shown.
      view |> with_target("#http-tab") |> render_click("show_raw_body", raw)
      assert_push_event(view, "update_body_display", %{"content" => stored})
      assert stored =~ @card

      html = hide(view, ref)
      refute html =~ @card
      assert html =~ "lunch"
    end

    test "a body without masked parts gets no button", ctx do
      ex = exchange(ctx.tenant, %{response_text_body: ~s({"note": "lunch"})})
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ex.id)

      refute peekable?(view, MaskingFixtures.ref("http", ex, "response_body"))
      assert peekable?(view, MaskingFixtures.ref("http", ex, "request_header", "Authorization"))
    end

    test "the preview of a file-stored text body is masked, and peeked at", ctx do
      # The secret sits past the start of the file: the body is masked whole
      # before the preview is cut from it.
      body = String.duplicate("x", 200) <> ~s( {"card": "#{@card}", "note": "lunch"})
      path = MaskingFixtures.body_file(ctx.tenant, body)

      ex =
        exchange(ctx.tenant, %{
          response_storage_type: :file,
          response_text_body: nil,
          response_body_file_path: path,
          response_body_size: byte_size(body),
          response_content_type: "text/plain"
        })

      {:ok, viewer_view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(viewer_view, 5_000)
      html = expand_exchange(viewer_view, ex.id)
      assert html =~ "lunch"
      refute html =~ @card
      refute has_element?(viewer_view, "[data-peek]")

      {:ok, view, _html} = live(log_in_user(build_conn(), ctx.admin), "/monitor")
      render_async(view, 5_000)
      html = expand_exchange(view, ex.id)
      refute html =~ @card

      assert peek(view, MaskingFixtures.ref("http", ex, "response_body")) =~ @card
    end

    test "what was peeked at goes when the row collapses or the page is loaded again", ctx do
      ex = exchange(ctx.tenant)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ex.id)

      header = MaskingFixtures.ref("http", ex, "request_header", "Authorization")
      assert peek(view, header) =~ @bearer

      expand_exchange(view, ex.id)
      refute has_element?(view, "[data-row-id='#{ex.id}'][data-expanded]")
      assert assigns_of(view, "http-tab").peeked == %{}

      html = expand_exchange(view, ex.id)
      refute html =~ @bearer

      assert peek(view, header) =~ @bearer
      view |> with_target("#http-tab") |> render_click("refresh", %{})
      html = render(view)
      assert has_element?(view, "[data-row-id='#{ex.id}'][data-expanded]")
      refute html =~ @bearer
      assert assigns_of(view, "http-tab").peeked == %{}
    end

    test "the rows held are the masked ones, peeked at or not", ctx do
      session = ListFixtures.create_ws_session(ctx.tenant, %{})
      payload = ~s({"card": "#{@card}", "note": "lunch"})

      message =
        ListFixtures.create_ws_message(ctx.tenant, session, %{
          payload_text: payload,
          payload_preview: payload
        })

      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.admin), "/monitor?monitor_tab=websocket_messages")

      render_async(view, 5_000)

      view
      |> element("[phx-click=toggle_expand][phx-value-id='#{message.id}']")
      |> render_click()

      assert peek(view, MaskingFixtures.ref("wsm", message, "payload")) =~ @card

      held = assigns_of(view, "websocket-messages-tab").expanded_message_cache
      refute inspect(held, limit: :infinity, printable_limit: :infinity) =~ @card
    end
  end

  describe "a member granted \"May see masked values\"" do
    setup ctx do
      MaskingFixtures.grant_view_unmasked(ctx.viewer, ctx.tenant)
      {:ok, ex: exchange(ctx.tenant)}
    end

    test "gets the buttons while the gate is on", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)

      html = expand_exchange(view, ctx.ex.id)
      refute html =~ @bearer

      header = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")
      assert peek(view, header) =~ @bearer
    end

    test "gets none while the gate is off, and is refused", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)

      html = expand_exchange(view, ctx.ex.id)
      refute html =~ @bearer
      refute has_element?(view, "[data-peek]")

      header = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")

      html =
        view
        |> with_target("#http-tab")
        |> render_click("reveal_masked_value", %{"row" => header})

      refute html =~ @bearer
    end
  end

  describe "body download" do
    setup ctx do
      body = ~s({"card": "#{@card}", "note": "lunch"})
      path = MaskingFixtures.body_file(ctx.tenant, body)

      ex =
        exchange(ctx.tenant, %{
          response_storage_type: :file,
          response_text_body: nil,
          response_body_file_path: path,
          response_body_size: byte_size(body),
          response_content_type: "application/json"
        })

      {:ok, ex: ex, body: body, path: path}
    end

    defp download(view, ex) do
      render_click(view, "download_body", %{"record-id" => ex.id, "type" => "response"})
      assert_push_event(view, "download", %{"content" => content, "filename" => filename})
      {Base.decode64!(content), filename}
    end

    test "is masked for a log viewer", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)

      {content, filename} = download(view, ctx.ex)
      refute content =~ @card
      assert content =~ @mask
      assert content =~ "lunch"
      assert filename == Path.basename(ctx.path)
    end

    test "is the stored bytes for an Administrator, peeking or not", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)

      assert {content, _filename} = download(view, ctx.ex)
      assert content == ctx.body
    end

    test "is refused for a log viewer when a compressed body cannot be inflated", ctx do
      path = MaskingFixtures.body_file(ctx.tenant, "not gzip at all")

      ex =
        exchange(ctx.tenant, %{
          response_headers: %{"content-encoding" => "gzip"},
          response_body_decompressed: false,
          response_storage_type: :file,
          response_text_body: nil,
          response_body_file_path: path,
          response_body_size: 15,
          response_content_type: "application/json"
        })

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)

      render_click(view, "download_body", %{"record-id" => ex.id, "type" => "response"})
      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "cannot be decompressed"
      refute_push_event(view, "download", %{})
    end
  end

  describe "WebSocket tabs" do
    setup ctx do
      session =
        ListFixtures.create_ws_session(ctx.tenant, %{
          upstream_url: "wss://ws.example.test/sock?token=#{@param}&room=shown-param",
          upstream_host: "ws.example.test",
          headers: %{"Authorization" => @bearer, "X-Visible" => "shown-header"},
          query_params: %{"token" => @param, "room" => "shown-param"}
        })

      payload = ~s({"card": "#{@card}", "note": "lunch"})

      message =
        ListFixtures.create_ws_message(ctx.tenant, session, %{
          payload_text: payload,
          payload_preview: payload
        })

      {:ok, session: session, message: message}
    end

    defp expand(view, id) do
      view |> element("[phx-click=toggle_expand][phx-value-id='#{id}']") |> render_click()
      render(view)
    end

    test "a session's URL, header and query param are peeked at one by one", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.admin), "/monitor?monitor_tab=websocket")

      render_async(view, 5_000)

      html = expand(view, ctx.session.id)
      assert html =~ "ws.example.test/sock"
      refute html =~ @param
      refute html =~ @bearer
      assert html =~ @mask

      url = MaskingFixtures.ref("wss", ctx.session, "url")
      header = MaskingFixtures.ref("wss", ctx.session, "header", "Authorization")
      param = MaskingFixtures.ref("wss", ctx.session, "query_param", "token")

      html = peek(view, header)
      assert html =~ @bearer
      refute html =~ @param

      html = hide(view, header)
      refute html =~ @bearer

      # The URL is drawn and copied whole while it is peeked at.
      html = peek(view, url)
      assert html =~ "sock?token=#{@param}"
      refute html =~ @bearer

      html = hide(view, url)
      refute html =~ @param

      assert peek(view, param) =~ @param

      # Collapsing drops it.
      expand(view, ctx.session.id)
      refute expand(view, ctx.session.id) =~ @param
    end

    test "a session URL without masked query values gets no button", ctx do
      plain =
        ListFixtures.create_ws_session(ctx.tenant, %{
          upstream_url: "wss://plain.example.test/sock?room=shown-param",
          query_params: %{"room" => "shown-param"}
        })

      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.admin), "/monitor?monitor_tab=websocket")

      render_async(view, 5_000)

      expand(view, plain.id)
      refute peekable?(view, MaskingFixtures.ref("wss", plain, "url"))
    end

    test "a log viewer gets no button on the session tab", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.viewer), "/monitor?monitor_tab=websocket")

      render_async(view, 5_000)

      html = expand(view, ctx.session.id)
      refute has_element?(view, "[data-peek]")
      refute html =~ @param
      refute html =~ @bearer

      html =
        view
        |> with_target("#websocket-tab")
        |> render_click("reveal_masked_value", %{
          "row" => MaskingFixtures.ref("wss", ctx.session, "url")
        })

      refute html =~ @param
    end

    test "a message's payload and its session's header are peeked at", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.admin), "/monitor?monitor_tab=websocket_messages")

      render_async(view, 5_000)

      html = expand(view, ctx.message.id)
      assert html =~ "lunch"
      refute html =~ @card
      refute html =~ @bearer

      payload = MaskingFixtures.ref("wsm", ctx.message, "payload")
      header = MaskingFixtures.ref("wss", ctx.message, "header", "Authorization")

      html = peek(view, payload)
      assert html =~ @card
      refute html =~ @bearer

      assert peek(view, header) == @bearer

      html = hide(view, payload)
      refute html =~ @card
      assert html =~ "lunch"

      assert assigns_of(view, "websocket-messages-tab").peeked == %{header => @bearer}
    end

    test "a payload without masked parts gets no button, a log viewer none at all", ctx do
      plain = ListFixtures.create_ws_message(ctx.tenant, ctx.session, %{payload_text: "hello"})

      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.admin), "/monitor?monitor_tab=websocket_messages")

      render_async(view, 5_000)

      expand(view, plain.id)
      refute peekable?(view, MaskingFixtures.ref("wsm", plain, "payload"))

      {:ok, viewer_view, _html} =
        live(log_in_user(build_conn(), ctx.viewer), "/monitor?monitor_tab=websocket_messages")

      render_async(viewer_view, 5_000)

      html = expand(viewer_view, ctx.message.id)
      refute has_element?(viewer_view, "[data-peek]")
      refute html =~ @card
    end

    test "a permitted viewer's payload filter matches the stored value", ctx do
      path = "/monitor?monitor_tab=websocket_messages&payload=#{@card}&time_range=60"

      {:ok, admin_view, _html} = live(log_in_user(ctx.conn, ctx.admin), path)
      render_async(admin_view, 5_000)
      # Found, and shown masked. (The page as a whole carries the term in
      # the filter field.)
      row = admin_view |> element("[data-row-id='#{ctx.message.id}']") |> render()
      assert row =~ "lunch"
      refute row =~ @card

      {:ok, viewer_view, _html} = live(log_in_user(build_conn(), ctx.viewer), path)
      render_async(viewer_view, 5_000)
      refute render(viewer_view) =~ "data-row-id=\"#{ctx.message.id}\""
    end
  end

  describe "URL filters" do
    # The URL filters of the WebSocket tabs read the path only, the half a
    # row renders (QueryBuilder.apply_url_path_filter/3, url_path/1), in the
    # database and on live rows alike. The query string, where a masked
    # param's value sits, is out of their reach for every viewer.
    setup ctx do
      session =
        ListFixtures.create_ws_session(ctx.tenant, %{
          upstream_url: "wss://urlfilter.example.test/sock?token=#{@param}",
          upstream_host: "urlfilter.example.test",
          query_params: %{"token" => @param}
        })

      message = ListFixtures.create_ws_message(ctx.tenant, session, %{payload_text: "hello"})
      {:ok, session: session, message: message}
    end

    for {role, user} <- [{"log viewer", :viewer}, {"tenant admin", :admin}] do
      test "a #{role}'s session URL filter does not reach a masked query value", ctx do
        conn = log_in_user(ctx.conn, Map.fetch!(ctx, unquote(user)))

        {:ok, view, _html} =
          live(conn, "/monitor?monitor_tab=websocket&ws_url=#{@param}&time_range=60")

        render_async(view, 5_000)

        refute has_element?(view, "[data-row-id='#{ctx.session.id}']")

        {:ok, view, _html} =
          live(conn, "/monitor?monitor_tab=websocket&ws_url=urlfilter.example&time_range=60")

        render_async(view, 5_000)

        assert has_element?(view, "[data-row-id='#{ctx.session.id}']")
      end

      test "a #{role}'s message URL filter does not reach a masked query value", ctx do
        conn = log_in_user(ctx.conn, Map.fetch!(ctx, unquote(user)))

        {:ok, view, _html} =
          live(conn, "/monitor?monitor_tab=websocket_messages&msg_url=#{@param}&time_range=60")

        render_async(view, 5_000)

        refute has_element?(view, "[data-row-id='#{ctx.message.id}']")

        {:ok, view, _html} =
          live(
            conn,
            "/monitor?monitor_tab=websocket_messages&msg_url=urlfilter.example&time_range=60"
          )

        render_async(view, 5_000)

        assert has_element?(view, "[data-row-id='#{ctx.message.id}']")
      end

      test "a live session is not admitted on a masked query value for a #{role}", ctx do
        conn = log_in_user(ctx.conn, Map.fetch!(ctx, unquote(user)))

        {:ok, view, _html} =
          live(conn, "/monitor?monitor_tab=websocket&ws_url=#{@param}&time_range=60")

        render_async(view, 5_000)

        live_session = %{
          ctx.session
          | id: Uniq.UUID.uuid7(),
            upstream_url: "wss://livefilter.example.test/sock?token=#{@param}"
        }

        send(
          view.pid,
          {:stream_batch, :websocket_sessions,
           %{messages: [{:websocket_session_created, live_session}], count: 1, dropped: 0}}
        )

        refute render(view) =~ "livefilter.example.test"
      end
    end
  end

  describe "a viewer demoted while the page is open" do
    setup ctx do
      session = ListFixtures.create_ws_session(ctx.tenant, %{})
      payload = ~s({"card": "#{@card}", "note": "lunch"})

      message =
        ListFixtures.create_ws_message(ctx.tenant, session, %{
          payload_text: payload,
          payload_preview: payload
        })

      {:ok, message: message}
    end

    test "matches masked from the next query on", ctx do
      path = "/monitor?monitor_tab=websocket_messages&payload=#{@card}&time_range=60"
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), path)
      render_async(view, 5_000)
      assert has_element?(view, "[data-row-id='#{ctx.message.id}']")

      MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "log_viewer")

      view |> with_target("#websocket-messages-tab") |> render_click("refresh", %{})
      render(view)

      refute has_element?(view, "[data-row-id='#{ctx.message.id}']")

      assigns = :sys.get_state(view.pid).socket.assigns
      refute assigns.masking_permitted
      assert assigns.search_scope == ctx.tenant.id
    end

    test "loses the buttons and what they were peeking at on the next query", ctx do
      ex = exchange(ctx.tenant)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ex.id)

      header = MaskingFixtures.ref("http", ex, "request_header", "Authorization")
      assert peek(view, header) =~ @bearer

      MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "log_viewer")

      view |> with_target("#http-tab") |> render_click("refresh", %{})
      html = render(view)

      assert has_element?(view, "[data-row-id='#{ex.id}'][data-expanded]")
      refute html =~ @bearer
      refute has_element?(view, "[data-peek]")
      refute :sys.get_state(view.pid).socket.assigns.masking_permitted
    end

    test "is refused the next peek, and loses what was shown", ctx do
      ex = exchange(ctx.tenant)
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ex.id)

      assert peek(view, MaskingFixtures.ref("http", ex, "request_header", "Authorization")) =~
               @bearer

      MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "log_viewer")

      body = MaskingFixtures.ref("http", ex, "response_body")
      view |> element("[data-peek=show][phx-value-row='#{body}']") |> render_click()

      html = render(view)
      refute html =~ @bearer
      refute html =~ @card
      refute has_element?(view, "[data-peek]")
    end
  end

  describe "body controls" do
    test "Expand nested JSON reads the body of the exchange", ctx do
      body = Jason.encode!(%{"outer" => Jason.encode!(%{"inner" => "nested-value"})})

      ex =
        exchange(ctx.tenant, %{
          response_text_body: body,
          response_body_size: byte_size(body)
        })

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ex.id)

      view
      |> with_target("#http-tab")
      |> render_click("expand_nested_json", %{
        "body_id" => "body-response-#{ex.id}",
        "record_id" => ex.id,
        "record_type" => "response"
      })

      assert_push_event(view, "update_body_display", %{
        "is_expanded" => true,
        "content" => content
      })

      assert content =~ "nested-value"
    end
  end

  describe "Test Executed panel" do
    @expected "want-sekrit-header"
    @observed "seen-sekrit-header"

    setup ctx do
      spy =
        Alternera.Testing.Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "Peek spy #{System.unique_integer([:positive])}",
          type: :spy,
          enabled: true,
          priority: 50,
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}},
          assertions: %{
            "request" => %{
              "assertions" => [
                %{
                  "id" => "a1b2c3d4-0000-4000-8000-000000000001",
                  "type" => "request_header",
                  "operator" => "equals",
                  "header_name" => "Authorization",
                  "value" => @expected,
                  "enabled" => true
                },
                %{
                  "id" => "a1b2c3d4-0000-4000-8000-000000000002",
                  "type" => "request_header",
                  "operator" => "equals",
                  "header_name" => "X-Visible",
                  "value" => "plain-expected",
                  "enabled" => true
                }
              ]
            }
          }
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      ex = exchange(ctx.tenant, %{executed_test_id: spy.id})

      Alternera.Testing.TestExecution
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          test_id: spy.id,
          http_exchange_id: ex.id,
          execution_type: :spy,
          execution_result: :failure,
          match_type: :conditions,
          assertion_results: %{
            "passed_count" => 0,
            "failed_count" => 2,
            "assertions" => [
              %{
                "assertion_id" => "a1b2c3d4-0000-4000-8000-000000000001",
                "assertion_type" => "request_header",
                "operator" => "equals",
                "passed" => false,
                "expected" => @expected,
                "actual" => @observed,
                "reason" => "Header has value '#{@observed}' but expected '#{@expected}'"
              },
              %{
                "assertion_id" => "a1b2c3d4-0000-4000-8000-000000000002",
                "assertion_type" => "request_header",
                "operator" => "equals",
                "passed" => false,
                "expected" => "plain-expected",
                "actual" => "plain-observed",
                "reason" => "plain-reason"
              }
            ]
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, ex: ex}
    end

    test "a result with masked values is peeked at, the others have no button", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)

      html = expand_exchange(view, ctx.ex.id)
      assert html =~ "plain-observed"
      refute html =~ @expected
      refute html =~ @observed

      masked = MaskingFixtures.ref("http", ctx.ex, "assertion", 0)
      assert peekable?(view, masked)
      refute peekable?(view, MaskingFixtures.ref("http", ctx.ex, "assertion", 1))

      html = peek(view, masked)
      assert html =~ @expected
      assert html =~ @observed
      refute html =~ @bearer

      html = hide(view, masked)
      refute html =~ @observed
    end

    test "the panel is a collapsible Test Execution group in the Request column", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      expand_exchange(view, ctx.ex.id)

      section = "#exchange-test-section-#{ctx.ex.id}"

      assert has_element?(
               view,
               "#req-section-#{ctx.ex.id} #{section}-toggle[data-details-group-toggle='test_execution']",
               "Test Execution"
             )

      assert has_element?(view, "#{section}-content [id^='copy-test-id-expanded-']")
      refute has_element?(view, "[data-collapsed-groups~='test_execution']")

      view |> element("#{section}-toggle") |> render_click()
      assert has_element?(view, "[data-collapsed-groups~='test_execution']")

      view |> element("#{section}-toggle") |> render_click()
      refute has_element?(view, "[data-collapsed-groups~='test_execution']")
    end

    test "a log viewer gets the results masked and no button", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/monitor")
      render_async(view, 5_000)

      html = expand_exchange(view, ctx.ex.id)
      assert html =~ "plain-observed"
      refute html =~ @expected
      refute html =~ @observed
      refute has_element?(view, "[data-peek]")
    end
  end

  describe "replay modal" do
    setup ctx do
      body = ~s({"card": "#{@card}", "note": "lunch"})

      ex =
        exchange(ctx.tenant, %{
          method: "POST",
          request_storage_type: :inline_text,
          request_text_body: body,
          request_body_size: byte_size(body),
          request_content_type: "application/json",
          response_text_body: "ok",
          response_body_size: 2
        })

      {:ok, ex: ex}
    end

    defp open_replay(view, ex) do
      view
      |> with_target("#http-tab")
      |> render_click("replay_exchange", %{"request_id" => ex.id})

      render(view)
    end

    defp peek_in_modal(view, ref) do
      view
      |> element("#monitor-replay-modal [data-peek=show][phx-value-row='#{ref}']")
      |> render_click()

      render(view)
    end

    defp header_index(view, name) do
      view
      |> assigns_of("monitor-replay-modal")
      |> Map.fetch!(:headers)
      |> Enum.find_index(&(&1.key == name))
    end

    test "carries no masked value and no button for a test admin", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.tester), "/monitor")
      render_async(view, 5_000)

      html = open_replay(view, ctx.ex)
      assert html =~ "shown-header"
      refute html =~ @bearer
      refute html =~ @param
      refute html =~ @card
      refute has_element?(view, "#monitor-replay-modal [data-peek]")
      assert assigns_of(view, "monitor-replay-modal").body_lock == :masked

      html =
        view
        |> with_target("#monitor-replay-modal")
        |> render_click("reveal_masked_value", %{"row" => "body"})

      refute html =~ @card
      assert assigns_of(view, "monitor-replay-modal").body_lock == :masked
    end

    test "an Administrator peeks at a header, which becomes editable", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)

      html = open_replay(view, ctx.ex)
      refute html =~ @bearer
      refute html =~ @param
      refute html =~ @card

      index = header_index(view, "Authorization")
      html = peek_in_modal(view, "headers:#{index}")
      assert html =~ @bearer
      refute html =~ @param
      refute html =~ @card

      assert has_element?(
               view,
               "#monitor-replay-modal input[name='headers[#{index}][value]'][value='#{@bearer}']"
             )

      view
      |> element("#monitor-replay-modal [data-peek=hide][phx-value-row='headers:#{index}']")
      |> render_click()

      refute render(view) =~ @bearer
    end

    test "a peeked query param shows in the URL field, a peeked body is unlocked", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      open_replay(view, ctx.ex)

      html = peek_in_modal(view, "params:0")
      modal = assigns_of(view, "monitor-replay-modal")
      assert Enum.at(modal.params, 0).key in ["token", "room"]

      if Enum.at(modal.params, 0).key == "token" do
        assert html =~ @param
        assert modal.url =~ @param
      end

      html = peek_in_modal(view, "body")
      assert html =~ @card
      assert assigns_of(view, "monitor-replay-modal").body_lock == nil

      view
      |> element("#monitor-replay-modal [data-peek=hide][phx-value-row='body']")
      |> render_click()

      refute render(view) =~ @card
      assert assigns_of(view, "monitor-replay-modal").body_lock == :masked
    end
  end

  describe "replay modal, sending masked values" do
    # The modal holds the recorded values of masked rows server-side and sends
    # them. A test admin who may not see them may still replay them, to where
    # they were recorded for: the recorded scheme, host and port.
    setup ctx do
      body = ~s({"card": "#{@card}", "note": "lunch"})

      with_body =
        exchange(ctx.tenant, %{
          method: "POST",
          request_storage_type: :inline_text,
          request_text_body: body,
          request_body_size: byte_size(body),
          request_content_type: "application/json"
        })

      {:ok, ex: exchange(ctx.tenant, %{method: "GET"}), with_body: with_body}
    end

    defp modal(view), do: assigns_of(view, "monitor-replay-modal")

    defp change_form(view, params) do
      view
      |> with_target("#monitor-replay-modal")
      |> render_change("form_changed", Map.merge(%{"mode" => "direct"}, params))
    end

    defp change_url(view, url), do: change_form(view, %{"_target" => ["url"], "url" => url})

    # Unchecks the rows named: an unchecked row is absent from the form.
    defp uncheck_headers(view, names) do
      rows =
        for {row, index} <- Enum.with_index(modal(view).headers),
            row.key not in names,
            into: %{},
            do:
              {Integer.to_string(index), %{"enabled" => "true", "key" => row.key, "value" => ""}}

      change_form(view, %{"_target" => ["headers"], "headers" => rows, "url" => modal(view).url})
    end

    # `{started?, html}`. A send that starts notes how it is routed in
    # `replay_summary` before the request leaves, and the answer (here an
    # error at once: the hosts do not resolve) leaves the note alone; a
    # refused send clears it.
    defp send_replay(view) do
      html = view |> with_target("#monitor-replay-modal") |> render_click("send_replay", %{})
      {modal(view).replay_summary != nil, html}
    end

    test "a test admin is refused a replay to another host", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.tester), "/monitor")
      render_async(view, 5_000)
      open_replay(view, ctx.ex)
      change_url(view, "https://elsewhere.example.test/pay?token=#{@mask}")

      assert {false, html} = send_replay(view)
      assert modal(view).response_error =~ "masked"
      assert html =~ "reveal.example.test"
      refute html =~ @bearer
      refute html =~ @param
    end

    test "nor to the recorded host on another scheme or port", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.tester), "/monitor")
      render_async(view, 5_000)
      open_replay(view, ctx.ex)

      for url <- [
            "http://reveal.example.test/pay?token=#{@mask}",
            "https://reveal.example.test:8443/pay?token=#{@mask}"
          ] do
        change_url(view, url)
        assert {false, _html} = send_replay(view)
      end
    end

    test "a test admin replays to the recorded host, on any path", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.tester), "/monitor")
      render_async(view, 5_000)
      open_replay(view, ctx.ex)

      assert {true, _html} = send_replay(view)

      change_url(view, "https://REVEAL.example.test:443/other/path?token=#{@mask}")
      assert {true, _html} = send_replay(view)
    end

    test "another host is allowed once no masked value would be sent", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.tester), "/monitor")
      render_async(view, 5_000)
      open_replay(view, ctx.ex)

      # The masked query parameter is taken out of the URL; the masked header
      # is still checked.
      change_url(view, "https://elsewhere.example.test/pay?room=shown-param")
      assert {false, _html} = send_replay(view)

      uncheck_headers(view, ["Authorization"])
      assert {true, _html} = send_replay(view)
    end

    test "a body with masked content is not sent to another host", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.tester), "/monitor")
      render_async(view, 5_000)
      open_replay(view, ctx.with_body)

      change_url(view, "https://elsewhere.example.test/pay?room=shown-param")
      uncheck_headers(view, ["Authorization"])

      assert modal(view).body_lock == :masked
      assert {false, _html} = send_replay(view)
    end

    test "a viewer who may see masked values replays anywhere", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)
      open_replay(view, ctx.with_body)
      change_url(view, "https://elsewhere.example.test/pay?token=#{@mask}")

      assert {true, _html} = send_replay(view)
    end
  end

  describe "replay modal, the response" do
    @resp_bearer "Bearer resp-sekrit"

    setup ctx do
      {:ok, ex: exchange(ctx.tenant, %{method: "POST"})}
    end

    # The response as the modal holds it once a replay was sent.
    defp with_response(view, ex) do
      view
      |> with_target("#http-tab")
      |> render_click("replay_exchange", %{"request_id" => ex.id})

      body = ~s({"card": "#{@card}", "note": "lunch"})

      response = %{
        status: 200,
        time_us: 1_000,
        body: body,
        headers: [{"Authorization", @resp_bearer}, {"X-Visible", "shown-header"}]
      }

      Phoenix.LiveView.send_update(view.pid, ReplayModal,
        id: "monitor-replay-modal",
        response: response,
        response_record: ReplayModal.build_response_record(response),
        response_headers: %{"Authorization" => @mask, "X-Visible" => "shown-header"},
        response_headers_stored: %{
          "Authorization" => @resp_bearer,
          "X-Visible" => "shown-header"
        },
        response_peeked: %{}
      )

      render(view)
    end

    defp modal_button(view, state, ref),
      do: element(view, "#monitor-replay-modal [data-peek=#{state}][phx-value-row='#{ref}']")

    test "stays masked, without a button, for a test admin", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.tester), "/monitor")
      render_async(view, 5_000)

      html = with_response(view, ctx.ex)
      assert html =~ "shown-header"
      assert html =~ "lunch"
      refute html =~ @resp_bearer
      refute html =~ @card
      refute has_element?(view, "#monitor-replay-modal [data-peek]")

      for ref <- ["resp_header:Authorization", "resp_body"] do
        html =
          view
          |> with_target("#monitor-replay-modal")
          |> render_click("reveal_masked_value", %{"row" => ref})

        refute html =~ @resp_bearer
        refute html =~ @card
      end

      assert assigns_of(view, "monitor-replay-modal").response_peeked == %{}
    end

    test "an Administrator peeks at a header and at the body, one by one", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
      render_async(view, 5_000)

      html = with_response(view, ctx.ex)
      refute html =~ @resp_bearer
      refute html =~ @card

      refute has_element?(view, "#monitor-replay-modal [phx-value-row='resp_header:X-Visible']")

      view |> modal_button("show", "resp_header:Authorization") |> render_click()
      html = render(view)
      assert html =~ @resp_bearer
      refute html =~ @card

      view |> modal_button("show", "resp_body") |> render_click()
      # The pane takes the body through its own hook, in the view it is in.
      assert_push_event(view, "update_body_display", %{
        "swap_content" => true,
        "content" => stored
      })

      assert stored =~ @card
      assert render(view) =~ @card

      view |> modal_button("hide", "resp_header:Authorization") |> render_click()
      html = render(view)
      refute html =~ @resp_bearer
      assert html =~ @card

      view |> modal_button("hide", "resp_body") |> render_click()

      assert_push_event(view, "update_body_display", %{
        "swap_content" => true,
        "content" => masked
      })

      refute masked =~ @card
      refute render(view) =~ @card
      assert assigns_of(view, "monitor-replay-modal").response_peeked == %{}
    end
  end

  test "rows without masked values carry no button", ctx do
    plain =
      ListFixtures.create_http_exchange(ctx.tenant, %{
        url: "https://plain.example.test/",
        request_headers: %{"X-Visible" => "shown-header"}
      })

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/monitor")
    render_async(view, 5_000)
    html = expand_exchange(view, plain.id)

    assert html =~ "shown-header"
    refute has_element?(view, "[data-peek]")
    assert assigns_of(view, "http-tab").peeked == %{}
  end
end
