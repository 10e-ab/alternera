defmodule AlterneraWeb.PeopleLiveTest do
  @moduledoc """
  The People list and a person's page (plan 072 phase 2): the list with its
  filters, adding a person, the person's sections and picks, their parts in
  systems, their login and mail, deleting; a system's owner and who to talk
  to; and a member who only reads.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin, erp: erp}
  end

  defp person!(ctx, name, attrs \\ %{}) do
    {:ok, person} = People.create(ctx.tenant.id, ctx.admin, Map.put(attrs, :name, name))
    person
  end

  defp reload(ctx, person) do
    {:ok, person} = People.get(ctx.tenant.id, ctx.admin, person.id)
    person
  end

  test "lists people, filters inside and outside, and finds by name", ctx do
    sam = person!(ctx, "Sam Cole", %{title: "Head of finance"})

    desk =
      person!(ctx, "Supplier desk", %{kind: :team, outside: true, organisation: "Weather Co"})

    {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)

    {:ok, view, _html} = live(ctx.conn, "/people")

    assert has_element?(view, "#person-row-#{sam.id}", "ERP: decides")
    assert has_element?(view, "#person-row-#{desk.id}", "Weather Co")

    clear = ~s(#people-filters button[phx-click="clear_filters"])
    assert has_element?(view, clear <> "[disabled]")

    view |> form("#people-filters", %{"filters" => %{"who" => "out"}}) |> render_change()
    assert_patch(view, "/people?who=out")
    refute has_element?(view, "#person-row-#{sam.id}")
    assert has_element?(view, "#person-row-#{desk.id}")
    refute has_element?(view, clear <> "[disabled]")

    view |> element(clear) |> render_click()
    assert_patch(view, "/people")

    view
    |> form("#people-filters", %{"filters" => %{"find" => "sam", "who" => "all"}})
    |> render_change()

    assert_patch(view, "/people?find=sam")
    assert has_element?(view, "#person-row-#{sam.id}")
    refute has_element?(view, "#person-row-#{desk.id}")

    # The search is in the address, and Enter keeps it.
    {:ok, view, _html} = live(ctx.conn, "/people?find=sam")
    refute has_element?(view, "#person-row-#{desk.id}")
    view |> form("#people-filters", %{"filters" => %{"find" => "desk"}}) |> render_submit()
    assert_patch(view, "/people?find=desk")
  end

  test "the tab strip shows People active, with the counts, and switches to Systems", ctx do
    person!(ctx, "Sam Cole")
    {:ok, view, _html} = live(ctx.conn, "/people")

    assert has_element?(view, "#systems-tabs .alternera-tab-active[phx-value-tab='/people']", "1")
    assert has_element?(view, "#systems-tabs [phx-value-tab='/systems']", "1")
    assert has_element?(view, "#systems-tabs [phx-value-tab='/quantum-readiness']")

    assert {:error, {:live_redirect, %{to: "/systems"}}} =
             view |> element("#systems-tabs [phx-value-tab='/systems']") |> render_click()
  end

  test "adds a person and opens their page", ctx do
    {:ok, view, _html} = live(ctx.conn, "/people")
    assert has_element?(view, "#people-empty")

    view |> element("#new-person") |> render_click()

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> form("#person-form", person: %{name: "Mia Ross", title: "Integration lead"})
             |> render_submit()

    {:ok, mia} = People.get(ctx.tenant.id, ctx.admin, "Mia Ross")
    assert to =~ "/people/#{mia.id}"
    assert mia.title == "Integration lead"
  end

  test "a person's page edits in place and gives parts in systems", ctx do
    sam = person!(ctx, "Sam Cole")
    {:ok, view, _html} = live(ctx.conn, "/people/#{sam.id}")

    assert has_element?(view, "#person-about")
    render_hook(view, "inline_save", %{"field" => "what_they_decide", "value" => "Payments."})
    render_hook(view, "inline_save", %{"field" => "hours", "value" => "9-17"})
    assert %{what_they_decide: "Payments.", hours: "9-17"} = reload(ctx, sam)

    render_hook(view, "pick", %{"field" => "outside", "value" => "true"})
    assert reload(ctx, sam).outside

    view |> element("#person-tabs button[phx-value-tab=roles]") |> render_click()

    view
    |> form("#role-form", role: %{system: ctx.erp.id, part: "decides"})
    |> render_submit()

    assert has_element?(view, "#role-#{ctx.erp.id}")
    render_hook(view, "pick_part", %{"field" => ctx.erp.id, "value" => "is_told"})
    assert [%{part: :is_told}] = reload(ctx, sam).roles

    render_hook(view, "pick_part", %{"field" => ctx.erp.id, "value" => "none"})
    assert [] = reload(ctx, sam).roles
  end

  test "a person's mail, login and deletion", ctx do
    sam = person!(ctx, "Sam Cole")
    {:ok, view, _html} = live(ctx.conn, "/people/#{sam.id}?tab=access")

    view |> form("#person-sent", mail: %{mail_conversation: "off"}) |> render_change()
    assert reload(ctx, sam).mail_conversation == :off
    view |> element("#person-sent-mail_reminder") |> render_click()
    refute reload(ctx, sam).mail_reminder

    view |> form("#link-user-form", user: ctx.admin.id) |> render_submit()
    assert reload(ctx, sam).user_id == ctx.admin.id
    assert has_element?(view, "#person-access", "Admin")

    view |> element("#unlink-user") |> render_click()
    assert is_nil(reload(ctx, sam).user_id)

    assert {:error, {:live_redirect, %{to: "/people"}}} =
             view |> element("#delete-person") |> render_click()

    assert {:ok, nil} = People.get(ctx.tenant.id, ctx.admin, sam.id)
  end

  test "a system's page shows its owner and who to talk to, and adds a person", ctx do
    sam = person!(ctx, "Sam Cole")
    {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)

    {:ok, view, _html} = live(ctx.conn, "/systems/#{ctx.erp.id}?tab=people")
    assert has_element?(view, "#system-owner", "Sam Cole")
    assert has_element?(view, "#system-tabs-people[aria-current=page]")
    assert has_element?(view, "#system-people", "Sam Cole")

    view |> element("#system-add-person") |> render_click()
    view |> form("#system-person-form", who: %{person: "new"}) |> render_change()

    view
    |> form("#system-person-form", who: %{person: "new", name: "Mia Ross", part: "looks_after"})
    |> render_submit()

    assert has_element?(view, "#system-people", "Mia Ross")
    {:ok, mia} = People.get(ctx.tenant.id, ctx.admin, "Mia Ross")
    assert [%{part: :looks_after}] = mia.roles
  end

  test "Who to talk to is marked until someone has a part, whatever admins are listed", ctx do
    ada = person!(ctx, "Ada Lind")
    {:ok, _} = People.update(ada, ctx.admin, %{user_id: ctx.admin.id})

    # The tenant admin is listed as building the integrations, but nobody
    # is named for the system yet.
    {:ok, view, _html} = live(ctx.conn, "/systems/#{ctx.erp.id}?tab=people")
    assert has_element?(view, "#system-people", "Ada Lind")
    assert has_element?(view, "#system-tabs-people .alternera-tab-mark[data-mark=missing]")

    sam = person!(ctx, "Sam Cole")
    {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)

    {:ok, view, _html} = live(ctx.conn, "/systems/#{ctx.erp.id}?tab=people")
    assert has_element?(view, "#system-tabs-people .alternera-tab-mark[data-mark=done]")
  end

  test "a member reads the pages and cannot change them", ctx do
    sam = person!(ctx, "Sam Cole")
    viewer = create_user()
    create_membership(viewer, ctx.tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), viewer)

    {:ok, view, _html} = live(conn, "/people")
    assert has_element?(view, "#person-row-#{sam.id}")
    refute has_element?(view, "#new-person")

    {:ok, view, _html} = live(conn, "/people/#{sam.id}")
    refute has_element?(view, "#delete-person")
    render_hook(view, "inline_save", %{"field" => "hours", "value" => "never"})
    render_hook(view, "pick_part", %{"field" => ctx.erp.id, "value" => "decides"})

    assert %{hours: nil, roles: []} = reload(ctx, sam)
  end
end
