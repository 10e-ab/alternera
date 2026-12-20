defmodule AlterneraWeb.RequestLiveTest do
  @moduledoc """
  Work and a request's page (plan 072 phase 3): starting a request from
  text and from an empty page, the page's tabs and what is missing, writing
  in place, the systems with their parts, flows and data rows, submitting,
  a tenant admin moving and assigning, the brief, the request types, and a
  member who did not ask and cannot change it.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTestRun
  alias AlterneraWeb.RequestLive.Components

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, shop} = Systems.create(tenant.id, admin, %{key: "shop", name: "Web shop"})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      erp: erp,
      shop: shop,
      type: type
    }
  end

  defp request!(ctx, title \\ "Orders to the ERP") do
    {:ok, request} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: ctx.type.id, title: title},
        action: :start,
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    request
  end

  defp reload(ctx, request) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    request
  end

  test "Work lists requests and finds them by their words", ctx do
    orders = request!(ctx, "Orders to the ERP")
    stock = request!(ctx, "Stock levels to the shop")

    {:ok, view, _html} = live(ctx.conn, "/work")
    assert has_element?(view, "#request-row-#{orders.id}", "Draft")
    assert has_element?(view, "#request-row-#{stock.id}")
    assert has_element?(view, "#request-types")

    view |> element("#work-find") |> render_change(%{"find" => "stock"})
    refute has_element?(view, "#request-row-#{orders.id}")
    assert has_element?(view, "#request-row-#{stock.id}")
  end

  test "Draft the request keeps the text and opens the page asking the assistant", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/new")
    assert has_element?(view, "#request-type-#{ctx.type.key}[aria-checked=true]")

    view |> element("#request-example") |> render_click()

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> form("#request-start-form") |> render_submit()

    assert to =~ "draft=1"
    [_, id] = Regex.run(~r{/requests/([^?]+)}, to)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, id)
    assert request.source_text =~ "manual order entry"
    assert request.title =~ "manual order entry"

    {:ok, view, _html} = live(ctx.conn, to)
    assert_push_event(view, "alternera:ask-assistant-now", %{text: text})
    assert text =~ id
    assert has_element?(view, "#request-drafted")

    view |> element("#request-tabs button[phx-value-tab=conversation]") |> render_click()
    assert has_element?(view, ".alternera-message", "manual order entry")
  end

  test "an empty text is refused and an empty page starts a plain draft", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/new")
    view |> form("#request-start-form", %{"text" => "  "}) |> render_submit()
    assert has_element?(view, "#request-start-error")

    assert {:error, {:live_redirect, %{to: "/requests/" <> _}}} =
             view |> element("#request-empty") |> render_click()
  end

  test "the page shows what is missing, saves in place and submits when nothing is", ctx do
    request = reload(ctx, request!(ctx))
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}")

    assert has_element?(view, "#submit-request[disabled]")
    assert has_element?(view, "#request-missing li", "Business purpose")
    assert has_element?(view, "#request-tabs .alternera-tab-mark[data-mark=missing]")

    render_hook(view, "inline_save", %{
      "field" => "description",
      "value" => "Paid orders become sales orders."
    })

    render_hook(view, "inline_save", %{
      "field" => "answer:business_purpose",
      "value" => "Stop typing orders."
    })

    request = reload(ctx, request)
    assert request.description == "Paid orders become sales orders."
    assert request.answers["business_purpose"] == "Stop typing orders."
    assert request.drafted_fields == []

    view |> element("#request-tabs button[phx-value-tab=systems]") |> render_click()

    view
    |> form("#request-add-system", system: %{id: ctx.shop.id, role: "sends"})
    |> render_submit()

    view
    |> form("#request-add-system", system: %{id: ctx.erp.id, role: "receives"})
    |> render_submit()

    assert has_element?(view, "#request-system-#{ctx.erp.id}", "Receives")
    assert has_element?(view, "#request-picture svg")

    render_hook(view, "pick_role", %{"field" => ctx.erp.id, "value" => "looked_up"})

    view
    |> form("#request-add-flow",
      flow: %{
        starts_when: "An order is paid",
        name: "Order to ERP",
        does: "Creates the sales order"
      }
    )
    |> render_submit()

    view
    |> form("#request-add-data",
      data: %{what: "Order", from: "Web shop", to: "ERP", sensitivity: "Personal data", note: ""}
    )
    |> render_submit()

    assert has_element?(view, "#request-flow-0", "Order to ERP")
    assert has_element?(view, "#request-data-0", "Personal data")

    request = reload(ctx, request)
    assert [%{"id" => _, "role" => "sends"}, %{"role" => "looked_up"}] = request.systems
    assert ctx.erp.id in request.system_ids

    view |> element("#request-tabs button[phx-value-tab=brief]") |> render_click()
    assert has_element?(view, "#request-brief-text-code", "Order to ERP")
    assert has_element?(view, "#request-brief-text-code", "## Unanswered")

    view |> element("#request-tabs button[phx-value-tab=technical]") |> render_click()
    answers = fill_required(request)
    view |> form("#request-answers", answers: answers) |> render_change()

    for %{"key" => key, "type" => "long_text"} <-
          Components.missing(reload(ctx, request)) do
      render_hook(view, "inline_save", %{"field" => "answer:" <> key, "value" => "Answered"})
    end

    assert Components.missing(reload(ctx, request)) == []

    refute has_element?(view, "#submit-request[disabled]")
    view |> element("#submit-request") |> render_click()
    assert %{status: :submitted} = reload(ctx, request)
  end

  test "after the submit a change goes into the draft change and is saved as version 2", ctx do
    request = submitted!(ctx)
    key = long_text_key(request)
    before = request.answers[key]

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=request")
    refute has_element?(view, "#change-bar")
    render_hook(view, "inline_save", %{"field" => "answer:" <> key, "value" => "Every 2 minutes"})

    # The saved version is unchanged; the editor sees the draft and the bar.
    assert reload(ctx, request).answers[key] == before
    assert has_element?(view, "#request-draft", "Draft change to version 1")
    assert has_element?(view, "#change-bar-count", "1 answer")
    assert has_element?(view, "#undo-#{key}")

    view |> element("#change-bar-keep") |> render_click()
    refute has_element?(view, "#change-bar")
    view |> element("#request-draft-open") |> render_click()

    view
    |> element("#change-bar")
    |> render_submit(%{"change" => %{"why" => "Anna asked on the call"}})

    request = reload(ctx, request)
    assert request.version == 2
    assert request.answers[key] == "Every 2 minutes"
    refute has_element?(view, "#change-bar")
    assert view |> element("#request-version") |> render() =~ "version 2"

    view |> element("#request-tabs button[phx-value-tab=changes]") |> render_click()
    assert has_element?(view, "#change-version-2", "Anna asked on the call")
    assert has_element?(view, "#change-version-1", "Submitted")
  end

  test "a change saved for a later day is coming until then, and can be withdrawn", ctx do
    request = submitted!(ctx)
    key = long_text_key(request)
    day = Date.add(Date.utc_today(), 30)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}")
    render_hook(view, "inline_save", %{"field" => "answer:" <> key, "value" => "Hourly"})

    view
    |> element("#change-bar")
    |> render_submit(%{
      "change" => %{
        "why" => "The ERP moves",
        "starts" => "true",
        "starts_on" => Date.to_iso8601(day)
      }
    })

    assert reload(ctx, request).version == 1
    view |> element("#request-tabs button[phx-value-tab=changes]") |> render_click()
    {:ok, %{coming: [coming]}} = Versions.list(reload(ctx, request), ctx.admin)
    assert has_element?(view, "#change-coming-#{coming.id}", "The ERP moves")

    view |> element("#change-coming-#{coming.id}-date") |> render_click()

    view
    |> element("#change-coming-#{coming.id} button[phx-click=withdraw_coming]")
    |> render_click()

    refute has_element?(view, "#change-coming-#{coming.id}")
  end

  test "a tenant admin moves a request, asks a question and assigns a builder", ctx do
    request = reload(ctx, request!(ctx))
    {:ok, request} = Submissions.save(request, ctx.admin, %{answers: fill_all(request)})
    {:ok, request} = Submissions.submit(request, ctx.admin, %{}, nil, nil)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}")
    view |> element("#request-move-approved") |> render_click()
    assert %{status: :approved} = reload(ctx, request)

    render_hook(view, "assign", %{"field" => "assignee", "value" => ctx.admin.id})
    assert reload(ctx, request).assignee_id == ctx.admin.id
    assert has_element?(view, "#request-builder", to_string(ctx.admin.email))

    view |> element("#request-tabs button[phx-value-tab=result]") |> render_click()
    assert has_element?(view, "#request-history", "Approved")
  end

  test "a member who did not ask reads the request and cannot change it", ctx do
    request = request!(ctx)
    viewer = create_user()
    create_membership(viewer, ctx.tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), viewer)

    {:ok, view, _html} = live(conn, "/work?whose=everyone")
    assert has_element?(view, "#request-row-#{request.id}")
    refute has_element?(view, "#request-types")

    {:ok, view, _html} = live(conn, "/requests/#{request.id}")
    refute has_element?(view, "#submit-request")
    refute has_element?(view, "#delete-request")
    render_hook(view, "inline_save", %{"field" => "title", "value" => "Mine now"})
    render_hook(view, "move", %{"to" => "approved"})

    assert %{title: "Orders to the ERP", status: :draft} = reload(ctx, request)

    assert {:error, {:live_redirect, %{to: "/work"}}} = live(conn, "/requests/types")
  end

  test "a tenant admin adds a question to a type as a new version", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/types/#{ctx.type.id}")
    assert has_element?(view, "#request-type-title-title", ctx.type.name)
    version = ctx.type.current_version

    view |> element("#add-request-field") |> render_click()
    view |> form("#request-type-fields") |> render_submit()

    {:ok, type} = Types.get(ctx.tenant.id, ctx.admin, ctx.type.id)
    assert type.current_version == version + 1
  end

  test "Hand over checks each line asked for and lists what was built with its tests", ctx do
    request = request!(ctx)

    {:ok, request} =
      Submissions.save(request, ctx.admin, %{
        answers: %{
          "business_purpose" => "Stop typing orders.",
          "what_should_happen" =>
            "- The web shop sends the order to Alternera\n\n2. A sales order is created"
        }
      })

    {:ok, request} =
      request
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :in_progress)
      |> Ash.update(authorize?: false)

    pipeline =
      PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders-to-erp"})

    {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, pipeline.id)

    [passing, failing, never_ran] =
      for name <- ["accepts a paid order", "answers with the number", "keeps the order"] do
        Ash.create!(
          PipelineTest,
          %{
            pipeline_id: pipeline.id,
            name: name,
            input: %{"method" => "POST", "url" => "http://shop.example/orders"}
          },
          authorize?: false,
          tenant: ctx.tenant.id
        )
      end

    run =
      Ash.create!(PipelineTestRun, %{trigger: :manual, scope: %{"all" => true}},
        authorize?: false,
        tenant: ctx.tenant.id
      )

    for {test, outcome} <- [{passing, :passed}, {failing, :failed}] do
      Ash.create!(
        PipelineTestResult,
        %{
          run_id: run.id,
          pipeline_test_id: test.id,
          pipeline_id: pipeline.id,
          outcome: outcome
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )
    end

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=handover")

    assert view |> element("#handover-asked-0") |> render() =~
             "The web shop sends the order to Alternera"

    assert view |> element("#handover-asked-1") |> render() =~ "A sales order is created"
    refute has_element?(view, "#handover-asked-2")
    assert view |> element("#handover-asked-0") |> render() =~ "Not checked"

    [link] = reload(ctx, request).links
    built = view |> element("#handover-built-#{link.id}") |> render()
    assert built =~ "orders-to-erp"
    assert built =~ "/pipelines/#{pipeline.id}/flow"
    assert built =~ "Live"

    tests = view |> element("#handover-built-tests") |> render()
    assert tests =~ "3 tests"
    assert tests =~ "Pipeline tests"
    assert tests =~ "1 passes, 1 fails, 1 not run yet"
    assert tests =~ "/pipelines/#{pipeline.id}/flow?pipeline_tab=tests"

    # The builder sets what checks each line: its tests, a note, a verdict.
    set_check(view, 0, "The web shop sends the order to Alternera", %{
      "test_ids" => ["", passing.id]
    })

    assert has_element?(view, "#handover-asked-0 td", ~s(Test "accepts a paid order"))
    assert has_element?(view, "#handover-asked-0-result.alternera-pill-sky", "Passes")

    set_check(view, 1, "A sales order is created", %{
      "test_ids" => ["", failing.id, never_ran.id],
      "note" => "Read by Anna on 10 Jan"
    })

    assert has_element?(
             view,
             "#handover-asked-1 td",
             ~s(Tests "answers with the number", "keeps the order"; Read by Anna on 10 Jan)
           )

    assert has_element?(view, "#handover-asked-1-result.alternera-pill-orange", "Fails")

    # A written verdict that falls short, with no failing test.
    set_check(view, 0, "The web shop sends the order to Alternera", %{
      "test_ids" => [""],
      "verdict" => "Not on Sundays 02 to 04",
      "holds" => "false"
    })

    assert has_element?(
             view,
             "#handover-asked-0-result.alternera-pill-orange",
             "Not on Sundays 02 to 04"
           )

    assert [%{"line" => "A sales order is created"}, %{"holds" => false}] =
             reload(ctx, request).checks
  end

  defp set_check(view, index, line, fields) do
    view |> element("#handover-asked-#{index}-edit") |> render_click()

    view
    |> element("#handover-asked-#{index}-form")
    |> render_submit(%{"check" => Map.merge(%{"line" => line, "holds" => "true"}, fields)})
  end

  test "Hand over says when nothing is built yet", ctx do
    {:ok, request} =
      ctx
      |> request!()
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :in_progress)
      |> Ash.update(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=handover")

    assert view |> element("#handover-asked") |> render() =~ "says nothing under"
    assert view |> element("#handover-built") |> render() =~ "Nothing yet."
    refute has_element?(view, "#handover-built-tests")
  end

  # Answers for the required questions not on The request tab.
  defp fill_required(request) do
    request
    |> Components.missing()
    |> Enum.reject(&(&1["type"] == "long_text"))
    |> Map.new(&{&1["key"], value_for(&1)})
  end

  defp submitted!(ctx) do
    request = reload(ctx, request!(ctx))
    {:ok, request} = Submissions.save(request, ctx.admin, %{answers: fill_all(request)})
    {:ok, request} = Submissions.submit(request, ctx.admin, %{}, nil, nil)
    reload(ctx, request)
  end

  defp long_text_key(request) do
    {:ok, version} = Submissions.version(request)
    %{"key" => key} = Enum.find(version.fields, &(&1["type"] == "long_text"))
    key
  end

  defp fill_all(request) do
    request
    |> Components.missing()
    |> Map.new(&{&1["key"], value_for(&1)})
  end

  defp value_for(%{"type" => type, "options" => [first | _]})
       when type in ~w(single_choice multiple_choice),
       do: if(type == "multiple_choice", do: [first], else: first)

  defp value_for(%{"type" => "yes_no"}), do: "true"
  defp value_for(%{"type" => "number"}), do: "10"
  defp value_for(%{"type" => "date"}), do: "2027-01-15"
  defp value_for(%{"type" => "url"}), do: "https://example.com"
  defp value_for(_field), do: "Answered"
end
