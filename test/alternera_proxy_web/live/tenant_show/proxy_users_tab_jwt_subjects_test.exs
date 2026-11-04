defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabJwtSubjectsTest do
  @moduledoc """
  The Token subjects block of a proxy user's API keys modal
  (`ProxyUserJwtSubject`): the subjects a JWT from a trusted issuer signs
  in as this user with, listed by issuer name and subject, added with an
  issuer select and a subject, removed after a confirm.

  Adding one needs the `client_auth` licence; without it the list stays and
  a subject can still be removed, and a user with subjects but no keys keeps
  the modal's button.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.{ProxyUserJwtSubject, TrustedIssuer}
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp license_client_auth(on?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, on?))
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=proxy")
    view
  end

  defp open_keys_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#manage-api-keys-#{user.id}")
    end)

    view |> element("#manage-api-keys-#{user.id}") |> render_click()
    assert has_element?(view, "#proxy-user-jwt-subjects-#{user.id}")
  end

  defp create_issuer(tenant, attrs \\ %{}) do
    tag = System.unique_integer([:positive])

    TrustedIssuer
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Issuer #{tag}",
          issuer: "https://login-#{tag}.example.com/",
          jwks_url: "https://login-#{tag}.example.com/jwks.json",
          audiences: ["orders-api"]
        },
        attrs
      ),
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_subject!(user, issuer, tenant, subject) do
    ProxyUserJwtSubject
    |> Ash.Changeset.for_create(:create, %{
      proxy_user_id: user.id,
      trusted_issuer_id: issuer.id,
      tenant_id: tenant.id,
      subject: subject
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp user_subjects(user, tenant) do
    ProxyUserJwtSubject
    |> Ash.Query.filter(proxy_user_id == ^user.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp add(view, issuer_id, subject) do
    view
    |> form("form#create-jwt-subject-form", %{
      "jwt_subject" => %{"trusted_issuer_id" => issuer_id, "subject" => subject}
    })
    |> render_submit()
  end

  describe "licensed" do
    setup do
      license_client_auth(true)
      :ok
    end

    test "a subject is added and listed by issuer name", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant, %{name: "Company sign-in"})
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      assert has_element?(view, "#jwt-subjects-empty")
      add(view, issuer.id, "  billing-service ")

      assert [subject] = user_subjects(user, tenant)
      assert subject.subject == "billing-service"
      assert subject.trusted_issuer_id == issuer.id

      assert has_element?(view, "#jwt-subject-#{subject.id}", "Company sign-in")
      assert has_element?(view, "#jwt-subject-#{subject.id}", "billing-service")
    end

    test "a blank subject is refused", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      add(view, issuer.id, "   ")

      assert has_element?(view, "#jwt-subject-error", "blank")
      assert user_subjects(user, tenant) == []
    end

    test "a subject taken by another user is refused", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      other = create_proxy_user(tenant, %{})
      create_subject!(other, issuer, tenant, "shared")
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      add(view, issuer.id, "shared")

      assert has_element?(view, "#jwt-subject-error")
      assert user_subjects(user, tenant) == []
    end

    test "with no trusted issuer the form is replaced by a hint", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      assert has_element?(view, "#jwt-subjects-no-issuers", "Trusted issuers")
      refute has_element?(view, "form#create-jwt-subject-form")
    end

    test "a subject can be removed", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      user = create_proxy_user(tenant, %{})
      subject = create_subject!(user, issuer, tenant, "remove-me")
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      assert has_element?(view, "#delete-jwt-subject-#{subject.id}[data-confirm]")
      view |> element("#delete-jwt-subject-#{subject.id}") |> render_click()

      assert user_subjects(user, tenant) == []
      refute has_element?(view, "#jwt-subject-#{subject.id}")
    end

    test "the row counts a user's token subjects", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      user = create_proxy_user(tenant, %{})
      create_subject!(user, issuer, tenant, "one")
      create_subject!(user, issuer, tenant, "two")
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-reverse-sign-in-#{user.id}", "Token subjects: 2")
      end)
    end
  end

  describe "unlicensed" do
    setup do
      license_client_auth(false)
      :ok
    end

    test "a user with subjects keeps the button; they list and can be removed", %{
      conn: conn,
      tenant: tenant
    } do
      issuer = create_issuer(tenant, %{name: "Company sign-in"})
      user = create_proxy_user(tenant, %{})
      subject = create_subject!(user, issuer, tenant, "kept")
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      assert has_element?(view, "#jwt-subjects-create-unlicensed")
      refute has_element?(view, "form#create-jwt-subject-form")
      assert has_element?(view, "#jwt-subject-#{subject.id}", "Company sign-in")

      view |> element("#delete-jwt-subject-#{subject.id}") |> render_click()
      assert user_subjects(user, tenant) == []
    end

    test "a user with neither keys nor subjects has no button", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#edit-proxy-user-#{user.id}")
      end)

      refute has_element?(view, "#manage-api-keys-#{user.id}")
    end
  end
end
