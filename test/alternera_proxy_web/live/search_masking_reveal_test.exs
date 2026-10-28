defmodule AlterneraProxyWeb.SearchMaskingRevealTest do
  @moduledoc """
  The Search page shows recorded values masked to everyone. A viewer who
  may look at them (`AlterneraProxy.MaskingAccess`: an Administrator, or a
  member granted "May see masked values") gets a peek button beside each
  masked value, and their searches match the stored values whatever the
  tenant's `allow_filter_on_masked_data` says. A log viewer gets neither.

  The rows the page and its caches hold are always the masked ones: a
  cached result is restored whatever was peeked at, and carries none of it.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Search.ResultCache

  @mask AlterneraProxy.Settings.default_mask_value()
  @bearer "Bearer search-sekrit"
  @param "tok-search-123"
  @card "4111-5555-6666"

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    viewer = MaskingFixtures.member(tenant, "log_viewer")
    body = ~s({"card": "#{@card}", "note": "lunch"})

    ex =
      ListFixtures.create_http_exchange(tenant, %{
        url: "https://searchreveal.example.test/pay?token=#{@param}",
        request_headers: %{"Authorization" => @bearer, "X-Visible" => "shown-header"},
        query_params: %{"token" => @param, "room" => "shown-param"},
        response_storage_type: :inline_text,
        response_text_body: body,
        response_body_size: byte_size(body),
        response_content_type: "application/json"
      })

    tab = "tab-#{System.unique_integer([:positive])}"
    {:ok, conn: conn, tenant: tenant, admin: admin, viewer: viewer, ex: ex, tab: tab, body: body}
  end

  @by_url "/search?url=searchreveal.example.test&time_range=1440"

  describe "display" do
    test "a log viewer sees masked values, no button and no stored value", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), @by_url)
      assert_row_rendered(view, ctx.ex.id)

      html = expand(view, ctx.ex.id)
      refute has_element?(view, "[data-peek]")
      refute html =~ @bearer
      refute html =~ @param
      refute html =~ @card
      assert html =~ @mask
      assert html =~ "shown-header"
    end

    test "a peek pushed by hand is refused for a viewer without the permission", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), @by_url)
      assert_row_rendered(view, ctx.ex.id)
      expand(view, ctx.ex.id)

      ref = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")
      html = render_click(view, "reveal_masked_value", %{"row" => ref})
      refute html =~ @bearer
      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "not allowed"

      state = assigns(view)
      assert state.peeked == %{}
      refute state.masking_permitted
      assert state.search_scope == ctx.tenant.id
    end

    test "an Administrator peeks at one header, and only that one is shown", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), @by_url)
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      html = expand(view, ctx.ex.id)
      refute html =~ @bearer
      refute html =~ @card
      assert html =~ @mask

      header = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")
      body = MaskingFixtures.ref("http", ctx.ex, "response_body")

      plain = MaskingFixtures.ref("http", ctx.ex, "request_header", "X-Visible")

      assert has_element?(view, "[data-peek=show][phx-value-row='#{header}']")
      assert has_element?(view, "[data-peek][aria-label='Show value'][title='Show value']")
      refute has_element?(view, "[data-peek][phx-value-row='#{plain}']")

      assert peek(view, header) == @bearer

      html = peek(view, body)
      assert html =~ @card
      refute html =~ @bearer

      assert hide(view, header) == @mask
      assert assigns(view).peeked |> Map.keys() == [body]

      # Collapsing the row drops what was peeked at in it.
      render_click(view, "toggle_expand", %{"id" => ctx.ex.id})
      assert assigns(view).peeked == %{}
      refute expand(view, ctx.ex.id) =~ @card
    end

    test "a WebSocket message payload and its session's values are peeked at", ctx do
      session =
        ListFixtures.create_ws_session(ctx.tenant, %{
          upstream_url: "wss://searchreveal.example.test/sock?token=#{@param}",
          query_params: %{"token" => @param}
        })

      payload = ~s({"card": "#{@card}", "note": "lunch"})

      message =
        ListFixtures.create_ws_message(ctx.tenant, session, %{
          payload_text: payload,
          payload_preview: payload
        })

      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.admin),
          "/search?search_type=websocket_messages&payload=lunch&time_range=1440"
        )

      assert_row_rendered(view, message.id)
      wait_until(view, &settled?/1)

      html = expand(view, message.id)
      refute html =~ @card
      refute html =~ @param

      html = peek(view, MaskingFixtures.ref("wsm", message, "payload"))
      assert html =~ @card
      refute html =~ @param

      param = MaskingFixtures.ref("wss", message, "query_param", "token")
      assert peek(view, param) == @param

      html = hide(view, MaskingFixtures.ref("wsm", message, "payload"))
      refute html =~ @card
      assert html =~ "lunch"
      assert assigns(view).peeked == %{param => @param}
    end

    test "a WebSocket session's URL is peeked at", ctx do
      session =
        ListFixtures.create_ws_session(ctx.tenant, %{
          upstream_url: "wss://searchreveal.example.test/sock?token=#{@param}",
          upstream_host: "searchreveal.example.test",
          query_params: %{"token" => @param}
        })

      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.admin),
          "/search?search_type=websocket_sessions&time_range=1440&upstream_host=searchreveal.example.test"
        )

      assert_row_rendered(view, session.id)
      wait_until(view, &settled?/1)

      refute expand(view, session.id) =~ @param
      assert peek(view, MaskingFixtures.ref("wss", session, "url")) =~ "sock?token=#{@param}"
      refute hide(view, MaskingFixtures.ref("wss", session, "url")) =~ @param
    end

    test "a tree leaf offers the same buttons", ctx do
      # Ungrouped, so the leaf is on the page without a group to open first.
      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.admin),
          @by_url <> "&search_view=tree&search_group_by=none"
        )

      leaf = "#search-tree-exchange-#{ctx.ex.id}"
      wait_until(view, &(settled?(&1) and &1.scan_complete))
      assert has_element?(view, leaf)

      view |> element(leaf) |> render_click()
      assert has_element?(view, "#search-tree-exchange-details-#{ctx.ex.id}")
      refute render(view) =~ @bearer

      # A leaf is drawn from the assigns: its diff carries the value and the
      # switched button (one element), next to the event.
      header = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")
      view |> element("[data-peek=show][phx-value-row='#{header}']") |> render_click()
      assert_push_event(view, "peek_value", %{ref: ^header, shown: true, text: @bearer})

      html = render(view)
      assert html =~ @bearer
      refute html =~ @param
      assert has_element?(view, "[data-peek=hide][phx-value-row='#{header}']")

      view |> element(leaf) |> render_click()
      assert assigns(view).peeked == %{}
    end
  end

  describe "a member granted \"May see masked values\"" do
    setup ctx do
      MaskingFixtures.grant_view_unmasked(ctx.viewer, ctx.tenant)
      :ok
    end

    @by_body_flag "/search?body=4111-5555-6666&time_range=1440"

    test "gets the buttons, and matches stored values, while the gate is on", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), @by_body_flag)
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      expand(view, ctx.ex.id)
      header = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")
      assert peek(view, header) =~ @bearer
    end

    # Without the gate the flag counts for nothing. (What a search matches
    # is then not restricted for anyone: `allow_filter_on_masked_data` is
    # part of the same gate, Settings.get_effective_allow_filter_on_masked_data/1.)
    test "gets no button while the gate is off, and is refused", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), @by_url)
      assert_row_rendered(view, ctx.ex.id)
      refute assigns(view).masking_permitted

      refute expand(view, ctx.ex.id) =~ @bearer
      refute has_element?(view, "[data-peek]")

      header = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")
      refute render_click(view, "reveal_masked_value", %{"row" => header}) =~ @bearer
    end
  end

  describe "matching" do
    @by_body "/search?body=4111-5555-6666&time_range=1440"

    test "a permitted viewer finds a masked value, shown masked", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), @by_body)
      assert_row_rendered(view, ctx.ex.id)

      state = wait_until(view, &settled?/1)
      assert state.search_scope == :unmasked

      # The page as a whole carries the term in the filter field; the row
      # shows the body masked.
      expand(view, ctx.ex.id)
      row = view |> element("[data-row-id='#{ctx.ex.id}']") |> render()
      assert row =~ "lunch"
      refute row =~ @card
    end

    test "a log viewer does not", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), @by_body)

      state = wait_until(view, &(settled?(&1) and &1.scan_complete))
      assert state.accumulated_results == []
      refute render(view) =~ "data-row-id=\"#{ctx.ex.id}\""
    end
  end

  describe "URL filters" do
    # The simple URL filter of the WebSocket types reads the path only, the
    # half a row renders, so a masked query value is out of its reach for
    # every viewer.
    setup ctx do
      session =
        ListFixtures.create_ws_session(ctx.tenant, %{
          upstream_url: "wss://wsurl.example.test/sock?token=#{@param}",
          upstream_host: "wsurl.example.test",
          query_params: %{"token" => @param}
        })

      message = ListFixtures.create_ws_message(ctx.tenant, session, %{payload_text: "hello"})
      {:ok, session: session, message: message}
    end

    for {role, user} <- [{"log viewer", :viewer}, {"tenant admin", :admin}],
        {type, row} <- [{"websocket_sessions", :session}, {"websocket_messages", :message}] do
      test "a #{role}'s #{type} URL filter does not reach a masked query value", ctx do
        conn = log_in_user(ctx.conn, Map.fetch!(ctx, unquote(user)))
        row = Map.fetch!(ctx, unquote(row))
        base = "/search?search_type=#{unquote(type)}&time_range=1440"

        {:ok, view, _html} = live(conn, base <> "&url=#{@param}")
        state = wait_until(view, &(settled?(&1) and &1.scan_complete))
        assert state.accumulated_results == []

        {:ok, view, _html} = live(conn, base <> "&url=wsurl.example")
        assert_row_rendered(view, row.id)
      end
    end
  end

  describe "a viewer demoted while the page is open" do
    test "searches masked on the next search", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), @by_body)
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "log_viewer")

      render_click(view, "search", %{})
      state = wait_until(view, &(settled?(&1) and &1.scan_complete))

      assert state.accumulated_results == []
      refute state.masking_permitted
      assert state.search_scope == ctx.tenant.id
      refute has_element?(view, "[data-row-id='#{ctx.ex.id}']")
    end

    test "loses the buttons and what they were peeking at on the next query", ctx do
      conn = ctx.conn |> log_in_user(ctx.admin) |> put_connect_params(%{"tab_id" => ctx.tab})
      {:ok, view, _html} = live(conn, @by_url)
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      expand(view, ctx.ex.id)
      header = MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")
      assert peek(view, header) =~ @bearer

      MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "log_viewer")

      # A sort would re-cut the rows held; it searches instead.
      render_click(view, "sort", %{"field" => "id", "direction" => "asc"})
      state = wait_until(view, &(settled?(&1) and not &1.masking_permitted))
      assert_row_rendered(view, ctx.ex.id)

      assert state.peeked == %{}
      assert state.type_cache == %{}

      html = expand(view, ctx.ex.id)
      refute html =~ @bearer
      refute has_element?(view, "[data-peek]")
    end

    test "is refused the next peek, and loses what was shown", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), @by_url)
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      expand(view, ctx.ex.id)

      assert peek(view, MaskingFixtures.ref("http", ctx.ex, "request_header", "Authorization")) =~
               @bearer

      MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "log_viewer")

      body = MaskingFixtures.ref("http", ctx.ex, "response_body")
      html = render_click(view, "reveal_masked_value", %{"row" => body})
      assert_push_event(view, "notification", %{type: "error"})
      refute_push_event(view, "update_body_display", %{"swap_content" => true}, 0)

      refute html =~ @bearer
      refute html =~ @card
      refute has_element?(view, "[data-peek]")
      assert assigns(view).peeked == %{}
    end

    test "a viewer promoted while the page is open gets the buttons on the next search", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), @by_body)
      wait_until(view, &(settled?(&1) and &1.scan_complete))

      MaskingFixtures.set_role_unannounced(ctx.viewer, ctx.tenant, "tenant_admin")

      render_click(view, "search", %{})
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      expand(view, ctx.ex.id)
      assert has_element?(view, "[data-peek=show]")
    end
  end

  describe "result caches" do
    setup ctx do
      session = ListFixtures.create_ws_session(ctx.tenant, %{})
      payload = ~s({"card": "#{@card}", "note": "lunch"})

      message =
        ListFixtures.create_ws_message(ctx.tenant, session, %{
          payload_text: payload,
          payload_preview: payload
        })

      conn = ctx.conn |> log_in_user(ctx.admin) |> put_connect_params(%{"tab_id" => ctx.tab})
      {:ok, message: message, tab_conn: conn}
    end

    @ws_search "/search?search_type=websocket_messages&payload=lunch&time_range=1440"

    test "hold masked rows, whatever was peeked at, and are restored", ctx do
      {:ok, view, _html} = live(ctx.tab_conn, @ws_search)
      assert_row_rendered(view, ctx.message.id)
      wait_until(view, &settled?/1)

      expand(view, ctx.message.id)
      assert peek(view, MaskingFixtures.ref("wsm", ctx.message, "payload")) =~ @card

      # A sort persists the page's results again, with a value on screen.
      render_click(view, "sort", %{"field" => "timestamp", "direction" => "asc"})
      state = wait_until(view, &settled?/1)

      assert %{snapshots: %{"websocket_messages" => snapshot}} =
               ResultCache.fetch(state.result_cache_key)

      held = {snapshot, state.accumulated_results}
      refute inspect(held, limit: :infinity, printable_limit: :infinity) =~ @card

      # A new mount in the same browser tab restores the result, masked.
      {:ok, back_view, _html} = live(ctx.tab_conn, "/search")
      back = assigns(back_view)
      assert length(back.accumulated_results) == 1
      assert back.peeked == %{}
      refute render(back_view) =~ @card
    end

    test "the in-process cache survives a peek", ctx do
      {:ok, view, _html} = live(ctx.tab_conn, @by_url)
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
      assert %{"http" => _} = assigns(view).type_cache

      render_click(view, "search", %{})
      assert_row_rendered(view, ctx.message.id)
      wait_until(view, &settled?/1)
      expand(view, ctx.message.id)
      assert peek(view, MaskingFixtures.ref("wsm", ctx.message, "payload")) =~ @card

      assert %{"http" => _} = assigns(view).type_cache
    end

    test "are not restored for a viewer who lost the permission", ctx do
      {:ok, view, _html} = live(ctx.tab_conn, @by_url)
      assert_row_rendered(view, ctx.ex.id)
      wait_until(view, &settled?/1)

      MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "log_viewer")

      {:ok, back_view, _html} = live(ctx.tab_conn, "/search")
      back = assigns(back_view)
      assert back.accumulated_results == []
      assert %{snapshots: snapshots} = ResultCache.fetch(back.result_cache_key)
      assert snapshots == %{}
    end
  end

  describe "body download" do
    setup ctx do
      path = MaskingFixtures.body_file(ctx.tenant, ctx.body)

      ex =
        ListFixtures.create_http_exchange(ctx.tenant, %{
          url: "https://searchreveal.example.test/file",
          response_storage_type: :file,
          response_body_file_path: path,
          response_body_size: byte_size(ctx.body),
          response_content_type: "application/json"
        })

      {:ok, file_ex: ex, path: path}
    end

    defp download(view, ex) do
      render_click(view, "download_body", %{"record-id" => ex.id, "type" => "response"})
      assert_push_event(view, "download", %{"content" => content})
      Base.decode64!(content)
    end

    test "is masked for a log viewer", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.viewer), "/search")

      content = download(view, ctx.file_ex)
      refute content =~ @card
      assert content =~ @mask
      assert content =~ "lunch"
    end

    test "is the stored bytes for an Administrator", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.admin), "/search")
      assert download(view, ctx.file_ex) == ctx.body
    end
  end

  # -- Helpers --

  defp expand(view, id) do
    render_click(view, "toggle_expand", %{"id" => id})
    render(view)
  end

  # A peek answers with events that change the value in place; a table row
  # is in a stream and is not inserted again, so the page the server holds
  # does not change. Returns what was pushed.
  defp peek(view, ref), do: press(view, ref, "reveal_masked_value", true)
  defp hide(view, ref), do: press(view, ref, "hide_masked_value", false)

  defp press(view, ref, event, shown) do
    assert has_element?(view, "[data-peek][phx-value-row='#{ref}']")
    before = render(view)

    # The page switches the button's event in place; the server is sent the
    # event the button carries at the time.
    render_click(view, event, %{"row" => ref})
    assert_push_event(view, "peek_value", %{ref: ^ref, shown: ^shown} = pushed)

    body =
      if String.ends_with?(ref, ["_body", ":payload"]) do
        assert_push_event(view, "update_body_display", %{"swap_content" => true} = swap)
        swap["content"]
      end

    # Nothing else moved: no row was inserted again.
    assert render(view) == before

    Enum.join(
      [pushed[:text], pushed[:html], pushed[:copy_text], body]
      |> Enum.reject(&is_nil/1),
      "\n"
    )
  end

  defp settled?(assigns) do
    not assigns.search_loading and assigns.timeline_pending_request == nil and
      not assigns.timeline_loading
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) -> assigns
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && wait_until(view, pred, tries - 1)
    end
  end

  defp assert_row_rendered(view, id, tries \\ 200) do
    cond do
      render(view) =~ "data-row-id=\"#{id}\"" -> :ok
      tries == 0 -> flunk("row #{id} never appeared in the view")
      true -> Process.sleep(20) && assert_row_rendered(view, id, tries - 1)
    end
  end
end
