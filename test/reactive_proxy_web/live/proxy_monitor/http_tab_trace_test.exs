defmodule ReactiveProxyWeb.ProxyMonitor.HttpTabTraceTest do
  @moduledoc """
  The trace of an exchange in the monitor's HTTP tab (feature 054, T026).

  Every exchange belongs to one trace (`ReactiveProxy.Proxy.TraceContext`):
  its stored `trace_id`, else its own id. An expanded exchange shows a trace
  panel: the trace as 32 hex, how many exchanges it has and, for more than
  one, a "Show trace" button that opens the trace in a modal over the table:
  the members as a tree nested by `parent_exchange_id` with waterfall bars,
  each one opening that exchange. The table, its filters and the URL stay as
  they were behind it; only a capped trace's "Show all" filters the table
  (`trace_id` in the URL, shown as a removable "Trace" chip). The count is
  read when the row is expanded, as the call count is (and not at all for a
  trace of one); the members are read once, when the modal opens.

  Whether a trace was read is observed through Repo telemetry, as
  `http_tab_statistics_panel_test.exs` does: every trace read filters on
  `trace_id` or selects only `id` and `trace_id`; the exchange's own reads
  do neither.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.ListFixtures, only: [create_http_exchange: 2]
  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias ReactiveProxy.Proxy.TraceContext
  alias ReactiveProxy.ScopedEnv

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Trace User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # Created in order: exchange ids are UUIDv7, so every member is newer
    # than the root that minted the trace, as recorded calls always are.
    root = create_http_exchange(tenant, %{url: "https://trace.example.test/root"})
    plain = create_http_exchange(tenant, %{url: "https://trace.example.test/plain"})

    child =
      create_http_exchange(tenant, %{
        url: "https://billing.example.test/child",
        method: "POST",
        status_code: 201,
        response_time_us: 2_500,
        parent_exchange_id: root.id,
        trace_id: root.id
      })

    grandchild =
      create_http_exchange(tenant, %{
        url: "https://ledger.example.test/grandchild",
        parent_exchange_id: child.id,
        trace_id: root.id
      })

    # A call whose parent is not among the members (retention dropped it).
    orphan =
      create_http_exchange(tenant, %{
        url: "https://billing.example.test/orphan",
        parent_exchange_id: Uniq.UUID.uuid7(),
        trace_id: root.id
      })

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     root: root,
     plain: plain,
     child: child,
     grandchild: grandchild,
     orphan: orphan}
  end

  defp row(id), do: "[data-row-id='#{id}']"

  defp toggle_row(view, exchange_id) do
    view
    |> element("[data-row-id='#{exchange_id}'] .main-row-content")
    |> render_click()
  end

  defp hex(id), do: TraceContext.to_hex(id)

  defp open_modal(view, exchange_id) do
    view |> element("#exchange-trace-show-#{exchange_id}") |> render_click()
  end

  defp member(exchange), do: "#trace-modal-member-#{exchange.id}"

  # Telemetry fires in the process that ran the query, so a read is told
  # apart from those of the tests running alongside by that pid.
  def report_trace_read(_event, _measurements, %{query: query}, test_pid) do
    if is_binary(query) and
         (query =~ ~r/WHERE.*"trace_id"/s or
            query =~ ~r/^SELECT \w+\."id", \w+\."trace_id" FROM/) do
      send(test_pid, {:trace_read, self(), query})
    end
  end

  # The trace reads `pid` ran since this was last asked.
  defp trace_reads_by(pid, acc \\ []) do
    receive do
      {:trace_read, ^pid, query} -> trace_reads_by(pid, [query | acc])
      {:trace_read, _other, _query} -> trace_reads_by(pid, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp watch_trace_reads do
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:reactive_proxy, :repo, :query],
      &__MODULE__.report_trace_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The groups a member opened in the trace modal draws collapsed, by the
  # DOM id prefix of their section and their title. Pipelines and Test
  # Execution show only on an exchange that has them; these have neither.
  defp collapsed_groups do
    [
      {"req-client-", "Client"},
      {"req-transport-", "Transport"},
      {"req-content-", "Request Content"},
      {"resp-summary-", "Response Summary"},
      {"resp-timing-", "Timing"},
      {"resp-content-", "Response Content"}
    ]
  end

  # The one group content under `scope` whose id starts with `prefix`. Some
  # sections take the response's id, so the id is matched by its ends.
  defp group_content(document, scope, prefix) do
    content = LazyHTML.query(document, "#{scope} [id^='#{prefix}'][id$='-content']")
    assert Enum.count(content) == 1, "#{scope} #{prefix}"
    content
  end

  defp content_id_to_chevron(content) do
    [id] = LazyHTML.attribute(content, "id")
    String.replace_suffix(id, "-content", "-chevron")
  end

  # The title button of a group, found by the chevron it holds.
  defp group_button(document, scope, content) do
    chevron_id = content_id_to_chevron(content)
    button = LazyHTML.query(document, "#{scope} button:has([id='#{chevron_id}'])")
    assert Enum.count(button) == 1, chevron_id
    button
  end

  defp toggle_member(view, exchange) do
    view |> element("#trace-modal-toggle-#{exchange.id}") |> render_click()
  end

  # Every read of an exchange row, by the pid that ran it, as the trace
  # reads above.
  def report_exchange_read(_event, _measurements, %{query: query}, test_pid) do
    if is_binary(query) and query =~ ~r/FROM "http_exchanges"/ do
      send(test_pid, {:exchange_read, self(), query})
    end
  end

  defp exchange_reads_by(pid, acc \\ []) do
    receive do
      {:exchange_read, ^pid, query} -> exchange_reads_by(pid, [query | acc])
      {:exchange_read, _other, _query} -> exchange_reads_by(pid, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp watch_exchange_reads do
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:reactive_proxy, :repo, :query],
      &__MODULE__.report_exchange_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The tab reads its first page in a task; the tests act on its rows.
  defp monitor(ctx, query \\ "") do
    {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http" <> query)
    {:ok, view, render_async(view, 5_000)}
  end

  defp members(ctx), do: [ctx.root, ctx.child, ctx.grandchild, ctx.orphan]

  # Every patch the view has pushed so far: an expansion publishes one of
  # its own, so the filter's is not necessarily the first.
  defp patches(view, acc \\ []) do
    path = assert_patch(view, 200)
    patches(view, [path | acc])
  rescue
    # assert_patch raises an ArgumentError when no patch arrives in time.
    ArgumentError -> Enum.reverse(acc)
  end

  defp assert_only_members(view, ctx) do
    for member <- members(ctx), do: assert(has_element?(view, row(member.id)))
    refute has_element?(view, row(ctx.plain.id))
  end

  describe "the trace panel of an expanded exchange" do
    test "shows the trace as 32 hex, its member count and a Show trace button", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)

      assert has_element?(view, "#exchange-trace-#{ctx.child.id}")
      assert has_element?(view, "#exchange-trace-id-#{ctx.child.id}", hex(ctx.root.id))
      assert has_element?(view, "#exchange-trace-count-#{ctx.child.id}", "4 exchanges")
      assert has_element?(view, "#exchange-trace-show-#{ctx.child.id}")
      assert has_element?(view, "#copy-trace-id-#{ctx.child.id}")
      refute has_element?(view, "#trace-modal")
    end

    test "keeps the call links working beside it", ctx do
      # A call whose own pipeline made a call: its Called by pipeline group
      # and the Calls line in its Pipelines group. A trace of their own, so the
      # setup's trace keeps its four members.
      pipeline = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Billing"})
      top = create_http_exchange(ctx.tenant, %{url: "https://trace.example.test/top"})

      middle =
        create_http_exchange(ctx.tenant, %{
          url: "https://billing.example.test/middle",
          applied_pipeline_ids: [pipeline.id],
          parent_exchange_id: top.id,
          trace_id: top.id
        })

      create_http_exchange(ctx.tenant, %{
        url: "https://ledger.example.test/bottom",
        parent_exchange_id: middle.id,
        trace_id: top.id
      })

      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, middle.id)
      assert has_element?(view, "#exchange-trace-#{middle.id}")

      assert has_element?(
               view,
               "#exchange-called-by-section-#{middle.id}-content #exchange-called-by-#{middle.id}",
               "GET /top"
             )

      assert has_element?(
               view,
               "#exchange-applied-pipelines-#{middle.id} #exchange-calls-#{middle.id}",
               "1 call"
             )
    end

    test "an exchange alone in a trace of its own id gets no trace panel", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.plain.id)

      # Its trace id would only repeat its own exchange id.
      refute has_element?(view, "#exchange-trace-#{ctx.plain.id}")
      refute has_element?(view, "#exchange-call-links-#{ctx.plain.id}")
    end

    test "a trace of one is answered without reading the trace", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)
      watch_trace_reads()

      toggle_row(view, ctx.plain.id)

      refute has_element?(view, "#exchange-trace-#{ctx.plain.id}")
      assert trace_reads_by(view.pid) == []
    end

    test "an exchange alone in a client's trace keeps the panel: the id is the client's", ctx do
      adopted =
        create_http_exchange(ctx.tenant, %{
          url: "https://trace.example.test/adopted",
          trace_id: "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"
        })

      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, adopted.id)

      assert has_element?(
               view,
               "#exchange-trace-id-#{adopted.id}",
               "4bf92f3577b34da6a3ce929d0e0e4736"
             )

      assert has_element?(view, "#exchange-trace-count-#{adopted.id}", "1 exchange")
      refute has_element?(view, "#exchange-trace-show-#{adopted.id}")
    end

    test "the expand reads only the count; opening the modal reads the members once", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)
      watch_trace_reads()

      # The root minted its trace: its own id is the floor, so the count is
      # the only read.
      toggle_row(view, ctx.root.id)

      assert has_element?(view, "#exchange-trace-count-#{ctx.root.id}", "4 exchanges")
      assert [count] = trace_reads_by(view.pid)
      assert count =~ "count("

      open_modal(view, ctx.root.id)

      assert has_element?(view, "#trace-modal")
      assert [members] = trace_reads_by(view.pid)
      refute members =~ "count("

      # Rendering the open modal again reads nothing more.
      render(view)
      assert trace_reads_by(view.pid) == []
    end

    test "a stored trace costs one count, bounded to 60 minutes either side", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)
      watch_trace_reads()

      toggle_row(view, ctx.grandchild.id)

      assert has_element?(view, "#exchange-trace-count-#{ctx.grandchild.id}", "4 exchanges")
      assert [count] = trace_reads_by(view.pid)
      assert count =~ "count("
      # Both ends of the window: every trace read has a time range.
      assert count =~ ~s("id"::uuid >= )
      assert count =~ ~s("id"::uuid <= )
    end

    test "an open for a row that is not expanded, or a malformed id, is ignored", ctx do
      # The suite logs at :none; the warning is what this asserts on.
      Logger.put_module_level(ReactiveProxyWeb.ProxyMonitor.HttpTab, :warning)
      on_exit(fn -> Logger.delete_module_level(ReactiveProxyWeb.ProxyMonitor.HttpTab) end)

      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      log =
        capture_log(fn ->
          for id <- [ctx.child.id, "not-a-uuid"] do
            view |> with_target("#http-tab") |> render_click("open_trace_modal", %{"id" => id})
          end
        end)

      assert log =~ "open_trace_modal"
      assert log =~ "not-a-uuid"
      refute has_element?(view, "#trace-modal")
    end
  end

  describe "the trace modal" do
    test "lists the members as a tree with waterfall bars, the current one marked", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      assert has_element?(view, "#trace-modal", "Trace #{String.slice(hex(ctx.root.id), 0, 8)}")
      assert has_element?(view, "#trace-modal-trace-id", hex(ctx.root.id))
      assert has_element?(view, "#trace-modal-copy")
      assert has_element?(view, "#trace-modal-count", "4 exchanges")
      assert has_element?(view, "#trace-modal-span")

      # Nested by parent: the root at the top, its call under it, the
      # call's call under that; the orphan is a top-level node.
      assert has_element?(view, member(ctx.root) <> "[data-depth='0']")
      assert has_element?(view, member(ctx.child) <> "[data-depth='1']")
      assert has_element?(view, member(ctx.grandchild) <> "[data-depth='2']")
      assert has_element?(view, member(ctx.orphan) <> "[data-depth='0']")

      for m <- members(ctx) do
        assert has_element?(view, "#trace-modal-bar-#{m.id}[style*='left:'][style*='width:']")
      end

      assert has_element?(view, member(ctx.child) <> "[data-current]", "(this exchange)")
      refute has_element?(view, member(ctx.root) <> "[data-current]")
      refute has_element?(view, "#trace-modal-open-#{ctx.child.id}")
      assert has_element?(view, "#trace-modal-open-#{ctx.root.id}")

      root = member(ctx.root)
      assert has_element?(view, root, "GET")
      assert has_element?(view, root, "https://trace.example.test/root")
      assert has_element?(view, root, "200")
      assert has_element?(view, root, "1.0ms")

      assert has_element?(view, member(ctx.child), "POST")
      assert has_element?(view, member(ctx.child), "201")
      assert has_element?(view, member(ctx.child), "2.5ms")
    end

    test "the table, its filters and the URL stay as they were, open and closed", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&methods=GET")
      render_async(view, 5_000)

      # The GET members and the plain exchange are rows; the POST call is not.
      assert has_element?(view, row(ctx.plain.id))
      refute has_element?(view, row(ctx.child.id))

      toggle_row(view, ctx.root.id)
      # The expansion publishes a patch of its own; drain it.
      _expansion = patches(view)

      open_modal(view, ctx.root.id)

      assert has_element?(view, "#trace-modal")
      # The modal shows the POST call the filter hides from the table.
      assert has_element?(view, member(ctx.child))
      refute has_element?(view, row(ctx.child.id))
      assert has_element?(view, row(ctx.plain.id))
      assert has_element?(view, row(ctx.root.id) <> "[data-expanded]")
      refute has_element?(view, "#trace-filter-chip")
      # The URL gains only the modal's parameter (spec 066).
      assert [opened] = patches(view)
      assert opened =~ "trace=#{ctx.root.id}"
      assert opened =~ "methods=GET"
      assert opened =~ "http_expanded="

      view |> element("#trace-modal-close") |> render_click()

      refute has_element?(view, "#trace-modal")
      assert has_element?(view, row(ctx.plain.id))
      refute has_element?(view, row(ctx.child.id))
      assert has_element?(view, row(ctx.root.id) <> "[data-expanded]")
      refute has_element?(view, "#trace-filter-chip")
      # Opened by the click, so closing goes back in the browser's history.
      assert_push_event(view, "history:back", %{})
      assert patches(view) == []
    end

    test "Escape closes it", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      view |> element("#trace-modal") |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#trace-modal")
      assert has_element?(view, row(ctx.child.id) <> "[data-expanded]")
    end

    test "Open on another member closes the modal and opens that exchange", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      view |> element("#trace-modal-open-#{ctx.grandchild.id}") |> render_click()

      refute has_element?(view, "#trace-modal")
      assert has_element?(view, row(ctx.grandchild.id) <> "[data-expanded]")
      refute has_element?(view, row(ctx.child.id))
      assert has_element?(view, "#id-filter[value='#{ctx.grandchild.id}']")
    end

    test "marks a member whose parent is gone with a placeholder above it", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      assert has_element?(view, "#{member(ctx.orphan)} #trace-modal-orphan-#{ctx.orphan.id}")
      refute has_element?(view, "#trace-modal-orphan-#{ctx.root.id}")
      refute has_element?(view, "#trace-modal-orphan-#{ctx.child.id}")
    end

    test "a trace over the limit shows the footer, and Show all applies the filter", ctx do
      ScopedEnv.put_test_override(:monitor_trace_limit, 2)
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.grandchild.id)
      open_modal(view, ctx.grandchild.id)

      assert has_element?(view, member(ctx.root))
      assert has_element?(view, member(ctx.child))
      refute has_element?(view, member(ctx.grandchild))
      assert has_element?(view, "#trace-modal-more", "Showing the first 2 of 4")
      assert has_element?(view, "#trace-modal-show-all", "Show all 4 in the table")

      view |> element("#trace-modal-show-all") |> render_click()

      refute has_element?(view, "#trace-modal")
      assert has_element?(view, "#trace-filter-chip", "Trace")
      assert has_element?(view, "#trace-filter-chip", String.slice(hex(ctx.root.id), 0, 8))
      assert_only_members(view, ctx)
      assert Enum.any?(patches(view), &(&1 =~ "trace_id=#{hex(ctx.root.id)}"))
    end

    test "a trace that fits shows no footer", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      refute has_element?(view, "#trace-modal-more")
      refute has_element?(view, "#trace-modal-show-all")
    end
  end

  describe "a member's details in the trace modal" do
    test "open under the member's line, inside the modal, and close again", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&methods=GET")
      render_async(view, 5_000)

      toggle_row(view, ctx.root.id)
      _expansion = patches(view)
      open_modal(view, ctx.root.id)

      # The POST call the table's filter hides.
      toggle_member(view, ctx.child)

      detail = "#trace-modal #{member(ctx.child)} #trace-modal-detail-#{ctx.child.id}"
      assert has_element?(view, detail)
      assert has_element?(view, "#{detail} #copy-all-trace-modal-request-headers-#{ctx.child.id}")
      assert has_element?(view, "#{detail} #trace-modal-req-section-#{ctx.child.id}")
      assert has_element?(view, "#{detail} #trace-modal-resp-section-#{ctx.child.id}")
      assert has_element?(view, member(ctx.child) <> "[data-expanded]")

      assert has_element?(
               view,
               "#trace-modal-toggle-#{ctx.child.id}[aria-expanded='true']" <>
                 "[aria-controls='trace-modal-detail-#{ctx.child.id}']"
             )

      # What acts on the table, or opens a modal over this one, is left out.
      refute has_element?(view, "#{detail} [phx-click='add_filter']")
      refute has_element?(view, "#{detail} #trace-modal-exchange-call-links-#{ctx.child.id}")
      refute has_element?(view, "#{detail} [id^='exchange-trace-']")
      refute has_element?(view, "#{detail} [phx-click='replay_exchange']")
      refute has_element?(view, "#{detail} [phx-click='show_connection']")

      # The table is as it was.
      refute has_element?(view, row(ctx.child.id))
      assert has_element?(view, row(ctx.plain.id))
      assert has_element?(view, row(ctx.root.id) <> "[data-expanded]")
      refute has_element?(view, "#trace-filter-chip")
      # The only patch is the modal's own (spec 066): `trace` in the URL.
      assert Enum.all?(patches(view), &(&1 =~ "trace="))

      toggle_member(view, ctx.child)

      refute has_element?(view, "#trace-modal-detail-#{ctx.child.id}")
      refute has_element?(view, "#copy-all-trace-modal-request-headers-#{ctx.child.id}")
      refute has_element?(view, member(ctx.child) <> "[data-expanded]")
      assert has_element?(view, "#trace-modal-toggle-#{ctx.child.id}[aria-expanded='false']")
      assert has_element?(view, "#trace-modal")
      assert patches(view) == []
    end

    test "several members can be open at once", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      toggle_member(view, ctx.root)
      toggle_member(view, ctx.grandchild)

      assert has_element?(view, "#trace-modal-req-section-#{ctx.root.id}")
      assert has_element?(view, "#trace-modal-req-section-#{ctx.grandchild.id}")
    end

    test "opening one reads the exchange once; closing and opening it again reads nothing",
         ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)
      watch_trace_reads()
      watch_exchange_reads()

      toggle_member(view, ctx.root)

      assert has_element?(view, "#trace-modal-req-section-#{ctx.root.id}")
      assert exchange_reads_by(view.pid) != []
      # Neither the call count nor the trace: the modal shows neither.
      assert trace_reads_by(view.pid) == []

      toggle_member(view, ctx.root)
      toggle_member(view, ctx.root)

      assert has_element?(view, "#trace-modal-req-section-#{ctx.root.id}")
      assert exchange_reads_by(view.pid) == []

      render(view)
      assert exchange_reads_by(view.pid) == []
    end

    test "the reads go with the modal", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)
      toggle_member(view, ctx.root)
      view |> element("#trace-modal-close") |> render_click()

      open_modal(view, ctx.child.id)

      refute has_element?(view, "#trace-modal-detail-#{ctx.root.id}")
      watch_exchange_reads()
      toggle_member(view, ctx.root)
      assert exchange_reads_by(view.pid) != []
    end

    test "the exchange it was opened from opens beside its table row, no id repeated", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)
      toggle_member(view, ctx.child)

      assert has_element?(view, "#{row(ctx.child.id)} #copy-all-request-headers-#{ctx.child.id}")

      assert has_element?(
               view,
               "#trace-modal-detail-#{ctx.child.id} #copy-all-trace-modal-request-headers-#{ctx.child.id}"
             )

      document = view |> render() |> LazyHTML.from_fragment()

      for id <- [
            "req-section-#{ctx.child.id}",
            "copy-exchange-id-#{ctx.child.id}",
            "copy-all-request-headers-#{ctx.child.id}",
            "trace-modal-req-section-#{ctx.child.id}",
            "trace-modal-copy-exchange-id-#{ctx.child.id}",
            "copy-all-trace-modal-request-headers-#{ctx.child.id}",
            "actions_dropdown_trace-modal-detail_#{ctx.child.id}"
          ] do
        assert document |> LazyHTML.query("[id='#{id}']") |> Enum.count() == 1, id
      end

      ids = document |> LazyHTML.query("[id]") |> LazyHTML.attribute("id")
      duplicates = ids |> Enum.frequencies() |> Enum.filter(fn {_id, n} -> n > 1 end)
      assert duplicates == []
    end

    test "open with only Request Summary showing; the table row keeps every group open",
         ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)
      toggle_member(view, ctx.child)

      document = view |> render() |> LazyHTML.from_fragment()
      detail = "#trace-modal-detail-#{ctx.child.id}"

      summary = "#{detail} #trace-modal-req-summary-#{ctx.child.id}-content"
      assert has_element?(view, summary <> ":not([style])")
      assert has_element?(view, "#{detail} button[aria-label='Collapse Request Summary']")

      for {prefix, title} <- collapsed_groups() do
        content = group_content(document, detail, "trace-modal-" <> prefix)
        assert LazyHTML.attribute(content, "style") == ["display: none"], prefix

        chevron =
          LazyHTML.query(document, "#{detail} [id='#{content_id_to_chevron(content)}']")

        assert LazyHTML.attribute(chevron, "style") == ["rotate: -90deg"], prefix

        button = group_button(document, detail, content)
        assert LazyHTML.attribute(button, "aria-expanded") == ["false"], prefix
        assert LazyHTML.attribute(button, "aria-label") == ["Expand #{title}"], prefix
      end

      # The table's expanded row behind the modal: every group open, as before.
      table_row = row(ctx.child.id)

      for {prefix, _title} <- [{"req-summary-", "Request Summary"} | collapsed_groups()] do
        content = group_content(document, table_row, prefix)
        assert LazyHTML.attribute(content, "style") == [], prefix
      end

      refute has_element?(view, "#{table_row} [style='display: none']")
      refute has_element?(view, "#{table_row} [style='rotate: -90deg']")
    end

    test "a collapsed group opens on its title, on the client, by the modal's ids", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)
      toggle_member(view, ctx.child)

      document = view |> render() |> LazyHTML.from_fragment()
      detail = "#trace-modal-detail-#{ctx.child.id}"

      for {prefix, title} <- collapsed_groups() do
        content = group_content(document, detail, "trace-modal-" <> prefix)
        [content_id] = LazyHTML.attribute(content, "id")
        chevron_id = content_id_to_chevron(content)

        [js] = document |> group_button(detail, content) |> LazyHTML.attribute("phx-click")
        ops = Jason.decode!(js)

        # No server event: the modal's groups toggle in the browser only.
        refute Enum.any?(ops, &match?(["push", _], &1)), prefix

        assert ["toggle", %{"to" => "#" <> ^content_id}] =
                 Enum.find(ops, &match?(["toggle", _], &1))

        assert Enum.any?(ops, fn
                 ["toggle_attr", %{"attr" => ["style", "rotate: -90deg", "rotate: 0deg"]} = op] ->
                   op["to"] == "#" <> chevron_id

                 _other ->
                   false
               end),
               prefix

        assert Enum.any?(
                 ops,
                 &match?(
                   ["toggle_attr", %{"attr" => ["aria-label", "Collapse " <> ^title, _]}],
                   &1
                 )
               ),
               prefix
      end
    end

    test "a member opened again after closing shows only Request Summary again", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)
      toggle_member(view, ctx.root)
      toggle_member(view, ctx.root)
      refute has_element?(view, "#trace-modal-detail-#{ctx.root.id}")
      toggle_member(view, ctx.root)

      detail = "#trace-modal-detail-#{ctx.root.id}"

      assert has_element?(
               view,
               "#{detail} #trace-modal-req-summary-#{ctx.root.id}-content:not([style])"
             )

      assert has_element?(
               view,
               "#{detail} #trace-modal-req-client-#{ctx.root.id}-content[style='display: none']"
             )
    end

    test "a member that cannot be read shows one line saying so", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      ReactiveProxy.Repo.query!("DELETE FROM http_exchanges WHERE id = $1", [
        Ecto.UUID.dump!(ctx.grandchild.id)
      ])

      # Logged as an error (`Logger.error/1`); not asserted on here: the
      # module level that would let it through is global, and another test
      # of this module sets it.
      toggle_member(view, ctx.grandchild)

      assert has_element?(
               view,
               "#trace-modal-detail-#{ctx.grandchild.id} " <>
                 "#trace-modal-detail-error-#{ctx.grandchild.id}"
             )

      refute has_element?(view, "#trace-modal-req-section-#{ctx.grandchild.id}")
      # The other members still open.
      toggle_member(view, ctx.root)
      assert has_element?(view, "#trace-modal-req-section-#{ctx.root.id}")
    end

    test "a toggle for an exchange that is not a member is ignored", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, ctx.child.id)
      open_modal(view, ctx.child.id)

      view
      |> with_target("#http-tab")
      |> render_click("toggle_trace_member", %{"id" => ctx.plain.id})

      assert has_element?(view, "#trace-modal")
      refute has_element?(view, "#trace-modal-detail-#{ctx.plain.id}")
      refute has_element?(view, "#trace-modal-req-section-#{ctx.plain.id}")
    end
  end

  # Spec 066: the open trace modal is kept in the URL as `trace`, the
  # exchange it was opened from, so a reload or a remount opens it again,
  # Back closes it and a link opens it.
  describe "the trace modal in the URL" do
    test "a URL with trace opens the modal on that exchange's trace", ctx do
      {:ok, view, _html} = monitor(ctx, "&trace=#{ctx.child.id}")

      assert has_element?(view, "#trace-modal")
      assert has_element?(view, "#trace-modal-count", "4 exchanges")
      for m <- members(ctx), do: assert(has_element?(view, member(m)))
      assert has_element?(view, member(ctx.child) <> "[data-current]")
      # Nothing to undo: the URL already says what is open.
      assert patches(view) == []
    end

    test "closing one the URL opened takes trace out, replacing the entry", ctx do
      {:ok, view, _html} = monitor(ctx, "&trace=#{ctx.child.id}")

      view |> element("#trace-modal-close") |> render_click()

      refute has_element?(view, "#trace-modal")
      assert [closed] = patches(view)
      refute closed =~ "trace="
      assert closed =~ "monitor_tab=http"
    end

    test "Back (the URL without trace) closes it and asks for nothing more", ctx do
      {:ok, view, _html} = monitor(ctx, "&trace=#{ctx.child.id}")

      render_patch(view, "/monitor?monitor_tab=http")

      refute has_element?(view, "#trace-modal")
      # The patch the test itself made, and nothing the modal asked for.
      assert patches(view) == ["/monitor?monitor_tab=http"]
    end

    test "Back after a click closes it; the patch after the close changes nothing", ctx do
      {:ok, view, _html} = monitor(ctx)
      toggle_row(view, ctx.root.id)
      open_modal(view, ctx.root.id)
      assert Enum.any?(patches(view), &(&1 =~ "trace=#{ctx.root.id}"))

      view |> element("#trace-modal-close") |> render_click()
      assert_push_event(view, "history:back", %{})
      # The browser goes back: the URL loses trace.
      render_patch(view, "/monitor?monitor_tab=http&http_expanded=#{ctx.root.id}")

      refute has_element?(view, "#trace-modal")
      assert has_element?(view, row(ctx.root.id) <> "[data-expanded]")
    end

    # The click's history entry is the current one only while the URL still
    # names the exchange it pushed: going back from a link's entry would
    # reopen the trace the click opened rather than close this one.
    test "after a link to another trace, closing replaces rather than goes back", ctx do
      {:ok, view, _html} = monitor(ctx)
      toggle_row(view, ctx.root.id)
      open_modal(view, ctx.root.id)
      assert Enum.any?(patches(view), &(&1 =~ "trace=#{ctx.root.id}"))

      render_patch(view, "/monitor?monitor_tab=http&trace=#{ctx.grandchild.id}")
      assert has_element?(view, member(ctx.grandchild) <> "[data-current]")
      _link = patches(view)

      view |> element("#trace-modal-close") |> render_click()

      refute has_element?(view, "#trace-modal")
      refute_push_event(view, "history:back", %{})
      assert [closed] = patches(view)
      refute closed =~ "trace="
    end

    test "another trace in the URL (Forward, a link) opens that one", ctx do
      {:ok, view, _html} = monitor(ctx, "&trace=#{ctx.child.id}")

      render_patch(view, "/monitor?monitor_tab=http&trace=#{ctx.grandchild.id}")

      assert has_element?(view, member(ctx.grandchild) <> "[data-current]")
      refute has_element?(view, member(ctx.child) <> "[data-current]")
    end

    test "a patch that only changes trace reads no list and no statistics", ctx do
      {:ok, view, _html} = monitor(ctx)
      watch_exchange_reads()
      _ = exchange_reads_by(view.pid)

      render_patch(view, "/monitor?monitor_tab=http&trace=#{ctx.child.id}")
      assert has_element?(view, "#trace-modal")
      render_patch(view, "/monitor?monitor_tab=http")
      refute has_element?(view, "#trace-modal")

      reads = exchange_reads_by(view.pid)
      assert reads != []

      # The exchange, by id, and the trace's count and members, by trace_id.
      # A list read or a statistics read names neither.
      for query <- reads do
        assert query =~ "trace_id" or query =~ ~r/\."id"(::uuid)? = \$/,
               "not a trace read: #{query}"
      end
    end

    test "leaving the HTTP tab takes trace out", ctx do
      {:ok, view, _html} = monitor(ctx, "&trace=#{ctx.child.id}")

      render_hook(view, "switch_tab", %{"tab" => "websocket"})

      assert [left] = patches(view)
      assert left =~ "monitor_tab=websocket"
      refute left =~ "trace="
    end

    test "Show all and a member's Open take trace out with their filter", ctx do
      ScopedEnv.put_test_override(:monitor_trace_limit, 2)
      {:ok, view, _html} = monitor(ctx, "&trace=#{ctx.grandchild.id}")

      view |> element("#trace-modal-show-all") |> render_click()
      assert [_ | _] = shown_all = patches(view)
      refute Enum.any?(shown_all, &(&1 =~ "trace="))
      assert has_element?(view, "#trace-filter-chip")

      ScopedEnv.put_test_override(:monitor_trace_limit, 200)
      {:ok, view, _html} = monitor(ctx, "&trace=#{ctx.child.id}")

      view |> element("#trace-modal-open-#{ctx.grandchild.id}") |> render_click()
      assert [_ | _] = opened = patches(view)
      refute Enum.any?(opened, &(&1 =~ "trace="))
      assert has_element?(view, "#id-filter[value='#{ctx.grandchild.id}']")
    end

    test "a value that opens nothing is refused, logged and taken out", ctx do
      other = create_tenant()
      other_root = create_http_exchange(other, %{url: "https://other.example.test/root"})

      create_http_exchange(other, %{
        url: "https://other.example.test/child",
        parent_exchange_id: other_root.id,
        trace_id: other_root.id
      })

      refusals = [
        {"not-an-id", "not an exchange id"},
        {Uniq.UUID.uuid7(), "not readable"},
        {other_root.id, "not readable"},
        {ctx.plain.id, "alone in its trace"}
      ]

      for {value, reason} <- refusals do
        log =
          capture_log(fn ->
            {:ok, view, _html} = monitor(ctx, "&trace=#{value}")

            refute has_element?(view, "#trace-modal"), value
            assert [refused] = patches(view)
            refute refused =~ "trace="
            assert refused =~ "monitor_tab=http"
          end)

        assert log =~ "trace=#{inspect(value)}", "#{value}: #{log}"
        assert log =~ reason, "#{value}: #{log}"
      end
    end
  end

  describe "the Trace filter" do
    test "removing the chip removes only that filter", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/monitor?monitor_tab=http&trace_id=#{hex(ctx.root.id)}&methods=GET")

      render_async(view, 5_000)

      refute has_element?(view, row(ctx.child.id))

      view |> element("#remove-trace-filter") |> render_click()

      refute has_element?(view, "#trace-filter-chip")
      assert has_element?(view, row(ctx.plain.id))
      # The method filter stays: the POST call is still hidden.
      refute has_element?(view, row(ctx.child.id))
      path = assert_patch(view)
      refute path =~ "trace_id"
      assert path =~ "methods"
    end

    test "the URL parameter applies the filter", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/monitor?monitor_tab=http&trace_id=#{hex(ctx.root.id)}")

      render_async(view, 5_000)

      assert has_element?(view, "#trace-filter-chip")
      assert_only_members(view, ctx)
    end

    test "the URL parameter takes a traceparent too", ctx do
      traceparent = "00-#{hex(ctx.root.id)}-00f067aa0ba902b7-01"

      {:ok, view, _html} =
        live(ctx.conn, "/monitor?monitor_tab=http&trace_id=#{traceparent}")

      render_async(view, 5_000)

      assert has_element?(view, "#trace-filter-chip")
      assert_only_members(view, ctx)
    end

    test "an invalid value shows an error in the chip", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&trace_id=not-a-trace")
      render_async(view, 5_000)

      assert has_element?(view, "#trace-filter-chip #trace-filter-error")
    end

    test "Clear removes it with the other filters", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/monitor?monitor_tab=http&trace_id=#{hex(ctx.root.id)}")

      render_async(view, 5_000)

      view |> element("[phx-click='clear_filters']") |> render_click()

      refute has_element?(view, "#trace-filter-chip")
      assert has_element?(view, row(ctx.plain.id))
    end

    test "a live row of the trace is shown, one of another trace is not", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/monitor?monitor_tab=http&trace_id=#{hex(ctx.root.id)}")

      render_async(view, 5_000)

      ours = live_exchange(%{trace_id: ctx.root.id, parent_exchange_id: ctx.root.id})
      theirs = live_exchange(%{trace_id: ctx.plain.id, parent_exchange_id: ctx.plain.id})
      untraced = live_exchange(%{})

      send_batch(view, [ours, theirs, untraced])

      assert has_element?(view, row(ours.id))
      refute has_element?(view, row(theirs.id))
      refute has_element?(view, row(untraced.id))
    end

    test "the live root of a minted trace is one of its members", ctx do
      root_id = Uniq.UUID.uuid7()

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&trace_id=#{hex(root_id)}")
      render_async(view, 5_000)

      root = live_exchange(%{id: root_id})
      call = live_exchange(%{trace_id: root_id, parent_exchange_id: root_id})
      other = live_exchange(%{})

      send_batch(view, [root, call, other])

      assert has_element?(view, row(root.id))
      assert has_element?(view, row(call.id))
      refute has_element?(view, row(other.id))
    end
  end

  defp send_batch(view, exchanges) do
    send(
      view.pid,
      {:stream_batch, :http_exchanges,
       %{
         messages: Enum.map(exchanges, &{:new_exchange, &1}),
         count: length(exchanges),
         dropped: 0
       }}
    )

    render(view)
  end

  # Mirrors what the recorder broadcasts through StreamBuffer for a completed
  # exchange (see http_tab_upstream_test.exs).
  defp live_exchange(overrides) do
    Map.merge(
      %{
        id: Uniq.UUID.uuid7(),
        method: "GET",
        url: "https://live.example.test/",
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
        parent_exchange_id: nil,
        trace_id: nil
      },
      overrides
    )
  end
end
