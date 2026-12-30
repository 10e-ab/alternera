defmodule AlterneraWeb.WorkLiveTest do
  @moduledoc """
  The Work page's layout: its Requests and Tasks tabs, the filter panel
  kept in the address (search, whose, state, type, system, wanted by and
  due), and New request among the filter's actions.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Tasks

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    other = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, types} = Types.list(tenant.id, admin)
    integration = Enum.find(types, &(&1.default_key == "new_integration"))
    consumer = Enum.find(types, &(&1.default_key == "new_api_consumer"))

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      other: other,
      erp: erp,
      integration: integration,
      consumer: consumer
    }
  end

  defp request!(ctx, type, title, actor \\ nil, attrs \\ %{}) do
    actor = actor || ctx.admin

    {:ok, request} =
      Ash.create(Alternera.Intakes.Intake, %{intake_type_id: type.id, title: title},
        action: :start,
        actor: actor,
        tenant: ctx.tenant.id
      )

    if attrs == %{} do
      request
    else
      {:ok, request} = Submissions.save(request, actor, attrs)
      request
    end
  end

  defp submit!(request) do
    {:ok, request} =
      request
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :submitted)
      |> Ash.Changeset.force_change_attribute(:version, 1)
      |> Ash.update(authorize?: false)

    request
  end

  test "the title keeps Request types; New request sits in the filter's actions", ctx do
    {:ok, view, _html} = live(ctx.conn, "/work")
    assert has_element?(view, "#request-types[href='/requests/types']")
    assert has_element?(view, "#work-filters")
    assert has_element?(view, "#new-request[href='/requests/new']", "New request")
    assert has_element?(view, "#work-refresh")

    assert {:error, {:live_redirect, %{to: "/requests/new"}}} =
             view |> element("#new-request") |> render_click()
  end

  test "the tabs patch to the Tasks list and back, keeping the filter", ctx do
    {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone")
    assert has_element?(view, "#work-tabs button[aria-current=page]", "Requests")
    assert has_element?(view, "#work-requests")

    view |> element("#work-tabs button[phx-value-tab=tasks]") |> render_click()
    assert_patch(view, "/work?list=tasks&whose=everyone")
    assert has_element?(view, "#work-tabs button[aria-current=page]", "Tasks")
    refute has_element?(view, "#work-requests")
    assert has_element?(view, "#work-tasks")
    # Type does not apply to tasks.
    refute has_element?(view, "#work-filters select[name='filters[type]']")

    view |> element("#work-tabs button[phx-value-tab=requests]") |> render_click()
    assert_patch(view, "/work?whose=everyone")
    assert has_element?(view, "#work-filters select[name='filters[type]']")
  end

  test "search narrows the requests by their title and answers", ctx do
    orders = request!(ctx, ctx.integration, "Orders to the ERP")

    stock =
      request!(ctx, ctx.integration, "Stock levels", nil, %{
        answers: %{"business_purpose" => "The shop shows what is in the warehouse"}
      })

    {:ok, view, _html} = live(ctx.conn, "/work?q=warehouse")
    refute has_element?(view, "#request-row-#{orders.id}")
    assert has_element?(view, "#request-row-#{stock.id}")

    view |> element("#work-filters") |> render_change(%{"filters" => %{"q" => "orders"}})
    assert_patch(view, "/work?q=orders")
    assert has_element?(view, "#request-row-#{orders.id}")
    refute has_element?(view, "#request-row-#{stock.id}")

    view |> element("#work-filters") |> render_change(%{"filters" => %{"q" => "nothing like it"}})
    assert has_element?(view, "#work-empty", "No request matches the filter.")
  end

  test "whose keeps mine, everyone's or what waits for me", ctx do
    mine = request!(ctx, ctx.integration, "Mine, a draft")
    theirs = request!(ctx, ctx.integration, "Theirs, a draft", ctx.other)

    {:ok, view, _html} = live(ctx.conn, "/work")
    assert has_element?(view, "#request-row-#{mine.id}")
    refute has_element?(view, "#request-row-#{theirs.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone")
    assert has_element?(view, "#request-row-#{mine.id}")
    assert has_element?(view, "#request-row-#{theirs.id}")

    # Their draft waits for them, mine for me.
    {:ok, view, _html} = live(ctx.conn, "/work?whose=waiting")
    assert has_element?(view, "#request-row-#{mine.id}")
    refute has_element?(view, "#request-row-#{theirs.id}")
  end

  test "state, type and system narrow the requests", ctx do
    draft = request!(ctx, ctx.integration, "A draft")

    submitted =
      ctx
      |> request!(ctx.consumer, "A submitted one", nil, %{
        systems: [%{"id" => ctx.erp.id, "role" => "receives"}]
      })
      |> submit!()

    {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone&state=submitted")
    refute has_element?(view, "#request-row-#{draft.id}")
    assert has_element?(view, "#request-row-#{submitted.id}")
    assert has_element?(view, "#work-filters option[value=draft]")

    {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone&type=#{ctx.integration.id}")
    assert has_element?(view, "#request-row-#{draft.id}")
    refute has_element?(view, "#request-row-#{submitted.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone&system=#{ctx.erp.id}")
    refute has_element?(view, "#request-row-#{draft.id}")
    assert has_element?(view, "#request-row-#{submitted.id}")
    assert has_element?(view, "#work-filters option[value='#{ctx.erp.id}']", "ERP")
  end

  test "wanted by narrows the requests by their desired date", ctx do
    today = Date.utc_today()

    late =
      request!(ctx, ctx.integration, "Late", nil, %{
        answers: %{"desired_date" => Date.to_iso8601(Date.add(today, -3))}
      })

    soon =
      request!(ctx, ctx.integration, "Soon", nil, %{
        answers: %{"desired_date" => Date.to_iso8601(Date.add(today, 3))}
      })

    undated = request!(ctx, ctx.integration, "Undated")

    {:ok, view, _html} = live(ctx.conn, "/work?wanted=overdue")
    assert has_element?(view, "#request-row-#{late.id}")
    refute has_element?(view, "#request-row-#{soon.id}")
    refute has_element?(view, "#request-row-#{undated.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?wanted=week")
    refute has_element?(view, "#request-row-#{late.id}")
    assert has_element?(view, "#request-row-#{soon.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?wanted=none")
    assert has_element?(view, "#request-row-#{undated.id}")
    refute has_element?(view, "#request-row-#{soon.id}")
  end

  test "Clear empties the filter but keeps the tab", ctx do
    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&whose=everyone&q=key")
    view |> element("#work-filters button[phx-click=clear_filters]") |> render_click()
    assert_patch(view, "/work?list=tasks")
  end

  test "the Tasks tab narrows by search, whose, state, system and due", ctx do
    today = Date.utc_today()

    {:ok, mine} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Map the fields",
        system_id: ctx.erp.id,
        assignee_user_id: ctx.admin.id,
        due_on: Date.add(today, -1)
      })

    {:ok, theirs} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", assignee_user_id: ctx.other.id})

    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks")
    assert has_element?(view, "#task-#{mine.id}")
    refute has_element?(view, "#task-#{theirs.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&whose=everyone&q=key")
    refute has_element?(view, "#task-#{mine.id}")
    assert has_element?(view, "#task-#{theirs.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&whose=everyone&system=#{ctx.erp.id}")
    assert has_element?(view, "#task-#{mine.id}")
    refute has_element?(view, "#task-#{theirs.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&whose=everyone&wanted=overdue")
    assert has_element?(view, "#task-#{mine.id}")
    refute has_element?(view, "#task-#{theirs.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&whose=everyone&state=done")
    refute has_element?(view, "#task-#{mine.id}")
    assert has_element?(view, "#work-tasks-empty", "No task matches the filter.")
  end

  test "the page's name, sentence and title follow the tab", ctx do
    {:ok, view, _html} = live(ctx.conn, "/work")
    assert has_element?(view, "#page-title", "Requests")
    assert page_title(view) =~ "Requests"

    view |> element("#work-tabs button[phx-value-tab=tasks]") |> render_click()
    assert has_element?(view, "#page-title", "Tasks")
    assert has_element?(view, "#page-lede", "What there is to do")
    refute has_element?(view, "#page-lede", "What people have asked for")
    assert page_title(view) =~ "Tasks"
  end

  test "a tab switch drops a state and a type the other tab does not offer", ctx do
    request = request!(ctx, ctx.integration, "Orders to the ERP")

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Map it", assignee_user_id: ctx.admin.id})

    {:ok, view, _html} = live(ctx.conn, "/work?state=submitted&type=#{ctx.integration.id}")
    view |> element("#work-tabs button[phx-value-tab=tasks]") |> render_click()
    assert_patch(view, "/work?list=tasks")
    assert has_element?(view, "#task-#{task.id}")
    assert has_element?(view, "#work-filters button[phx-click=clear_filters][disabled]")

    view
    |> element("#work-filters")
    |> render_change(%{"filters" => %{"state" => "not_started"}})

    assert_patch(view, "/work?list=tasks&state=not_started")
    view |> element("#work-tabs button[phx-value-tab=requests]") |> render_click()
    assert_patch(view, "/work")
    assert has_element?(view, "#request-row-#{request.id}")

    # A link with a state of the other tab.
    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&state=submitted")
    assert has_element?(view, "#task-#{task.id}")
  end

  test "Enter in the search filters as typing does", ctx do
    orders = request!(ctx, ctx.integration, "Orders to the ERP")
    stock = request!(ctx, ctx.integration, "Stock levels")
    {:ok, view, _html} = live(ctx.conn, "/work")

    view |> form("#work-filters", %{"filters" => %{"q" => "stock"}}) |> render_submit()
    assert_patch(view, "/work?q=stock")
    assert has_element?(view, "#request-row-#{stock.id}")
    refute has_element?(view, "#request-row-#{orders.id}")
  end

  test "New request sits in the title bar; the table scrolls sideways", ctx do
    {:ok, view, _html} = live(ctx.conn, "/work")
    assert has_element?(view, ".overflow-x-auto > #work-requests")
    assert has_element?(view, "#new-request.alternera-btn-primary")
    refute has_element?(view, "#work-filters #new-request")
    assert has_element?(view, "#work-filters #work-refresh")
  end

  test "an error reading the tasks stays while the requests are read again", ctx do
    {:ok, view, _html} = live(ctx.conn, "/work")
    refute has_element?(view, "#work-load-error")

    # What a failed read of the tasks leaves (`load/1`).
    :sys.replace_state(view.pid, fn state ->
      %{state | socket: Phoenix.Component.assign(state.socket, :load_error, "Not read.")}
    end)

    view |> element("#work-filters") |> render_change(%{"filters" => %{"q" => "orders"}})
    assert has_element?(view, "#work-load-error", "Not read.")

    view |> element("#work-refresh") |> render_click()
    refute has_element?(view, "#work-load-error")
  end

  describe "the sidebar's quick filters" do
    defp quick(view, kind), do: element(view, "#work-quick-#{kind}")
    defp in_use?(view, kind), do: has_element?(view, "#work-quick-#{kind}[aria-pressed=true]")

    defp count?(view, kind, n),
      do: has_element?(view, "#work-quick-#{kind} .tabular-nums", "#{n}")

    test "Requests: waiting for me, open and overdue, counted within the other filters", ctx do
      late = %{answers: %{"desired_date" => Date.to_iso8601(Date.add(Date.utc_today(), -3))}}
      draft = request!(ctx, ctx.integration, "Orders to the ERP")
      theirs = ctx |> request!(ctx.integration, "Stock levels", ctx.other, late) |> submit!()
      request!(ctx, ctx.consumer, "A draft of theirs", ctx.other)

      {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone")
      assert in_use?(view, "all")
      assert has_element?(view, "#work-quick-all", "All requests")
      assert count?(view, "all", 3)
      assert count?(view, "waiting", 2)
      assert count?(view, "open", 3)
      assert count?(view, "overdue", 1)

      view |> quick("overdue") |> render_click()
      assert_patch(view, "/work?wanted=overdue&whose=everyone")
      assert in_use?(view, "overdue")
      assert has_element?(view, "#request-row-#{theirs.id}")
      refute has_element?(view, "#request-row-#{draft.id}")
      # What a pick leaves out still counts for the others.
      assert count?(view, "all", 3)

      view |> quick("waiting") |> render_click()
      assert_patch(view, "/work?whose=waiting")
      assert in_use?(view, "waiting")
      assert has_element?(view, "#request-row-#{draft.id}")

      # The panel's own filters narrow every count, and stay.
      {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone&q=stock")
      assert count?(view, "all", 1)
      view |> quick("open") |> render_click()
      assert_patch(view, "/work?q=stock&state=open&whose=everyone")
    end

    test "Tasks: open, overdue and waiting; a state none of them says marks none", ctx do
      add = fn title, attrs ->
        attrs = Map.merge(%{title: title, assignee_user_id: ctx.admin.id}, attrs)
        {:ok, task} = Tasks.add(ctx.tenant.id, ctx.admin, attrs)
        task
      end

      late = add.("Map the fields", %{due_on: Date.add(Date.utc_today(), -1)})
      other = add.("Get a key", %{})

      {:ok, view, _html} = live(ctx.conn, "/work?list=tasks")
      assert has_element?(view, "#work-quick-all", "All of mine")
      assert count?(view, "all", 2)
      assert count?(view, "open", 2)
      assert count?(view, "overdue", 1)
      assert has_element?(view, "#work-quick-waiting[disabled]")

      view |> quick("overdue") |> render_click()
      assert_patch(view, "/work?list=tasks&wanted=overdue")
      assert has_element?(view, "#task-#{late.id}")
      refute has_element?(view, "#task-#{other.id}")

      view |> quick("open") |> render_click()
      assert_patch(view, "/work?list=tasks&state=open")
      assert has_element?(view, "#task-#{other.id}")

      {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&state=working")
      refute has_element?(view, "#work-quick [aria-pressed=true]")
    end
  end
end
