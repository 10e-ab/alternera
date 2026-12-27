defmodule AlterneraWeb.TenantShow.ClientsTabJwtSubjectsTest do
  @moduledoc """
  The Token subjects block of the client tab
  (`ClientJwtSubject`): the subjects a JWT from a trusted issuer signs
  in as this client with, listed by issuer name and subject, added with an
  issuer select and a subject, removed after a confirm.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers, only: [open_client: 3]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.{ClientJwtSubject, TrustedIssuer}

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=clients")
    view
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
    ClientJwtSubject
    |> Ash.Changeset.for_create(:create, %{
      client_id: user.id,
      trusted_issuer_id: issuer.id,
      tenant_id: tenant.id,
      subject: subject
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp user_subjects(user, tenant) do
    ClientJwtSubject
    |> Ash.Query.filter(client_id == ^user.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp add(view, issuer_id, subject) do
    view
    |> form("form#p0-client-create-jwt-subject", %{
      "jwt_subject" => %{"trusted_issuer_id" => issuer_id, "subject" => subject}
    })
    |> render_submit()
  end

  describe "token subjects" do
    test "a subject is added and listed by issuer name", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant, %{name: "Company sign-in"})
      user = create_client(tenant, %{auth_methods: [:password, :jwt]})
      view = open_client(conn, tenant, user)

      add(view, issuer.id, "  billing-service ")

      assert [subject] = user_subjects(user, tenant)
      assert subject.subject == "billing-service"
      assert subject.trusted_issuer_id == issuer.id

      assert has_element?(view, "#p0-client-jwt-subject-#{subject.id}", "Company sign-in")
      assert has_element?(view, "#p0-client-jwt-subject-#{subject.id}", "billing-service")
    end

    test "a blank subject is refused", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      user = create_client(tenant, %{auth_methods: [:password, :jwt]})
      view = open_client(conn, tenant, user)

      add(view, issuer.id, "   ")

      assert has_element?(view, "#p0-client-jwt-subject-error", "blank")
      assert user_subjects(user, tenant) == []
    end

    test "a subject taken by another client is refused", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      other = create_client(tenant, %{})
      create_subject!(other, issuer, tenant, "shared")
      user = create_client(tenant, %{auth_methods: [:password, :jwt]})
      view = open_client(conn, tenant, user)

      add(view, issuer.id, "shared")

      assert has_element?(view, "#p0-client-jwt-subject-error")
      assert user_subjects(user, tenant) == []
    end

    test "with no trusted issuer the form is replaced by a hint", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{auth_methods: [:password, :jwt]})
      view = open_client(conn, tenant, user)

      assert has_element?(view, "#p0-client-no-issuers", "Trusted issuers")
      refute has_element?(view, "form#p0-client-create-jwt-subject")
    end

    test "a subject can be removed", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      user = create_client(tenant, %{})
      subject = create_subject!(user, issuer, tenant, "remove-me")
      view = open_client(conn, tenant, user)

      assert has_element?(view, "#p0-client-delete-jwt-subject-#{subject.id}[data-confirm]")
      view |> element("#p0-client-delete-jwt-subject-#{subject.id}") |> render_click()

      assert user_subjects(user, tenant) == []
      refute has_element?(view, "#p0-client-jwt-subject-#{subject.id}")
    end

    test "the row counts a client's token subjects", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      user = create_client(tenant, %{})
      create_subject!(user, issuer, tenant, "one")
      create_subject!(user, issuer, tenant, "two")
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#client-reverse-sign-in-#{user.id}", "Token subjects: 2")
      end)
    end
  end
end
