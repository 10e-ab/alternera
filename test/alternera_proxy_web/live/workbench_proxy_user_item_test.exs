defmodule AlterneraProxyWeb.WorkbenchProxyUserItemTest do
  @moduledoc """
  A proxy user's editor as a Workbench tab (`Workbench.ProxyUserItem`): it
  edits and saves the user, creates one from `proxy-user:<tenant>:new` and
  takes the saved user's key, asks before closing over unsaved changes,
  adds credentials at once and deletes the user. With the Workbench on, the
  Proxy Users tab's rows keep only Edit, Pause and Delete.

  As in `workbench_pipeline_history_item_test.exs`, the hook's events are
  pushed with `render_hook/3`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias AlterneraProxy.Accounts.{
    ProxyIpAddress,
    ProxyUser,
    ProxyUserApiKey,
    ProxyUserJwtSubject,
    TrustedIssuer
  }

  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ProxyUserItem
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()

    admin =
      create_user(%{
        email: "wb-proxy-user-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    proxy_user = create_proxy_user(tenant, %{display_name: "Billing service"})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, proxy_user: proxy_user}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp reload(proxy_user, tenant),
    do: Ash.get!(ProxyUser, proxy_user.id, tenant: tenant.id, authorize?: false)

  test "edits a user and saves it", %{conn: conn, tenant: tenant, proxy_user: proxy_user} do
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

    assert has_element?(view, "#workbench-tab-0-select", "Billing service")
    assert has_element?(view, "#p0-proxy-user-username", proxy_user.username)
    refute has_element?(view, "#wb-proxy-user-discard:not([disabled])")

    view
    |> form("#p0-proxy-user-permissions-form", %{"user" => %{"test_control_headers" => "true"}})
    |> render_change()

    assert has_element?(view, "#wb-proxy-user-discard:not([disabled])")

    view |> element("#wb-proxy-user-save") |> render_click()

    assert reload(proxy_user, tenant).test_control_headers
    refute has_element?(view, "#wb-proxy-user-discard:not([disabled])")
  end

  test "the section list jumps to each section, Delete in red", %{
    conn: conn,
    tenant: tenant,
    proxy_user: proxy_user
  } do
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

    html = render(view)

    # Overrides is shown only where its licence allows.
    for id <- ~w(sign-in access permissions usage delete) do
      assert html =~ ~s(id="p0-proxy-user-#{id}"), "no section #{id}"

      assert has_element?(
               view,
               ~s(#p0-proxy-user-nav-#{id}[phx-click*="alternera:scroll-into-view"][phx-click*="#p0-proxy-user-#{id}"])
             )
    end

    assert has_element?(view, "#p0-proxy-user-nav-delete.text-red-700")
  end

  test "Discard puts the form back", %{conn: conn, tenant: tenant, proxy_user: proxy_user} do
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

    view
    |> form("#p0-proxy-user-name-form", %{"user" => %{"display_name" => "Renamed"}})
    |> render_change()

    view |> element("#wb-proxy-user-discard") |> render_click()

    refute has_element?(view, "#wb-proxy-user-discard:not([disabled])")
    assert has_element?(view, ~s(#p0-proxy-user-display-name[value="Billing service"]))
    assert reload(proxy_user, tenant).display_name == "Billing service"
  end

  test "creates a user and takes its key", %{conn: conn, tenant: tenant} do
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, :new))

    assert has_element?(view, "#workbench-tab-0-select", "New proxy user")

    view
    |> form("#p0-proxy-user-name-form", %{"user" => %{"display_name" => "Payments"}})
    |> render_change()

    view |> element("#wb-proxy-user-save") |> render_click()

    [created] =
      ProxyUser
      |> Ash.Query.filter(tenant_id == ^tenant.id and display_name == "Payments")
      |> Ash.read!(authorize?: false, tenant: tenant.id)

    assert has_element?(view, "#workbench-tab-0-select", "Payments")

    assert has_element?(
             view,
             "#" <> Workbench.item_dom_id(ProxyUserItem.key(tenant.id, created.id))
           )

    # The password the create made is shown once.
    assert has_element?(view, "#p0-proxy-user-reveal", created.username)
  end

  test "Save with no sign-in method is refused", %{conn: conn, tenant: tenant} do
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, :new))

    view
    |> form("#p0-proxy-user-method-method_password", %{"user" => %{"method_password" => "false"}})
    |> render_change()

    view |> element("#wb-proxy-user-save") |> render_click()

    assert has_element?(view, "#p0-proxy-user-error", "at least one sign-in method")
  end

  test "Close asks first over unsaved changes", %{
    conn: conn,
    tenant: tenant,
    proxy_user: proxy_user
  } do
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

    view
    |> form("#p0-proxy-user-name-form", %{"user" => %{"display_name" => "Renamed"}})
    |> render_change()

    view |> element("#workbench-close") |> render_click()
    assert has_element?(view, "#wb-proxy-user-close-question")

    view |> element("#wb-proxy-user-keep-editing") |> render_click()
    refute has_element?(view, "#wb-proxy-user-close-question")

    view |> element("#workbench-close") |> render_click()
    view |> element("#wb-proxy-user-discard-close") |> render_click()

    refute has_element?(view, "#workbench-tab-0-select")
    assert reload(proxy_user, tenant).display_name == "Billing service"
  end

  # On an installation with several tenants only a super admin may claim
  # an address (`proxy_users_tab_ip_claim_test.exs`).
  test "adds an IP address at once", %{tenant: tenant} do
    super_admin = create_user(%{is_super_admin: true})
    conn = log_in_user(build_conn(), super_admin)
    proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip]})
    ip = "10.#{rem(System.unique_integer([:positive]), 250)}.79.#{:rand.uniform(250)}"
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

    assert has_element?(view, "#p0-proxy-user-no-ip")

    view
    |> form("#p0-proxy-user-add-ip", %{"ip" => ip, "description" => "build box"})
    |> render_submit()

    assert [%{ip_address: ^ip}] =
             ProxyIpAddress
             |> Ash.Query.filter(proxy_user_id == ^proxy_user.id)
             |> Ash.read!(authorize?: false, tenant: tenant.id)

    refute has_element?(view, "#p0-proxy-user-no-ip")
  end

  test "Delete removes the user and closes the tab", %{
    conn: conn,
    tenant: tenant,
    proxy_user: proxy_user
  } do
    view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

    view |> element("#p0-proxy-user-delete-button") |> render_click()

    assert {:error, _not_found} =
             Ash.get(ProxyUser, proxy_user.id, tenant: tenant.id, authorize?: false)

    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "a key for another tenant's user does not open", %{conn: conn, proxy_user: proxy_user} do
    other = create_tenant()
    view = mount_workbench(conn, ProxyUserItem.key(other.id, proxy_user.id))

    refute has_element?(view, "#workbench-tab-0-select")
  end

  describe "passwords" do
    test "Regenerate makes a new password and shows it once", %{
      conn: conn,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      before = reload(proxy_user, tenant).password_hash
      view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

      refute has_element?(view, "#p0-proxy-user-reveal")
      view |> element("#p0-proxy-user-regenerate-password") |> render_click()

      assert has_element?(view, "#p0-proxy-user-reveal", proxy_user.username)
      refute reload(proxy_user, tenant).password_hash == before

      view |> element("#p0-proxy-user-dismiss-reveal") |> render_click()
      refute has_element?(view, "#p0-proxy-user-reveal")
    end

    test "turning Password on for a user without one makes one on Save", %{
      conn: conn,
      tenant: tenant
    } do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip]})
      view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

      refute has_element?(view, "#p0-proxy-user-regenerate-password")

      view
      |> form("#p0-proxy-user-method-method_password", %{
        "user" => %{"method_password" => "true"}
      })
      |> render_change()

      view |> element("#wb-proxy-user-save") |> render_click()

      assert :password in reload(proxy_user, tenant).auth_methods
      assert has_element?(view, "#p0-proxy-user-reveal", proxy_user.username)
      assert has_element?(view, "#p0-proxy-user-regenerate-password")
    end
  end

  describe "with client authentication licensed" do
    setup do
      features = Map.new(Licensing.configured_features())
      Licensing.put_test_override(:features, Map.put(features, :client_auth, true))
      :ok
    end

    test "offers usage plans by name and saves the one picked", %{
      conn: conn,
      tenant: tenant,
      proxy_user: proxy_user
    } do
      plan =
        AlterneraProxy.Accounts.UsagePlan
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: tenant.id, name: "Partner plan", rate_requests: 5, rate_per_seconds: 10},
          tenant: tenant.id
        )
        |> Ash.create!(authorize?: false)

      view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

      assert has_element?(
               view,
               ~s(#p0-proxy-user-usage-plan option[value="#{plan.id}"]),
               "Partner plan"
             )

      view
      |> form("#p0-proxy-user-usage-plan-form", %{"user" => %{"usage_plan_id" => plan.id}})
      |> render_change()

      view |> element("#wb-proxy-user-save") |> render_click()

      assert reload(proxy_user, tenant).usage_plan_id == plan.id
    end

    test "creates an API key, shows it once, turns it off and deletes it", %{
      conn: conn,
      tenant: tenant
    } do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:password, :api_key]})
      key = ProxyUserItem.key(tenant.id, proxy_user.id)
      view = mount_workbench(conn, key)

      view
      |> form("#p0-proxy-user-create-api-key", %{"api_key" => %{"name" => "ci"}})
      |> render_submit()

      [api_key] =
        ProxyUserApiKey
        |> Ash.Query.filter(proxy_user_id == ^proxy_user.id)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert api_key.name == "ci"
      assert has_element?(view, "#p0-proxy-user-new-api-key-value-code", "alternera_ck_")
      assert has_element?(view, "#p0-proxy-user-api-key-#{api_key.id}")

      # Another tab drawn and this one again: the key is not shown again.
      render_hook(view, "open", %{"item" => ProxyUserItem.key(tenant.id, :new)})
      view |> element("#workbench-tab-0-select") |> render_click()
      refute has_element?(view, "#p0-proxy-user-new-api-key")

      view |> element("#p0-proxy-user-toggle-api-key-#{api_key.id}") |> render_click()
      refute Ash.get!(ProxyUserApiKey, api_key.id, tenant: tenant.id, authorize?: false).active
      assert has_element?(view, "#p0-proxy-user-api-key-state-#{api_key.id}", "Off")

      view |> element("#p0-proxy-user-delete-api-key-#{api_key.id}") |> render_click()

      assert {:error, _gone} =
               Ash.get(ProxyUserApiKey, api_key.id, tenant: tenant.id, authorize?: false)

      refute has_element?(view, "#p0-proxy-user-api-key-#{api_key.id}")
    end

    test "adds and removes a token subject", %{conn: conn, tenant: tenant} do
      tag = System.unique_integer([:positive])

      issuer =
        TrustedIssuer
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Issuer #{tag}",
            issuer: "https://login-#{tag}.example.com/",
            jwks_url: "https://login-#{tag}.example.com/jwks.json",
            audiences: ["orders-api"]
          },
          tenant: tenant.id
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      proxy_user = create_proxy_user(tenant, %{auth_methods: [:password, :jwt]})
      view = mount_workbench(conn, ProxyUserItem.key(tenant.id, proxy_user.id))

      view
      |> form("#p0-proxy-user-create-jwt-subject", %{
        "jwt_subject" => %{"trusted_issuer_id" => issuer.id, "subject" => "billing-service"}
      })
      |> render_submit()

      [subject] =
        ProxyUserJwtSubject
        |> Ash.Query.filter(proxy_user_id == ^proxy_user.id)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert subject.subject == "billing-service"
      assert has_element?(view, "#p0-proxy-user-jwt-subject-#{subject.id}", "billing-service")

      view |> element("#p0-proxy-user-delete-jwt-subject-#{subject.id}") |> render_click()

      assert [] =
               ProxyUserJwtSubject
               |> Ash.Query.filter(proxy_user_id == ^proxy_user.id)
               |> Ash.read!(authorize?: false, tenant: tenant.id)

      refute has_element?(view, "#p0-proxy-user-jwt-subject-#{subject.id}")
    end
  end

  test "the Proxy Users tab's rows keep only Edit, Pause and Delete", %{
    conn: conn,
    tenant: tenant,
    proxy_user: proxy_user
  } do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=proxy")

    assert_eventually(fn -> assert has_element?(view, "#edit-proxy-user-#{proxy_user.id}") end)
    assert has_element?(view, "#toggle-proxy-user-#{proxy_user.id}")
    assert has_element?(view, "#delete-proxy-user-#{proxy_user.id}")
    refute has_element?(view, "#regenerate-proxy-user-#{proxy_user.id}")
    refute has_element?(view, "#manage-api-keys-#{proxy_user.id}")

    # No Workbench runs beside a page under test: the open is queued for
    # the Workbench hook, in the page's tenant's key.
    view |> element("#edit-proxy-user-#{proxy_user.id}") |> render_click()

    assert_push_event(view, "workbench:open", %{
      item: "proxy-user:" <> _rest = key
    })

    assert key == ProxyUserItem.key(tenant.id, proxy_user.id)
  end
end
