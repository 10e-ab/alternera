defmodule AlterneraWeb.GuestPagesTest do
  @moduledoc """
  A guest's own pages (plan 072 phase 9, step 2): Home shows what waits for
  their yes and their systems; a system they decide about shows its
  requests, one they are told about only its page and open alerts; a
  request they decide about takes their yes, their question or their no;
  they ask for something in their own words; and nothing outside their
  parts is found.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.{GuestLogins, User}
  alias Alternera.Intakes.{Intake, Submissions, Types, Versions}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.SystemActor
  alias Alternera.Work.Tasks
  alias AlterneraWeb.GuestLive.Scope

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{
        key: "erp",
        name: "ERP",
        what_it_is: "The business system."
      })

    {:ok, pay} = Systems.create(tenant.id, admin, %{key: "payments", name: "Payments"})
    {:ok, crm} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})

    {:ok, sam} =
      People.create(tenant.id, admin, %{
        name: "Sam Cole",
        email: "sam#{System.unique_integer([:positive])}@example.com"
      })

    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, _} = People.set_part(sam, pay, admin, :is_told)
    {:ok, sam} = People.get(tenant.id, admin, sam.id)

    {:ok, _login} = Guests.invite(sam, admin, %{"email" => sam.email})
    login = GuestLogins.of_person(tenant.id, sam.id)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    drain()

    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    %{
      conn: log_in_user(conn, user),
      tenant: tenant,
      admin: admin,
      user: user,
      erp: erp,
      pay: pay,
      crm: crm,
      type: type,
      orders: request!(tenant, admin, type, "Web shop orders into the ERP", [erp]),
      payments: request!(tenant, admin, type, "Refunds from Payments", [pay]),
      crm_request: request!(tenant, admin, type, "Leads into the CRM", [crm])
    }
  end

  defp request!(tenant, admin, type, title, systems) do
    Ash.create!(
      Intake,
      %{
        title: title,
        intake_type_id: type.id,
        source_text: "Please. " <> title,
        requester_id: admin.id,
        systems: Enum.map(systems, &%{"id" => &1.id, "role" => "receives"})
      },
      action: :ask,
      actor: SystemActor.new(),
      tenant: tenant.id
    )
  end

  defp guest_person(ctx) do
    {:ok, person} = Guests.person_of(GuestLogins.of_user(ctx.user.id) |> hd())
    person
  end

  defp drain do
    receive do
      {:email, _} -> drain()
    after
      0 -> :ok
    end
  end

  test "Home shows what waits for the guest's yes and their systems", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest")

    assert has_element?(view, "#guest-need-#{ctx.orders.id}", "Web shop orders into the ERP")
    refute has_element?(view, "#guest-need-#{ctx.payments.id}")
    assert has_element?(view, "#guest-home-lede", "One thing is waiting for you.")
    assert has_element?(view, "#guest-system-#{ctx.erp.id}")
    refute has_element?(view, "#guest-system-#{ctx.crm.id}")
    assert has_element?(view, "#guest-scope", "ERP and Payments")
  end

  test "the requests list holds only what the parts allow", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/requests")

    assert has_element?(view, "#guest-request-row-#{ctx.orders.id}", "Waiting for your yes")
    refute has_element?(view, "#guest-request-row-#{ctx.payments.id}")
    refute has_element?(view, "#guest-request-row-#{ctx.crm_request.id}")

    # Asking for one outside the view is refused.
    assert {:error, {:live_redirect, %{to: "/guest/requests"}}} =
             live(ctx.conn, "/guest/requests/#{ctx.crm_request.id}")

    assert {:error, {:live_redirect, %{to: "/guest"}}} = live(ctx.conn, "/guest/systems/crm")
  end

  test "a system the guest decides about shows its requests; one they are told about does not",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/systems/erp")
    assert has_element?(view, "#guest-system-part", "You decide about it")
    assert has_element?(view, "#guest-what-it-is", "The business system.")
    view |> element("#guest-system-tabs button[phx-value-tab=requests]") |> render_click()
    assert has_element?(view, "#guest-system-request-#{ctx.orders.id}")

    {:ok, view, _html} = live(ctx.conn, "/guest/systems/payments")
    assert has_element?(view, "#guest-system-told", "You are told about Payments.")
    refute has_element?(view, "#guest-system-tabs button[phx-value-tab=requests]")
    refute has_element?(view, "#guest-system-numbers")
  end

  test "the long texts are shown rendered from Markdown, with nothing to edit", ctx do
    {:ok, _} =
      Systems.update(ctx.erp, ctx.admin, %{
        good_to_know: "Closed on **Sundays**, see [the wiki](https://wiki.example)."
      })

    {:ok, view, _html} = live(ctx.conn, "/guest/systems/erp")
    assert has_element?(view, "#guest-good-to-know.alternera-md strong", "Sundays")

    assert has_element?(
             view,
             ~s(#guest-good-to-know a[href="https://wiki.example"][target=_blank])
           )

    refute has_element?(view, "[phx-hook=ProseEdit]")
  end

  test "the builder's plan is not shown to a guest", ctx do
    {:ok, _} =
      Submissions.plan(ctx.orders, ctx.admin, %{analysis: "Found it", decisions: "Secret plan"})

    {:ok, view, _html} = live(ctx.conn, "/guest/requests/#{ctx.orders.id}")
    html = view |> element("#guest-request-tabs button[phx-value-tab=decide]") |> render_click()
    assert has_element?(view, "#guest-request-decide")
    refute html =~ "Secret plan"
    refute html =~ "Found it"
  end

  test "the guest writes to the conversation in Markdown; it is shown rendered", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/requests/#{ctx.orders.id}")
    view |> element("#guest-request-tabs button[phx-value-tab=talk]") |> render_click()
    assert has_element?(view, "#guest-request-body[data-composer] textarea[name=body]")

    view |> form("#guest-request-post", %{body: "Only **at night**."}) |> render_submit()

    assert_push_event(view, "prose-reset", %{id: "guest-request-body"})
    assert has_element?(view, "#guest-request-talk .alternera-md strong", "at night")
  end

  test "the guest says yes with a note; it is on the request and in its conversation", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/requests/#{ctx.orders.id}")
    assert has_element?(view, "#guest-request-status", "Waiting for your yes")
    assert has_element?(view, "#guest-answer")

    view |> form("#guest-answer-form", %{note: "Not on Sundays."}) |> render_change()
    view |> element("#guest-yes-#{ctx.erp.id}") |> render_click()

    refute has_element?(view, "#guest-answer")
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.orders.id)
    assert %{"by" => "Sam Cole", "note" => "Not on Sundays."} = request.yeses[ctx.erp.id]

    view |> element("#guest-request-tabs button[phx-value-tab=talk]") |> render_click()
    assert render(view) =~ "Yes, go ahead for ERP. Not on Sundays."
  end

  test "the flows say where they go and whether they are built", ctx do
    {:ok, _} =
      ctx.orders
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:systems, [
        %{"id" => ctx.crm.id, "role" => "sends"},
        %{"id" => ctx.pay.id, "role" => "between"},
        %{"id" => ctx.erp.id, "role" => "receives"}
      ])
      |> Ash.Changeset.force_change_attribute(:flows, [
        %{
          "name" => "Orders",
          "from" => [ctx.crm.id],
          "comes_through" => ctx.pay.id,
          "to" => [ctx.erp.id]
        },
        %{"name" => "Stock", "pipeline_id" => Ecto.UUID.generate()}
      ])
      |> Ash.update(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/guest/requests/#{ctx.orders.id}?tab=decide")
    view |> element("#guest-request-tabs button[phx-value-tab=decide]") |> render_click()
    assert has_element?(view, "#guest-flow-0", "CRM → Payments → Alternera → ERP · not built")

    assert has_element?(
             view,
             "#guest-flow-1",
             "Every sender → Alternera → every system it reaches · pipeline named"
           )
  end

  test "a change to what they decided about asks again and shows what changed since", ctx do
    yes = %{"by" => "Sam Cole", "at" => DateTime.to_iso8601(DateTime.utc_now()), "version" => 1}
    {:ok, orders} = Submissions.plan(ctx.orders, ctx.admin, %{yeses: %{ctx.erp.id => yes}})

    rows = [%{"what" => "Purchase price", "sensitivity" => "Confidential"}]

    {:ok, %{intake: orders}} =
      Versions.write(orders, ctx.admin, %{"_data_rows" => rows},
        why: "The shop hides articles sold at a loss"
      )

    assert orders.version == 2

    {:ok, view, _html} = live(ctx.conn, "/guest/requests/#{orders.id}")
    assert has_element?(view, "#guest-since-yes", "You said yes on")
    assert has_element?(view, "#guest-yes-version-#{ctx.erp.id}", "Yes, as it is now")
    assert has_element?(view, "#guest-since-yes-decides", "Purchase price")
    refute has_element?(view, "#guest-answer")

    view |> element("#guest-yes-version-#{ctx.erp.id}") |> render_click()
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, orders.id)
    assert %{"version" => 2} = request.yeses[ctx.erp.id]
    refute has_element?(view, "#guest-since-yes")
  end

  test "a part taken away while the request is open reads the page again: no yes is left", ctx do
    path = "/guest/requests/#{ctx.orders.id}"
    {:ok, view, _html} = live(ctx.conn, path)
    assert has_element?(view, "#guest-yes-#{ctx.erp.id}")

    {:ok, nil} = People.set_part(guest_person(ctx), ctx.erp, ctx.admin, nil)
    assert_redirect(view, path)

    # The request names no system of theirs any more: the page is gone.
    assert {:error, {:live_redirect, %{to: "/guest/requests"}}} = live(ctx.conn, path)

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.orders.id)
    assert request.yeses == %{}
  end

  test "a no needs a reason and goes into the conversation; a question too", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/requests/#{ctx.orders.id}")

    view |> element("#guest-no") |> render_click()
    assert has_element?(view, "#guest-answer-error", "Say why")

    view |> form("#guest-answer-form", %{note: "Does it run at night?"}) |> render_change()
    view |> element("#guest-ask-first") |> render_click()
    assert has_element?(view, "#guest-request-talk", "Does it run at night?")

    view |> form("#guest-answer-form", %{note: "Not before the upgrade."}) |> render_change()
    view |> element("#guest-no") |> render_click()
    assert has_element?(view, "#guest-request-talk", "Not this: Not before the upgrade.")

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.orders.id)
    assert request.yeses == %{}
  end

  test "a comment on a task says which task, and what it answers", ctx do
    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Get a key",
        intake_id: ctx.orders.id
      })

    {:ok, asked} = Tasks.comment(task, ctx.admin, "Ready?")
    {:ok, answer} = Tasks.comment(task, ctx.admin, "Yes.", asked.id)

    {:ok, view, _html} = live(ctx.conn, "/guest/requests/#{ctx.orders.id}")
    render_click(view, "tab", %{"tab" => "talk"})
    assert has_element?(view, "#guest-message-task-#{asked.id}", "On task: Get a key")
    assert has_element?(view, "#guest-message-reply-#{answer.id}", "Reply to Tom Baker")
  end

  test "the guest asks for something in their own words", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/requests/new?system=#{ctx.erp.id}")
    assert has_element?(view, "#guest-ask-system-#{ctx.erp.id}[checked]")

    view |> element("#guest-ask-type-#{ctx.type.key}") |> render_click()

    view
    |> form("#guest-ask-form", %{
      text: "Customers should get an order mail. The ERP has the order.",
      systems: [ctx.erp.id]
    })
    |> render_submit()

    {path, _flash} = assert_redirect(view)
    "/guest/requests/" <> id = path
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, id)
    assert request.status == :submitted
    assert request.requester_id == ctx.user.id
    assert request.title == "Customers should get an order mail."
    assert request.system_ids == [ctx.erp.id]

    # A system the guest has no part in is never listed, whatever is sent.
    {:ok, other} =
      Scope.ask(
        ctx.tenant.id,
        guest_person(ctx),
        ctx.user.id,
        "Leads should reach the CRM every hour.",
        ctx.type.id,
        [ctx.crm.id, ctx.erp.id]
      )

    assert other.system_ids == [ctx.erp.id]
  end

  test "with Requests off a guest is told so, and gets their pages back", ctx do
    {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, :requests, false, ctx.admin)

    assert {:error, {_kind, %{to: "/guest/turned-off"}}} = live(ctx.conn, "/guest")
    {:ok, view, _html} = live(ctx.conn, "/guest/turned-off")
    assert has_element?(view, "#guest-turned-off")

    {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, :requests, true, ctx.admin)
    assert {:ok, _view, _html} = live(ctx.conn, "/guest")
  end

  test "with Alerts off a guest's Home does not say their systems are well", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest")
    assert has_element?(view, "#guest-home-lede", "systems")

    {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, :alerts, false, ctx.admin)
    {:ok, view, _html} = live(ctx.conn, "/guest")
    refute has_element?(view, "#guest-home-lede", "systems")
  end
end
