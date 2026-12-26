defmodule AlterneraWeb.HomeLiveTest do
  @moduledoc """
  Home for one person (plan 072 phase 9): what waits for them, their
  systems with their part and open alerts, what was said lately; a tenant
  admin's preview of another person's Home; a login that is no person.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Alerts.About
  alias Alternera.Alerts.Book
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.{Submissions, Types}
  alias Alternera.Landscape.{People, Systems}
  alias Alternera.SystemActor

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, pay} = Systems.create(tenant.id, admin, %{key: "payments", name: "Payments"})
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})
    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, _} = People.set_part(sam, pay, admin, :is_told)

    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Web shop orders into the ERP"},
        action: :start,
        actor: admin,
        tenant: tenant.id
      )

    {:ok, request} =
      Submissions.save(request, admin, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

    Alternera.Repo.query!(
      "UPDATE intakes SET status = 'submitted', submitted_at = now() WHERE id = $1",
      [
        Ecto.UUID.dump!(request.id)
      ]
    )

    {:ok, _} =
      Threads.add_message(tenant.id, admin, {:system, erp.id}, %{
        kind: :note,
        body: "The maintenance window stays on Sundays."
      })

    {:ok, _, :new} =
      Book.raise_alert(erp.tenant_id, [About.system(erp)], SystemActor.new(), %{
        "title" => "The certificate expires soon",
        "raised_by_kind" => :watch
      })

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      erp: erp,
      sam: sam,
      request: request
    }
  end

  test "a login that is no person is told how to become one", ctx do
    {:ok, view, _html} = live(ctx.conn, "/home")
    assert has_element?(view, "#home-no-person")
  end

  test "an admin sees a person's Home: the request waiting for their yes, their systems, what was said",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/home?person=#{ctx.sam.id}")

    assert has_element?(view, "#home-preview")
    assert has_element?(view, "#home-title", "Home of Sam Cole")
    assert has_element?(view, "#home-need-#{ctx.request.id}", "Web shop orders into the ERP")
    assert has_element?(view, "#home-system-#{ctx.erp.id}", "Sam decides about it")
    assert has_element?(view, "#home-system-#{ctx.erp.id}", "The certificate expires soon")
    assert render(view) =~ "Sam is told about it"
    assert has_element?(view, "#home-lately", "The maintenance window stays on Sundays.")
    assert has_element?(view, "#home-lede", "One thing is waiting for Sam Cole.")
  end

  test "the person whose login it is sees it as their own", ctx do
    {:ok, _} = People.update(ctx.sam, ctx.admin, %{user_id: ctx.admin.id})
    {:ok, view, _html} = live(ctx.conn, "/home")
    refute has_element?(view, "#home-preview")
    assert has_element?(view, "#home-title", "Sam")
    assert has_element?(view, "#home-system-#{ctx.erp.id}", "You decide about it")

    Alternera.Repo.query!("UPDATE intakes SET yeses = $1 WHERE id = $2", [
      %{ctx.erp.id => %{"by" => "admin", "at" => "2026-12-12T00:00:00Z"}},
      Ecto.UUID.dump!(ctx.request.id)
    ])

    {:ok, view, _html} = live(ctx.conn, "/home")
    assert has_element?(view, "#home-waiting-none")
  end

  test "what the tenant turned off is not spoken of", ctx do
    off = fn id -> {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, id, false, ctx.admin) end
    path = "/home?person=#{ctx.sam.id}"

    # The open alert stays open, unseen: the system is not said to be well.
    off.(:alerts)
    {:ok, view, _html} = live(ctx.conn, path)
    assert has_element?(view, "#home-lede", "One thing is waiting for Sam Cole.")
    refute has_element?(view, "#home-lede", "working normally")
    assert has_element?(view, "#home-system-#{ctx.erp.id}")
    refute has_element?(view, "#home-system-#{ctx.erp.id}", "no open alerts")

    # What is said on a request goes with Requests, on a system stays.
    note = %{kind: :note, body: "Orders come every hour."}
    {:ok, _} = Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, note)
    {:ok, view, _html} = live(ctx.conn, path)
    assert has_element?(view, "#home-lately", "Orders come every hour.")

    off.(:requests)
    {:ok, view, _html} = live(ctx.conn, path)
    refute has_element?(view, "#home-lately", "Orders come every hour.")
    assert has_element?(view, "#home-lately", "The maintenance window stays on Sundays.")
    refute render(view) =~ "waiting"

    off.(:systems)
    {:ok, view, _html} = live(ctx.conn, path)
    assert has_element?(view, "#home-title", "Home of Sam Cole")
    refute has_element?(view, "#home-systems-none")
    refute has_element?(view, "#home-lately-none")
  end
end
