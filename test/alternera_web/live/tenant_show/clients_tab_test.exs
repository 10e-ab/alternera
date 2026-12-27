defmodule AlterneraWeb.ClientsTabTest do
  @moduledoc """
  T036 — Tests for the Clients tab, and the client tab its rows open in the
  Workbench, under the 029 unified auth model:
  `auth_methods` ([:password, :ip, :client_cert], min 1) + `auth_match`
  (:any OR / :all AND) replaced the old `auth_mode` /
  `require_credentials_with_cert` pair.

  Covers: a new client (method switches + any/all control, at-least-one
  validation), an edit (method/operator changes, minted password when
  :password is newly enabled on a previously password-less user),
  regenerate-button gating on :password, and method badges + operator chip
  in the row display.

  The tab loads its rows via Task + send_update, so row assertions poll
  with `assert_eventually/1`.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [change_client: 2, open_client: 3, save_client: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.SSL.ProxyClientCertificate
  alias Alternera.Test.MtlsFixtures

  setup do
    # Binding a certificate to a client goes through the cert resource's
    # :update action, which is gated on the :secure_ingress licence.
    global = Application.get_env(:alternera, :features, %{})
    Alternera.Licensing.put_test_override(:features, Map.put(global, :secure_ingress, true))

    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin =
      create_user(%{
        email: "clients-admin-#{unique_id}@test.com",
        name: "Clients Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=clients"

  # Row assertions poll with TestHelpers.assert_eventually/1 — the tab streams
  # rows from an async Task (send_update), so first render may still be loading.

  defp tenant_clients(tenant) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user, tenant) do
    Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)
  end

  defp register_unassigned_cert!(tenant, name, client_id \\ nil) do
    ProxyClientCertificate
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: name,
        cert_pem: MtlsFixtures.fixtures().client.cert_pem,
        client_id: client_id
      },
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create!()
  end

  defp reload_cert(cert) do
    Ash.get!(ProxyClientCertificate, cert.id,
      authorize?: false,
      tenant: cert.tenant_id
    )
  end

  # Rows are read whole and sliced in memory, and the read has no ORDER BY, so
  # the tests below assert on WHICH ids are on a page, never on their order.
  defp visible_user_ids(view, ids) do
    Enum.filter(ids, &has_element?(view, "#edit-client-#{&1}"))
  end

  @pagination "[data-palette-section='Clients'] [data-palette-pagination]"

  describe "a new client" do
    test "create with selected methods and operator persists", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      view = open_client(log_in_user(conn, admin), tenant, :new)

      # Method checkboxes and the any/all control are present.
      assert has_element?(view, "#p0-client-method_password")
      assert has_element?(view, "#p0-client-method_ip")
      assert has_element?(view, "#p0-client-method_client_cert")
      assert has_element?(view, "#p0-client-auth-match-any")
      assert has_element?(view, "#p0-client-auth-match-all")

      save_client(view, %{
        "display_name" => "CI Pipeline",
        "method_password" => "true",
        "method_ip" => "true",
        "method_client_cert" => "false",
        "auth_match" => "all"
      })

      # Password is among the methods, so the one-time credentials box shows
      # the minted password.
      assert has_element?(view, "#p0-client-reveal")
      assert has_element?(view, "#p0-client-toggle-password")

      assert [user] = tenant_clients(tenant)
      assert user.display_name == "CI Pipeline"
      assert Enum.sort(user.auth_methods) == [:ip, :password]
      assert user.auth_match == :all
      assert user.password_hash != "not_used"

      # Row renders method badges plus the operator chip.
      {:ok, view, _html} = live(log_in_user(conn, admin), tab_path(tenant))

      assert_eventually(fn ->
        assert has_element?(view, "#client-auth-method-password-#{user.id}", "Password")
        assert has_element?(view, "#client-auth-method-ip-#{user.id}", "IP")
        assert has_element?(view, "#client-auth-operator-#{user.id}", "all of")
      end)
    end

    test "create with no method selected shows an error and creates nothing", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      view = open_client(log_in_user(conn, admin), tenant, :new)

      save_client(view, %{
        "display_name" => "No Methods",
        "method_password" => "false",
        "method_ip" => "false",
        "method_client_cert" => "false",
        "auth_match" => "any"
      })

      assert has_element?(
               view,
               "#p0-client-error",
               "Turn on at least one sign-in method"
             )

      # Nothing was created.
      assert tenant_clients(tenant) == []
    end
  end

  describe "an edit" do
    test "changes methods and operator and persists", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      user = create_client(tenant, %{auth_methods: [:password], auth_match: :any})

      view = open_client(log_in_user(conn, admin), tenant, user)

      # Prefilled from the user: password checked, ip/client_cert unchecked,
      # any selected.
      assert has_element?(view, "#p0-client-method_password[checked]")
      refute has_element?(view, "#p0-client-method_ip[checked]")
      refute has_element?(view, "#p0-client-method_client_cert[checked]")
      assert has_element?(view, "#p0-client-auth-match-any[aria-checked='true']")

      assert has_element?(
               view,
               "input#p0-client-display-name[value='#{user.display_name}']"
             )

      save_client(view, %{
        "display_name" => user.display_name,
        "method_password" => "true",
        "method_ip" => "true",
        "method_client_cert" => "false",
        "auth_match" => "all"
      })

      reloaded = reload_user(user, tenant)
      assert Enum.sort(reloaded.auth_methods) == [:ip, :password]
      assert reloaded.auth_match == :all

      # Password was already a live method — no new credentials box.
      refute has_element?(view, "#p0-client-reveal")
    end

    test "submitting with no method selected shows an error and does not persist", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      user = create_client(tenant, %{auth_methods: [:password], auth_match: :any})

      view = open_client(log_in_user(conn, admin), tenant, user)

      save_client(view, %{
        "display_name" => user.display_name,
        "method_password" => "false",
        "method_ip" => "false",
        "method_client_cert" => "false",
        "auth_match" => "any"
      })

      assert has_element?(
               view,
               "#p0-client-error",
               "Turn on at least one sign-in method"
             )

      reloaded = reload_user(user, tenant)
      assert reloaded.auth_methods == [:password]
    end

    test "enabling password on an IP-only user surfaces the minted password once", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      user = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      assert user.password_hash == "not_used"

      view = open_client(log_in_user(conn, admin), tenant, user)

      save_client(view, %{
        "display_name" => user.display_name,
        "method_password" => "true",
        "method_ip" => "true",
        "method_client_cert" => "false",
        "auth_match" => "any"
      })

      # A real password was minted and stored.
      reloaded = reload_user(user, tenant)
      assert Enum.sort(reloaded.auth_methods) == [:ip, :password]
      assert reloaded.password_hash != "not_used"

      # The one-time credentials box appears with the reveal control...
      assert has_element?(view, "#p0-client-reveal")
      assert has_element?(view, "#p0-client-toggle-password")

      # ...and is gone once dismissed (shown exactly once).
      view
      |> element("#p0-client-dismiss-reveal")
      |> render_click()

      refute has_element?(view, "#p0-client-reveal")
    end
  end

  describe "certificate-first workflow" do
    test "an unassigned certificate can be picked while creating the client", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # The point of the flip: register the certificate FIRST, with no client
      # to bind it to, then create the client and select it. Previously the
      # certificate could not exist without a client and the client could not
      # authenticate without a certificate.
      cert = register_unassigned_cert!(tenant, "laptop-cert")
      assert cert.client_id == nil

      view = open_client(log_in_user(conn, admin), tenant, :new)

      # The picker only appears once client-cert auth is selected.
      refute has_element?(view, "#p0-client-certificates")

      change_client(view, %{"method_client_cert" => "true"})

      assert has_element?(view, "#p0-client-certificates")
      assert has_element?(view, "#p0-client-cert-#{cert.id}")

      save_client(view, %{
        "display_name" => "Acme",
        "method_password" => "false",
        "method_ip" => "false",
        "method_client_cert" => "true",
        "auth_match" => "any",
        "cert_ids" => [cert.id]
      })

      assert [user] = tenant_clients(tenant)
      assert user.auth_methods == [:client_cert]

      assert reload_cert(cert).client_id == user.id,
             "the certificate selected at create time must be bound to the new client"
    end

    test "ticking Client certificate keeps the client's own certificate ticked and bound", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # A certificate bound to a client who does not sign in by certificate
      # yet: registered for them, the method ticked later.
      user = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      cert = register_unassigned_cert!(tenant, "waiting-cert", user.id)

      view = open_client(log_in_user(conn, admin), tenant, user)

      change_client(view, %{"method_client_cert" => "true"})

      assert has_element?(view, "#p0-client-cert-#{cert.id}[checked]")

      save_client(view, %{})

      assert :client_cert in reload_user(user, tenant).auth_methods
      assert reload_cert(cert).client_id == user.id
    end

    test "unchecking a certificate releases it without deleting it", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      user = create_client(tenant, %{auth_methods: [:client_cert], auth_match: :any})
      cert = register_unassigned_cert!(tenant, "bound-cert", user.id)
      assert reload_cert(cert).client_id == user.id

      view = open_client(log_in_user(conn, admin), tenant, user)

      # Already-bound certificates start checked.
      assert has_element?(view, "#p0-client-cert-#{cert.id}[checked]")

      save_client(view, %{"cert_ids" => [""]})

      released = reload_cert(cert)
      assert released.client_id == nil, "unchecking must unbind the certificate"
      assert released.id == cert.id, "unbinding must not delete the certificate"
    end

    test "the certificate list refreshes when a client create binds a certificate", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # The certificates render on the Clients page, beside the Workbench, so
      # binding there has to tell the page to re-read — otherwise a certificate the operator
      # just assigned still reads "Unassigned" until a page reload.
      cert = register_unassigned_cert!(tenant, "sibling-refresh-cert")

      conn = log_in_user(conn, admin)
      {:ok, page, _html} = live(conn, tab_path(tenant))

      assert_eventually(fn ->
        assert has_element?(page, "#access-certificate-unassigned-#{cert.id}")
      end)

      conn
      |> open_client(tenant, :new)
      |> save_client(%{
        "display_name" => "Sibling Refresh",
        "method_password" => "false",
        "method_ip" => "false",
        "method_client_cert" => "true",
        "auth_match" => "any",
        "cert_ids" => [cert.id]
      })

      assert_eventually(fn ->
        refute has_element?(page, "#access-certificate-unassigned-#{cert.id}"),
               "the certificate section must drop the Unassigned marker once the cert is bound"
      end)
    end

    test "deleting a client leaves its certificate behind, unassigned", %{tenant: tenant} do
      user = create_client(tenant, %{auth_methods: [:client_cert], auth_match: :any})
      cert = register_unassigned_cert!(tenant, "survivor-cert", user.id)

      :ok = Ash.destroy(user, authorize?: false, tenant: tenant.id)

      surviving = reload_cert(cert)
      assert surviving.client_id == nil
    end
  end

  describe "regenerate password" do
    test "reveals the new password in the one-time credentials box", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # Regenerating invalidates the old password, so failing to show the new
      # one locks the operator out with no way to recover it. The reveal used
      # to be assigned to a key the template never rendered.
      user = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      original_hash = user.password_hash

      view = open_client(log_in_user(conn, admin), tenant, user)

      # Two steps: the browser asks before the event is sent (a test click
      # skips the dialog, so the attribute is what is checked here).
      assert has_element?(view, "#p0-client-regenerate-password[data-confirm]")

      view |> element("#p0-client-regenerate-password") |> render_click()

      assert has_element?(view, "#p0-client-reveal"),
             "the regenerated password must be revealed, not silently discarded"

      assert has_element?(view, "#p0-client-toggle-password")
      assert render(view) =~ user.username

      # It really rotated, and the reveal can be dismissed.
      assert [reloaded] = tenant_clients(tenant)
      assert reloaded.password_hash != original_hash

      view |> element("#p0-client-dismiss-reveal") |> render_click()
      refute has_element?(view, "#p0-client-reveal")
    end
  end

  describe "pagination" do
    test "shows ten rows per page and reaches the eleventh on page 2", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      ids =
        for _ <- 1..11 do
          create_client(tenant, %{auth_methods: [:password], auth_match: :any}).id
        end

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert_eventually(fn ->
        assert length(visible_user_ids(view, ids)) == 10
      end)

      page_one = visible_user_ids(view, ids)
      assert has_element?(view, @pagination)

      view |> element(@pagination <> " button", "Next") |> render_click()

      page_two = visible_user_ids(view, ids)

      assert page_two == ids -- page_one,
             "page 2 must show exactly the row that did not fit on page 1"

      assert length(page_two) == 1

      # ...and back again.
      view |> element(@pagination <> " button", "Previous") |> render_click()
      assert visible_user_ids(view, ids) == page_one
    end

    test "renders no pagination control when every client fits on one page", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      ids =
        for _ <- 1..3 do
          create_client(tenant, %{auth_methods: [:password], auth_match: :any}).id
        end

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert_eventually(fn ->
        assert length(visible_user_ids(view, ids)) == 3
      end)

      refute has_element?(view, @pagination)
    end
  end

  describe "row display" do
    test "regenerate button is hidden for clients without the password method", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      ip_user = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      pw_user = create_client(tenant, %{auth_methods: [:password], auth_match: :any})

      conn = log_in_user(conn, admin)

      assert conn
             |> open_client(tenant, pw_user)
             |> has_element?("#p0-client-regenerate-password")

      refute conn
             |> open_client(tenant, ip_user)
             |> has_element?("#p0-client-regenerate-password")
    end

    test "method badges, operator chip, and client-cert warnings render", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      cert_user =
        create_client(tenant, %{auth_methods: [:password, :client_cert], auth_match: :all})

      solo_user = create_client(tenant, %{auth_methods: [:password], auth_match: :any})

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      assert_eventually(fn ->
        assert has_element?(
                 view,
                 "#client-auth-method-password-#{cert_user.id}",
                 "Password"
               )

        assert has_element?(view, "#client-auth-method-client_cert-#{cert_user.id}", "Cert")
        assert has_element?(view, "#client-auth-operator-#{cert_user.id}", "all of")
      end)

      # client_cert selected but no registered certificate — warning shown.
      assert has_element?(view, "#client-no-cert-warning-#{cert_user.id}")

      # :all with client_cert — TLS-only note shown.
      assert has_element?(view, "#client-tls-only-note-#{cert_user.id}")

      # Single-method user: badge but no operator chip, no cert warnings.
      assert has_element?(view, "#client-auth-method-password-#{solo_user.id}")
      refute has_element?(view, "#client-auth-operator-#{solo_user.id}")
      refute has_element?(view, "#client-no-cert-warning-#{solo_user.id}")
      refute has_element?(view, "#client-tls-only-note-#{solo_user.id}")
    end
  end
end
