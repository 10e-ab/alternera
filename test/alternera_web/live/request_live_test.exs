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
  alias Alternera.Work.Tasks
  alias AlterneraWeb.GuestLive.Scope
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

    view |> element("#work-filters") |> render_change(%{"filters" => %{"q" => "stock"}})
    assert_patch(view, "/work?q=stock")
    refute has_element?(view, "#request-row-#{orders.id}")
    assert has_element?(view, "#request-row-#{stock.id}")
  end

  test "a request's title is its first line as it reads, without Markdown marks", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/new")

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> form("#request-start-form", %{text: "## Orders into the **ERP**\n\nEvery night."})
             |> render_submit()

    [_, id] = Regex.run(~r{/requests/([^?]+)}, to)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, id)
    assert request.title == "Orders into the ERP"
    assert request.source_text =~ "## Orders"

    # The guest's ask makes its title the same way.
    assert Scope.title_of("# Orders **now**. And more") == "Orders now."
  end

  test "Draft the request keeps the text and opens the page asking the assistant", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/new")
    assert has_element?(view, "#request-type-#{ctx.type.key}[aria-checked=true]")

    # The box is the Markdown editor; the example goes into it.
    assert has_element?(view, "#request-text[data-composer] textarea[name=text]")
    view |> element("#request-example") |> render_click()
    assert_push_event(view, "prose-reset", %{id: "request-text", value: example})
    assert example =~ "manual order entry"

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> form("#request-start-form", %{text: example}) |> render_submit()

    assert to =~ "draft=1"
    [_, id] = Regex.run(~r{/requests/([^?]+)}, to)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, id)
    assert request.source_text =~ "manual order entry"
    assert request.title =~ "manual order entry"

    {:ok, view, _html} = live(ctx.conn, to)
    assert_push_event(view, "alternera:ask-assistant-now", %{text: text})
    assert text =~ id
    refute has_element?(view, "#request-drafted")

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

  test "what the assistant wrote is not marked as its own", ctx do
    {:ok, request} =
      request!(ctx)
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:answers, %{
        "business_purpose" => "Stop typing orders."
      })
      |> Ash.Changeset.force_change_attribute(:drafted_fields, ["business_purpose"])
      |> Ash.update(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=request")
    assert has_element?(view, "#request-answer-business_purpose")
    refute has_element?(view, "#request-prose-business_purpose .alternera-drafted")
    refute has_element?(view, ".alternera-drafted-tag")
  end

  test "the page shows what is missing, saves in place and submits when nothing is", ctx do
    request = reload(ctx, request!(ctx))
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=request")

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

    # A long answer is Markdown: stored as written, shown rendered.
    render_hook(view, "inline_save", %{
      "field" => "answer:business_purpose",
      "value" => "Stop **typing** orders:\n\n- web shop\n- phone"
    })

    assert reload(ctx, request).answers["business_purpose"] ==
             "Stop **typing** orders:\n\n- web shop\n- phone"

    assert has_element?(view, "#request-answer-business_purpose-shown strong", "typing")
    assert has_element?(view, "#request-answer-business_purpose-shown li", "phone")

    assert has_element?(
             view,
             "#request-answer-business_purpose[data-field='answer:business_purpose']"
           )

    view |> element("#request-tabs button[phx-value-tab=systems]") |> render_click()

    # A system is picked by its name, typed with suggestions: a name no
    # system has is refused in the open dialog.
    view |> element("#add-system") |> render_click()
    assert has_element?(view, "input#request-add-system-system[name='system[name]']")
    refute has_element?(view, "#request-add-system-form select")

    view
    |> form("#request-add-system-form", system: %{name: "Nowhere", role: "sends"})
    |> render_submit()

    assert has_element?(
             view,
             "#request-add-system-error",
             "No system that can be added is named Nowhere."
           )

    assert reload(ctx, request).systems == []

    view
    |> form("#request-add-system-form", system: %{name: ctx.shop.name, role: "sends"})
    |> render_submit()

    refute has_element?(view, "#request-add-system-form")

    # The name is matched whole, in any case and trimmed.
    view |> element("#add-system") |> render_click()

    view
    |> form("#request-add-system-form",
      system: %{name: "  #{String.upcase(ctx.erp.name)} ", role: "receives"}
    )
    |> render_submit()

    # What the request has is not offered again.
    view |> element("#add-system") |> render_click()

    view
    |> form("#request-add-system-form", system: %{name: ctx.erp.name, role: "sends"})
    |> render_submit()

    assert has_element?(view, "#request-add-system-error", "No system that can be added")
    view |> element("#request-add-system button", "Cancel") |> render_click()

    assert has_element?(view, "#request-system-#{ctx.erp.id}", "Receives")
    assert has_element?(view, "#request-picture svg")
    # The picture as Mermaid text, behind its button: the text itself, not
    # the template's placeholder.
    assert has_element?(view, "#request-picture-mermaid", "flowchart LR")

    # The part is changed in the system's form, not on the card.
    refute has_element?(view, "#request-role-#{ctx.erp.id} button")
    view |> element("#edit-system-#{ctx.erp.id}") |> render_click()
    view |> form("#request-add-system-form", system: %{role: "looked_up"}) |> render_submit()

    # A flow with no name is refused, and the modal stays open with the
    # reason; one that is saved closes it.
    view |> element("#add-flow") |> render_click()

    view
    |> form("#request-add-flow-form", flow: %{starts_when: "An order is paid", name: ""})
    |> render_submit()

    assert has_element?(view, "#request-add-flow-error", "Give the flow a name.")

    view
    |> form("#request-add-flow-form",
      flow: %{
        starts_when: "An order is paid",
        name: "Order to ERP",
        does: "Creates the sales order"
      }
    )
    |> render_submit()

    view |> element("#add-data") |> render_click()

    view
    |> form("#request-add-data-form",
      data: %{what: "Order", from: "Web shop", to: "ERP", sensitivity: "Personal data", note: ""}
    )
    |> render_submit()

    refute has_element?(view, "#request-add-flow")
    refute has_element?(view, "#request-add-data")
    assert has_element?(view, "#request-flow-0", "Order to ERP")
    # Its name opens its details: the path's systems, linked to their pages.
    assert has_element?(view, "#request-flow-0-details.hidden")
    assert has_element?(view, "#request-flow-0-toggle[aria-controls='request-flow-0-details']")
    assert has_element?(view, "#request-flow-0-details-list a[href*='/systems/']")
    assert has_element?(view, "#request-data-0", "Personal data")

    # Editing a flow, a data row and a system's part opens the add modal
    # with the row in it; a save puts it back in its place. No known
    # caller: the path says so and the flow keeps the mark.
    view |> element("#request-flow-0-edit") |> render_click()
    assert has_element?(view, "#request-add-flow-name[value='Order to ERP']")

    view
    |> form("#request-add-flow-form", flow: %{from: "unknown", does: "Creates the order"})
    |> render_submit()

    refute has_element?(view, "#request-add-flow")

    assert [%{"name" => "Order to ERP", "does" => "Creates the order"}] =
             reload(ctx, request).flows

    view |> element("#request-data-0-edit") |> render_click()
    view |> form("#request-add-data-form", data: %{note: "Only the name"}) |> render_submit()
    assert [%{"what" => "Order", "note" => "Only the name"}] = reload(ctx, request).data_rows

    view |> element("#edit-system-#{ctx.erp.id}") |> render_click()
    view |> form("#request-add-system-form", system: %{role: "receives"}) |> render_submit()

    assert Enum.find(reload(ctx, request).systems, &(&1["id"] == ctx.erp.id))["role"] ==
             "receives"

    assert has_element?(view, "#request-flow-0-words", "No known caller")
    assert [%{"no_caller" => "true", "from" => []}] = reload(ctx, request).flows

    # A click on a box selects it, as on the Systems map, instead of
    # opening the system; a second click lets go.
    erp = ~s(#request-picture [aria-label="Select #{ctx.erp.name}"])
    view |> element(erp) |> render_click()
    assert has_element?(view, "#request-picture-selection-receives-flow-0", "Order to ERP")
    assert has_element?(view, "#request-picture-selection-open")
    view |> element(erp) |> render_click()
    refute has_element?(view, "#request-picture-selection")

    # Escape on the focused box lets go too: the box's own key binding
    # would otherwise keep it from the page's Escape.
    view |> element(erp) |> render_click()
    view |> element(erp) |> render_keydown(%{"key" => "Escape"})
    refute has_element?(view, "#request-picture-selection")

    request = reload(ctx, request)
    assert [%{"id" => _, "role" => "sends"}, %{"role" => "receives"}] = request.systems
    assert ctx.erp.id in request.system_ids

    view |> element("#request-tabs button[phx-value-tab=brief]") |> render_click()
    assert has_element?(view, "#request-brief-text-code", "Order to ERP")
    assert has_element?(view, "#request-brief-text-code", "## Unanswered")

    # Each answer is on the tab its section names: Requesting team on The
    # request, Direction on Landscape, Format and protocol on
    # Technical details, and Error handling, a long one, written there too.
    for {tab, form} <- [
          {"request", "#request-answers-request"},
          {"systems", "#request-answers-systems"},
          {"technical", "#request-answers"}
        ] do
      view |> element("#request-tabs button[phx-value-tab=#{tab}]") |> render_click()
      answers = fill_required(request, tab)
      if answers != %{}, do: view |> form(form, answers: answers) |> render_change()
    end

    view |> element("#request-tabs button[phx-value-tab=technical]") |> render_click()
    assert has_element?(view, "#request-field-format_protocol")
    assert has_element?(view, "#request-prose-error_handling")
    refute has_element?(view, "#request-field-requesting_team")
    view |> element("#request-tabs button[phx-value-tab=request]") |> render_click()
    assert has_element?(view, "#request-field-requesting_team")
    refute has_element?(view, "#request-prose-error_handling")

    for %{"key" => key, "type" => "long_text"} <-
          Components.missing(reload(ctx, request)) do
      render_hook(view, "inline_save", %{"field" => "answer:" <> key, "value" => "Answered"})
    end

    assert Components.missing(reload(ctx, request)) == []
    # Nothing missing: no tab has a mark.
    refute has_element?(view, "#request-tabs .alternera-tab-mark")

    refute has_element?(view, "#submit-request[disabled]")
    view |> element("#submit-request") |> render_click()
    assert %{status: :submitted} = reload(ctx, request)
  end

  test "after the submit a change is written at once and kept on the Changes tab", ctx do
    request = submitted!(ctx)
    key = long_text_key(request)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=request")
    refute has_element?(view, "#change-bar")
    render_hook(view, "inline_save", %{"field" => "answer:" <> key, "value" => "Every 2 minutes"})

    request = reload(ctx, request)
    assert request.version == 2
    assert request.answers[key] == "Every 2 minutes"
    assert has_element?(view, "#mark-#{key}", "Changed")
    # Never built: no version number anywhere.
    refute has_element?(view, "#request-version")
    refute has_element?(view, "#request-versions-now", "No changes since it was submitted")

    # A second edit by the same person moments later folds into the same entry.
    render_hook(view, "inline_save", %{"field" => "answer:" <> key, "value" => "Every 5 minutes"})
    request = reload(ctx, request)
    assert request.version == 2
    assert request.answers[key] == "Every 5 minutes"

    view |> element("#request-tabs button[phx-value-tab=changes]") |> render_click()
    assert has_element?(view, "#change-version-2", "Every 5 minutes")
    refute has_element?(view, "#change-version-3")
    # Never built and no yes: All is no choice, so there is no filter.
    refute has_element?(view, "#changes-filter")

    # Side by side by default: Before and After, the old line next to the new one.
    assert has_element?(view, "#changes-view-side[aria-checked=true]")
    assert has_element?(view, "#change-version-2-#{key} .alternera-change-side-head", "Before")
    assert has_element?(view, "#change-version-2-#{key} [data-new=true]", "Every 5 minutes")
    view |> element("#changes-view-inline") |> render_click()
    refute has_element?(view, "#change-version-2 .alternera-change-side")
    view |> element("#changes-view-side") |> render_click()
    assert has_element?(view, "#change-version-2 .alternera-change-side")
  end

  test "an add_system event without a part keeps the dialog open and says so", ctx do
    request = request!(ctx)
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=systems")
    view |> element("#add-system") |> render_click()

    # The dialog always sends a part; a hand-made event may not.
    for params <- [%{"system" => %{"name" => ctx.shop.name}}, %{}] do
      render_hook(view, "add_system", params)
      assert has_element?(view, "#request-add-system-error", "Pick the part it plays.")
      assert has_element?(view, "#request-add-system-form")
    end

    assert reload(ctx, request).systems == []
  end

  test "a system removed since it was added has no page to open from the picture", ctx do
    {:ok, request} =
      Submissions.save(request!(ctx), ctx.admin, %{
        systems: [
          %{"id" => ctx.shop.id, "role" => "sends"},
          %{"id" => ctx.erp.id, "role" => "receives"}
        ]
      })

    :ok = Systems.delete(ctx.erp, ctx.admin)
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=systems")

    view |> element(~s(#request-picture [aria-label="Select #{ctx.shop.name}"])) |> render_click()
    assert has_element?(view, "#request-picture-selection-open[href='/systems/#{ctx.shop.id}']")
    refute has_element?(view, "#request-picture-selection-removed")

    view |> element(~s(#request-picture [aria-label="Select Removed system"])) |> render_click()
    assert has_element?(view, "#request-picture-selection", "Removed system")
    refute has_element?(view, "#request-picture-selection-open")

    assert has_element?(
             view,
             "#request-picture-selection-removed",
             "The system has been removed since it was linked."
           )
  end

  test "a flow names where it starts and goes, passes a system in between, and is built once linked",
       ctx do
    {:ok, queue} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "queue", name: "Order queue"})
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders-to-erp"})

    {:ok, request} =
      Submissions.save(request!(ctx), ctx.admin, %{
        systems: [
          %{"id" => ctx.shop.id, "role" => "sends"},
          %{"id" => queue.id, "role" => "between"},
          %{"id" => ctx.erp.id, "role" => "receives"}
        ],
        # Written before flows had ends: drawn from every sender to every
        # system on the far side, as before.
        flows: [%{"name" => "Old flow"}]
      })

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=systems")
    assert has_element?(view, "#request-system-#{queue.id}", "In between")
    assert has_element?(view, "#request-flow-0-edit[aria-label='Edit the flow Old flow']")
    assert has_element?(view, "#request-picture svg[aria-label$='1 flow planned']")

    view |> element("#add-flow") |> render_click()

    view
    |> form("#request-add-flow-form",
      flow: %{
        name: "Order batch",
        from: ctx.shop.id,
        comes_through: queue.id,
        goes_through: "",
        to: ctx.erp.id,
        pipeline_id: ""
      }
    )
    |> render_submit()

    request = reload(ctx, request)

    assert [_old, %{"name" => "Order batch", "from" => [shop], "to" => [erp]} = batch] =
             request.flows

    assert {shop, batch["comes_through"], erp} == {ctx.shop.id, queue.id, ctx.erp.id}
    refute Map.has_key?(batch, "pipeline_id")
    refute Map.has_key?(batch, "goes_through")
    assert has_element?(view, "#request-flow-1", "New")
    assert has_element?(view, "#request-picture title", "Order queue")
    assert has_element?(view, "#request-picture svg[aria-label$='2 flows planned']")
    refute has_element?(view, "#request-picture .alternera-picture-legend", "Built")

    # The same queue on the way out, set in the flow's edit modal: the
    # flow now passes it on both sides of Alternera, and keeps the rest.
    edit_flow = fn changes ->
      view |> element("#request-flow-1-edit") |> render_click()
      view |> form("#request-add-flow-form", flow: changes) |> render_submit()
    end

    edit_flow.(%{goes_through: queue.id})

    assert %{"goes_through" => goes, "name" => "Order batch"} =
             reload(ctx, request).flows |> Enum.at(1)

    assert goes == queue.id
    assert has_element?(view, "#request-flow-1-words", "Order queue")

    edit_flow.(%{pipeline_id: pipeline.name})

    assert reload(ctx, request).flows |> Enum.at(1) |> Map.get("pipeline_id") ==
             to_string(pipeline.id)

    assert has_element?(view, "#request-flow-1", "Built")
    # The pipeline is a link: a Workbench tab, or its flow page without.
    assert has_element?(
             view,
             "#request-flow-1-pipeline[data-workbench-open='pipeline-flow:#{pipeline.id}'][href*='/pipelines/#{pipeline.id}/flow']",
             "orders-to-erp"
           )

    assert has_element?(view, "#request-picture svg[aria-label$='1 built, 1 planned']")
    assert has_element?(view, "#request-picture .alternera-picture-legend", "Built")
    assert has_element?(view, "#request-picture .alternera-picture-legend", "Planned")

    # Every sender again: the key is taken out. Alternera itself: an
    # empty list.
    edit_flow.(%{from: ""})
    refute reload(ctx, request).flows |> Enum.at(1) |> Map.has_key?("from")
    edit_flow.(%{from: "none"})
    assert reload(ctx, request).flows |> Enum.at(1) |> Map.get("from") == []

    # The system the flow goes to leaves the request: the flow keeps naming
    # it, is not drawn to it, and says so.
    view |> element("#remove-system-#{ctx.erp.id}") |> render_click()
    assert has_element?(view, "#request-flow-1-off", "no longer in this request")

    view |> element("#request-tabs button[phx-value-tab=brief]") |> render_click()
    assert has_element?(view, "#request-brief-text-code", "Order batch")
    assert has_element?(view, "#request-brief-text-code", "Order queue")
  end

  test "the builder's flow table adds and links flows the same way", ctx do
    {:ok, request} =
      Submissions.save(request!(ctx), ctx.admin, %{
        systems: [
          %{"id" => ctx.shop.id, "role" => "sends"},
          %{"id" => ctx.erp.id, "role" => "receives"}
        ]
      })

    # The builder's tabs open once the request is being built.
    {:ok, request} =
      request
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :in_progress)
      |> Ash.update(authorize?: false)

    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "orders-to-erp"})
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=scope")

    # The picture zooms and goes fullscreen in the browser: its controls are there.
    for control <- ~w(zoom-out zoom-actual zoom-in zoom-fit fullscreen) do
      assert has_element?(view, "#scope-picture-#{control}")
    end

    view |> element("#scope-add-flow-button") |> render_click()

    view
    |> form("#scope-add-flow-form",
      flow: %{name: "Order to ERP", from: ctx.shop.id, to: ctx.erp.id, pipeline_id: ""}
    )
    |> render_submit()

    assert [%{"from" => [_], "to" => [_]}] = reload(ctx, request).flows
    assert has_element?(view, "#scope-flow-0", "New")

    # The pipeline is picked by its name in the flow's edit modal; a name
    # that names no pipeline is refused and the modal stays open.
    view |> element("#scope-flow-0-edit") |> render_click()

    view
    |> form("#scope-add-flow-form", flow: %{pipeline_id: "orders-to"})
    |> render_submit()

    assert has_element?(view, "#scope-add-flow-error", "No pipeline is named orders-to.")
    assert has_element?(view, "#scope-flow-0", "New")

    view
    |> form("#scope-add-flow-form", flow: %{pipeline_id: pipeline.name})
    |> render_submit()

    assert [%{"pipeline_id" => pipeline_id}] = reload(ctx, request).flows
    assert pipeline_id == to_string(pipeline.id)
    assert has_element?(view, "#scope-flow-0", "Built")
    assert has_element?(view, "#scope-picture svg[aria-label$='1 flow built']")
  end

  test "after the submit the builder's flow table writes each change at once", ctx do
    {:ok, request} =
      submitted!(ctx)
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :in_progress)
      |> Ash.Changeset.force_change_attribute(:flows, [%{"name" => "Orders"}])
      |> Ash.update(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=scope")

    # Each change is written as it is made, and the table shows the
    # request as it stands.
    view |> element("#scope-add-flow-button") |> render_click()

    view
    |> form("#scope-add-flow-form", flow: %{name: "Invoices", from: "", to: "", pipeline_id: ""})
    |> render_submit()

    view |> element("#scope-flow-0 button[phx-click=plan_remove_flow]") |> render_click()

    assert [%{"name" => "Invoices"}] = reload(ctx, request).flows
    assert has_element?(view, "#scope-flow-0", "Invoices")
    refute has_element?(view, "#scope-flow-1")
  end

  test "a change planned for a later day is coming until then, and can be withdrawn", ctx do
    request = submitted!(ctx)
    key = long_text_key(request)
    day = Date.add(Date.utc_today(), 30)

    {:ok, %{coming: _}} =
      Versions.write(request, ctx.admin, %{key => "Hourly"},
        why: "The ERP moves",
        starts_on: day
      )

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=request")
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

  test "a developer moves, assigns and deletes a request someone else asked for", ctx do
    request = submitted!(ctx)

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", intake_id: request.id})

    {:ok, comment} = Tasks.comment(task, ctx.admin, "Ready?")

    developer = create_user()
    create_membership(developer, ctx.tenant, "developer")

    developer =
      Ash.update!(developer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), developer)

    # Nobody builds it yet, so it waits for a developer as for an admin.
    {:ok, view, _html} = live(conn, "/work")
    assert has_element?(view, "#request-row-#{request.id}")
    assert has_element?(view, "#request-types")

    {:ok, view, _html} = live(conn, "/requests/#{request.id}")
    assert has_element?(view, "#request-approve")
    assert has_element?(view, "#request-assignee")
    assert has_element?(view, "#delete-request")

    render_hook(view, "inline_save", %{"field" => "title", "value" => "Orders, all of them"})
    render_hook(view, "assign", %{"field" => "assignee", "value" => developer.id})
    view |> element("#request-move-approved") |> render_click()

    assert %{title: "Orders, all of them", status: :approved, assignee_id: assignee} =
             reload(ctx, request)

    assert assignee == developer.id

    # The Tasks section is theirs to open; deleting what someone else said
    # stays the tenant admin's.
    {:ok, view, _html} = live(conn, "/requests/#{request.id}?tab=conversation")
    assert has_element?(view, "a#message-task-#{comment.id}", "On task: Get a key")
    refute has_element?(view, "#delete-message-#{comment.id}")

    {:ok, view, _html} = live(conn, "/requests/#{request.id}")
    view |> element("#delete-request") |> render_click()
    assert_redirect(view, "/work")
    assert {:ok, nil} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
  end

  test "a developer adds a question to a type as a new version", ctx do
    developer = create_user()
    create_membership(developer, ctx.tenant, "developer")

    developer =
      Ash.update!(developer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    version = ctx.type.current_version
    conn = log_in_user(build_conn(), developer)
    {:ok, view, _html} = live(conn, "/requests/types/#{ctx.type.id}")

    view |> element("#add-request-field") |> render_click()
    view |> form("#request-type-fields") |> render_submit()

    {:ok, type} = Types.get(ctx.tenant.id, ctx.admin, ctx.type.id)
    assert type.current_version == version + 1
  end

  test "a tenant admin adds a question to a type as a new version", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/types/#{ctx.type.id}")
    assert has_element?(view, "#request-type-title-#{ctx.type.id}-title", ctx.type.name)
    version = ctx.type.current_version

    # The section is one of the request's tabs.
    assert has_element?(
             view,
             "#request-type-field-0-section option[selected][value='The request']"
           )

    view |> element("#add-request-field") |> render_click()
    view |> form("#request-type-fields") |> render_submit()

    {:ok, type} = Types.get(ctx.tenant.id, ctx.admin, ctx.type.id)
    assert type.current_version == version + 1
  end

  test "a task comment links to the task only for those who open the Tasks section", ctx do
    request = submitted!(ctx)

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Get a key",
        intake_id: request.id
      })

    {:ok, comment} = Tasks.comment(task, ctx.admin, "Ready?")

    # A tenant admin builds: the pill opens the task.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=conversation")
    assert has_element?(view, "a#message-task-#{comment.id}", "On task: Get a key")

    # A member who is neither an admin nor the builder reads it, unlinked.
    member = create_user()
    create_membership(member, ctx.tenant, "log_viewer")

    member =
      Ash.update!(member, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), member)
    {:ok, view, _html} = live(conn, "/requests/#{request.id}?tab=conversation")
    assert has_element?(view, "span#message-task-#{comment.id}", "On task: Get a key")
    refute has_element?(view, "a#message-task-#{comment.id}")
  end

  test "the missing list names the tab each answer is on", ctx do
    request = reload(ctx, request!(ctx))
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}")

    # Direction is a required Landscape question.
    assert has_element?(
             view,
             "#request-missing li button[phx-value-tab=systems]",
             "Landscape"
           )

    refute has_element?(view, "#request-missing li button[phx-value-tab=systems]", "Technical")
  end

  test "moving to another type shows that type's name with its questions", ctx do
    {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
    change = Enum.find(types, &(&1.default_key == "flow_change"))

    {:ok, view, _html} = live(ctx.conn, "/requests/types/#{change.id}")
    assert has_element?(view, "#request-type-title-#{change.id}-title", change.name)

    view |> element("#request-type-link-#{ctx.type.id}") |> render_click()

    # The title is kept by the browser while it is edited: it is a new
    # element for the other type, never the one before.
    assert has_element?(view, "#request-type-title-#{ctx.type.id}-title", ctx.type.name)
    refute has_element?(view, "#request-type-title-#{change.id}-title")
    assert has_element?(view, "#request-type-link-#{ctx.type.id}[aria-current=page]")
    assert has_element?(view, "#request-type-field-0 input[value='Requesting team']")
  end

  test "a question's section decides its tab, and the tab's mark", ctx do
    {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
    change = Enum.find(types, &(&1.default_key == "flow_change"))

    {:ok, request} =
      Submissions.start(ctx.tenant.id, ctx.admin, change.id, "Add the VAT field", %{
        "breaking" => true
      })

    request = reload(ctx, request)
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=technical")

    # A long answer under Technical details is prose there, below its rows.
    assert has_element?(view, "#request-answers #request-field-breaking")
    assert has_element?(view, "#request-technical #request-prose-breaking_details")
    # The pipeline is a Landscape question; it is missing, so is the tab.
    assert has_element?(
             view,
             "#request-tabs button[phx-value-tab=systems] .alternera-tab-mark[data-mark=missing]"
           )

    view |> element("#request-tabs button[phx-value-tab=systems]") |> render_click()
    assert has_element?(view, "#request-answers-systems #request-field-pipeline")

    render_hook(view, "inline_save", %{
      "field" => "answer:breaking_details",
      "value" => "The shop reads the new field."
    })

    assert reload(ctx, request).answers["breaking_details"] == "The shop reads the new field."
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

    # The builder sets what checks each line, in a modal: its tests are
    # picked from a search and show as chips, then a note and a verdict.
    assert has_element?(view, "#handover-asked-0-edit", "Add check")
    view |> element("#handover-asked-0-edit") |> render_click()
    assert has_element?(view, "#handover-check-line", "The web shop sends the order to Alternera")
    assert has_element?(view, "#handover-check-option-#{passing.id}", "orders-to-erp · passes")

    view
    |> element("#handover-check-form")
    |> render_change(%{"check" => %{"test_ids" => ["", passing.id]}})

    assert has_element?(view, "#handover-check-chip-#{passing.id}", "accepts a paid order")
    refute has_element?(view, "#handover-check-option-#{passing.id}")

    # A refused Save says why inside the modal, not behind it.
    view
    |> element("#handover-check-form")
    |> render_submit(%{
      "check" => %{
        "line" => "The web shop sends the order to Alternera",
        "test_ids" => [Ecto.UUID.generate()],
        "holds" => "true"
      }
    })

    assert has_element?(view, "#handover-check-modal #handover-check-error")

    # Cancel keeps nothing.
    view |> element("#handover-check-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#handover-check-modal")
    assert has_element?(view, "#handover-asked-0-result", "Not checked")

    set_check(view, 0, "The web shop sends the order to Alternera", %{
      "test_ids" => ["", passing.id]
    })

    assert has_element?(view, "#handover-asked-0-edit", "Edit check")
    refute has_element?(view, "#handover-check-modal")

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
    |> element("#handover-check-form")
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
  defp fill_required(request, tab) do
    request
    |> Components.missing()
    |> Enum.reject(&(&1["type"] == "long_text"))
    |> Enum.filter(&(Components.tab_of(&1) == tab))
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
