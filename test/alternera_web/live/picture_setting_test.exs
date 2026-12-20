defmodule AlterneraWeb.PictureSettingTest do
  @moduledoc """
  The picture dialog on a system's page, a person's page and the guest
  view: opened from the picture or the Actions menu, an icon, letters and a
  colour chosen, a photo dropped and saved, a refused file named; a member
  who only reads gets no button.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.PictureFixtures
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.{GuestLogins, User}
  alias Alternera.Landscape.{Guests, People, Pictures, Systems}
  alias Alternera.SystemActor

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})

    {:ok, sam} =
      People.create(tenant.id, admin, %{
        name: "Sam Cole",
        email: "sam#{System.unique_integer([:positive])}@example.com"
      })

    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    %{conn: conn, tenant: tenant, admin: admin, erp: erp, sam: sam}
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "a system's picture: an icon on a colour, from the picture button", ctx do
    view = ctx.conn |> log_in_user(ctx.admin) |> open("/systems/erp")
    refute has_element?(view, "#system-picture-setting-modal")

    view |> element("#system-picture") |> render_click()
    assert has_element?(view, "#system-picture-setting-modal")

    view |> element("#system-picture-setting-kind-icon") |> render_click()
    view |> element("#system-picture-setting-icon-database") |> render_click()
    view |> element("#system-picture-setting-colour-teal") |> render_click()
    view |> element("#system-picture-setting-save") |> render_click()

    refute has_element?(view, "#system-picture-setting-modal")

    assert has_element?(
             view,
             ~s(#system-picture .alternera-avatar[data-kind="icon"][data-tint="teal"])
           )

    {:ok, erp} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
    assert {erp.picture_kind, erp.picture_icon, erp.picture_colour} == {:icon, :database, :teal}
  end

  test "a system's letters, from the Actions menu; four are cut to three", ctx do
    view = ctx.conn |> log_in_user(ctx.admin) |> open("/systems/erp")

    view |> element("#system-open-picture") |> render_click()

    view
    |> element("#system-picture-setting-letters-form")
    |> render_change(%{"letters" => "erpx"})

    view |> element("#system-picture-setting-save") |> render_click()

    {:ok, erp} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
    assert erp.picture_letters == "ERP"
  end

  test "a dropped image is shown, then saved; a refused one is named", ctx do
    view = ctx.conn |> log_in_user(ctx.admin) |> open("/systems/erp")
    view |> element("#system-picture") |> render_click()
    view |> element("#system-picture-setting-kind-image") |> render_click()

    view
    |> element("#system-picture-setting-drop")
    |> render_hook("image", %{"data" => Base.encode64(png(400, 300))})

    assert has_element?(view, "#system-picture-setting-error")

    view
    |> element("#system-picture-setting-drop")
    |> render_hook("image", %{"data" => Base.encode64(png(64, 64))})

    refute has_element?(view, "#system-picture-setting-error")
    assert has_element?(view, ~s(#system-picture-setting-preview img[src^="data:image/png"]))

    view |> element("#system-picture-setting-save") |> render_click()

    {:ok, erp} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
    assert erp.picture_kind == :image

    assert has_element?(
             view,
             ~s(#system-picture img[src="/pictures/systems/#{erp.id}/#{erp.picture_digest}"])
           )
  end

  test "Cancel keeps the picture as it was", ctx do
    view = ctx.conn |> log_in_user(ctx.admin) |> open("/systems/erp")
    view |> element("#system-picture") |> render_click()
    view |> element("#system-picture-setting-colour-rose") |> render_click()
    view |> element("#system-picture-setting-modal button", "Cancel") |> render_click()

    {:ok, erp} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
    assert erp.picture_colour == nil
  end

  test "a member who only reads sees the picture but cannot change it", ctx do
    reader = create_user(%{})
    create_membership(reader, ctx.tenant, "log_viewer")
    reader = %{reader | current_tenant_id: ctx.tenant.id}

    view = ctx.conn |> log_in_user(reader) |> open("/systems/erp")
    assert has_element?(view, "#system-picture")
    refute has_element?(view, "#system-picture-setting")
    refute has_element?(view, "#system-open-picture")
  end

  test "an admin sets a person's photo on their page", ctx do
    view = ctx.conn |> log_in_user(ctx.admin) |> open("/people/#{ctx.sam.id}")

    view |> element("#person-picture") |> render_click()
    view |> element("#person-picture-setting-kind-image") |> render_click()

    view
    |> element("#person-picture-setting-drop")
    |> render_hook("image", %{"data" => Base.encode64(png(128, 128))})

    view |> element("#person-picture-setting-save") |> render_click()

    {:ok, sam} = People.get(ctx.tenant.id, ctx.admin, ctx.sam.id)
    assert sam.picture_kind == :image
    assert {:ok, %{data: data}} = Pictures.image(:people, sam.id)
    assert data == png(128, 128)
  end

  test "a guest sets their own picture from the menu", ctx do
    {:ok, _login} = Guests.invite(ctx.sam, ctx.admin, %{"email" => ctx.sam.email})
    login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())

    view = ctx.conn |> log_in_user(user) |> open("/guest")

    view |> element("#guest-menu-picture") |> render_click()
    assert has_element?(view, "#guest-picture-setting-modal")
    refute has_element?(view, "#guest-picture-setting-kind-icon")

    view |> element("#guest-picture-setting-colour-violet") |> render_click()
    view |> element("#guest-picture-setting-save") |> render_click()

    {:ok, sam} = People.get(ctx.tenant.id, ctx.admin, ctx.sam.id)
    assert sam.picture_colour == :violet
  end
end
