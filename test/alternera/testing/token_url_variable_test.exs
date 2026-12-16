defmodule Alternera.Testing.TokenUrlVariableTest do
  @moduledoc """
  A variable an auth profile's `token_url` names decides where the
  profile's credentials are sent. A test admin may change it, but a change
  that can move the token URL to another origin makes the profile forget
  its stored secrets and switches it off (G30); a tenant admin's change,
  and one on the same origin, keep them.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.Variable

  setup do
    tenant = create_tenant(%{})
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    tester = create_user(%{})
    create_membership(tester, tenant, "test_admin")

    AuthProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "IdP",
        grant_type: :oauth2_client_credentials,
        host_pattern: "api.example.com",
        token_url: "{{IDP_BASE}}/oauth/token",
        client_id: "app",
        client_secret: "s3cret"
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)

    idp =
      Variable
      |> Ash.Changeset.for_create(
        :create,
        %{key: "IDP_BASE", value: "https://idp.example.com", is_global: true},
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false)

    %{tenant: tenant, admin: admin, tester: tester, idp: idp}
  end

  defp update(variable, attrs, actor, tenant) do
    variable
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant.id)
    |> Ash.update()
  end

  defp create(attrs, actor, tenant) do
    Variable
    |> Ash.Changeset.for_create(:create, attrs, actor: actor, tenant: tenant.id)
    |> Ash.create()
  end

  defp profile(tenant), do: Ash.read_one!(AuthProfile, tenant: tenant.id, authorize?: false)

  test "a test admin who moves the token URL's host makes the profile forget its secrets", ctx do
    assert {:ok, _} =
             update(ctx.idp, %{value: "https://attacker.example"}, ctx.tester, ctx.tenant)

    forgotten = profile(ctx.tenant)
    assert forgotten.encrypted_client_secret == nil
    refute forgotten.enabled
    assert forgotten.client_id == "app"
  end

  test "creating the variable counts as a move", ctx do
    assert :ok = Ash.destroy(ctx.idp, authorize?: false, tenant: ctx.tenant.id)

    assert {:ok, _} =
             create(
               %{key: "IDP_BASE", value: "https://idp.example.com", is_global: true},
               ctx.tester,
               ctx.tenant
             )

    assert profile(ctx.tenant).encrypted_client_secret == nil
  end

  test "a change on the same origin keeps the secrets", ctx do
    assert {:ok, _} =
             update(
               ctx.idp,
               %{value: "https://IDP.example.com:443/realm"},
               ctx.tester,
               ctx.tenant
             )

    kept = profile(ctx.tenant)
    assert kept.encrypted_client_secret != nil
    assert kept.enabled
  end

  test "a tenant admin moves it and the profile keeps its secrets", ctx do
    assert {:ok, _} =
             update(ctx.idp, %{value: "https://idp2.example.com"}, ctx.admin, ctx.tenant)

    assert profile(ctx.tenant).encrypted_client_secret != nil
  end

  test "a test admin's other variables touch no profile", ctx do
    assert {:ok, _} =
             create(
               %{key: "BASE_URL", value: "https://a.test", is_global: true},
               ctx.tester,
               ctx.tenant
             )

    assert profile(ctx.tenant).enabled
  end
end
