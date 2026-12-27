defmodule AlterneraWeb.CorrelationHeaderScreensTest do
  @moduledoc """
  The correlation header (`Alternera.Proxy.CorrelationHeader`) on the
  screens: the tenant setting's text box, the reverse site's checkbox, and in
  the monitor the value on an expanded exchange, the exchanges that share it
  in the trace modal, and the "Correlation" filter with its chip.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.TestHelpers
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.Tenant
  alias Alternera.MaskingFixtures
  alias Alternera.Proxy.ReverseSite
  alias Alternera.ScopedEnv
  alias Alternera.SettingsCache

  require Ash.Query

  @id "order-4711"

  setup do
    tenant = tenant_masking([])
    %{tenant: tenant}
  end

  defp tenant_masking(headers) do
    tenant =
      create_tenant(%{
        correlation_header: "x-correlation-id",
        mask_headers: headers,
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp sign_in(conn, tenant, role) do
    log_in_user(conn, MaskingFixtures.member(tenant, role, %{auto_pause_on_expand: false}))
  end

  defp seed(tenant, slug, value) do
    create_http_exchange(tenant, %{
      url: "https://#{slug}.example.test/path",
      request_headers: if(value, do: %{"x-correlation-id" => value}, else: %{}),
      correlation_id: value
    })
  end

  describe "the tenant's settings" do
    @form "#tenant-settings-form"
    @box "#{@form} input#tenant-settings-correlation-header"

    defp settings(ctx) do
      {:ok, view, _html} =
        ctx.conn
        |> sign_in(ctx.tenant, "tenant_admin")
        |> live(~p"/tenants/#{ctx.tenant.id}?tenants_tab=settings")

      view
    end

    defp save(view, value) do
      view
      |> form(@form, %{"form" => %{"correlation_header" => value}})
      |> render_submit()
    end

    defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false).correlation_header

    test "the box shows the name, saves another and clears it", ctx do
      view = settings(ctx)
      assert has_element?(view, @box <> "[value='x-correlation-id']")

      save(view, " X-Request-ID ")
      assert stored(ctx.tenant) == "x-request-id"

      save(view, "")
      assert stored(ctx.tenant) == nil
    end

    test "a refused name is not stored and says why", ctx do
      html = ctx |> settings() |> save("Authorization")
      assert html =~ "cannot be authorization"
      assert stored(ctx.tenant) == "x-correlation-id"
    end
  end

  describe "the reverse site form" do
    test "stores the option, off by default", ctx do
      conn = sign_in(ctx.conn, ctx.tenant, "tenant_admin")
      view = open_workbench(conn, "reverse-site:#{ctx.tenant.id}:new")
      box = "#p0-reverse-site-form input[type='checkbox'][name='site_form[send_correlation_id]']"
      assert has_element?(view, box)
      refute has_element?(view, box <> "[checked]")

      view
      |> form("#p0-reverse-site-form", %{
        "site_form" => %{
          "name" => "Correlated",
          "hostnames" => "c#{System.unique_integer([:positive])}.alternera-test.example",
          "upstream_scheme" => "http",
          "upstream_host" => "upstream.internal",
          "upstream_port" => "8080",
          "send_correlation_id" => "true"
        }
      })
      |> render_change()

      view |> element("#wb-reverse-site-save") |> render_click()

      assert [%{send_correlation_id: true}] =
               ReverseSite
               |> Ash.Query.filter(tenant_id == ^ctx.tenant.id)
               |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    end
  end

  describe "the monitor" do
    defp monitor(conn, query \\ "") do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http" <> query)
      render_async(view, 5_000)
      view
    end

    defp row?(view, exchange), do: has_element?(view, "[data-row-id='#{exchange.id}']")

    defp expand(view, exchange) do
      view |> element("[data-row-id='#{exchange.id}'] .main-row-content") |> render_click()
    end

    test "an expanded exchange shows the value, and those that share it", ctx do
      inbound = seed(ctx.tenant, "inbound", @id)
      call = seed(ctx.tenant, "call", @id)
      other = seed(ctx.tenant, "other", "order-4712")

      view = ctx.conn |> sign_in(ctx.tenant, "log_viewer") |> monitor()
      assert expand(view, call) =~ "Correlation ID"
      assert has_element?(view, "#copy-correlation-id-#{call.id}")
      assert has_element?(view, "#exchange-trace-count-#{call.id}", "2 exchanges")

      trace =
        ctx.conn |> sign_in(ctx.tenant, "log_viewer") |> open_workbench("trace:#{call.id}")

      assert has_element?(trace, "#p0-trace-modal-correlation")
      assert has_element?(trace, "#p0-trace-modal-member-#{inbound.id}")
      refute has_element?(trace, "#p0-trace-modal-member-#{other.id}")
    end

    test "Show all in the table filters on the value, and the chip removes it", ctx do
      ScopedEnv.put_test_override(:monitor_trace_limit, 1)
      inbound = seed(ctx.tenant, "inbound", @id)
      call = seed(ctx.tenant, "call", @id)
      other = seed(ctx.tenant, "other", nil)

      conn = sign_in(ctx.conn, ctx.tenant, "log_viewer")
      trace = open_workbench(conn, "trace:#{call.id}")
      # Not a number: the table lists those that share the id, not the trace.
      assert has_element?(trace, "#workbench-trace-show-all", "Filter the table")
      trace |> element("#workbench-trace-show-all") |> render_click()
      assert_push_event(trace, "workbench:navigate", %{href: href})

      {:ok, view, _html} = live(conn, href)
      render_async(view, 5_000)

      assert has_element?(view, "#correlation-filter-chip", @id)
      refute has_element?(view, "#trace-filter-chip")
      assert row?(view, inbound) and row?(view, call)
      refute row?(view, other)

      view |> element("#remove-correlation-filter") |> render_click()
      render_async(view, 5_000)
      refute has_element?(view, "#correlation-filter-chip")
      assert row?(view, other)
    end

    test "the filter in the URL holds for live rows", ctx do
      view =
        ctx.conn |> sign_in(ctx.tenant, "log_viewer") |> monitor("&correlation_id=#{@id}")

      assert has_element?(view, "#correlation-filter-chip", @id)
      assert broadcast(view, "live-same", @id) =~ "live-same"
      refute broadcast(view, "live-other", "order-4712") =~ "live-other"
    end

    test "the filter holds for a request still waiting for its answer", ctx do
      view =
        ctx.conn |> sign_in(ctx.tenant, "log_viewer") |> monitor("&correlation_id=#{@id}")

      for {slug, value} <- [{"waiting-same", @id}, {"waiting-other", "order-4712"}] do
        send_messages(view, [{:new_request, live_row(slug, value)}])
      end

      # A waiting request is held back for a moment, in case its answer comes.
      Alternera.TestHelpers.assert_eventually(fn ->
        assert render(view) =~ "waiting-same"
      end)

      refute render(view) =~ "waiting-other"
    end

    test "a viewer who sees the header masked cannot find or read the value", ctx do
      tenant = tenant_masking(["x-correlation-id"])
      inbound = seed(tenant, "inbound", @id)
      call = seed(tenant, "call", @id)
      conn = sign_in(ctx.conn, tenant, "log_viewer")

      view = monitor(conn)
      refute expand(view, call) =~ @id
      refute has_element?(view, "#copy-correlation-id-#{call.id}")

      filtered = monitor(conn, "&correlation_id=#{@id}")
      refute row?(filtered, inbound)
      refute broadcast(filtered, "live-same", @id) =~ "live-same"
    end
  end

  # A row as the recorder delivers it to an open monitor.
  defp broadcast(view, slug, value),
    do: send_messages(view, [{:new_exchange, live_row(slug, value)}])

  defp live_row(slug, value) do
    %{
      id: Uniq.UUID.uuid7(),
      method: "GET",
      url: "https://#{slug}.example.test/path",
      status_code: 200,
      response_time_us: 1000,
      upstream_protocol: "HTTP/1.1",
      client_protocol: "HTTP/1.1",
      request_headers: %{"x-correlation-id" => value},
      response_headers: %{},
      query_params: %{},
      request_body_preview: nil,
      response_body_preview: nil,
      request_body_size: 0,
      response_body_size: 20,
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now(),
      direction: :forward,
      pipelines_applied: false,
      applied_pipeline_ids: [],
      correlation_id: value
    }
  end

  defp send_messages(view, messages) do
    send(
      view.pid,
      {:stream_batch, :http_exchanges, %{messages: messages, count: length(messages), dropped: 0}}
    )

    # The page hands the row on to its HTTP tab in a message of its own, which
    # the first render may overtake.
    render(view)
    render(view)
  end
end
