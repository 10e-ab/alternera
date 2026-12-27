defmodule AlterneraWeb.Tests.SavedRequestsTabTest do
  @moduledoc """
  The Tests page's Saved requests tab: what it lists, what a row opens, who
  may delete, and that it is there only with the tenant's Simulator on.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory
  alias Alternera.TenantFeatures
  alias Alternera.Testing.SavedRequest

  @path "/tests?tests_tab=saved_requests"
  @tab "button[phx-click='select_tab'][phx-value-tab='saved_requests']"
  @off "The simulator is turned off for this tenant."
  @gone "That saved request is gone."
  @notify_timeout 5_000

  setup %{conn: conn} do
    tenant = create_tenant()
    switch(tenant, true)
    set_feature_flag(:workbench_enabled, true)
    developer = MaskingFixtures.member(tenant, "developer")
    %{conn: log_in_user(conn, developer), tenant: tenant, developer: developer}
  end

  defp switch(tenant, on?),
    do: {:ok, _tenant} = TenantFeatures.put(tenant, :simulator, on?, %{system: true})

  defp save(tenant, attrs) do
    %{
      tenant_id: tenant.id,
      name: "New order",
      method: "POST",
      content: %{url: "https://api.example.com/orders?token=s3cr3t", headers: [], body: nil}
    }
    |> Map.merge(attrs)
    |> SavedRequest.create!(actor: %{system: true}, tenant: tenant.id)
  end

  defp stored(tenant), do: SavedRequest.list!(actor: %{system: true}, tenant: tenant.id)

  defp row(saved), do: "#saved-requests-table [data-row-id='#{saved.id}']"

  # An event as a client would push it by hand, whatever the page shows.
  defp forge(view, event, id),
    do: view |> with_target("#saved-requests-tab") |> render_click(event, %{"id" => id})

  defp open_tab(conn) do
    {:ok, view, _html} = live(conn, @path)
    view
  end

  defp assert_error(view, message),
    do:
      assert_push_event(
        view,
        "notification",
        %{type: "error", message: ^message},
        @notify_timeout
      )

  test "says there are none, and how to save one", %{conn: conn} do
    view = open_tab(conn)
    assert has_element?(view, @tab)
    assert has_element?(view, "#saved-requests-empty", "No saved requests")
    refute has_element?(view, "#saved-requests-table")
  end

  test "lists how each is sent, and never the URL", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Sign orders"})
    plain = save(ctx.tenant, %{name: "Plain"})

    prepared =
      save(ctx.tenant, %{
        name: "Signed",
        mode: :prepared,
        pipeline_id: pipeline.id,
        send_mode: :direct
      })

    none = save(ctx.tenant, %{name: "Orphan", mode: :prepared})
    view = open_tab(ctx.conn)

    assert has_element?(view, row(plain), "Plain")
    assert has_element?(view, "#saved-request-sent-as-#{plain.id}", "As recorded")
    assert has_element?(view, "#saved-request-way-#{plain.id}", "Through the proxy")

    assert has_element?(view, "#saved-request-sent-as-#{prepared.id}", "Prepared by Sign orders")
    assert has_element?(view, "#saved-request-way-#{prepared.id}", "Direct to upstream")

    assert has_element?(
             view,
             "#saved-request-sent-as-#{none.id}",
             "Prepared by a pipeline, none chosen"
           )

    refute has_element?(view, "#saved-requests-tab", "s3cr3t")
    refute has_element?(view, "#saved-requests-empty")
  end

  test "finds by name and by pipeline, and clears", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Sign orders"})
    plain = save(ctx.tenant, %{name: "Plain"})

    signed =
      save(ctx.tenant, %{name: "Other", mode: :prepared, pipeline_id: pipeline.id})

    view = open_tab(ctx.conn)
    form = element(view, "#saved-requests-filter-form")

    render_change(form, %{"find" => " PLAIN "})
    assert has_element?(view, row(plain))
    refute has_element?(view, row(signed))

    render_change(form, %{"find" => "sign ord"})
    refute has_element?(view, row(plain))
    assert has_element?(view, row(signed))

    view |> with_target("#saved-requests-tab") |> render_click("clear_filters", %{})
    assert has_element?(view, row(plain))
    assert has_element?(view, row(signed))
  end

  test "one saved, renamed or deleted since shows at once", ctx do
    view = open_tab(ctx.conn)
    _another_tenants = save(create_tenant(), %{name: "Elsewhere"})
    saved = save(ctx.tenant, %{})
    assert_eventually(fn -> assert has_element?(view, row(saved), "New order") end)

    renamed =
      SavedRequest.update!(saved, %{name: "Renamed"},
        actor: %{system: true},
        tenant: ctx.tenant.id
      )

    assert_eventually(fn -> assert has_element?(view, row(saved), "Renamed") end)
    :ok = SavedRequest.destroy(renamed, actor: %{system: true}, tenant: ctx.tenant.id)
    assert_eventually(fn -> refute has_element?(view, row(saved)) end)
  end

  test "a row and its menu open the request in Replay", ctx do
    saved = save(ctx.tenant, %{})
    item = "replay:saved:#{saved.id}"
    view = open_tab(ctx.conn)

    for selector <- [row(saved) <> " .main-row-content", "#saved-request-open-#{saved.id}"] do
      view |> element(selector) |> render_click()
      assert_push_event(view, "workbench:open", %{item: ^item}, @notify_timeout)
    end
  end

  test "with the Workbench off a row opens the tab's own Replay dialog", ctx do
    set_feature_flag(:workbench_enabled, false)
    saved = save(ctx.tenant, %{})
    view = open_tab(ctx.conn)
    refute has_element?(view, "#saved-requests-replay-modal-form")

    view |> element(row(saved) <> " .main-row-content") |> render_click()
    assert has_element?(view, "#saved-requests-replay-modal-form")
  end

  test "a developer deletes one, told what goes with it", ctx do
    saved = save(ctx.tenant, %{})
    kept = save(ctx.tenant, %{name: "Kept"})
    view = open_tab(ctx.conn)

    assert has_element?(
             view,
             "#saved-request-delete-#{saved.id}[data-confirm*='credentials it holds are deleted']"
           )

    view |> element("#saved-request-delete-#{saved.id}") |> render_click()
    refute has_element?(view, row(saved))
    assert has_element?(view, row(kept))
    assert Enum.map(stored(ctx.tenant), & &1.id) == [kept.id]
  end

  test "a log_viewer has no tab, and its address shows the tests", ctx do
    save(ctx.tenant, %{})
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = open_tab(log_in_user(build_conn(), viewer))

    refute has_element?(view, @tab)
    refute has_element?(view, "#saved-requests-tab")
    assert has_element?(view, "button.alternera-tab-active[phx-value-tab='mocks_spies']")
  end

  test "who became a log_viewer under an open tab opens and deletes nothing", ctx do
    saved = save(ctx.tenant, %{})
    view = open_tab(ctx.conn)
    MaskingFixtures.set_role_unannounced(ctx.developer, ctx.tenant, "log_viewer")

    forge(view, "delete_saved_request", saved.id)
    assert_error(view, "You don't have permission to delete a saved request")
    forge(view, "open_saved_request", saved.id)
    assert_error(view, "You don't have permission to open a saved request")
    refute_push_event(view, "workbench:open", %{})

    refute has_element?(view, "#saved-request-delete-#{saved.id}")
    assert [_kept] = stored(ctx.tenant)
  end

  test "another tenant's request is not listed, opened or deleted", ctx do
    other = create_tenant()
    foreign = save(other, %{name: "Foreign"})
    view = open_tab(ctx.conn)
    assert has_element?(view, "#saved-requests-empty")

    for id <- [foreign.id, "not-an-id"],
        event <- ["open_saved_request", "delete_saved_request"] do
      forge(view, event, id)
      assert_error(view, @gone)
    end

    refute_push_event(view, "workbench:open", %{})
    assert [_kept] = stored(other)
  end

  describe "with the Simulator off" do
    test "there is no tab, and its address shows the tests", ctx do
      save(ctx.tenant, %{})
      switch(ctx.tenant, false)
      view = open_tab(ctx.conn)

      refute has_element?(view, @tab)
      refute has_element?(view, "#saved-requests-tab")
      assert has_element?(view, "button.alternera-tab-active[phx-value-tab='mocks_spies']")
    end

    test "a tenant that never switched it on has no tab", _ctx do
      tenant = create_tenant()
      developer = MaskingFixtures.member(tenant, "developer")
      view = open_tab(log_in_user(build_conn(), developer))
      refute has_element?(view, @tab)
      refute has_element?(view, "#saved-requests-tab")
    end

    test "an open tab refuses to open and delete, and nothing is deleted", ctx do
      saved = save(ctx.tenant, %{})
      view = open_tab(ctx.conn)
      switch(ctx.tenant, false)

      forge(view, "delete_saved_request", saved.id)
      assert_error(view, @off)
      forge(view, "open_saved_request", saved.id)
      assert_error(view, @off)
      refute_push_event(view, "workbench:open", %{})
      assert [_kept] = stored(ctx.tenant)

      # The page looks again a moment after the switch (`FeatureGate`).
      send(view.pid, {AlterneraWeb.FeatureGate, :look_again})
      assert has_element?(view, "#saved-requests-turned-off")
      refute has_element?(view, "#saved-requests-table")
      refute has_element?(view, @tab)

      switch(ctx.tenant, true)
      send(view.pid, {AlterneraWeb.FeatureGate, :look_again})
      assert has_element?(view, row(saved))
    end
  end
end
