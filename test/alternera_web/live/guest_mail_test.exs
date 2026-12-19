defmodule AlterneraWeb.GuestMailTest do
  @moduledoc """
  A guest's "What I am sent by mail" (`GuestLive.Mail`, screen 10): the
  menu leads there, each kind of mail shows when it goes, a change is
  saved at once on the guest's person, and the admin sees the same on the
  person's page.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.{GuestLogins, User}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.SystemActor

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, pay} = Systems.create(tenant.id, admin, %{key: "payments", name: "Payments"})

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

    %{conn: log_in_user(conn, user), tenant: tenant, admin: admin, sam: sam}
  end

  defp reload(ctx), do: People.get(ctx.tenant.id, ctx.admin, ctx.sam.id) |> elem(1)

  test "the menu under the guest's name leads to the page", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest")
    assert has_element?(view, "#guest-menu-mail[href='/guest/mail']", "What I am sent by mail")
  end

  test "the page shows when each kind of mail goes, and who chose it", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/mail")

    assert has_element?(view, "#guest-mail-lede", ctx.sam.email)
    assert has_element?(view, "#guest-mail-choices-mail_waiting option[value=at_once][selected]")

    assert has_element?(
             view,
             "#guest-mail-choices-mail_conversation option[value=summary][selected]"
           )

    assert has_element?(
             view,
             "#guest-mail-choices-mail_alert_told option[value=summary][selected]"
           )

    assert has_element?(view, "#guest-mail-choices-mail_reminder[aria-checked=true]")
    assert has_element?(view, "#guest-mail-choices", "ERP, which you decide about, and Payments")
    assert has_element?(view, "#guest-mail-choices", "Always sent")
    assert has_element?(view, "#guest-mail-note", "Tom Baker chose this to begin with")
    refute has_element?(view, "#guest-mail-choices-saved")
  end

  test "a system the guest only looks after is said so, not as one they decide about", ctx do
    {:ok, weather} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "weather", name: "Weather service"})

    {:ok, _} = People.set_part(ctx.sam, weather, ctx.admin, :looks_after)

    {:ok, view, _html} = live(ctx.conn, "/guest/mail")

    assert has_element?(
             view,
             "#guest-mail-choices",
             "ERP, which you decide about, Weather service, which you look after, and Payments, which you are told about."
           )

    refute has_element?(view, "#guest-mail-choices", "Weather service, which you decide about")
  end

  test "a change saves at once on the guest's person", ctx do
    {:ok, view, _html} = live(ctx.conn, "/guest/mail")

    view
    |> form("#guest-mail-choices", mail: %{mail_alert_told: "off", mail_conversation: "at_once"})
    |> render_change()

    assert has_element?(view, "#guest-mail-choices-saved", "Saved")
    assert %{mail_alert_told: :off, mail_conversation: :at_once} = reload(ctx)

    view |> element("#guest-mail-choices-mail_reminder") |> render_click()
    refute reload(ctx).mail_reminder
  end

  test "the admin sees the guest's choice on the person's page", ctx do
    {:ok, _} = People.set_mail(reload(ctx), ctx.admin, %{mail_waiting: :summary})
    admin_conn = log_in_user(build_conn(), ctx.admin)
    {:ok, view, _html} = live(admin_conn, "/people/#{ctx.sam.id}?tab=access")

    assert has_element?(view, "#person-sent-mail_waiting option[value=summary][selected]")
    assert has_element?(view, "#person-sent", "Something waits for Sam's yes or answer")
    assert has_element?(view, "#person-sent-note", "Sam sees and changes this too")
  end
end
