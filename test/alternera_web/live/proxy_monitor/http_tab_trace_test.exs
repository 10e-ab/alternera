defmodule AlterneraWeb.ProxyMonitor.HttpTabTraceTest do
  @moduledoc """
  The trace of an exchange in the monitor's HTTP tab (feature 054, T026).

  Every exchange belongs to one trace (`Alternera.Proxy.TraceContext`):
  its stored `trace_id`, else its own id. An expanded exchange shows a trace
  panel: the trace as 32 hex, how many exchanges it has and, for more than
  one, a "Show trace" button that opens the trace in the Workbench
  (`Workbench.TraceItem`): the members as a tree nested by
  `parent_exchange_id` with waterfall bars, each one opening that exchange. A
  capped trace's "Show all" filters the table (`trace_id` in the URL, shown as
  a removable "Trace" chip). The count is read when the row is expanded, as
  the call count is (and not at all for a trace of one); the members are read
  once, when the tab opens.

  Whether a trace was read is observed through Repo telemetry, as
  `http_tab_statistics_panel_test.exs` does: every trace read filters on
  `trace_id` or selects only `id` and `trace_id`; the exchange's own reads
  do neither.
  """

  use AlterneraWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import AlterneraWeb.WorkbenchHelpers, only: [asked_tab: 1, open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Proxy.TraceContext
  alias Alternera.ScopedEnv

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

  # The Workbench with the trace `exchange` is in, as Show trace opens it.
  defp open_trace(ctx, exchange), do: open_workbench(ctx.conn, "trace:#{exchange.id}")

  defp member(exchange), do: "#p0-trace-modal-member-#{exchange.id}"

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
      [:alternera, :repo, :query],
      &__MODULE__.report_trace_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The groups a member opened in the trace tab draws collapsed, by the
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
    view |> element("#p0-trace-modal-toggle-#{exchange.id}") |> render_click()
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
      [:alternera, :repo, :query],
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

    test "the expand reads only the count; opening the trace reads the members once", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)
      watch_trace_reads()

      # The root minted its trace: its own id is the floor, so the count is
      # the only read.
      toggle_row(view, ctx.root.id)

      assert has_element?(view, "#exchange-trace-count-#{ctx.root.id}", "4 exchanges")
      assert [count] = trace_reads_by(view.pid)
      assert count =~ "count("

      # The tab reads the exchange, counts its trace and reads the members.
      view = open_trace(ctx, ctx.root)
      assert has_element?(view, member(ctx.child))
      assert [_members] = Enum.reject(trace_reads_by(view.pid), &(&1 =~ "count("))

      # Rendering the open tab again reads nothing more.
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
  end

  describe "the trace tab" do
    test "lists the members as a tree with waterfall bars, the current one marked", ctx do
      view = open_trace(ctx, ctx.child)

      assert has_element?(
               view,
               "#workbench-tab-0-select",
               "Trace · #{String.slice(hex(ctx.root.id), 0, 8)}"
             )

      assert has_element?(view, "#p0-trace-modal-trace-id", hex(ctx.root.id))
      assert has_element?(view, "#p0-trace-modal-copy")
      assert has_element?(view, "#p0-trace-modal-count", "4 exchanges")
      assert has_element?(view, "#p0-trace-modal-span")

      # Nested by parent: the root at the top, its call under it, the
      # call's call under that; the orphan is a top-level node.
      assert has_element?(view, member(ctx.root) <> "[data-depth='0']")
      assert has_element?(view, member(ctx.child) <> "[data-depth='1']")
      assert has_element?(view, member(ctx.grandchild) <> "[data-depth='2']")
      assert has_element?(view, member(ctx.orphan) <> "[data-depth='0']")

      for m <- members(ctx) do
        assert has_element?(view, "#p0-trace-modal-bar-#{m.id}[style*='left:'][style*='width:']")
      end

      assert has_element?(view, member(ctx.child) <> "[data-current]", "(this exchange)")
      refute has_element?(view, member(ctx.root) <> "[data-current]")
      refute has_element?(view, "#p0-trace-modal-open-#{ctx.child.id}")
      assert has_element?(view, "#p0-trace-modal-open-#{ctx.root.id}")

      root = member(ctx.root)
      assert has_element?(view, root, "GET")
      assert has_element?(view, root, "https://trace.example.test/root")
      assert has_element?(view, root, "200")
      assert has_element?(view, root, "1.0 ms")

      assert has_element?(view, member(ctx.child), "POST")
      assert has_element?(view, member(ctx.child), "201")
      assert has_element?(view, member(ctx.child), "2.5 ms")
    end

    test "marks a member whose parent is gone with a placeholder above it", ctx do
      view = open_trace(ctx, ctx.child)

      assert has_element?(view, "#{member(ctx.orphan)} #p0-trace-modal-orphan-#{ctx.orphan.id}")
      refute has_element?(view, "#p0-trace-modal-orphan-#{ctx.root.id}")
      refute has_element?(view, "#p0-trace-modal-orphan-#{ctx.child.id}")
    end

    test "a trace over the limit shows the footer, and Show all applies the filter", ctx do
      ScopedEnv.put_test_override(:monitor_trace_limit, 2)
      view = open_trace(ctx, ctx.grandchild)

      assert has_element?(view, member(ctx.root))
      assert has_element?(view, member(ctx.child))
      refute has_element?(view, member(ctx.grandchild))
      assert has_element?(view, "#p0-trace-modal-more", "Showing the first 2 of 4")
      assert has_element?(view, "#workbench-trace-show-all", "Show all 4 in the table")

      view |> element("#workbench-trace-show-all") |> render_click()
      assert_push_event(view, "workbench:navigate", %{href: href})
      assert href =~ "trace_id=#{hex(ctx.root.id)}"

      {:ok, view, _html} = live(ctx.conn, href)
      render_async(view, 5_000)
      assert has_element?(view, "#trace-filter-chip", "Trace")
      assert has_element?(view, "#trace-filter-chip", String.slice(hex(ctx.root.id), 0, 8))
      assert_only_members(view, ctx)
    end

    test "a trace that fits shows no footer", ctx do
      view = open_trace(ctx, ctx.child)

      refute has_element?(view, "#p0-trace-modal-more")
      refute has_element?(view, "#workbench-trace-show-all")
    end
  end

  describe "a member's details in the trace tab" do
    test "open under the member's line, and close again", ctx do
      view = open_trace(ctx, ctx.root)
      toggle_member(view, ctx.child)

      detail = "#{member(ctx.child)} #p0-trace-modal-detail-#{ctx.child.id}"
      assert has_element?(view, detail)

      assert has_element?(
               view,
               "#{detail} #copy-all-p0-trace-modal-request-headers-#{ctx.child.id}"
             )

      assert has_element?(view, "#{detail} #p0-trace-modal-req-section-#{ctx.child.id}")
      assert has_element?(view, "#{detail} #p0-trace-modal-resp-section-#{ctx.child.id}")
      assert has_element?(view, member(ctx.child) <> "[data-expanded]")

      assert has_element?(
               view,
               "#p0-trace-modal-toggle-#{ctx.child.id}[aria-expanded='true']" <>
                 "[aria-controls='p0-trace-modal-detail-#{ctx.child.id}']"
             )

      # What acts on the table, or opens the trace again, is left out.
      refute has_element?(view, "#{detail} [phx-click='add_filter']")
      refute has_element?(view, "#{detail} #p0-trace-modal-exchange-call-links-#{ctx.child.id}")
      refute has_element?(view, "#{detail} [id^='exchange-trace-']")
      refute has_element?(view, "#{detail} [phx-click='show_connection']")

      toggle_member(view, ctx.child)

      refute has_element?(view, "#p0-trace-modal-detail-#{ctx.child.id}")
      refute has_element?(view, "#copy-all-p0-trace-modal-request-headers-#{ctx.child.id}")
      refute has_element?(view, member(ctx.child) <> "[data-expanded]")
      assert has_element?(view, "#p0-trace-modal-toggle-#{ctx.child.id}[aria-expanded='false']")
    end

    test "several members can be open at once", ctx do
      view = open_trace(ctx, ctx.child)

      toggle_member(view, ctx.root)
      toggle_member(view, ctx.grandchild)

      assert has_element?(view, "#p0-trace-modal-req-section-#{ctx.root.id}")
      assert has_element?(view, "#p0-trace-modal-req-section-#{ctx.grandchild.id}")
    end

    test "opening one reads the exchange once; closing and opening it again reads nothing",
         ctx do
      view = open_trace(ctx, ctx.child)
      watch_trace_reads()
      watch_exchange_reads()

      toggle_member(view, ctx.root)

      assert has_element?(view, "#p0-trace-modal-req-section-#{ctx.root.id}")
      assert exchange_reads_by(view.pid) != []
      # Neither the call count nor the trace: the tab shows neither.
      assert trace_reads_by(view.pid) == []

      toggle_member(view, ctx.root)
      toggle_member(view, ctx.root)

      assert has_element?(view, "#p0-trace-modal-req-section-#{ctx.root.id}")
      assert exchange_reads_by(view.pid) == []

      render(view)
      assert exchange_reads_by(view.pid) == []
    end

    test "the reads go with the tab", ctx do
      view = open_trace(ctx, ctx.child)
      toggle_member(view, ctx.root)
      view |> element("#workbench-tab-0-close") |> render_click()

      render_hook(view, "open", %{"item" => "trace:#{ctx.child.id}"})

      refute has_element?(view, "#p0-trace-modal-detail-#{ctx.root.id}")
      watch_exchange_reads()
      toggle_member(view, ctx.root)
      assert exchange_reads_by(view.pid) != []
    end

    test "open with only Request Summary showing; a table row keeps every group open",
         ctx do
      view = open_trace(ctx, ctx.child)
      toggle_member(view, ctx.child)

      document = view |> render() |> LazyHTML.from_fragment()
      detail = "#p0-trace-modal-detail-#{ctx.child.id}"

      summary = "#{detail} #p0-trace-modal-req-summary-#{ctx.child.id}-content"
      assert has_element?(view, summary <> ":not([style])")
      assert has_element?(view, "#{detail} button[aria-label='Collapse Request Summary']")

      for {prefix, title} <- collapsed_groups() do
        content = group_content(document, detail, "p0-trace-modal-" <> prefix)
        assert LazyHTML.attribute(content, "style") == ["display: none"], prefix

        chevron =
          LazyHTML.query(document, "#{detail} [id='#{content_id_to_chevron(content)}']")

        assert LazyHTML.attribute(chevron, "style") == ["rotate: -90deg"], prefix

        button = group_button(document, detail, content)
        assert LazyHTML.attribute(button, "aria-expanded") == ["false"], prefix
        assert LazyHTML.attribute(button, "aria-label") == ["Expand #{title}"], prefix
      end

      # An expanded row of the table: every group open.
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)
      toggle_row(view, ctx.child.id)
      document = view |> render() |> LazyHTML.from_fragment()
      table_row = row(ctx.child.id)

      for {prefix, _title} <- [{"req-summary-", "Request Summary"} | collapsed_groups()] do
        content = group_content(document, table_row, prefix)
        assert LazyHTML.attribute(content, "style") == [], prefix
      end

      refute has_element?(view, "#{table_row} [style='display: none']")
      refute has_element?(view, "#{table_row} [style='rotate: -90deg']")
    end

    test "a collapsed group opens on its title, on the client, by the tab's ids", ctx do
      view = open_trace(ctx, ctx.child)
      toggle_member(view, ctx.child)

      document = view |> render() |> LazyHTML.from_fragment()
      detail = "#p0-trace-modal-detail-#{ctx.child.id}"

      for {prefix, title} <- collapsed_groups() do
        content = group_content(document, detail, "p0-trace-modal-" <> prefix)
        [content_id] = LazyHTML.attribute(content, "id")
        chevron_id = content_id_to_chevron(content)

        [js] = document |> group_button(detail, content) |> LazyHTML.attribute("phx-click")
        ops = Jason.decode!(js)

        # No server event: the tab's groups toggle in the browser only.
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
      view = open_trace(ctx, ctx.child)
      toggle_member(view, ctx.root)
      toggle_member(view, ctx.root)
      refute has_element?(view, "#p0-trace-modal-detail-#{ctx.root.id}")
      toggle_member(view, ctx.root)

      detail = "#p0-trace-modal-detail-#{ctx.root.id}"

      assert has_element?(
               view,
               "#{detail} #p0-trace-modal-req-summary-#{ctx.root.id}-content:not([style])"
             )

      assert has_element?(
               view,
               "#{detail} #p0-trace-modal-req-client-#{ctx.root.id}-content[style='display: none']"
             )
    end

    test "a member that cannot be read shows one line saying so", ctx do
      view = open_trace(ctx, ctx.child)

      Alternera.Repo.query!("DELETE FROM http_exchanges WHERE id = $1", [
        Ecto.UUID.dump!(ctx.grandchild.id)
      ])

      # Logged as an error (`Logger.error/1`); not asserted on here: the
      # module level that would let it through is global, and another test
      # of this module sets it.
      toggle_member(view, ctx.grandchild)

      assert has_element?(
               view,
               "#p0-trace-modal-detail-#{ctx.grandchild.id} " <>
                 "#p0-trace-modal-detail-error-#{ctx.grandchild.id}"
             )

      refute has_element?(view, "#p0-trace-modal-req-section-#{ctx.grandchild.id}")
      # The other members still open.
      toggle_member(view, ctx.root)
      assert has_element?(view, "#p0-trace-modal-req-section-#{ctx.root.id}")
    end

    test "a toggle for an exchange that is not a member is ignored", ctx do
      view = open_trace(ctx, ctx.child)

      view
      |> with_target("[data-workbench-item]")
      |> render_click("toggle_trace_member", %{"id" => ctx.plain.id})

      refute has_element?(view, "#p0-trace-modal-detail-#{ctx.plain.id}")
      refute has_element?(view, "#p0-trace-modal-req-section-#{ctx.plain.id}")
    end
  end

  # A link or a bookmark with `trace`, the exchange the trace is opened from.
  describe "?trace= in the URL" do
    test "a patch that carries it opens the trace and reads no list", ctx do
      {:ok, view, _html} = monitor(ctx)
      watch_exchange_reads()
      _ = exchange_reads_by(view.pid)

      render_patch(view, "/monitor?monitor_tab=http&trace=#{ctx.child.id}")

      assert asked_tab(view) == "trace:#{ctx.child.id}"
      _ = render(view)
      assert exchange_reads_by(view.pid) == []
      refute List.last(patches(view)) =~ "trace="
    end

    test "a value that opens nothing is refused and logged", ctx do
      # The suite logs at :none; the warnings are what this asserts on.
      raise_module_level(AlterneraWeb.WorkbenchLive, :info)

      other = create_tenant()
      other_root = create_http_exchange(other, %{url: "https://other.example.test/root"})

      create_http_exchange(other, %{
        url: "https://other.example.test/child",
        parent_exchange_id: other_root.id,
        trace_id: other_root.id
      })

      refusals = [
        {Uniq.UUID.uuid7(), "not readable"},
        {other_root.id, "not readable"},
        {ctx.plain.id, "alone in its trace"}
      ]

      for {value, reason} <- refusals do
        log =
          capture_log(fn ->
            view = open_workbench(ctx.conn, "trace:#{value}")
            refute has_element?(view, "#workbench-modal"), value
          end)

        assert log =~ "trace:#{value}", "#{value}: #{log}"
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
