defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabRewrittenBodyTest do
  @moduledoc """
  An exchange whose body a pipeline rewrote shows, in the monitor's
  details, an "After pipelines" / "Before pipelines" switch on that side: the
  body after the pipelines first, the body as the client (or upstream) sent it
  beside it, hidden until the switch is pressed. The body after the pipelines is masked like
  the original, and one that cannot be read says so.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, so the tenant's mask patterns have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SettingsCache

  @mask AlterneraProxy.Settings.default_mask_value()
  @card "4111-2222-3333"

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        mask_body_patterns: [~s("card":\\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    viewer = MaskingFixtures.member(tenant, "log_viewer")

    {:ok, conn: log_in_user(conn, viewer), tenant: tenant}
  end

  defp exchange(tenant, rewritten_bodies) do
    request = ~s({"note": "as-sent-marker"})
    response = ~s({"ok": true})

    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "POST",
      url: "https://rewrite.example.test/pay",
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1",
      upstream_protocol: "HTTP/1.1",
      direction: :forward,
      request_headers: %{"content-type" => "application/json"},
      response_headers: %{"content-type" => "application/json"},
      query_params: %{},
      request_storage_type: :inline_text,
      request_text_body: request,
      request_body_size: byte_size(request),
      request_content_type: "application/json",
      response_storage_type: :inline_text,
      response_text_body: response,
      response_body_size: byte_size(response),
      response_content_type: "application/json",
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.Changeset.force_change_attribute(:rewritten_bodies, rewritten_bodies)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp inline(text) do
    %{
      "size" => byte_size(text),
      "content_type" => "application/json",
      "storage_type" => "inline_text",
      "text" => text
    }
  end

  defp expand(view, id) do
    view |> element("[data-row-id='#{id}'] .main-row-content") |> render_click()
  end

  defp text_of(view, selector) do
    view |> element(selector) |> render()
  end

  # The JS commands a button runs, as `[[op, args], ...]`.
  defp js_ops(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("phx-click")
    |> hd()
    |> Jason.decode!()
  end

  test "the request side switches between the body as sent and after the pipelines", ctx do
    after_body = ~s({"note": "after-pipelines-marker", "card": "#{@card}"})
    ex = exchange(ctx.tenant, %{"request" => inline(after_body)})

    {:ok, view, _html} = live(ctx.conn, "/monitor")
    render_async(view, 5_000)
    expand(view, ex.id)

    base = "#request-body-container-#{ex.id}"

    # "After pipelines" shows first; the body before them is rendered, hidden.
    assert has_element?(view, "#{base}-show-after-pipelines[aria-pressed='true']")
    assert has_element?(view, "#{base}-show-before-pipelines[aria-pressed='false']")
    assert has_element?(view, "#{base}-before-pipelines.hidden")
    refute has_element?(view, "#{base}-after-pipelines.hidden")

    as_sent = text_of(view, "#{base}-before-pipelines")
    assert as_sent =~ "as-sent-marker"
    refute as_sent =~ "after-pipelines-marker"

    after_pipelines = text_of(view, "#{base}-after-pipelines")
    assert after_pipelines =~ "after-pipelines-marker"
    refute after_pipelines =~ "as-sent-marker"

    # Masked like the original: the card never reaches the page.
    refute after_pipelines =~ @card
    assert after_pipelines =~ @mask

    # The switch: "After pipelines" shows its pane and hides the other, and
    # the other way round.
    ops = js_ops(view, "#{base}-show-after-pipelines")
    assert ["remove_class", %{"to" => "#{base}-after-pipelines"}] in Enum.map(ops, &drop_extra/1)
    assert ["add_class", %{"to" => "#{base}-before-pipelines"}] in Enum.map(ops, &drop_extra/1)

    ops = js_ops(view, "#{base}-show-before-pipelines")
    assert ["remove_class", %{"to" => "#{base}-before-pipelines"}] in Enum.map(ops, &drop_extra/1)
    assert ["add_class", %{"to" => "#{base}-after-pipelines"}] in Enum.map(ops, &drop_extra/1)

    # The pane after the pipelines has no Prettify / Raw buttons: they re-read
    # the stored body, which is the one before the pipelines.
    refute has_element?(view, "#{base}-after-pipelines [phx-click='show_raw_body']")
    refute has_element?(view, "#{base}-after-pipelines [phx-click='prettify_body']")

    # The response was left alone: no switch on that side.
    refute has_element?(view, "#response-body-container-#{ex.id}-versions")
    assert has_element?(view, "#response-body-container-#{ex.id}")
  end

  # Its host is not on the tenant's large-payload file storage list, so the
  # recording kept the start of the body after the pipelines: the pane warns
  # as the original's does, with the whole body's size.
  test "a body after the pipelines kept only in part warns it was truncated", ctx do
    kept = ~s([{"data": "after-pipelines-marker"})

    ex =
      exchange(ctx.tenant, %{
        "response" => %{
          "size" => 73_093,
          "content_type" => "application/json",
          "storage_type" => "inline_text",
          "text" => kept,
          "truncated" => true
        }
      })

    {:ok, view, _html} = live(ctx.conn, "/monitor")
    render_async(view, 5_000)
    expand(view, ex.id)

    after_pipelines = text_of(view, "#response-body-container-#{ex.id}-after-pipelines")
    assert after_pipelines =~ "after-pipelines-marker"
    assert after_pipelines =~ "Large content truncated to 64KB - Original size: 71.4 KB"
    assert after_pipelines =~ "Domain not configured for file storage"
    refute after_pipelines =~ "Showing the start"
  end

  # Over the recording size limit the start is kept too, whatever the host,
  # and the warning says why.
  test "a body after the pipelines over the size limit warns with that reason", ctx do
    ex =
      exchange(ctx.tenant, %{
        "response" => %{
          "size" => 104_857_600,
          "content_type" => "application/json",
          "storage_type" => "inline_text",
          "text" => ~s([{"id": 1}),
          "truncated" => true,
          "reason" => "over_size_limit"
        }
      })

    {:ok, view, _html} = live(ctx.conn, "/monitor")
    render_async(view, 5_000)
    expand(view, ex.id)

    after_pipelines = text_of(view, "#response-body-container-#{ex.id}-after-pipelines")
    assert after_pipelines =~ "Original size: 100.0 MB"
    assert after_pipelines =~ "Over the recording size limit"
    refute after_pipelines =~ "Domain not configured"
  end

  test "a body after the pipelines that cannot be read says so", ctx do
    ex =
      exchange(ctx.tenant, %{
        "response" => %{
          "size" => 10,
          "content_type" => "application/json",
          "storage_type" => "capture_failed"
        }
      })

    {:ok, view, _html} = live(ctx.conn, "/monitor")
    render_async(view, 5_000)
    expand(view, ex.id)

    base = "#response-body-container-#{ex.id}"
    assert has_element?(view, "#{base}-show-after-pipelines")
    assert text_of(view, "#{base}-after-pipelines") =~ "could not be read"
    refute has_element?(view, "#request-body-container-#{ex.id}-versions")
  end

  defp drop_extra([op, args]), do: [op, Map.take(args, ["to"])]
end
