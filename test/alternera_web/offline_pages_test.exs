defmodule AlterneraWeb.OfflinePagesTest do
  @moduledoc """
  The pages that open while the database is away: Live with the traffic as it
  passes, Database outage, and Admin's Offline mode. None of them asks the
  database for anything, and who may do what is answered from the copy.
  """
  # async: false — the offline mode's snapshot, the health check and the copy
  # are global (`Alternera.OutageHelpers`).
  use AlterneraWeb.ConnCase, async: false

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.OutageHelpers
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers, only: [create_server_certificate!: 2]
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Pipelines.Store.Copies
  alias Alternera.Pipelines.Store.Copies.Rows
  alias Alternera.Pipelines.Store.Copies.Sync
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Declaration
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader

  @nothing_changed "The database is offline. Nothing was changed."

  setup %{conn: conn} do
    raise_module_level(AlterneraWeb.OfflineGuard, :error)
    answers = start_health_check()
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, name: "Anna"})
    admin = create_user(%{current_tenant_id: tenant.id, name: "Ada", is_super_admin: true})

    features =
      Map.merge(Map.new(Alternera.Licensing.configured_features()), %{
        super_admin_bypass: true,
        multi_user: true
      })

    Alternera.Licensing.put_test_override(:features, features)

    %{
      answers: answers,
      tenant: tenant,
      user: user,
      admin: admin,
      conn: log_in_user(conn, user),
      admin_conn: log_in_user(build_conn(), admin)
    }
  end

  # Every query made from here on, with the processes it was made for.
  defp watch_queries do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [[:alternera, :repo, :query], [:alternera, :traffic_repo, :query]],
      fn _event, _times, %{query: query}, _config ->
        send(test, {:query, [self() | Process.get(:"$callers", [])], query})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp queries_of(pid, found \\ []) do
    receive do
      {:query, pids, query} ->
        queries_of(pid, if(pid in pids, do: [query | found], else: found))
    after
      0 -> found
    end
  end

  # One persistent store of each setting, with this node's copies of them, and
  # a pipeline that reads one.
  defp stores(%{tenant: tenant}) do
    features = Map.new(Alternera.Licensing.configured_features())
    override = Map.merge(features, %{super_admin_bypass: true, multi_user: true})
    Alternera.Licensing.put_test_override(:features, Map.put(override, :persistent_store, true))

    for {name, during} <- [locks: :refuse, prices: :read_only, counts: :read_write] do
      attrs = %{kind: :persistent, during_outage: during}
      opts = [authorize?: false, tenant: tenant.id]
      {:ok, _config} = StoreConfig.upsert(tenant.id, to_string(name), attrs, opts)
    end

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "Price lookup",
      before: [
        %{
          "id" => "look",
          "plugin" => "store",
          "settings" => %{"operation" => "get", "store" => "prices", "key" => "k"}
        }
      ]
    })

    {:ok, stores} = Rows.stores()
    own = for {{id, _name}, _settings} = store <- stores, id == tenant.id, do: store
    :ok = Copies.reconcile(own)
    for {store, _settings} <- own, do: :ok = Sync.run(store)
    on_exit(fn -> Copies.reconcile([]) end)
  end

  defp pass(view, stream, messages) do
    send(
      view.pid,
      {:stream_batch, stream, %{messages: messages, count: length(messages), dropped: 0}}
    )

    render(view)
    render(view)
  end

  defp exchange(url) do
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
      applied_pipeline_ids: []
    }
  end

  describe "persistent stores on Database outage" do
    test "a user sees those of their tenants, and how old a copy is", ctx do
      turn_on()
      stores(ctx)
      go_offline(ctx)

      {:ok, view, _html} = live(ctx.conn, "/database-outage")
      table = "#database-outage-stores-table"
      assert has_element?(view, "#{table} tr[data-store=locks]", "Stops")
      assert has_element?(view, "#{table} tr[data-store=prices]", "As it was at")
      refute has_element?(view, "#{table} tr[data-store=counts]")
      refute has_element?(view, "#database-outage-kept")
    end

    test "nobody sees those of another tenant", ctx do
      turn_on()
      stores(ctx)
      other = create_user(%{current_tenant_id: create_tenant().id})

      {:ok, view, _html} = live(log_in_user(build_conn(), other), "/database-outage")
      refute has_element?(view, "#database-outage-stores")
    end
  end

  describe "Live" do
    test "opens, shows what passes and asks the database for nothing", ctx do
      turn_on()
      go_offline(ctx)
      watch_queries()

      {:ok, view, _html} = live(ctx.conn, "/monitor")
      assert has_element?(view, "#monitor-database-away", "Only the traffic as it passes")
      assert render(view) =~ "What passed earlier waits for the database."

      row = exchange("https://orders.example.test/v1/passing")
      html = pass(view, :http_exchanges, [{:new_exchange, row}])
      assert html =~ "orders.example.test/v1/passing"

      send(view.pid, :monitor_health)
      render(view)
      assert queries_of(view.pid) == []
      assert queries_of(self()) == []
    end

    test "each tab opens without a query", ctx do
      turn_on()
      go_offline(ctx)
      watch_queries()

      for tab <- ~w(websocket websocket_messages connections passthrough ssl_errors metrics) do
        {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=#{tab}")
        render(view)
        assert has_element?(view, "#monitor-database-away"), tab
        refute render(view) =~ "Loading", tab
        # What was not read is not said to be none.
        refute render(view) =~ "Showing 0", tab
        refute has_element?(view, "#conn-stat-active, #ws-stat-active"), tab
        assert {tab, queries_of(view.pid)} == {tab, []}
        assert {tab, queries_of(self())} == {tab, []}
      end
    end

    test "filters what passes, and refuses a row's details and another page", ctx do
      turn_on()
      go_offline(ctx)
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      row = exchange("https://orders.example.test/v1/passing")
      pass(view, :http_exchanges, [{:new_exchange, row}])

      view
      |> with_target("#http-tab")
      |> render_hook("toggle_expand", %{"id" => row.id})

      assert_push_event(view, "notification", %{
        message: "The details wait until the database is back."
      })

      view
      |> with_target("#http-tab")
      |> render_hook("http_page_change", %{"page" => "2"})

      assert_push_event(view, "notification", %{
        message: "Other pages wait until the database is back."
      })

      assert render(view) =~ "orders.example.test/v1/passing"

      view |> form("#filter-form", %{"filters" => %{"url" => "invoices"}}) |> render_change()
      # Typing waits a moment before the list is made again.
      assert_eventually(fn -> refute render(view) =~ "orders.example.test/v1/passing" end)

      pass(view, :http_exchanges, [{:new_exchange, exchange("https://orders.example.test/v1/2")}])
      refute render(view) =~ "orders.example.test/v1/2"

      html =
        pass(view, :http_exchanges, [
          {:new_exchange, exchange("https://orders.example.test/invoices")}
        ])

      assert html =~ "orders.example.test/invoices"
    end

    test "an open one keeps its rows, and reads again when the database is back", ctx do
      turn_on()
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)
      refute has_element?(view, "#monitor-database-away")
      row = exchange("https://orders.example.test/v1/passing")
      pass(view, :http_exchanges, [{:new_exchange, row}])

      go_offline(ctx)
      assert_eventually(fn -> assert has_element?(view, "#monitor-database-away") end)
      watch_queries()
      send(view.pid, :monitor_health)
      assert render(view) =~ "orders.example.test/v1/passing"
      assert queries_of(view.pid) == []

      come_back(ctx)
      assert_eventually(fn -> refute has_element?(view, "#monitor-database-away") end)
      render_async(view, 5_000)
      assert queries_of(view.pid) != []
      # It was never recorded.
      refute render(view) =~ "orders.example.test/v1/passing"
    end

    test "lets look behind the mask by the role the copy knows, and nobody else", ctx do
      viewer = create_user(%{name: "Vera"})
      create_membership(viewer, ctx.tenant, :log_viewer)
      viewer_conn = log_in_user(build_conn(), viewer)
      turn_on()
      go_offline(ctx)
      Declaration.declare("the test")
      on_exit(fn -> Declaration.withdraw("the test") end)
      path = "/monitor?tenant_id=#{ctx.tenant.id}"

      for {user, conn, may?} <- [{ctx.user, ctx.conn, true}, {viewer, viewer_conn, false}] do
        {:ok, view, _html} = live(conn, path)
        assigns = :sys.get_state(view.pid).socket.assigns
        assert {user.name, assigns.masking_permitted} == {user.name, may?}
      end

      # Without what the copy knows nothing is to be read, and that is a no.
      refute Alternera.MaskingAccess.unmasked?(ctx.user, ctx.tenant.id)
    end
  end

  describe "Database outage" do
    test "says what works to everybody, and has the nodes for an administrator only", ctx do
      turn_on()
      go_offline(ctx)
      watch_queries()

      {:ok, view, _html} = live(ctx.conn, "/database-outage")
      assert has_element?(view, "#database-outage-works", "Works now")
      assert has_element?(view, "#database-outage-waits")
      assert has_element?(view, "#database-banner")
      refute has_element?(view, "#database-outage-nodes")
      refute has_element?(view, "#database-outage-access")
      assert queries_of(view.pid) == []

      {:ok, view, _html} = live(ctx.admin_conn, "/database-outage")
      assert has_element?(view, "#database-outage-nodes")
      assert has_element?(view, "#database-outage-access")
      assert queries_of(view.pid) == []
    end

    test "names the certificates that end soon, to an administrator only", ctx do
      turn_on()
      {certificate, _files} = create_server_certificate!(ctx.tenant, name: "Shop front")
      soon = DateTime.add(DateTime.utc_now(), 3, :day)

      Alternera.Repo.query!("UPDATE server_certificates SET not_after = $1 WHERE id = $2", [
        soon,
        Ecto.UUID.dump!(certificate.id)
      ])

      {:ok, view, _html} = live(ctx.admin_conn, "/database-outage")
      refute has_element?(view, "#database-outage-certificates")

      Loader.warm_tenants()
      go_offline(ctx)
      {:ok, view, _html} = live(ctx.admin_conn, "/database-outage")
      assert has_element?(view, "#database-outage-certificates tr", "Shop front")
      assert has_element?(view, "#database-outage-certificates tr", "Server certificate")

      {:ok, view, _html} = live(ctx.conn, "/database-outage")
      refute has_element?(view, "#database-outage-certificates")
    end

    test "says that the database is there", ctx do
      turn_on()
      {:ok, view, _html} = live(ctx.admin_conn, "/database-outage")
      assert has_element?(view, "#database-outage-online", "The database is online")
      refute has_element?(view, "#database-outage-access")
      refute has_element?(view, "#database-banner")
    end

    test "says that the database is read-only, and lets access be taken then too", ctx do
      turn_on()
      Agent.update(ctx.answers, fn _ -> {:ok, %{rows: [[true]]}} end)
      assert_eventually(fn -> assert DatabaseHealth.cannot_save?() end, timeout: 3_000)

      {:ok, view, _html} = live(ctx.admin_conn, "/database-outage")
      assert has_element?(view, "#database-outage-read-only")
      assert has_element?(view, "#database-banner", "read-only")
      assert has_element?(view, "#database-outage-access")
      refute has_element?(view, "#database-outage-works")

      # An ordinary page opens: it can be read.
      {:ok, view, _html} = live(ctx.conn, "/systems")
      refute has_element?(view, "#offline-notice")
      assert has_element?(view, "#database-banner", "read-only")
    end

    test "an administrator takes a user's access away", ctx do
      turn_on()
      go_offline(ctx)
      {:ok, view, _html} = live(ctx.admin_conn, "/database-outage")

      view |> form("#database-outage-search", %{"text" => "nobody at all"}) |> render_change()
      assert has_element?(view, "#database-outage-none")

      view |> form("#database-outage-search", %{"text" => "anna"}) |> render_change()
      row = "#access-user-#{ctx.user.id}"
      assert has_element?(view, row, "User")
      assert has_element?(view, "#{row} button[data-confirm*='at once on every node']", "Block")

      view |> element("#{row} button") |> render_click()
      assert has_element?(view, "#{row} [data-taken]", "Blocked by Ada")
      refute has_element?(view, "#{row} button")
      assert SignInCopy.user(ctx.user.id).disabled
    end

    test "nobody else does, whatever is sent", ctx do
      turn_on()
      go_offline(ctx)
      {:ok, view, _html} = live(ctx.conn, "/database-outage")

      render_hook(view, "search", %{"text" => "a"})
      refute has_element?(view, "#database-outage-found")

      render_hook(view, "take", %{"kind" => "user", "id" => ctx.admin.id})

      assert_push_event(view, "notification", %{
        message: "Only an administrator of the installation can do this"
      })

      refute SignInCopy.user(ctx.admin.id).disabled
    end
  end

  # Declared, so that a query is refused here too: the test's own connection
  # would answer it.
  describe "a page that was open says of what it cannot read" do
    setup do
      turn_on()
      :ok
    end

    defp declare do
      :ok = Declaration.declare("the test")
      assert_eventually(fn -> refute DatabaseHealth.readable?() end, timeout: 3_000)
    end

    defp withdraw do
      :ok = Declaration.withdraw("the test")
      assert_eventually(fn -> assert DatabaseHealth.readable?() end, timeout: 3_000)
    end

    test "a tenant's clients, and lists them when it is back", ctx do
      client = create_client(ctx.tenant)
      {:ok, view, _html} = live(ctx.admin_conn, "/tenants/#{ctx.tenant.id}")
      render_async(view, 5_000)
      declare()

      view |> element("#tenant-nav-clients") |> render_click()
      assert has_element?(view, "#tenant-section-clients [data-offline-part]")
      refute render(view) =~ "No clients created yet"

      withdraw()

      assert_eventually(
        fn -> assert has_element?(view, "#tenant-section-clients", client.username) end,
        timeout: 8_000
      )
    end

    test "a search, which finds nothing and does not say that there is nothing", ctx do
      {:ok, view, _html} = live(ctx.conn, "/search")
      render_async(view, 5_000)
      declare()

      render_hook(view, "search", %{})

      assert_push_event(view, "notification", %{
        message: "The database is offline. No data could be read."
      })

      refute render(view) =~ "No HTTP exchanges found"
      withdraw()
      assert_eventually(fn -> assert render(view) =~ "No HTTP exchanges found" end)
    end

    test "another tab, whose part says so until it is back", ctx do
      {:ok, view, _html} = live(ctx.conn, "/pipelines")
      render_async(view, 5_000)
      declare()
      view |> element("#pipelines-tabs-executions") |> render_click()
      assert has_element?(view, "[data-offline-part]")
      withdraw()

      assert_eventually(fn -> refute has_element?(view, "[data-offline-part]") end,
        timeout: 8_000
      )
    end

    test "a search that the outage cut short, which is made again", ctx do
      {:ok, view, _html} = live(ctx.conn, "/search")
      render_async(view, 5_000)
      tell = fn message -> send(view.pid, message) end

      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket.assigns.error_message, "Failed to load results. Please try again.")
      end)

      declare()
      tell.(:noop)
      assert_eventually(fn -> assert render(view) =~ "No data could be read" end)
      withdraw()

      assert_eventually(fn ->
        assert :sys.get_state(view.pid).socket.assigns.searched_at
      end)

      refute render(view) =~ "No data could be read"
    end

    test "a tenant's members, which are counted when it is back", ctx do
      {:ok, view, _html} = live(ctx.admin_conn, "/tenants/#{ctx.tenant.id}")
      render_async(view, 5_000)
      members = :sys.get_state(view.pid).socket.assigns.stats.member_count
      assert members > 0
      declare()

      # As a page that opens just as the database goes.
      send(view.pid, {:load_tenant_data, ctx.tenant, "overview"})
      render_async(view, 5_000)
      assert :sys.get_state(view.pid).socket.assigns.stats.member_count == members
      withdraw()
    end

    test "the figures of Metrics for another time range, and not those it has", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=metrics")
      render_async(view, 5_000)
      refute render(view) =~ "These figures wait for the database."
      declare()

      view
      |> element("#metrics-time-range-form")
      |> render_change(%{"time_range" => "1440"})

      assert_eventually(
        fn -> assert render(view) =~ "These figures wait for the database." end,
        timeout: 8_000
      )

      withdraw()

      assert_eventually(
        fn -> refute render(view) =~ "These figures wait for the database." end,
        timeout: 8_000
      )
    end

    test "the figures of Metrics", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=metrics")
      render_async(view, 5_000)
      declare()
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=metrics")
      assert render(view) =~ "These figures wait for the database."
      refute render(view) =~ "in this window yet"
    end
  end

  describe "Admin, Offline mode" do
    test "opens first, and the other sections say what is missing", ctx do
      turn_on()
      go_offline(ctx)
      watch_queries()
      {:ok, view, _html} = live(ctx.admin_conn, "/admin")
      assert has_element?(view, "#offline-mode-card")
      assert has_element?(view, "#admin-nav-offline_mode[aria-current='page']")
      assert queries_of(view.pid) == []

      {:ok, view, _html} = live(ctx.admin_conn, "/admin?admin_tab=users")
      assert has_element?(view, "#offline-notice")
      refute has_element?(view, "#offline-mode-card")
      assert queries_of(view.pid) == []
    end

    test "an open one says so of a section that is opened meanwhile", ctx do
      turn_on()
      {:ok, view, _html} = live(ctx.admin_conn, "/admin?admin_tab=offline_mode")
      go_offline(ctx)
      assert_eventually(fn -> assert has_element?(view, "#database-banner") end)
      assert has_element?(view, "#offline-mode-card")

      view |> element("#admin-nav-tenants") |> render_click()
      assert has_element?(view, "#offline-notice")
      refute has_element?(view, "#new-tenant")
      refute render(view) =~ "No tenants"

      come_back(ctx)
      assert_eventually(fn -> refute has_element?(view, "#offline-notice") end)
      assert_eventually(fn -> assert render(view) =~ ctx.tenant.name end)
      assert has_element?(view, "#new-tenant")

      # The one on screen keeps what it has read.
      go_offline(ctx)
      assert_eventually(fn -> assert has_element?(view, "#database-banner") end)
      assert render(view) =~ ctx.tenant.name
    end

    test "saves nothing, and says so", ctx do
      turn_on()
      go_offline(ctx)
      {:ok, view, _html} = live(ctx.admin_conn, "/admin?admin_tab=offline_mode")
      params = %{"offline_mode" => %{"enabled" => "true", "spool_max_gb" => "7"}}
      view |> form("#offline-mode-form", params) |> render_submit()
      assert_push_event(view, "notification", %{message: @nothing_changed})
      assert has_element?(view, "#offline-mode-size[value='7']")
    end

    test "declares the database offline and ends it", ctx do
      turn_on()
      {:ok, view, _html} = live(ctx.admin_conn, "/admin?admin_tab=offline_mode")
      assert has_element?(view, "#offline-mode-declare:not([disabled])")

      view |> element("#offline-mode-declare") |> render_click()
      assert has_element?(view, "#offline-mode-ask-no-stores")
      assert Declaration.current() == nil

      view |> element("#offline-mode-ask-cancel") |> render_click()
      refute has_element?(view, "#offline-mode-ask")
      assert Declaration.current() == nil

      view |> element("#offline-mode-declare") |> render_click()
      view |> element("#offline-mode-ask-declare") |> render_click()
      refute has_element?(view, "#offline-mode-ask")
      assert has_element?(view, "#offline-mode-declared", "Declared offline by Ada")
      assert DatabaseHealth.offline?()

      assert_eventually(fn ->
        assert has_element?(view, "#database-banner", "Ada declared the database offline")
      end)

      view |> element("#offline-mode-withdraw") |> render_click()
      assert has_element?(view, "#offline-mode-declare")
      assert Declaration.current() == nil
      assert_eventually(fn -> refute has_element?(view, "#database-banner") end)
    end

    test "says first which persistent stores stop or can only be read", ctx do
      turn_on()
      stores(ctx)
      {:ok, view, _html} = live(ctx.admin_conn, "/admin?admin_tab=offline_mode")
      view |> element("#offline-mode-declare") |> render_click()

      stops = "#offline-mode-ask-stores tr[data-store=locks][data-effect=stops]"
      assert has_element?(view, stops, ctx.tenant.name)
      assert has_element?(view, stops, "None found")
      reads = "#offline-mode-ask-stores tr[data-store=prices][data-effect=read_only]"
      assert has_element?(view, reads, "Price lookup")
      refute has_element?(view, "#offline-mode-ask-stores tr[data-store=counts]")
    end

    test "cannot declare with the mode off", ctx do
      {:ok, view, _html} = live(ctx.admin_conn, "/admin?admin_tab=offline_mode")
      assert has_element?(view, "#offline-mode-declare[disabled]")
      assert has_element?(view, "#offline-mode-declare-off")

      view |> with_target("#offline-mode-card") |> render_hook("declare", %{})
      assert_push_event(view, "notification", %{message: "Turn on Database offline mode first"})
      assert Declaration.current() == nil
    end

    test "one who is no longer an administrator cannot declare", ctx do
      turn_on()
      {:ok, view, _html} = live(ctx.admin_conn, "/admin?admin_tab=offline_mode")
      Ash.Seed.update!(ctx.admin, %{is_super_admin: false})

      view |> element("#offline-mode-declare") |> render_click()
      view |> element("#offline-mode-ask-declare") |> render_click()

      assert_push_event(view, "notification", %{
        message: "Only an administrator of the installation can do this"
      })

      assert Declaration.current() == nil
    end
  end
end
