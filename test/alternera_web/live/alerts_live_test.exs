defmodule AlterneraWeb.AlertsLiveTest do
  @moduledoc """
  Alerts (plan 072 phase 6): the list with its figures, graphs as filters
  and search; one alert taken, kept quiet, made a task and closed by hand;
  the system's Alerts tab; and the header's count. What raises alerts is
  `AlertRulesLiveTest`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures

  alias Alternera.Alerts.About
  alias Alternera.Alerts.Book
  alias Alternera.Alerts.Settings
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.SystemActor
  alias Alternera.Work.Tasks

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, shop} = Systems.create(tenant.id, admin, %{key: "shop", name: "Web shop"})

    {:ok, open, :new} =
      Book.raise_alert(erp.tenant_id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Orders are not reaching the ERP",
        "raised_by_kind" => :pipeline,
        "raised_by" => "orders-to-erp"
      })

    {:ok, over, :new} =
      Book.raise_alert(shop.tenant_id, [About.system(shop)], SystemActor.new(), %{
        "title" => "The shop answers slowly",
        "raised_by_kind" => :watch,
        "rule" => "slow"
      })

    {:ok, _} =
      Book.end_alert(over, SystemActor.new(), "Closed by itself: answers are back to usual")

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      erp: erp,
      shop: shop,
      open: open,
      over: over
    }
  end

  test "the list follows the search, the state and the graphs", ctx do
    {:ok, view, _html} = live(ctx.conn, "/alerts")
    assert has_element?(view, "#alert-#{ctx.open.id}")
    assert has_element?(view, "#alert-#{ctx.over.id}")
    assert view |> element("#alerts-figure-by-themselves") |> render() =~ "1 of 1"

    assert view |> element("#header-alerts-count") |> render() =~
             ~r/1<span class="sr-only"> open, nobody has it/

    {:ok, view, _html} = live(ctx.conn, "/alerts?state=open")
    refute has_element?(view, "#alert-#{ctx.over.id}")

    {:ok, view, _html} = live(ctx.conn, "/alerts?q=shop")
    assert has_element?(view, "#alert-#{ctx.over.id}")
    refute has_element?(view, "#alert-#{ctx.open.id}")

    {:ok, view, _html} = live(ctx.conn, "/alerts")
    assert view |> element("#alert-#{ctx.open.id}") |> render() =~ "alternera-about-thing"

    view |> element("#alerts-by-about a", "ERP") |> render_click()
    assert_patch(view, "/alerts?about=system%3A#{ctx.erp.id}")
    refute has_element?(view, "#alert-#{ctx.over.id}")
    assert view |> element("#alerts-filters-line") |> render() =~ ~r/Showing 1<span[^>]*> of 2/
    assert has_element?(view, "#alerts-filter-about option[selected]", "ERP")

    # Searching finds an alert by any thing it is about.
    {:ok, view, _html} = live(ctx.conn, "/alerts?q=erp")
    assert has_element?(view, "#alert-#{ctx.open.id}")
  end

  test "an alert about a host nobody named offers to name it, and admins are told", ctx do
    {:ok, alert, :new} =
      Book.raise_alert(ctx.tenant.id, [About.host("cdn.example.org")], SystemActor.new(), %{
        "title" => "No answer from cdn.example.org",
        "raised_by_kind" => :watch,
        "rule" => "unreachable"
      })

    {:ok, view, _html} = live(ctx.conn, "/alerts")
    row = view |> element("#alert-#{alert.id}") |> render()
    assert row =~ "cdn.example.org"
    assert row =~ "Name it"

    # A kind shows only that kind's bars; the list stays as it is.
    {:ok, view, _html} = live(ctx.conn, "/alerts?kind=host")
    bars = view |> element("#alerts-by-about") |> render()
    assert bars =~ "cdn.example.org"
    refute bars =~ "ERP"
    assert has_element?(view, "#alerts-kind-host[aria-pressed=true]")

    {:ok, view, _html} = live(ctx.conn, "/alerts/ALR-#{alert.number}")
    assert has_element?(view, "#alert-name-host")
    view |> element("#alert-tabs button[phx-value-tab=told]") |> render_click()
    assert view |> element("#alert-told") |> render() =~ "Admin of Alternera"

    admin_id = ctx.admin.id
    assert [%{"user_id" => ^admin_id, "why" => "Admin of Alternera"}] = alert.told
  end

  test "one alert is taken, kept quiet, made a task and closed by hand", ctx do
    {:ok, view, _html} = live(ctx.conn, "/alerts/ALR-#{ctx.open.number}")
    assert view |> element("#alert-meta") |> render() =~ "orders-to-erp"

    view |> element("#alert-take") |> render_click()
    assert has_element?(view, "#alert-give-back")

    view |> element("#alert-quiet") |> render_click()
    assert view |> element("#alert-state") |> render() =~ "Quiet until"

    view |> element("#alert-make-task") |> render_click()
    {:ok, [task]} = Tasks.list(ctx.tenant.id, ctx.admin, %{alert_id: ctx.open.id})
    assert task.assignee_user_id == ctx.admin.id
    assert task.system_id == ctx.erp.id

    view |> element("#alert-close") |> render_click()

    view
    |> form("#alert-close-form", %{"how" => "The supplier restarted a service"})
    |> render_submit()

    assert view |> element("#alert-ended-how") |> render() =~ "The supplier restarted a service"
    assert has_element?(view, "#alert-reopen")

    view |> element("#alert-tabs button[phx-value-tab=told]") |> render_click()
    assert has_element?(view, "#alert-told")
  end

  test "what is happening: calls per minute, what it touches, the last refused call", ctx do
    {:ok, carrier} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "carrier", name: "Carrier"}, [
        %{host_pattern: "api.carrier.example"}
      ])

    {:ok, alert, :new} =
      Book.raise_alert(ctx.tenant.id, [About.system(carrier)], SystemActor.new(), %{
        "title" => "The carrier refuses calls",
        "raised_by_kind" => :watch,
        "rule" => "failing"
      })

    flow = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "book-shipment"})

    create_http_exchange(ctx.tenant, %{
      url: "https://api.carrier.example/rates",
      status_code: 200,
      applied_pipeline_ids: [flow.id]
    })

    last =
      create_http_exchange(ctx.tenant, %{
        method: "POST",
        url: "https://api.carrier.example/shipments?key=hidden",
        status_code: 503,
        response_time_us: 31_000,
        applied_pipeline_ids: [flow.id],
        response_storage_type: :inline_text,
        response_text_body: ~s({ "error": "backend not available" })
      })

    {:ok, view, _html} = live(ctx.conn, "/alerts/ALR-#{alert.number}")
    render_async(view)

    assert view |> element("#alert-chart") |> render() =~ "1 refused"
    assert has_element?(view, "#alert-chart > span:nth-child(60)")
    refute has_element?(view, "#alert-chart > span:nth-child(61)")
    assert view |> element("#alert-calls") |> render() =~ "per minute, last hour"

    touches = view |> element("#alert-touches-#{flow.id}") |> render()
    assert touches =~ "book-shipment"
    assert touches =~ "1 of 2 calls refused in the last hour"
    assert has_element?(view, ~s(#alert-touches-#{flow.id}[data-kind="warn"]))

    call = view |> element("#alert-last-call-code") |> render()
    assert call =~ "POST https://api.carrier.example/shipments"
    refute call =~ "hidden"
    assert call =~ "503 Service Unavailable · after 31 ms"
    assert call =~ "backend not available"

    assert has_element?(
             view,
             ~s(#alert-last-call-monitor[href*="monitor_tab=http"][href*="id=#{last.id}"])
           )

    assert has_element?(
             view,
             ~s(#alert-refused-monitor[href*="status=5xx"][href*="url=api.carrier.example"])
           )

    assert view |> element("#alert-refused") |> render() =~ "1 call"
    refute has_element?(view, "#alert-kept")
    refute has_element?(view, "#alert-lost")

    # What its pipeline keeps and lost, as a Raise an alert step says it.
    {:ok, _} = Book.seen(alert, %{"data" => %{"kept" => "23 orders", "lost" => "Nothing"}})
    {:ok, view, _html} = live(ctx.conn, "/alerts/ALR-#{alert.number}")
    assert view |> element("#alert-kept") |> render() =~ "23 orders"
    assert view |> element("#alert-lost") |> render() =~ "Nothing"
  end

  test "a quiet system's alert says nothing was refused and touches nothing", ctx do
    {:ok, view, _html} = live(ctx.conn, "/alerts/ALR-#{ctx.open.number}")
    render_async(view)

    assert has_element?(view, "#alert-calls-quiet")
    assert has_element?(view, "#alert-touches-none")
    refute has_element?(view, "#alert-last-call-code")
    assert view |> element("#alert-refused") |> render() =~ "0 calls"
    assert view |> element("#alert-before-count") |> render() =~ "Never"
  end

  test "a system's Alerts tab shows its open alerts, and takes one", ctx do
    {:ok, view, _html} = live(ctx.conn, "/systems/erp?tab=alerts")
    assert has_element?(view, "#system-alerts-here-open-#{ctx.open.id}")
    refute has_element?(view, "#system-alerts-here-open-#{ctx.over.id}")
    assert view |> element("#system-alerts-here-sub-open") |> render() =~ "1"

    view |> element("#system-alerts-here-take-#{ctx.open.id}") |> render_click()
    assert view |> element("#system-alerts-here-holder-#{ctx.open.id}") |> render() =~ "You"

    view |> element("#system-alerts-here-sub-before") |> render_click()

    assert has_element?(
             view,
             ~s(#system-alerts-here-all[href="/alerts?about=system:#{ctx.erp.id}"])
           )
  end

  test "a system's Alerts tab lists the pipelines whose step names it in Also about", ctx do
    # "Also about" is stored as the step's comma-separated text.
    about =
      PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "orders",
        before: [
          %{
            "id" => "stuck",
            "plugin" => "raise_alert",
            "settings" => %{"title" => "Orders are stuck", "also_about" => "billing, erp"}
          }
        ]
      })

    other =
      PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "invoices",
        before: [
          %{
            "id" => "late",
            "plugin" => "raise_alert",
            "settings" => %{"title" => "Invoices are late", "also_about" => "erp-old"}
          }
        ]
      })

    {:ok, view, _html} = live(ctx.conn, "/systems/erp?tab=alerts")
    view |> element("#system-alerts-here-sub-rules") |> render_click()

    assert has_element?(view, "#system-alerts-here-step-#{about.id}-stuck")
    refute has_element?(view, "#system-alerts-here-step-#{other.id}-late")
  end

  test "a rule made on a system's Alerts tab is about the system", ctx do
    {:ok, view, _html} = live(ctx.conn, "/systems/erp?tab=alerts")
    view |> element("#system-alerts-here-sub-rules") |> render_click()
    assert has_element?(view, "#system-alerts-here-fixed-failing")
    view |> element("#system-alerts-here-new") |> render_click()
    assert view |> element("#system-alerts-here-form-about") |> render() =~ "will be about ERP"

    view
    |> form("#system-alerts-here-form", rule: %{name: "ERP refuses orders", amount: "3"})
    |> render_submit()

    {:ok, [rule]} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    assert {rule.scope, rule.system_id, rule.made_by} == {:system, ctx.erp.id, nil}
    assert has_element?(view, "#system-alerts-here-rule-#{rule.id}")

    view |> element("#system-alerts-here-rule-switch-#{rule.id}") |> render_click()
    {:ok, rule} = Settings.own_rule(ctx.tenant.id, ctx.admin, rule.id)
    refute rule.enabled
  end

  test "a watched rule is turned off for one system, and back to the usual", ctx do
    {:ok, view, _html} = live(ctx.conn, "/systems/erp?tab=alerts")
    view |> element("#system-alerts-here-sub-rules") |> render_click()

    view |> element("#system-alerts-here-fixed-switch-slow") |> render_click()
    assert view |> element("#system-alerts-here-fixed-slow") |> render() =~ "Own limits here"
    assert view |> element("#system-alerts-here-fixed-slow") |> render() =~ "Not watched for ERP"

    view |> element("#system-alerts-here-same-slow") |> render_click()
    refute view |> element("#system-alerts-here-fixed-slow") |> render() =~ "Own limits here"
  end

  describe "the list page" do
    test "Alerts, Rules and Solved before share a tab strip, each its own tab active", ctx do
      for path <- ["/alerts", "/alerts/rules", "/alerts/kb"] do
        {:ok, view, _html} = live(ctx.conn, path)

        assert has_element?(
                 view,
                 ~s(#alerts-tabs button[aria-current=page][phx-value-tab="#{path}"])
               )

        assert view |> element(~s(#alerts-tabs button[phx-value-tab="/alerts"])) |> render() =~
                 ~r/alternera-sidebar-badge[^>]*>\s*1\s*</
      end

      {:ok, view, _html} = live(ctx.conn, "/alerts")
      view |> element(~s(#alerts-tabs button[phx-value-tab="/alerts/rules"])) |> render_click()
      assert_redirect(view, "/alerts/rules")

      {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
      view |> element(~s(#alerts-tabs button[phx-value-tab="/alerts/kb"])) |> render_click()
      assert_redirect(view, "/alerts/kb")
    end

    test "each filter field narrows the list through the URL", ctx do
      {:ok, view, _html} = live(ctx.conn, "/alerts")
      clear = ~s(#alerts-filters button[phx-click="clear_filters"])
      assert has_element?(view, clear <> "[disabled]")

      view |> form("#alerts-filters", %{"filters" => %{"state" => "open"}}) |> render_change()
      refute has_element?(view, clear <> "[disabled]")
      assert_patch(view, "/alerts?state=open")
      assert has_element?(view, "#alert-#{ctx.open.id}")
      refute has_element?(view, "#alert-#{ctx.over.id}")

      {:ok, view, _html} = live(ctx.conn, "/alerts")
      view |> form("#alerts-filters", %{"filters" => %{"q" => "slowly"}}) |> render_change()
      assert_patch(view, "/alerts?q=slowly")
      assert has_element?(view, "#alert-#{ctx.over.id}")
      refute has_element?(view, "#alert-#{ctx.open.id}")

      {:ok, view, _html} = live(ctx.conn, "/alerts")
      about = "system:#{ctx.shop.id}"
      view |> form("#alerts-filters", %{"filters" => %{"about" => about}}) |> render_change()
      assert_patch(view, "/alerts?" <> URI.encode_query(%{"about" => about}))
      assert has_element?(view, "#alert-#{ctx.over.id}")
      refute has_element?(view, "#alert-#{ctx.open.id}")

      {:ok, _} = Book.take(ctx.open, ctx.admin, ctx.admin)
      {:ok, view, _html} = live(ctx.conn, "/alerts")
      view |> form("#alerts-filters", %{"filters" => %{"holder" => "me"}}) |> render_change()
      assert_patch(view, "/alerts?holder=me")
      assert has_element?(view, "#alert-#{ctx.open.id}")
      refute has_element?(view, "#alert-#{ctx.over.id}")

      {:ok, view, _html} = live(ctx.conn, "/alerts?holder=nobody")
      assert has_element?(view, "#alert-#{ctx.over.id}")
      refute has_element?(view, "#alert-#{ctx.open.id}")

      view |> element(~s(#alerts-filters button[phx-click="clear_filters"])) |> render_click()
      assert_patch(view, "/alerts")
      assert has_element?(view, "#alert-#{ctx.open.id}")
    end

    test "About and Who has it name what a link set, with no such alert in the window", ctx do
      forty_days_ago = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)

      Alternera.Repo.query!("UPDATE alerts SET opened_at = $1 WHERE id = $2", [
        forty_days_ago,
        Ecto.UUID.dump!(ctx.over.id)
      ])

      # Only the alert before the window is about the shop.
      {:ok, view, _html} = live(ctx.conn, "/alerts?about=system:#{ctx.shop.id}")
      assert has_element?(view, "#alerts-filter-about option[selected]", ctx.shop.name)
      assert has_element?(view, "#alerts-empty", "No alert matches")

      # A system no alert was ever about.
      {:ok, crm} =
        Systems.create(ctx.tenant.id, ctx.admin, %{key: "crm", name: "CRM"})

      {:ok, view, _html} = live(ctx.conn, "/alerts?about=system:#{crm.id}")
      assert has_element?(view, "#alerts-filter-about option[selected]", "CRM")

      {:ok, view, _html} = live(ctx.conn, "/alerts?about=host:cdn.example")

      assert has_element?(
               view,
               "#alerts-filter-about option[selected]",
               "cdn.example (host, not named)"
             )

      {:ok, view, _html} = live(ctx.conn, "/alerts?holder=#{Ecto.UUID.generate()}")

      assert has_element?(
               view,
               "#alerts-filter-holder option[selected]",
               "Someone no longer here"
             )
    end

    test "Enter in the search filters as typing does", ctx do
      {:ok, view, _html} = live(ctx.conn, "/alerts")
      view |> form("#alerts-filters", %{"filters" => %{"q" => "slowly"}}) |> render_submit()
      assert_patch(view, "/alerts?q=slowly")
      refute has_element?(view, "#alert-#{ctx.open.id}")
    end

    test "the time range sets the window, and ‹ steps it back", ctx do
      ten_days_ago = DateTime.add(DateTime.utc_now(), -10 * 86_400, :second)

      Alternera.Repo.query!("UPDATE alerts SET opened_at = $1 WHERE id = $2", [
        ten_days_ago,
        Ecto.UUID.dump!(ctx.over.id)
      ])

      {:ok, view, _html} = live(ctx.conn, "/alerts")
      assert has_element?(view, "#alert-#{ctx.over.id}")

      view
      |> form("#alerts-filters", %{"time_range" => "10080"})
      |> render_change(%{"_target" => ["time_range"]})

      assert_patch(view, "/alerts?range=10080")
      refute has_element?(view, "#alert-#{ctx.over.id}")
      assert has_element?(view, "#alert-#{ctx.open.id}")
      assert view |> element("#alerts-figure-raised") |> render() =~ "in the last 7 days"

      view |> element(~s(#alerts-filters button[phx-value-dir="-1"])) |> render_click()
      path = assert_patch(view)
      assert path =~ "range=10080"
      assert path =~ "at="
      assert has_element?(view, "#alert-#{ctx.over.id}")
      refute has_element?(view, "#alert-#{ctx.open.id}")

      # Custom opens From and To.
      {:ok, view, _html} = live(ctx.conn, "/alerts")

      view
      |> form("#alerts-filters", %{"time_range" => "custom"})
      |> render_change(%{"_target" => ["time_range"]})

      assert assert_patch(view) =~ "range=custom"
      assert has_element?(view, "#alerts-filter-from")
      assert has_element?(view, "#alerts-filter-to")
    end

    test "the card with the figures and graphs folds", ctx do
      {:ok, view, _html} = live(ctx.conn, "/alerts")
      assert has_element?(view, "#alerts-figure-raised")
      assert has_element?(view, "#alerts-per-day")

      view |> element(~s(#alerts-stats button[phx-click="toggle_stats_panel"])) |> render_click()
      assert assert_patch(view) =~ "alerts_stats_collapsed=true"
      # The figures stay on one line, the graphs go.
      assert has_element?(view, ".alternera-stats-line #alerts-figure-raised")
      refute has_element?(view, "#alerts-per-day")
    end
  end

  describe "Solved before" do
    alias Alternera.Alerts.SolvedBefore

    test "the list shows the drafts waiting for a check and the entries, and searches them",
         ctx do
      {:ok, _} =
        SolvedBefore.write(ctx.tenant.id, ctx.admin, %{
          title: "The ERP refuses every call",
          system_id: ctx.erp.id,
          state: :published
        })

      {:ok, draft} =
        SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{
          title: "The shop is slow on Sundays",
          system_id: ctx.shop.id,
          from_alert_id: ctx.over.id
        })

      {:ok, view, _html} = live(ctx.conn, "/alerts/kb")
      assert has_element?(view, "#kb-draft-#{draft.id}")
      assert view |> element("#kb-table") |> render() =~ "The ERP refuses every call"
      assert view |> element("#kb-figures") |> render() =~ "drafted, waiting for a check"

      view |> form("#kb-filters", %{"q" => "price list"}) |> render_change()
      assert_patch(view, "/alerts/kb?q=price+list")
      assert view |> element("#kb-table") |> render() =~ "Nothing solved before matches"

      {:ok, view, _html} = live(ctx.conn, "/alerts")

      assert view |> element(~s(#alerts-tabs button[phx-value-tab="/alerts/kb"])) |> render() =~
               ~r/alternera-sidebar-badge[^>]*>\s*1\s*</
    end

    test "an entry: take an addition, leave one, publish a draft, discard another", ctx do
      {:ok, entry} =
        SolvedBefore.write(ctx.tenant.id, ctx.admin, %{
          title: "The ERP refuses every call",
          system_id: ctx.erp.id,
          state: :published,
          todo: "Check"
        })

      {:ok, entry} =
        SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{
          entry: entry,
          additions: [
            %{"section" => "todo", "text" => "Tell the order desk"},
            %{"section" => "why", "text" => "An upgrade"}
          ]
        })

      [todo, why] = entry.additions
      {:ok, view, _html} = live(ctx.conn, "/alerts/kb/KB-#{entry.number}")
      assert has_element?(view, "#kb-draft-callout")
      view |> element("#kb-take-#{todo["id"]}") |> render_click()
      view |> element("#kb-leave-#{why["id"]}") |> render_click()
      refute has_element?(view, "#kb-draft-callout")
      {:ok, entry} = SolvedBefore.get(ctx.tenant.id, ctx.admin, entry.id)
      assert entry.todo == "Check\nTell the order desk"

      view
      |> render_hook("inline_save", %{
        "field" => "why",
        "value" => "The supplier restarts a service"
      })

      {:ok, entry} = SolvedBefore.get(ctx.tenant.id, ctx.admin, entry.id)
      assert entry.why == "The supplier restarts a service"

      {:ok, draft} =
        SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{
          title: "A draft",
          system_id: ctx.erp.id
        })

      {:ok, view, _html} = live(ctx.conn, "/alerts/kb/KB-#{draft.number}")
      view |> element("#kb-publish") |> render_click()
      assert view |> element("#kb-entry-state") |> render() =~ "Checked"

      {:ok, other} = SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{title: "Throwaway"})
      {:ok, view, _html} = live(ctx.conn, "/alerts/kb/KB-#{other.number}")
      view |> element("#kb-discard") |> render_click()
      assert_redirect(view, "/alerts/kb")
    end

    test "a new entry is made by the first thing written into it", ctx do
      {:ok, view, _html} = live(ctx.conn, "/alerts/kb/new")
      assert has_element?(view, "#kb-start-from")

      view
      |> render_hook("inline_save", %{
        "field" => "title",
        "value" => "The price list file is empty"
      })

      {path, _flash} = assert_redirect(view)
      assert path =~ "/alerts/kb/KB-"

      assert {:ok, [%{title: "The price list file is empty", state: :draft}]} =
               SolvedBefore.list(ctx.tenant.id, ctx.admin)
    end

    test "an open alert shows its entry first, and It helped is recorded", ctx do
      {:ok, entry} =
        SolvedBefore.write(ctx.tenant.id, ctx.admin, %{
          title: "The ERP refuses every call",
          system_id: ctx.erp.id,
          state: :published,
          todo: "Check every flow\nWrite to the supplier",
          shows_on: [ctx.open.key]
        })

      {:ok, view, _html} = live(ctx.conn, "/alerts/ALR-#{ctx.open.number}?tab=todo")
      assert has_element?(view, "#alert-entry-#{entry.id}")
      assert has_element?(view, "#alert-step-#{entry.id}-1")
      view |> element("#alert-entry-helped-#{entry.id}") |> render_click()
      assert has_element?(view, "#alert-entry-helped-#{entry.id}[aria-pressed=true]")
      {:ok, entry} = SolvedBefore.get(ctx.tenant.id, ctx.admin, entry.id)
      assert SolvedBefore.worked(entry) == {1, 1}
    end
  end

  test "the sidebar's quick filters set State and Who has it", ctx do
    {:ok, held, :new} =
      Book.raise_alert(ctx.tenant.id, [About.system(ctx.erp)], SystemActor.new(), %{
        "title" => "Prices are late",
        "raised_by_kind" => :watch,
        "rule" => "late"
      })

    {:ok, _} = Book.take(held, ctx.admin, ctx.admin)
    {:ok, view, _html} = live(ctx.conn, "/alerts")

    for {kind, count} <- [all: 3, open: 2, nobody: 1, mine: 1],
        do: assert(has_element?(view, "#alerts-quick-#{kind} .tabular-nums", "#{count}"))

    assert has_element?(view, "#alerts-quick-all[aria-pressed=true]")

    view |> element("#alerts-quick-nobody") |> render_click()
    assert_patch(view, "/alerts?holder=nobody&state=open")
    assert has_element?(view, "#alerts-quick-nobody[aria-pressed=true]")
    assert has_element?(view, "#alert-#{ctx.open.id}")
    refute has_element?(view, "#alert-#{held.id}")

    view |> element("#alerts-quick-mine") |> render_click()
    assert_patch(view, "/alerts?holder=me&state=open")
    assert has_element?(view, "#alert-#{held.id}")
    refute has_element?(view, "#alert-#{ctx.open.id}")

    view |> element("#alerts-quick-all") |> render_click()
    assert_patch(view, "/alerts")

    # Within the panel's other filters, which stay; over alerts are no
    # quick filter's.
    {:ok, view, _html} = live(ctx.conn, "/alerts?q=prices&state=over")
    refute has_element?(view, "#alerts-quick [aria-pressed=true]")
    assert has_element?(view, "#alerts-quick-all .tabular-nums", "1")
    assert has_element?(view, "#alerts-quick-nobody[disabled]")
    view |> element("#alerts-quick-open") |> render_click()
    assert_patch(view, "/alerts?q=prices&state=open")
  end
end
