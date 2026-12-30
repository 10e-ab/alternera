defmodule AlterneraWeb.SystemsLiveTest do
  @moduledoc """
  The Systems page and a system's page (spec 070, plan 072 phase 1): the
  cards with their calls, the map, the hosts not named yet with their
  guesses, creating a system (and a tie refused), ignoring and restoring a
  host; a system's page with its sections edited in place, its picks and
  rules, its Connections and Traffic tabs, the hosts dialog, deleting; and a
  member who only reads.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures

  alias Alternera.Alerts.{About, Book}
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.SystemActor
  alias Alternera.Testing.AuthProfile
  alias Alternera.Work.Tasks
  alias AlterneraWeb.SystemsLive.Components
  alias AlterneraWeb.SystemsLive.Filter
  alias AlterneraWeb.SystemsLive.Show

  setup %{conn: conn} do
    tenant = create_tenant()
    # A tenant_admin membership comes with the current tenant.
    admin = create_user(%{current_tenant_id: tenant.id})
    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp system!(ctx, key, patterns) do
    {:ok, system} =
      Systems.create(
        ctx.tenant.id,
        ctx.admin,
        %{key: key, name: String.upcase(key)},
        Enum.map(patterns, &%{host_pattern: &1})
      )

    system
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "shows a row per system with its calls, and the hosts not named yet", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])

    for status <- [200, 200, 503] do
      create_http_exchange(ctx.tenant, %{
        url: "https://api.erp.example/orders",
        status_code: status
      })
    end

    create_outbound_connection(ctx.tenant, %{host: "cdn.example", bytes_received: 5})

    view = open(ctx.conn, "/systems")

    # The table is the default view.
    assert has_element?(view, "#systems-as-table[aria-pressed=true]")
    assert has_element?(view, "#systems-as-cards[aria-pressed=false]")
    refute has_element?(view, "#system-cards")

    for column <- ["System", "Kind", "Owner", "State", "Last 7 days", "Calls", "Hosts"] do
      assert has_element?(view, "#system-table th", column)
    end

    row = "#system-row-#{erp.id}"
    assert has_element?(view, row, "ERP")
    assert has_element?(view, ~s(#{row} a[href="/systems/erp"]))
    assert has_element?(view, "#{row} [data-field=owner]", "Nobody yet")
    assert has_element?(view, "#{row} [data-field=calls]", "3")
    assert has_element?(view, "#{row} [data-field=hosts]", "1")
    assert has_element?(view, "#{row} svg.alternera-spark")
    assert has_element?(view, "#unnamed-cdn\\.example")
    refute has_element?(view, "#unnamed-api\\.erp\\.example")
    refute has_element?(view, "#systems-traffic-error")

    # The filter narrows the table.
    view |> form("#systems-filters", filters: %{find: "nothing like it"}) |> render_change()
    refute has_element?(view, "#system-row-#{erp.id}")
    assert has_element?(view, "#systems-empty", "No system matches")
  end

  test "the cards show a system's calls and health, and the view is kept in the URL", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])

    for status <- [200, 200, 503] do
      create_http_exchange(ctx.tenant, %{
        url: "https://api.erp.example/orders",
        status_code: status
      })
    end

    view = open(ctx.conn, "/systems")

    view |> element("#systems-as-cards") |> render_click()
    assert_patch(view, "/systems?as=cards")
    assert has_element?(view, "#systems-as-cards[aria-pressed=true]")
    assert has_element?(view, "#system-card-#{erp.id}", "ERP")
    assert has_element?(view, "#system-card-#{erp.id}", "3 calls")
    refute has_element?(view, "#system-table")

    view |> element("#systems-as-map") |> render_click()
    assert_patch(view, "/systems?as=map")
    assert has_element?(view, "#systems-map")

    view |> element("#systems-as-table") |> render_click()
    assert_patch(view, "/systems")
    assert has_element?(view, "#system-row-#{erp.id}")
  end

  test "the filter is kept in the URL, beside the view", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    shop = system!(ctx, "shop", ["api.shop.example"])
    view = open(ctx.conn, "/systems")

    view |> form("#systems-filters", filters: %{find: "erp"}) |> render_submit()
    assert_patch(view, "/systems?find=erp")
    view |> element("#systems-as-cards") |> render_click()
    assert_patch(view, "/systems?as=cards&find=erp")

    view = open(ctx.conn, "/systems?as=cards&find=erp")
    assert has_element?(view, "#system-card-#{erp.id}")
    refute has_element?(view, "#system-card-#{shop.id}")
    assert has_element?(view, "#systems-filters input[value=erp]")

    view
    |> element("#systems-filters button[phx-click=clear_filters]")
    |> render_click()

    assert_patch(view, "/systems?as=cards")
    assert has_element?(view, "#system-card-#{shop.id}")
  end

  test "the table scrolls sideways", ctx do
    system!(ctx, "erp", [])
    view = open(ctx.conn, "/systems")
    assert has_element?(view, ".overflow-x-auto > #system-table")
  end

  test "the folded unnamed hosts are read from the address", ctx do
    system!(ctx, "erp", [])

    view = open(ctx.conn, "/systems?systems_unnamed_collapsed=true")
    refute has_element?(view, "#unnamed-body")
  end

  test "the tab strip switches to People and Quantum readiness", ctx do
    system!(ctx, "erp", [])
    view = open(ctx.conn, "/systems")

    assert has_element?(view, "#systems-tabs [aria-current=page][phx-value-tab='/systems']")
    assert has_element?(view, "#systems-tabs [phx-value-tab='/systems']", "1")
    assert has_element?(view, "#systems-tabs [phx-value-tab='/people']", "People")
    assert has_element?(view, "#systems-tabs [phx-value-tab='/quantum-readiness']")

    assert {:error, {:live_redirect, %{to: "/people"}}} =
             view |> element("#systems-tabs [phx-value-tab='/people']") |> render_click()

    view = open(ctx.conn, "/systems")

    assert {:error, {:live_redirect, %{to: "/quantum-readiness"}}} =
             view
             |> element("#systems-tabs [phx-value-tab='/quantum-readiness']")
             |> render_click()
  end

  test "the bar offers Export, Import and New system", ctx do
    view = open(ctx.conn, "/systems")
    tenant_id = ctx.tenant.id

    assert has_element?(view, ~s(#systems-export-link[href="/export?tenant_id=#{tenant_id}"]))
    assert has_element?(view, ~s(#systems-import-link[href="/import?tenant_id=#{tenant_id}"]))
    assert has_element?(view, "#page-bar #new-system", "New system")

    view |> element("#new-system") |> render_click()
    assert has_element?(view, "#system-form")
  end

  test "the hosts not named yet fold away and open again", ctx do
    create_outbound_connection(ctx.tenant, %{host: "cdn.example"})
    view = open(ctx.conn, "/systems")

    assert has_element?(view, "#unnamed-toggle[aria-expanded=true]")
    assert has_element?(view, "#unnamed-card", "Seen in traffic, not named yet")
    assert has_element?(view, "#unnamed-cdn\\.example")

    view |> element("#unnamed-toggle") |> render_click()
    assert has_element?(view, "#unnamed-toggle[aria-expanded=false]")
    assert has_element?(view, "#unnamed-toggle", "1")
    refute has_element?(view, "#unnamed-cdn\\.example")

    view |> element("#unnamed-toggle") |> render_click()
    assert has_element?(view, "#unnamed-cdn\\.example")
  end

  test "draws the map of who calls what", ctx do
    system!(ctx, "erp", ["api.erp.example"])
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/orders"})

    view = open(ctx.conn, "/systems?as=map")
    assert has_element?(view, "#systems-as-map[aria-pressed=true]")
    assert has_element?(view, "#systems-map svg[data-picture]")
    assert has_element?(view, "#systems-map", "ERP")
  end

  test "a click on the map selects a system, dims the rest and offers its page", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    system!(ctx, "crm", ["api.crm.example"])
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/orders"})
    create_http_exchange(ctx.tenant, %{url: "https://api.crm.example/people"})

    view = open(ctx.conn, "/systems?as=map")
    box = "#systems-map [phx-value-id='system:#{erp.id}']"
    refute has_element?(view, "#systems-map [data-dim]")

    view |> element(box) |> render_click()
    assert has_element?(view, "#systems-map-selection", "ERP")
    assert has_element?(view, "#systems-map-selection", "api.erp.example")
    assert has_element?(view, "#systems-map-selection-open[href='/systems/erp']")
    assert has_element?(view, "#{box}[aria-pressed=true]")
    assert has_element?(view, "#systems-map .alternera-pic-node[data-dim]", "CRM")
    refute has_element?(view, "#systems-map .alternera-pic-node[data-dim]", "ERP")

    # A second click lets go, as Escape does.
    view |> element(box) |> render_click()
    refute has_element?(view, "#systems-map-selection")
    refute has_element?(view, "#systems-map [data-dim]")

    view |> element(box) |> render_click()
    render_keydown(view, "clear_map_selection", %{"key" => "Escape"})
    refute has_element?(view, "#systems-map-selection")
  end

  test "every system the filter counts is on the map; an open alert is something to look at",
       ctx do
    system!(ctx, "erp", ["api.erp.example"])
    quiet = system!(ctx, "crm", ["api.crm.example"])
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/orders"})

    {:ok, _alert, :new} =
      Book.raise_alert(ctx.tenant.id, [About.system(quiet)], SystemActor.new(), %{
        "title" => "Customers are not saved",
        "summary" => "Every call refused",
        "raised_by_kind" => :pipeline
      })

    view = open(ctx.conn, "/systems?as=cards")
    assert has_element?(view, "#system-card-#{quiet.id}", "1 thing to look at")
    refute has_element?(view, "#system-card-#{quiet.id}", "No calls in")

    view |> element("#systems-as-map") |> render_click()
    assert has_element?(view, "#systems-map-line", "2 systems on the map")
    assert has_element?(view, "#systems-map", "CRM")
    assert has_element?(view, "#systems-map", "no calls in 7 d")
  end

  test "an alert raised while the page is open shows on the system's card", ctx do
    crm = system!(ctx, "crm", ["api.crm.example"])
    view = open(ctx.conn, "/systems?as=cards")
    refute has_element?(view, "#system-card-#{crm.id}", "1 thing to look at")

    {:ok, _alert, :new} =
      Book.raise_alert(ctx.tenant.id, [About.system(crm)], SystemActor.new(), %{
        "title" => "Customers are not saved",
        "summary" => "Every call refused",
        "raised_by_kind" => :pipeline
      })

    # The page reads the open alerts once, a moment after the first message.
    assert_eventually(fn ->
      assert has_element?(view, "#system-card-#{crm.id}", "1 thing to look at")
    end)
  end

  test "a burst of alerts is read once and every one of them shows", ctx do
    crm = system!(ctx, "crm", ["api.crm.example"])
    view = open(ctx.conn, "/systems?as=cards")

    for title <- ["Customers are not saved", "Orders are slow", "Logins fail"] do
      {:ok, _alert, :new} =
        Book.raise_alert(ctx.tenant.id, [About.system(crm)], SystemActor.new(), %{
          "title" => title,
          "raised_by_kind" => :pipeline
        })
    end

    assert_eventually(fn ->
      assert has_element?(view, "#system-card-#{crm.id}", "3 things to look at")
    end)

    # Under load the alerts can land more than one refresh apart: the first
    # read already shows all three and a late message schedules one more,
    # which clears the flag again. None is left pending.
    assert_eventually(fn ->
      refute :sys.get_state(view.pid).socket.assigns.alerts_refresh_pending
    end)
  end

  test "one filter keeps systems in the list and on the map", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    shop = system!(ctx, "shop", ["api.shop.example"])
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/orders"})
    create_http_exchange(ctx.tenant, %{url: "https://api.shop.example/carts"})

    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/invoices",
      applied_pipeline_ids: [Ecto.UUID.generate()]
    })

    view = open(ctx.conn, "/systems")
    view |> form("#systems-filters", filters: %{find: "erp"}) |> render_change()
    assert has_element?(view, "#system-row-#{erp.id}")
    refute has_element?(view, "#system-row-#{shop.id}")

    view |> element("#systems-as-map") |> render_click()
    assert has_element?(view, "#systems-map", "ERP")
    refute has_element?(view, "#systems-map", "SHOP")

    view
    |> form("#systems-filters", filters: %{find: "", owner: "none", pipeline: "direct"})
    |> render_change()

    assert has_element?(view, "#systems-map", "SHOP")

    # Any pipeline keeps only the calls some pipeline handled: ERP's.
    view
    |> form("#systems-filters", filters: %{owner: "", pipeline: "Any pipeline"})
    |> render_change()

    assert has_element?(view, "#systems-map", "ERP")
    refute has_element?(view, "#systems-map", "SHOP")
    refute has_element?(view, "#systems-map", "No pipeline")

    view |> form("#systems-filters", filters: %{find: "nothing like it"}) |> render_change()
    assert has_element?(view, "#systems-map", "No system matches")
  end

  test "a system that owns a client is on the map's left, and Direction keeps it", ctx do
    client = create_client(ctx.tenant, %{display_name: "Shop backend"})
    shop = system!(ctx, "shop", ["api.shop.example"])
    erp = system!(ctx, "erp", ["api.erp.example"])
    {:ok, _shop} = Systems.set_callers(shop, ctx.admin, ["client:#{client.id}"])

    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/orders",
      client_ref: "client:#{client.id}",
      client_name: "Shop backend"
    })

    view = open(ctx.conn, "/systems?as=map")
    assert has_element?(view, ~s(#systems-map [aria-label="Select SHOP"]))
    assert has_element?(view, ~s(#systems-map [aria-label="Select ERP"]))

    view |> form("#systems-filters", filters: %{direction: "in"}) |> render_change()

    view |> element("#systems-as-cards") |> render_click()
    assert has_element?(view, "#system-card-#{shop.id}")
    refute has_element?(view, "#system-card-#{erp.id}")
  end

  test "a quiet system is drawn on the side it would be on, never as called when it only calls" do
    system = fn id, endpoints, callers ->
      %{
        id: id,
        key: id,
        name: String.upcase(id),
        kind: :saas,
        endpoints: endpoints,
        callers: callers,
        roles: [],
        description: nil
      }
    end

    systems = [
      system.("caller", [], ["client:c1"]),
      system.("called", [%{host_pattern: "api.called.example"}], [])
    ]

    overview = {:ok, %{calls: %{systems: %{}}, pipeline_names: %{}, site_names: %{}}}
    entries = Filter.entries(systems, overview)

    picture =
      Filter.map(systems, entries, overview, %{}, MapSet.new())

    assert Enum.map(picture.left, & &1.id) == ["from:caller"]
    assert Enum.map(picture.right, & &1.id) == ["system:called"]
    assert [%{sub: "SaaS · no calls in 7 d"}] = picture.left
    assert picture.flows == []

    # Asked for the callers, a quiet system is drawn with them.
    picture =
      Filter.map(
        systems,
        entries,
        overview,
        %{"direction" => "out"},
        MapSet.new()
      )

    assert Enum.map(picture.left, & &1.id) == []
    assert Enum.map(picture.right, & &1.id) == ["system:called"]
  end

  test "the pipelines: +N more opens, an opened group hides nothing, a name part filters" do
    system = %{
      id: "erp",
      key: "erp",
      name: "ERP",
      kind: :saas,
      endpoints: [%{host_pattern: "api.erp.example"}],
      callers: [],
      roles: [],
      description: nil
    }

    # Nine routes of one app and ten apps of one route each: 19 pipelines.
    names =
      Map.new(
        for(i <- 1..9, do: {"ifs-#{i}", "ifs-sapi · GET /r#{i}"}) ++
          for(i <- 10..19, do: {"app-#{i}", "app#{i} · GET /x"})
      )

    clients =
      for {id, _name} <- names,
          do: %{pipeline_id: id, client_name: "Shop", calls: 10, failed: 0}

    overview =
      {:ok,
       %{
         calls: %{systems: %{"erp" => %{clients: clients}}},
         pipeline_names: names,
         site_names: %{}
       }}

    entries = Filter.entries([system], overview)
    map = &Filter.map([system], entries, overview, &1, MapSet.new(&2))
    ids = fn picture -> Enum.map(picture.flows, & &1.id) end

    # Folded: one ifs-sapi box and ten apps do not fit; "+N more" opens.
    folded = map.(%{}, [])
    assert length(folded.flows) == 8
    assert %{id: "more", name: "+4 more", open: "flows:more"} = List.last(folded.flows)
    assert length(map.(%{}, ["flows:more"]).flows) == 11

    # An opened group hides nothing: 9 routes + 10 apps.
    opened = map.(%{}, ["flows:ifs-sapi"])
    assert length(opened.flows) == 19
    refute "more" in ids.(opened)

    # A part of a name keeps that app's routes alone, case ignored.
    assert ids.(map.(%{"pipeline" => "IFS-sapi"}, [])) == ["group:flows:ifs-sapi"]
    only_ifs = map.(%{"pipeline" => "ifs-sapi"}, ["flows:ifs-sapi"])
    assert only_ifs |> ids.() |> Enum.sort() == Enum.map(1..9, &"ifs-#{&1}")
    assert Filter.options([system], overview).pipelines |> hd() == "Any pipeline"
  end

  test "the Pipeline text: names before the choices, and a pipeline with no name" do
    system = %{
      id: "erp",
      key: "erp",
      name: "ERP",
      kind: :saas,
      endpoints: [%{host_pattern: "api.erp.example"}],
      callers: [],
      roles: [],
      description: nil
    }

    overview = fn names ->
      clients =
        for id <- ["debit", "gone", nil],
            do: %{pipeline_id: id, client_name: "Shop", calls: 10, failed: 0}

      {:ok,
       %{
         calls: %{systems: %{"erp" => %{clients: clients}}},
         pipeline_names: names,
         site_names: %{}
       }}
    end

    flows = fn names, filter ->
      o = overview.(names)
      entries = Filter.entries([system], o)

      Filter.map([system], entries, o, %{"pipeline" => filter}, MapSet.new()).flows
      |> Enum.map(& &1.id)
      |> Enum.sort()
    end

    named = %{"debit" => "direct-debit · POST /x"}
    # A part of a name is a name, even one of the choices' words.
    assert flows.(named, "direct") == ["debit"]
    assert flows.(named, "No pipeline") == ["direct"]
    # The old URL value still means No pipeline while no name has it.
    assert flows.(%{"debit" => "billing · POST /x"}, "direct") == ["direct"]
    # A pipeline with no name is offered, and found, as "A pipeline".
    assert "A pipeline" in Filter.options([system], overview.(named)).pipelines
    assert flows.(named, "A pipeline") == ["gone"]
  end

  test "one client is one system: a second system is refused it", ctx do
    client = create_client(ctx.tenant)
    shop = system!(ctx, "shop", [])
    erp = system!(ctx, "erp", [])
    {:ok, _shop} = Systems.set_callers(shop, ctx.admin, ["client:#{client.id}"])

    assert {:error, {:taken, _caller, "SHOP"}} =
             Systems.set_callers(erp, ctx.admin, ["client:#{client.id}"])

    assert {:error, _invalid} = Systems.set_callers(erp, ctx.admin, ["somebody"])
  end

  test "adds a client to a system in its dialog", ctx do
    client = create_client(ctx.tenant, %{display_name: "Shop backend"})
    system!(ctx, "shop", [])

    view = open(ctx.conn, "/systems/shop")
    view |> element("#system-open-callers") |> render_click()
    view |> form("#caller-form", caller: "client:#{client.id}") |> render_submit()
    assert has_element?(view, "#callers-list", "Shop backend")

    {:ok, shop} = Systems.get(ctx.tenant.id, ctx.admin, "shop")
    assert shop.callers == ["client:#{client.id}"]
  end

  test "many systems: still a table, and a crowded map side grouped by kind that opens", ctx do
    for i <- 1..13 do
      system!(ctx, "sys#{i}", ["api#{i}.example"])
      create_http_exchange(ctx.tenant, %{url: "https://api#{i}.example/x"})
    end

    view = open(ctx.conn, "/systems")
    assert has_element?(view, "#system-table")
    refute has_element?(view, "#system-cards")

    # Cards stay cards for any count.
    view |> element("#systems-as-cards") |> render_click()
    assert has_element?(view, "#system-cards")
    refute has_element?(view, "#system-table")

    view |> element("#systems-as-map") |> render_click()
    assert has_element?(view, ~s(#systems-map [phx-value-group="right:Other"]))
    refute has_element?(view, "#systems-group-again")

    view |> element(~s(#systems-map [phx-click="open_group"])) |> render_click()
    assert has_element?(view, ~s(#systems-map [aria-label="Select SYS1"]))
    assert has_element?(view, "#systems-group-again")

    view |> element("#systems-group-again") |> render_click()
    refute has_element?(view, ~s(#systems-map [aria-label="Select SYS1"]))
  end

  test "guesses a host on the domain of a system as part of it and adds it there", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    create_outbound_connection(ctx.tenant, %{host: "files.erp.example"})

    view = open(ctx.conn, "/systems")
    row = "#unnamed-files\\.erp\\.example"
    assert has_element?(view, row, "Part of ERP")

    view |> element("#{row} button", "Add to ERP") |> render_click()
    render_async(view)

    {:ok, erp} = Systems.get(ctx.tenant.id, ctx.admin, erp.id)
    assert "files.erp.example" in Enum.map(erp.endpoints, & &1.host_pattern)
    refute has_element?(view, row)
  end

  test "a system with no endpoints is found by the name in a host's domain", ctx do
    ifs = system!(ctx, "ifs", [])
    create_outbound_connection(ctx.tenant, %{host: "itab-cfg.ifs.cloud"})

    view = open(ctx.conn, "/systems")
    row = "#unnamed-itab-cfg\\.ifs\\.cloud"
    assert has_element?(view, row, "its domain carries the name")

    view |> element("#{row} button", "Add to IFS") |> render_click()
    render_async(view)

    {:ok, ifs} = Systems.get(ctx.tenant.id, ctx.admin, ifs.id)
    assert Enum.map(ifs.endpoints, & &1.host_pattern) == ["itab-cfg.ifs.cloud"]
    refute has_element?(view, row)
  end

  test "creates a system from the modal, its key suggested from the name", ctx do
    view = open(ctx.conn, "/systems")
    assert has_element?(view, "#systems-empty")

    view |> element("#new-system") |> render_click()
    assert has_element?(view, "#system-form")

    view
    |> form("#system-form", system: %{name: "Billing Service"})
    |> render_change(%{"_target" => ["system", "name"]})

    assert has_element?(view, "#system-form-key[value='billing-service']")

    view
    |> form("#system-form",
      system: %{
        name: "Billing Service",
        key: "billing-service",
        kind: "saas",
        criticality: "high",
        endpoints: "api.billing.example\n*.billing.example:8443\n"
      }
    )
    |> render_submit()

    assert {:ok, system} = Systems.get(ctx.tenant.id, ctx.admin, "billing-service")
    assert system.kind == :saas
    assert system.criticality == :high

    assert system.endpoints |> Enum.map(& &1.host_pattern) |> Enum.sort() ==
             ["*.billing.example:8443", "api.billing.example"]

    assert_redirect(view, "/systems/billing-service")
  end

  test "an endpoint another system has is refused, naming it, in the form", ctx do
    system!(ctx, "erp", ["api.erp.example"])
    view = open(ctx.conn, "/systems")

    view |> element("#new-system") |> render_click()

    view
    |> form("#system-form",
      system: %{name: "Billing", key: "billing", endpoints: "api.erp.example"}
    )
    |> render_submit()

    assert has_element?(view, "#system-form-error", "already belongs to the system ERP (erp)")
    assert {:ok, nil} = Systems.get(ctx.tenant.id, ctx.admin, "billing")
  end

  test "a key that is taken offers to add the endpoints to that system", ctx do
    system!(ctx, "erp", ["api.erp.example"])
    view = open(ctx.conn, "/systems")

    view |> element("#new-system") |> render_click()

    view
    |> form("#system-form",
      system: %{name: "ERP", key: "erp", endpoints: "api.erp.example\nfiles.erp.example\n"}
    )
    |> render_change(%{"_target" => ["system", "endpoints"]})

    assert has_element?(view, "#system-form-existing", "ERP is already a system")
    refute has_element?(view, "#save-system")

    view
    |> element("#add-to-existing-system", "Add the endpoint to ERP")
    |> render_click()

    assert_redirect(view, "/systems/erp")
    {:ok, erp} = Systems.get(ctx.tenant.id, ctx.admin, "erp")

    assert erp.endpoints |> Enum.map(& &1.host_pattern) |> Enum.sort() ==
             ["api.erp.example", "files.erp.example"]
  end

  test "a name that is taken, in other letters, finds the system too", ctx do
    system!(ctx, "erp", [])
    view = open(ctx.conn, "/systems")

    view |> element("#new-system") |> render_click()

    view
    |> form("#system-form", system: %{name: "erp"})
    |> render_change(%{"_target" => ["system", "name"]})

    assert has_element?(view, "#add-to-existing-system", "Open ERP")

    view
    |> form("#system-form", system: %{name: "Billing", key: "billing"})
    |> render_change(%{"_target" => ["system", "key"]})

    refute has_element?(view, "#system-form-existing")
    assert has_element?(view, "#save-system")
  end

  test "names a host from the traffic: the modal opens with it", ctx do
    create_outbound_connection(ctx.tenant, %{host: "pay.example"})
    view = open(ctx.conn, "/systems")

    view |> element("#unnamed-pay\\.example button", "Name it") |> render_click()
    assert has_element?(view, "#system-form-endpoints", "pay.example")
  end

  test "ignores a host and shows it again", ctx do
    create_outbound_connection(ctx.tenant, %{host: "cdn.example"})
    view = open(ctx.conn, "/systems")

    view |> element("#unnamed-cdn\\.example button", "Ignore") |> render_click()
    refute has_element?(view, "#unnamed-cdn\\.example")
    assert has_element?(view, "#toggle-ignored", "1 ignored host")

    view |> element("#toggle-ignored") |> render_click()
    view |> element("#ignored-hosts button", "Show it again") |> render_click()
    assert has_element?(view, "#unnamed-cdn\\.example")
    refute has_element?(view, "#toggle-ignored")
  end

  describe "a system's page" do
    test "Overview shows the page, its side nav, its rail and the empty sections", ctx do
      erp = system!(ctx, "erp", ["api.erp.example"])
      create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/orders"})
      create_outbound_connection(ctx.tenant, %{host: "files.erp.example"})

      view = open(ctx.conn, "/systems/erp")

      assert has_element?(view, "#system-title", "ERP")
      assert has_element?(view, "#system-tabs-about[aria-current=page]", "Overview")
      # Unwritten texts mark Overview in the side nav.
      assert has_element?(view, "#system-tabs-about .alternera-tab-mark[data-mark=missing]")
      assert has_element?(view, "#system-what-it-is-empty")
      assert has_element?(view, "#system-week", "1")
      assert has_element?(view, "#system-reached-at", "api.erp.example")
      assert has_element?(view, "#system-reached-at", "Every environment")
      assert has_element?(view, "#system-seen", "files.erp.example")
      refute has_element?(view, "#system-near")

      # The drawing has an entry of its own, and its link goes to Connections.
      view |> element("#system-tabs-connected") |> render_click()
      assert has_element?(view, "#system-near svg[data-picture]")
      assert has_element?(view, "#system-tabs-connected[aria-current=page]")

      # Off Overview the rail is marked to hide wherever it would stack
      # under the section (the CSS test below covers both places).
      assert has_element?(view, ".alternera-rail[data-narrow-hidden]")

      # The same page by id.
      view = open(ctx.conn, "/systems/#{erp.id}")
      assert has_element?(view, "#system-title", "ERP")
    end

    test "the rail hides off Overview wherever it would stack under the section" do
      # Under the side nav the page grid stacks for two reasons: a narrow
      # window (a media query) and a narrow main column, as with the
      # assistant panel open (a container query). Each must hide the rail.
      css = File.read!(Path.expand("../../../assets/css/app.css", __DIR__))
      hide = ".alternera-page-grid > .alternera-rail[data-narrow-hidden] { display: none; }"

      [_, container] = String.split(css, "@container alternera-request-main (max-width: 48rem) {")
      [container_block | _] = String.split(container, "\n  }")
      assert container_block =~ hide

      [_, media] = String.split(css, "@media (max-width: 1023px) {\n    .alternera-page-grid")
      [media_block | _] = String.split(media, "\n  }")
      assert media_block =~ hide
    end

    test "saves the text edited in place, the picks and the yes rule", ctx do
      system!(ctx, "erp", [])
      view = open(ctx.conn, "/systems/erp")

      render_hook(view, "inline_save", %{"field" => "what_it_is", "value" => "The ledger."})
      render_hook(view, "inline_save", %{"field" => "run_by", "value" => "Finance IT"})
      render_hook(view, "inline_save", %{"field" => "name", "value" => "Enterprise"})
      render_click(view, "pick", %{"field" => "lifecycle", "value" => "retiring"})
      render_click(view, "pick", %{"field" => "kind", "value" => "not-a-kind"})
      view |> element("#system-requires-yes") |> render_click()

      {:ok, system} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
      assert system.what_it_is == "The ledger."
      assert system.run_by == "Finance IT"
      assert system.name == "Enterprise"
      assert system.lifecycle == :retiring
      assert system.requires_yes
      assert has_element?(view, "#system-lifecycle", "Being replaced")
      assert has_element?(view, "#system-checked", "By")

      # Clearing a section stores nothing rather than an empty text.
      render_hook(view, "inline_save", %{"field" => "what_it_is", "value" => "  "})
      {:ok, system} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
      assert system.what_it_is == nil
    end

    test "a long text is Markdown: shown rendered, its source kept for the editor, saved in place",
         ctx do
      system!(ctx, "erp", [])
      view = open(ctx.conn, "/systems/erp")

      # Empty: the dashed box that starts the writing, the editor beside it.
      assert has_element?(view, "#system-what-it-is[phx-hook=ProseEdit] #system-what-it-is-empty")
      assert has_element?(view, "#system-what-it-is-editor [data-md=bold]")
      assert has_element?(view, "#system-what-it-is-editor textarea[data-prose-fallback]")

      text = """
      ## Ledger
      The **books**, see [the wiki](https://wiki.example/erp) and [orders](/systems/orders).

      - one
      - two

      <script>alert(1)</script>
      """

      render_hook(view, "inline_save", %{"field" => "what_it_is", "value" => text})

      {:ok, system} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
      assert system.what_it_is == text

      refute has_element?(view, "#system-what-it-is-empty")
      assert has_element?(view, "#system-what-it-is[data-markdown*='**books**']")
      assert has_element?(view, "#system-what-it-is-shown.alternera-md h4", "Ledger")
      assert has_element?(view, "#system-what-it-is-shown strong", "books")
      assert has_element?(view, "#system-what-it-is-shown li", "two")

      assert has_element?(
               view,
               ~s(#system-what-it-is-shown a[href="https://wiki.example/erp"][target=_blank][rel="noopener noreferrer"])
             )

      assert has_element?(view, ~s(#system-what-it-is-shown a[href="/systems/orders"]))
      refute has_element?(view, "#system-what-it-is-shown script")
      assert has_element?(view, "#system-what-it-is-shown", "<script>")
    end

    test "a reader sees the long text rendered, with no editor", ctx do
      erp = system!(ctx, "erp", [])
      {:ok, _system} = Systems.update(erp, ctx.admin, %{what_it_is: "Runs the *books*."})

      viewer = create_user()
      create_membership(viewer, ctx.tenant, "log_viewer")

      viewer =
        Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
          action: :set_current_tenant,
          authorize?: false
        )

      view = open(log_in_user(build_conn(), viewer), "/systems/erp")

      assert has_element?(view, "#system-what-it-is.alternera-md em", "books")
      refute has_element?(view, "#system-what-it-is[phx-hook]")

      list = open(log_in_user(build_conn(), viewer), "/systems")
      refute has_element?(list, "#systems-export-link")
    end

    test "Rename changes the name and the key, warns of what still says them and moves the page",
         ctx do
      system!(ctx, "erp", [])

      PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "orders-to-erp",
        before: [
          %{
            "id" => "alert",
            "plugin" => "raise_alert",
            "settings" => %{"title" => "Orders are stuck", "also_about" => "erp, billing"}
          }
        ]
      })

      PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "quiet-one",
        before: [
          %{
            "id" => "alert",
            "plugin" => "raise_alert",
            "settings" => %{"title" => "Quiet", "leave_out" => "ERP"}
          }
        ]
      })

      view = open(ctx.conn, "/systems/erp?tab=people")
      view |> element("#system-open-rename") |> render_click()
      assert has_element?(view, "#system-rename-form")
      refute has_element?(view, "#system-rename-key-warning")
      refute has_element?(view, "#system-rename-name-warning")

      view
      |> form("#system-rename-form", rename: %{name: "Enterprise", key: "ledger"})
      |> render_change()

      assert has_element?(view, "#system-rename-key-pipelines", "orders-to-erp")
      refute has_element?(view, "#system-rename-key-pipelines", "quiet-one")
      assert has_element?(view, "#system-rename-name-warning", "quiet-one")

      # A key the resource refuses keeps the dialog open with the reason.
      view
      |> form("#system-rename-form", rename: %{name: "Enterprise", key: "Not A Key"})
      |> render_submit()

      assert has_element?(view, "#system-rename-error")
      assert {:ok, %{name: "ERP"}} = Systems.get(ctx.tenant.id, ctx.admin, "erp")

      view
      |> form("#system-rename-form", rename: %{name: "Enterprise", key: "ledger"})
      |> render_submit()

      assert_patch(view, "/systems/ledger?tab=people")
      refute has_element?(view, "#system-rename-form")
      assert {:ok, nil} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
      assert {:ok, %{name: "Enterprise"}} = Systems.get(ctx.tenant.id, ctx.admin, "ledger")
      assert page_title(view) =~ "Enterprise"
    end

    test "Connections lists the flows that call it and what else names its hosts", ctx do
      system!(ctx, "erp", ["api.erp.example"])

      full =
        PipelineFactory.insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "ERP orders",
          host_pattern: "api.erp.example"
        })

      partial =
        PipelineFactory.insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "Everything in example",
          host_pattern: "*.example"
        })

      view = open(ctx.conn, "/systems/erp?tab=connections")

      assert has_element?(view, "#system-flows", "ERP orders")
      assert has_element?(view, "#system-other", "Everything in example")
      assert has_element?(view, "#system-other", "Wider")
      refute has_element?(view, "#system-flows", "Everything in example")
      assert full.id && partial.id
    end

    test "Connections says what each flow does and the State of each sign-in", ctx do
      system!(ctx, "erp", ["api.erp.example"])

      flow =
        PipelineFactory.insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "customer-sync",
          description: "Copies changed customers from the CRM",
          host_pattern: "api.erp.example"
        })

      profile =
        AuthProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ERP sign-in profile",
            host_pattern: "api.erp.example",
            grant_type: :oauth2_client_credentials,
            token_url: "https://idp.erp.example/token",
            client_id: "demo",
            client_secret: "s3cret"
          },
          tenant: ctx.tenant.id
        )
        |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

      view = open(ctx.conn, "/systems/erp?tab=connections")

      assert has_element?(view, "#system-flows th", "What it does")

      assert has_element?(
               view,
               "#system-flow-#{flow.id}",
               "Copies changed customers from the CRM"
             )

      assert has_element?(view, "#system-sign-in th", "State")
      refute has_element?(view, "#system-sign-in th", "Match")

      assert has_element?(
               view,
               "#system-sign-in-#{profile.id} [data-role=sign-in-state]",
               "In use"
             )
    end

    test "a sign-in's State: off, expired, expiring soon or in use" do
      now = ~U[2026-12-19 12:00:00Z]
      in_days = &DateTime.add(now, &1 * 86_400 + 60, :second)

      assert {"gray", "Disabled"} =
               Show.sign_in_state(%{kind: :auth_profiles, enabled: false}, now)

      assert {"gray", "Inactive"} =
               Show.sign_in_state(%{kind: :client_certificates, enabled: false}, now)

      assert {"orange", "Expired"} =
               Show.sign_in_state(%{kind: :ca_certificates, valid_until: in_days.(-2)}, now)

      assert {"amber", "Expires in 81 days"} =
               Show.sign_in_state(
                 %{kind: :client_certificates, enabled: true, valid_until: in_days.(81)},
                 now
               )

      assert {"gray", "In use"} =
               Show.sign_in_state(
                 %{kind: :client_certificates, enabled: true, valid_until: in_days.(400)},
                 now
               )

      assert {"gray", "In use"} = Show.sign_in_state(%{kind: :auth_profiles, enabled: true}, now)
    end

    test "Requests lists who asked, when, its state and what came of it", ctx do
      erp = system!(ctx, "erp", [])
      {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
      type = Enum.find(types, &(&1.default_key == "new_integration"))

      start = fn title ->
        {:ok, request} =
          Ash.create(Intake, %{intake_type_id: type.id, title: title},
            action: :start,
            actor: ctx.admin,
            tenant: ctx.tenant.id
          )

        {:ok, request} =
          Submissions.save(request, ctx.admin, %{systems: [%{"id" => erp.id, "role" => "other"}]})

        request
      end

      built = start.("Stock levels for resellers")
      draft = start.("Web shop orders into the ERP")

      pipeline =
        PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "stock-levels"})

      {:ok, _link} = Submissions.link(built, ctx.admin, :pipeline, pipeline.id)

      view = open(ctx.conn, "/systems/erp?tab=requests")

      for heading <- ["Request", "Asked by", "When", "State", "Came of it"] do
        assert has_element?(view, "#system-request-list th", heading)
      end

      assert has_element?(
               view,
               ~s(#system-request-list-#{built.id} [data-role=came-of-it] a[href="/pipelines/#{pipeline.id}/flow"]),
               "stock-levels"
             )

      assert has_element?(view, "#system-request-list-#{draft.id} [data-role=came-of-it]", "-")
      assert has_element?(view, "#system-request-list-#{draft.id}", "Draft")
    end

    test "Tasks has a Who column, Remind for a task given to someone, and a link to Work", ctx do
      erp = system!(ctx, "erp", [])
      {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})

      {:ok, task} =
        Tasks.add(ctx.tenant.id, ctx.admin, %{
          title: "Confirm the maintenance window for 2027",
          system_id: erp.id,
          assignee_person_id: sam.id
        })

      # A task of a request that names the system is listed too, with
      # where it comes from; one of a request that does not is not.
      {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
      type = Enum.find(types, &(&1.default_key == "new_integration"))

      start = fn title, systems ->
        {:ok, request} =
          Ash.create(Intake, %{intake_type_id: type.id, title: title},
            action: :start,
            actor: ctx.admin,
            tenant: ctx.tenant.id
          )

        {:ok, request} = Submissions.save(request, ctx.admin, %{systems: systems})
        request
      end

      naming = start.("Web shop orders into the ERP", [%{"id" => erp.id, "role" => "receives"}])
      other = start.("Something else", [])

      {:ok, of_request} =
        Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Draft orders-to-erp", intake_id: naming.id})

      {:ok, elsewhere} =
        Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Unrelated", intake_id: other.id})

      view = open(ctx.conn, "/systems/erp?tab=tasks")

      assert has_element?(view, "#system-task-list-table th", "Who")
      assert has_element?(view, "#task-#{task.id}", "Sam Cole")
      assert has_element?(view, "#task-#{task.id}", "This system")
      assert has_element?(view, "#task-#{of_request.id}", "Request: Web shop orders into the ERP")
      refute has_element?(view, "#task-#{elsewhere.id}")
      assert has_element?(view, "#system-tabs [phx-value-tab=tasks]", "2")
      assert has_element?(view, ~s(#system-all-tasks[href="/work?list=tasks"]))

      view |> element("#remind-#{task.id}") |> render_click()
      {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, sam.id})
      assert Enum.any?(messages, &(&1.body =~ "Confirm the maintenance window for 2027"))
    end

    test "New request about the system starts a request that names it", ctx do
      erp = system!(ctx, "erp", [])
      view = open(ctx.conn, "/systems/erp")

      assert has_element?(
               view,
               ~s(#system-new-request[href="/requests/new?system=#{erp.id}"][title="New request about the ERP"]),
               "New request"
             )

      {:ok, view, _html} = live(ctx.conn, "/requests/new?system=#{erp.id}")
      assert has_element?(view, "#request-system", "ERP")

      assert {:error, {:live_redirect, %{to: "/requests/" <> id}}} =
               view |> element("#request-empty") |> render_click()

      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, id)
      assert [%{"id" => erp_id}] = request.systems
      assert erp_id == erp.id
      assert erp.id in request.system_ids
    end

    test "Traffic shows the chart and the connections by host", ctx do
      system!(ctx, "erp", ["api.erp.example"])
      create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/orders"})

      create_outbound_connection(ctx.tenant, %{
        host: "api.erp.example",
        bytes_sent: 10,
        bytes_received: 90
      })

      view = open(ctx.conn, "/systems/erp?tab=traffic")
      assert has_element?(view, "#system-chart")
      assert has_element?(view, "#system-hosts-traffic", "api.erp.example")
      assert has_element?(view, "#period-7d[aria-pressed=true]")

      view |> element("#period-24h") |> render_click()
      render_async(view)
      assert has_element?(view, "#period-24h[aria-pressed=true]")
      assert has_element?(view, "#system-chart")
    end

    test "adds a host in the hosts dialog, and shows a tie in the form", ctx do
      system!(ctx, "erp", ["api.erp.example"])
      billing = system!(ctx, "billing", [])
      view = open(ctx.conn, "/systems/billing")

      render_click(view, "open_hosts", %{})
      assert has_element?(view, "#hosts-modal")

      view
      |> form("#endpoint-form", endpoint: %{host_pattern: "api.erp.example"})
      |> render_submit()

      assert has_element?(view, "#endpoint-error", "already belongs to the system ERP (erp)")

      view
      |> form("#endpoint-form", endpoint: %{host_pattern: "pay.billing.example"})
      |> render_submit()

      refute has_element?(view, "#endpoint-error")
      assert has_element?(view, "#hosts-list", "pay.billing.example")
      {:ok, billing} = Systems.get(ctx.tenant.id, ctx.admin, billing.id)
      assert [%{host_pattern: "pay.billing.example"}] = billing.endpoints

      view |> element("#hosts-list button", "Remove") |> render_click()
      {:ok, billing} = Systems.get(ctx.tenant.id, ctx.admin, billing.id)
      assert billing.endpoints == []
    end

    test "deletes the system", ctx do
      system!(ctx, "erp", [])
      view = open(ctx.conn, "/systems/erp")

      view |> element("#delete-system") |> render_click()
      assert_redirect(view, "/systems")
      assert {:ok, nil} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
    end

    test "a system that is not there goes back to the list", ctx do
      assert {:error, {:live_redirect, %{to: "/systems"}}} = live(ctx.conn, "/systems/nothing")
    end
  end

  test "a log viewer sees the systems but no write controls", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    create_outbound_connection(ctx.tenant, %{host: "cdn.example"})

    viewer = create_user()
    create_membership(viewer, ctx.tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), viewer)

    view = open(conn, "/systems")
    assert has_element?(view, "#system-row-#{erp.id}")
    assert has_element?(view, "#unnamed-cdn\\.example")
    refute has_element?(view, "#systems-export-link")
    refute has_element?(view, "#systems-import-link")
    refute has_element?(view, "#new-system")
    refute has_element?(view, "#unnamed-cdn\\.example button")

    # A forged write is refused.
    render_click(view, "ignore_host", %{"host" => "cdn.example"})
    assert has_element?(view, "#unnamed-cdn\\.example")

    view = open(conn, "/systems/erp")
    assert has_element?(view, "#system-reached-at", "api.erp.example")
    refute has_element?(view, "#system-actions")
    refute has_element?(view, "#system-title[contenteditable]")

    render_hook(view, "inline_save", %{"field" => "name", "value" => "Mine"})
    {:ok, erp} = Systems.get(ctx.tenant.id, viewer, "erp")
    assert erp.name == "ERP"

    render_click(view, "rename", %{"rename" => %{"name" => "Mine", "key" => "mine"}})
    assert {:ok, %{name: "ERP"}} = Systems.get(ctx.tenant.id, viewer, "erp")
  end

  test "a developer writes systems, and leaves new people to the tenant admin", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    create_outbound_connection(ctx.tenant, %{host: "cdn.example"})
    {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})

    developer = create_user()
    create_membership(developer, ctx.tenant, "developer")

    developer =
      Ash.update!(developer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), developer)

    view = open(conn, "/systems")
    assert has_element?(view, "#system-row-#{erp.id}")
    assert has_element?(view, "#new-system")
    assert has_element?(view, "#systems-import-link")
    assert has_element?(view, "#unnamed-cdn\\.example button")

    render_click(view, "ignore_host", %{"host" => "cdn.example"})
    refute has_element?(view, "#unnamed-cdn\\.example")

    view = open(conn, "/systems/erp")
    assert has_element?(view, "#system-actions")
    assert has_element?(view, "#system-open-rename")
    assert has_element?(view, "#system-picture-setting")

    render_hook(view, "inline_save", %{"field" => "what_it_is", "value" => "Runs the books."})
    assert {:ok, %{what_it_is: "Runs the books."}} = Systems.get(ctx.tenant.id, developer, "erp")

    # A part goes to someone who is in People; a new person is not offered,
    # and a forged one is refused.
    view = open(conn, "/systems/erp?tab=people")
    view |> element("#system-add-person") |> render_click()
    assert has_element?(view, "#system-person-form option[value='#{sam.id}']")
    refute has_element?(view, "#system-person-form option[value=new]")
    assert has_element?(view, "#system-person-admin-note")

    render_submit(view, "add_person", %{
      "who" => %{"person" => "new", "name" => "Kim Lind", "part" => "decides"}
    })

    assert has_element?(view, "#system-person-error", "Only a tenant admin adds a new person")
    {:ok, people} = People.list(ctx.tenant.id, ctx.admin)
    refute Enum.any?(people, &(&1.name == "Kim Lind"))

    view
    |> form("#system-person-form", %{"who" => %{"person" => sam.id, "part" => "decides"}})
    |> render_submit()

    assert has_element?(view, "#system-person-#{sam.id}", "Sam Cole")
  end

  # The failed read itself is not injected (`Traffic.read/3` has no seam);
  # the callout both pages show for it is.
  test "the traffic error callout says the traffic could not be read" do
    html = render_component(&Components.traffic_error/1, id: "traffic-error")
    assert html =~ "The traffic could not be read"
  end

  test "the sidebar's quick filters set State and Owner", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    crm = system!(ctx, "crm", ["api.crm.example"])

    {:ok, _, :new} =
      Book.raise_alert(ctx.tenant.id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Orders are not reaching the ERP",
        "raised_by_kind" => :watch,
        "rule" => "orders"
      })

    view = open(ctx.conn, "/systems")

    for {kind, count} <- [all: 2, warn: 1, quiet: 1, no_owner: 2],
        do: assert(has_element?(view, "#systems-quick-#{kind} .tabular-nums", "#{count}"))

    view |> element("#systems-quick-warn") |> render_click()
    assert_patch(view, "/systems?state=warn")
    assert has_element?(view, "#systems-quick-warn[aria-pressed=true]")
    assert has_element?(view, "#system-row-#{erp.id}")
    refute has_element?(view, "#system-row-#{crm.id}")

    view |> element("#systems-quick-no_owner") |> render_click()
    assert_patch(view, "/systems?owner=none")
    assert has_element?(view, "#systems-quick-no_owner[aria-pressed=true]")

    # The panel's other filters stay, and narrow the counts.
    view = open(ctx.conn, "/systems?find=crm")
    assert has_element?(view, "#systems-quick-warn[disabled]")
    view |> element("#systems-quick-quiet") |> render_click()
    assert_patch(view, "/systems?find=crm&state=quiet")
    assert has_element?(view, "#system-row-#{crm.id}")
  end
end
