defmodule AlterneraWeb.ExportKeyBindingTest do
  @moduledoc """
  The export routes checked membership alone, which is the wrong question for
  an API key: a key is bound to one tenant, and its owner's other memberships
  are none of that key's business. They also kept working against a disabled
  tenant, which used to be covered indirectly by the tenant page disabling
  every key when a tenant was disabled — a cascade that is gone.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  setup %{conn: conn} do
    home = create_tenant()
    other = create_tenant()

    # A user who belongs to BOTH tenants, holding a key bound to one of them.
    user = create_user(%{current_tenant_id: home.id})
    create_membership(user, other, "tenant_admin")
    key = create_api_key(user, home, %{role: :developer})

    conn = put_req_header(conn, "authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")

    %{conn: conn, home: home, other: other}
  end

  test "a key bound to one tenant cannot export another its owner belongs to", %{
    conn: conn,
    other: other
  } do
    conn = get(conn, "/api/tenants/#{other.id}/settings/export")

    assert %{"error" => "You do not have access to this tenant"} = json_response(conn, 403)
  end

  test "the key's own tenant still exports", %{conn: conn, home: home} do
    conn = get(conn, "/api/tenants/#{home.id}/settings/export")

    assert conn.status == 200
  end

  test "a disabled tenant refuses the export", %{conn: conn, home: home} do
    home
    |> Ash.Changeset.for_update(:update_basic, %{disabled: true}, authorize?: false)
    |> Ash.update!()

    conn = get(conn, "/api/tenants/#{home.id}/settings/export")

    assert %{"error" => "This tenant is disabled"} = json_response(conn, 403)
  end
end
