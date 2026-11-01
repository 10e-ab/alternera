defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabExchangeCallsTest do
  @moduledoc """
  Linked calls in the monitor's HTTP tab (feature 043, T162/T163).

  A call a pipeline's Request step made is recorded with
  `parent_exchange_id` set to the exchange whose pipeline made it. The tab
  filters on it (`parent_exchange_id` in the URL, shown as a removable
  "Calls of" chip), an expanded call links back to its parent (the "Called
  by pipeline" group, naming the parent by its method and path),
  and an expanded parent links to its calls in a new browser tab ("N calls",
  the Calls line of its Pipelines group, under the outcome), counted when
  the row is expanded, the address alone holding the filter, the tenant and
  a range wide enough.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.ExchangeCalls
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.ProxyMonitor.Shared.DatetimeHelpers

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Calls User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # Created in order: exchange ids are UUIDv7, so the calls are newer than
    # their parent, as recorded calls always are.
    # The calls are made by a pipeline's Request steps: the parent applied
    # one, and its Pipelines group carries the Calls line.
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Caller"})

    parent =
      create_http_exchange(tenant, %{
        url: "https://calls.example.test/parent",
        applied_pipeline_ids: [pipeline.id]
      })

    plain = create_http_exchange(tenant, %{url: "https://calls.example.test/plain"})

    call_1 =
      create_http_exchange(tenant, %{
        url: "https://billing.example.test/one",
        parent_exchange_id: parent.id
      })

    call_2 =
      create_http_exchange(tenant, %{
        url: "https://billing.example.test/two",
        parent_exchange_id: parent.id
      })

    {:ok,
     tenant: tenant,
     user: user,
     conn: log_in_user(conn, user),
     parent: parent,
     plain: plain,
     call_1: call_1,
     call_2: call_2}
  end

  defp row(id), do: "[data-row-id='#{id}']"

  defp toggle_row(view, exchange_id) do
    view
    |> element("[data-row-id='#{exchange_id}'] .main-row-content")
    |> render_click()
  end

  defp short(id), do: String.slice(id, 0, 8)

  defp calls_href(view, exchange_id) do
    [href] =
      view
      |> element("#exchange-calls-#{exchange_id}")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")

    href
  end

  # An exchange recorded at `at`: the id is what the time range reads. A
  # `from_datetime/1` id is a floor, so each `at` here must differ.
  defp old_exchange(tenant, at, attrs) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://calls.example.test/old",
          status_code: 200,
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          client_protocol: "HTTP/1.1",
          upstream_protocol: "HTTP/1.1",
          direction: :forward,
          request_headers: %{},
          response_headers: %{},
          query_params: %{},
          request_body_size: 0,
          response_body_size: 0,
          requested_at: at,
          responded_at: at
        },
        attrs
      )
    )
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7.from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "the Calls of filter" do
    test "the URL filter shows the calls of one exchange under a chip", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")
      render_async(view, 5_000)

      assert has_element?(view, "#parent-exchange-filter-chip", "Calls of")
      assert has_element?(view, "#parent-exchange-filter-chip", short(ctx.parent.id))
      assert has_element?(view, row(ctx.call_1.id))
      assert has_element?(view, row(ctx.call_2.id))
      refute has_element?(view, row(ctx.parent.id))
      refute has_element?(view, row(ctx.plain.id))
    end

    test "removing the chip brings every row back and drops the URL param", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")
      render_async(view, 5_000)

      view |> element("#remove-parent-exchange-filter") |> render_click()

      refute has_element?(view, "#parent-exchange-filter-chip")
      assert has_element?(view, row(ctx.parent.id))
      assert has_element?(view, row(ctx.plain.id))
      refute assert_patch(view) =~ "parent_exchange_id"
    end

    test "a change of the filter form keeps it", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")
      render_async(view, 5_000)

      # A select applies at once (a text field waits out the debounce).
      view
      |> form("#filter-form", %{"filters" => %{"termination" => "completed"}})
      |> render_change()

      assert has_element?(view, "#parent-exchange-filter-chip")
      assert has_element?(view, row(ctx.call_1.id))
      assert has_element?(view, row(ctx.call_2.id))
      refute has_element?(view, row(ctx.plain.id))
      refute has_element?(view, row(ctx.parent.id))
    end

    test "Clear removes it with the other filters", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")
      render_async(view, 5_000)

      view |> element("[phx-click='clear_filters']") |> render_click()

      refute has_element?(view, "#parent-exchange-filter-chip")
      assert has_element?(view, row(ctx.plain.id))
    end

    test "a live call of the filtered exchange is shown, another's is not", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")
      render_async(view, 5_000)

      ours = live_exchange("https://billing.example.test/live", ctx.parent.id)
      theirs = live_exchange("https://billing.example.test/other", ctx.plain.id)

      send(
        view.pid,
        {:stream_batch, :http_exchanges,
         %{
           messages: [{:new_exchange, ours}, {:new_exchange, theirs}],
           count: 2,
           dropped: 0
         }}
      )

      render(view)
      assert has_element?(view, row(ours.id))
      refute has_element?(view, row(theirs.id))
    end
  end

  describe "an expanded exchange" do
    test "a parent links to its calls, and the link filters to them", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.parent.id)

      calls_line =
        "#exchange-applied-pipelines-#{ctx.parent.id} #exchange-calls-line-#{ctx.parent.id}"

      assert has_element?(view, calls_line, "Calls:")
      assert has_element?(view, "#{calls_line} #exchange-calls-#{ctx.parent.id}", "2 calls")
      refute has_element?(view, "#exchange-called-by-#{ctx.parent.id}")
      refute has_element?(view, "#exchange-call-links-#{ctx.parent.id}")

      link = "#exchange-calls-#{ctx.parent.id}"
      assert has_element?(view, "#{link}[target='_blank'][rel='noopener'][data-no-expand]")
      refute has_element?(view, "#{link}[data-workbench-open]")

      # The page stays as it was, the row open: the address does the rest.
      assert has_element?(view, row(ctx.plain.id))
      refute has_element?(view, "#parent-exchange-filter-chip")

      {:ok, calls, _html} = live(ctx.conn, calls_href(view, ctx.parent.id))
      render_async(calls, 5_000)

      assert has_element?(calls, "#parent-exchange-filter-chip", short(ctx.parent.id))
      assert has_element?(calls, row(ctx.call_1.id))
      assert has_element?(calls, row(ctx.call_2.id))
      refute has_element?(calls, row(ctx.parent.id))
      refute has_element?(calls, row(ctx.plain.id))
    end

    test "the link's address holds the filter, the tenant and a range", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)
      toggle_row(view, ctx.parent.id)

      uri = view |> calls_href(ctx.parent.id) |> URI.parse()
      query = URI.decode_query(uri.query)
      {:ok, started} = UUIDv7.to_datetime(ctx.parent.id)

      assert uri.path == "/monitor"

      assert %{
               "monitor_tab" => "http",
               "parent_exchange_id" => parent_id,
               "tenant_id" => tenant_id,
               "time_range" => "custom"
             } = query

      assert parent_id == ctx.parent.id
      assert tenant_id == ctx.tenant.id

      from = DatetimeHelpers.parse_datetime(query["date_from"], "UTC")
      to = DatetimeHelpers.parse_datetime(query["date_to"], "UTC")
      assert DateTime.compare(from, started) == :lt
      assert DateTime.diff(to, started, :hour) in 23..24
    end

    test "the address opens another tenant's exchange on its calls", ctx do
      other = create_tenant()
      create_membership(ctx.user, other)
      parent = create_http_exchange(other, %{url: "https://calls.example.test/other"})

      call =
        create_http_exchange(other, %{
          url: "https://billing.example.test/other",
          parent_exchange_id: parent.id
        })

      {:ok, view, _html} =
        live(ctx.conn, "/monitor?parent_exchange_id=#{parent.id}&tenant_id=#{other.id}")

      render_async(view, 5_000)

      assert has_element?(view, row(call.id))
    end

    test "the address finds an exchange's calls outside the default hour", ctx do
      started = DateTime.add(DateTime.utc_now(), -3, :hour)

      parent =
        old_exchange(ctx.tenant, started, %{
          applied_pipeline_ids: ctx.parent.applied_pipeline_ids
        })

      call =
        old_exchange(ctx.tenant, DateTime.add(started, 1, :second), %{
          url: "https://billing.example.test/old",
          parent_exchange_id: parent.id
        })

      {:ok, view, _html} = live(ctx.conn, "/monitor?time_range=1440")
      render_async(view, 5_000)
      toggle_row(view, parent.id)

      {:ok, calls, _html} = live(ctx.conn, calls_href(view, parent.id))
      render_async(calls, 5_000)

      assert has_element?(calls, row(call.id))
      refute has_element?(calls, row(ctx.call_1.id))
    end

    test "a call links to its parent, which opens on its own, expanded", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.call_1.id)

      link =
        "#exchange-called-by-section-#{ctx.call_1.id}-content #exchange-called-by-#{ctx.call_1.id}"

      assert has_element?(view, link, "GET /parent")
      assert has_element?(view, "#{link} code", short(ctx.parent.id))
      refute has_element?(view, link, "Called by")
      refute has_element?(view, "#exchange-calls-#{ctx.call_1.id}")
      refute has_element?(view, "#exchange-calls-line-#{ctx.call_1.id}")

      view |> element("#exchange-called-by-#{ctx.call_1.id}") |> render_click()

      assert has_element?(view, row(ctx.parent.id) <> "[data-expanded]")
      refute has_element?(view, row(ctx.call_1.id))
      refute has_element?(view, row(ctx.plain.id))
      assert has_element?(view, "#id-filter[value='#{ctx.parent.id}']")
    end

    test "calls of an exchange that names no pipeline still link from a Pipelines group",
         ctx do
      lone = create_http_exchange(ctx.tenant, %{url: "https://calls.example.test/lone"})

      create_http_exchange(ctx.tenant, %{
        url: "https://b.example.test/x",
        parent_exchange_id: lone.id
      })

      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, lone.id)

      calls_line =
        "#exchange-pipelines-section-#{lone.id}-content #exchange-calls-line-#{lone.id}"

      assert has_element?(view, "#{calls_line} #exchange-calls-#{lone.id}", "1 call")
      refute has_element?(view, "#exchange-applied-pipelines-#{lone.id}")
    end

    test "a call whose parent is gone names it by its id alone", ctx do
      # Older than the call, as a parent is, but never recorded: retention
      # deleted it.
      gone_id = Uniq.UUID.uuid7()

      orphan =
        create_http_exchange(ctx.tenant, %{
          url: "https://billing.example.test/orphan?page=2",
          parent_exchange_id: gone_id
        })

      # The suite logs at :none; the warning is what this asserts on.
      Logger.put_module_level(ExchangeCalls, :warning)
      on_exit(fn -> Logger.delete_module_level(ExchangeCalls) end)

      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      log = capture_log(fn -> toggle_row(view, orphan.id) end)
      assert log =~ "#{gone_id} that made call #{orphan.id}"

      link = "#exchange-called-by-#{orphan.id}"
      assert has_element?(view, link, "Called by")
      assert has_element?(view, "#{link} code", short(gone_id))
    end

    test "an exchange that is neither shows no call links", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.plain.id)
      assert has_element?(view, row(ctx.plain.id) <> "[data-expanded]")
      refute has_element?(view, "#exchange-call-links-#{ctx.plain.id}")
      refute has_element?(view, "#exchange-calls-line-#{ctx.plain.id}")
    end
  end

  describe "ExchangeCalls.parent_call/3" do
    test "reads the parent's method and path, without host or query", ctx do
      parent =
        create_http_exchange(ctx.tenant, %{
          method: "POST",
          url: "https://sapi.example.test/translate-sapi/v1/translate?key=secret"
        })

      call = create_http_exchange(ctx.tenant, %{parent_exchange_id: parent.id})

      assert ExchangeCalls.parent_call(ctx.tenant.id, call.id, parent.id) ==
               %{method: "POST", path: "/translate-sapi/v1/translate"}
    end

    test "is nil, logged, for a parent that is not recorded", ctx do
      # The suite logs at :none; the warning is what this asserts on.
      Logger.put_module_level(ExchangeCalls, :warning)
      on_exit(fn -> Logger.delete_module_level(ExchangeCalls) end)

      log =
        capture_log(fn ->
          assert ExchangeCalls.parent_call(
                   ctx.tenant.id,
                   ctx.call_1.id,
                   Uniq.UUID.uuid7()
                 ) == nil
        end)

      assert log =~ "is not recorded"
    end
  end

  # Mirrors what the recorder broadcasts through StreamBuffer for a completed
  # exchange (see http_tab_upstream_test.exs).
  defp live_exchange(url, parent_id) do
    %{
      id: Uniq.UUID.uuid7(),
      method: "GET",
      url: url,
      status_code: 200,
      response_time_us: 1000,
      upstream_protocol: "HTTP/1.1",
      client_protocol: "HTTP/1.1",
      request_headers: %{},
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
      parent_exchange_id: parent_id
    }
  end
end
