defmodule AlterneraWeb.PictureControllerTest do
  @moduledoc """
  The picture route: a member sees every uploaded picture of the tenant, a
  guest those of their own systems, their own photo and the non-guests',
  and anyone else gets a 404. A response runs nothing and is cached only
  under the digest it was stored with.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.PictureFixtures
  import Alternera.TestHelpers

  alias Alternera.Accounts.{GuestLogins, User}
  alias Alternera.Landscape.{Guests, People, Pictures, Systems}
  alias Alternera.SystemActor

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, crm} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole", email: unique_email()})
    {:ok, mia} = People.create(tenant.id, admin, %{name: "Mia Ross"})
    {:ok, _} = People.set_part(sam, erp, admin, :decides)

    {:ok, erp} = Pictures.set(erp, admin, %{"kind" => "image", "image" => png(32, 32)})
    {:ok, crm} = Pictures.set(crm, admin, %{"kind" => "image", "image" => png(48, 48)})
    {:ok, sam} = Pictures.set(sam, admin, %{"kind" => "image", "image" => png(64, 64)})
    {:ok, mia} = Pictures.set(mia, admin, %{"kind" => "image", "image" => png(16, 16)})

    %{tenant: tenant, admin: admin, erp: erp, crm: crm, sam: sam, mia: mia}
  end

  defp unique_email, do: "sam#{System.unique_integer([:positive])}@example.com"

  defp picture_path(:systems, system),
    do: "/pictures/systems/#{system.id}/#{system.picture_digest}"

  defp picture_path(:people, person), do: "/pictures/people/#{person.id}/#{person.picture_digest}"

  defp guest!(tenant, admin, person) do
    {:ok, _login} = Guests.invite(person, admin, %{"email" => person.email})
    login = GuestLogins.of_person(tenant.id, person.id)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    user
  end

  test "a member gets the image, with a policy that runs nothing", ctx do
    conn = ctx.conn |> log_in_user(ctx.admin) |> get(picture_path(:systems, ctx.erp))

    assert response(conn, 200) == png(32, 32)
    assert response_content_type(conn, :png)
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "default-src 'none'" and csp =~ "sandbox"
    assert get_resp_header(conn, "cache-control") == ["private, max-age=31536000, immutable"]
  end

  test "an old digest is served but not kept", ctx do
    conn =
      ctx.conn
      |> log_in_user(ctx.admin)
      |> get("/pictures/people/#{ctx.sam.id}/0000000000000000")

    assert response(conn, 200)
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
  end

  test "an unknown owner, id or picture is a 404", ctx do
    conn = log_in_user(ctx.conn, ctx.admin)

    assert conn |> get("/pictures/clients/#{ctx.erp.id}/x") |> response(404)
    assert conn |> get("/pictures/systems/#{Ash.UUID.generate()}/x") |> response(404)
    assert conn |> get("/pictures/systems/not-a-uuid/x") |> response(404)
  end

  test "someone of another tenant gets a 404", ctx do
    other = create_tenant()
    stranger = create_user(%{})
    create_membership(stranger, other, "tenant_admin")

    conn = log_in_user(ctx.conn, stranger)
    assert conn |> get(picture_path(:systems, ctx.erp)) |> response(404)
    assert conn |> get(picture_path(:people, ctx.mia)) |> response(404)
  end

  test "a guest sees their systems, themself and the non-guests, nothing else", ctx do
    conn = log_in_user(ctx.conn, guest!(ctx.tenant, ctx.admin, ctx.sam))

    assert conn |> get(picture_path(:systems, ctx.erp)) |> response(200)
    assert conn |> get(picture_path(:people, ctx.sam)) |> response(200)
    assert conn |> get(picture_path(:people, ctx.mia)) |> response(200)
    assert conn |> get(picture_path(:systems, ctx.crm)) |> response(404)
  end

  test "a guest sees another guest only when they share a system", ctx do
    {:ok, ana} =
      People.create(ctx.tenant.id, ctx.admin, %{name: "Ana Reed", email: unique_email()})

    {:ok, ana} = Pictures.set(ana, ctx.admin, %{"kind" => "image", "image" => png(20, 20)})
    _ana_user = guest!(ctx.tenant, ctx.admin, ana)
    conn = log_in_user(ctx.conn, guest!(ctx.tenant, ctx.admin, ctx.sam))

    assert conn |> get(picture_path(:people, ana)) |> response(404)

    {:ok, _} = People.set_part(ana, ctx.erp, ctx.admin, :is_told)
    assert conn |> get(picture_path(:people, ana)) |> response(200)
  end
end
