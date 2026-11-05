defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabApiKeysTest do
  @moduledoc """
  Reverse-door client sign-in on the proxy-users tab: the API keys modal of a
  proxy user, the "Reverse sites" field of the create and edit modals, and
  saving a user with no forward sign-in method.

  Creating a key, choosing sites and a user without methods need the
  `:client_auth` licence feature. Without it the keys a user already has are
  still listed and can be turned off or deleted, so a lapsed install can
  revoke them.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]

  require Ash.Query

  alias AlterneraProxy.Accounts.{ProxyUser, ProxyUserApiKey}
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  # Scoped to this test process and the LiveView it spawns, so the module
  # stays async.
  defp license_client_auth(on?),
    do: Licensing.put_test_override(:features, %{client_auth: on?})

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=proxy")
    view
  end

  defp tenant_proxy_users(tenant) do
    ProxyUser
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user, tenant),
    do: Ash.get!(ProxyUser, user.id, tenant: tenant.id, authorize?: false)

  defp user_keys(user, tenant) do
    ProxyUserApiKey
    |> Ash.Query.filter(proxy_user_id == ^user.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  # Keys are created past the policy, so a test can seed one without the
  # licence.
  defp create_key!(user, tenant, name) do
    ProxyUserApiKey
    |> Ash.Changeset.for_create(:create, %{
      proxy_user_id: user.id,
      tenant_id: tenant.id,
      name: name
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_keys_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#manage-api-keys-#{user.id}")
    end)

    view |> element("#manage-api-keys-#{user.id}") |> render_click()
    assert has_element?(view, "#proxy-user-api-keys-#{user.id}")
  end

  defp open_create_modal(view) do
    view |> element("#new-proxy-user") |> render_click()
    assert has_element?(view, "form#create-proxy-user-form")
  end

  defp submit_create(view, params) do
    view
    |> form("form#create-proxy-user-form", %{"create_proxy_user_form" => params})
    |> render_submit()
  end

  defp open_edit_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#edit-proxy-user-#{user.id}")
    end)

    view |> element("#edit-proxy-user-#{user.id}") |> render_click()
    assert has_element?(view, "form#edit-proxy-user-form")
  end

  describe "API keys, licensed" do
    setup do
      license_client_auth(true)
      :ok
    end

    test "a new key is shown once, and not after the modal is reopened", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      assert has_element?(view, "#api-keys-empty")

      view
      |> form("form#create-api-key-form", %{
        "api_key" => %{"name" => "Billing service", "expires_on" => ""}
      })
      |> render_submit()

      assert [key] = user_keys(user, tenant)
      assert key.name == "Billing service"
      assert key.expires_at == nil

      assert has_element?(view, "#new-api-key-warning", "will not be shown again")
      plaintext = view |> element("#new-api-key-value-code") |> render()
      assert plaintext =~ ProxyUserApiKey.key_prefix()
      assert ProxyUserApiKey.hash(key_text(plaintext)) == key.key_hash

      assert has_element?(view, "#api-key-#{key.id}", key.key_hint)
      assert has_element?(view, "#api-key-state-#{key.id}", "Active")

      view |> element("#api-keys-close") |> render_click()
      open_keys_modal(view, user)

      refute has_element?(view, "#new-api-key")
      refute render(view) =~ key_text(plaintext)
      assert has_element?(view, "#api-key-#{key.id}")
    end

    test "an expiry date is stored as the end of that day", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      date = Date.add(Date.utc_today(), 30)

      view
      |> form("form#create-api-key-form", %{
        "api_key" => %{"name" => "Expiring", "expires_on" => Date.to_iso8601(date)}
      })
      |> render_submit()

      assert [key] = user_keys(user, tenant)
      assert key.expires_at == DateTime.new!(date, ~T[23:59:59], "Etc/UTC")
    end

    test "a past expiry date is refused", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      view
      |> form("form#create-api-key-form", %{
        "api_key" => %{
          "name" => "Old",
          "expires_on" => Date.to_iso8601(Date.add(Date.utc_today(), -1))
        }
      })
      |> render_submit()

      assert has_element?(view, "#api-key-error", "already passed")
      assert user_keys(user, tenant) == []
    end

    test "a key can be turned off and on again", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      key = create_key!(user, tenant, "Toggle me")
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      view |> element("#toggle-api-key-#{key.id}") |> render_click()
      assert [%{active: false}] = user_keys(user, tenant)
      assert has_element?(view, "#api-key-state-#{key.id}", "Off")

      view |> element("#toggle-api-key-#{key.id}") |> render_click()
      assert [%{active: true}] = user_keys(user, tenant)
      assert has_element?(view, "#api-key-state-#{key.id}", "Active")
    end

    test "a key can be deleted", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      key = create_key!(user, tenant, "Delete me")
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      assert has_element?(view, "#delete-api-key-#{key.id}[data-confirm]")
      view |> element("#delete-api-key-#{key.id}") |> render_click()

      assert user_keys(user, tenant) == []
      refute has_element?(view, "#api-key-#{key.id}")
      assert has_element?(view, "#api-keys-empty")
    end
  end

  describe "API keys, unlicensed" do
    setup do
      license_client_auth(false)
      :ok
    end

    test "a user without keys has no keys button", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#edit-proxy-user-#{user.id}")
      end)

      refute has_element?(view, "#manage-api-keys-#{user.id}")
    end

    test "existing keys are listed and can be turned off and deleted, not created", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_proxy_user(tenant, %{})
      key = create_key!(user, tenant, "Legacy")
      other = create_key!(user, tenant, "Other")
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      refute has_element?(view, "form#create-api-key-form")
      assert has_element?(view, "#api-keys-create-unlicensed")
      assert has_element?(view, "#api-key-#{key.id}")

      view |> element("#toggle-api-key-#{key.id}") |> render_click()
      assert Enum.find(user_keys(user, tenant), &(&1.id == key.id)).active == false

      view |> element("#delete-api-key-#{other.id}") |> render_click()
      assert [%{id: id}] = user_keys(user, tenant)
      assert id == key.id
    end

    test "a crafted create is refused", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      create_key!(user, tenant, "Legacy")
      view = open_tab(conn, tenant)
      open_keys_modal(view, user)

      view
      |> with_target("#proxy-users-tab")
      |> render_click("create_api_key", %{"api_key" => %{"name" => "Sneaky", "expires_on" => ""}})

      assert [%{name: "Legacy"}] = user_keys(user, tenant)
    end
  end

  describe "reverse sites and forward methods, licensed" do
    setup do
      license_client_auth(true)
      :ok
    end

    test "create stores the chosen sites, with only the API key method", %{
      conn: conn,
      tenant: tenant
    } do
      site_a =
        create_reverse_site!(tenant, name: "Alpha", hostname: "alpha.test", upstream_port: 4001)

      _site_b =
        create_reverse_site!(tenant, name: "Beta", hostname: "beta.test", upstream_port: 4002)

      view = open_tab(conn, tenant)
      open_create_modal(view)

      assert has_element?(view, "#create_proxy_user_method_api_key")
      assert has_element?(view, "#create_proxy_user_method_jwt")
      assert has_element?(view, "#create_proxy_user_reverse_site_#{site_a.id}")

      submit_create(view, %{
        "display_name" => "Reverse client",
        "method_password" => "false",
        "method_api_key" => "true",
        "method_ip" => "false",
        "method_client_cert" => "false",
        "all_reverse_sites" => "false",
        "reverse_site_ids" => ["", site_a.id]
      })

      refute has_element?(view, "#create-proxy-user-error")
      assert [user] = tenant_proxy_users(tenant)
      assert user.auth_methods == [:api_key]
      assert user.all_reverse_sites == false
      assert user.reverse_site_ids == [site_a.id]

      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-auth-method-api_key-#{user.id}")
      end)

      assert has_element?(view, "#proxy-user-reverse-sign-in-#{user.id}")
    end

    test "edit stores all sites, and hides the site list while it is ticked", %{
      conn: conn,
      tenant: tenant
    } do
      site =
        create_reverse_site!(tenant, name: "Alpha", hostname: "alpha.test", upstream_port: 4001)

      user = create_proxy_user(tenant, %{reverse_site_ids: [site.id]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      assert has_element?(view, "#edit_proxy_user_reverse_site_#{site.id}[checked]")
      refute has_element?(view, "#edit_proxy_user_reverse_site_list.hidden")

      view
      |> form("form#edit-proxy-user-form", %{
        "edit_proxy_user_form" => %{"all_reverse_sites" => "true"}
      })
      |> render_change()

      assert has_element?(view, "#edit_proxy_user_reverse_site_list.hidden")

      view
      |> form("form#edit-proxy-user-form", %{
        "edit_proxy_user_form" => %{"all_reverse_sites" => "true"}
      })
      |> render_submit()

      reloaded = reload_user(user, tenant)
      assert reloaded.all_reverse_sites == true
      # The hidden list still travelled with the submit.
      assert reloaded.reverse_site_ids == [site.id]
    end

    test "unticking every site empties the list", %{conn: conn, tenant: tenant} do
      site =
        create_reverse_site!(tenant, name: "Alpha", hostname: "alpha.test", upstream_port: 4001)

      user = create_proxy_user(tenant, %{reverse_site_ids: [site.id]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)

      view
      |> element("form#edit-proxy-user-form")
      |> render_submit(%{
        "edit_proxy_user_form" => %{
          "display_name" => user.display_name,
          "method_password" => "true",
          "all_reverse_sites" => "false",
          "reverse_site_ids" => [""]
        }
      })

      assert reload_user(user, tenant).reverse_site_ids == []
    end

    test "edit can trade every forward method for an API key, not for nothing", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)

      view
      |> form("form#edit-proxy-user-form", %{
        "edit_proxy_user_form" => %{"method_password" => "false"}
      })
      |> render_submit()

      assert has_element?(view, "#edit-proxy-user-error", "at least one")
      assert reload_user(user, tenant).auth_methods == [:password]

      view
      |> form("form#edit-proxy-user-form", %{
        "edit_proxy_user_form" => %{"method_password" => "false", "method_api_key" => "true"}
      })
      |> render_submit()

      refute has_element?(view, "#edit-proxy-user-error")
      assert reload_user(user, tenant).auth_methods == [:api_key]
    end
  end

  describe "reverse sites and forward methods, unlicensed" do
    setup do
      license_client_auth(false)
      :ok
    end

    test "no reverse-sites field, and a user without methods is refused", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      refute has_element?(view, "#create_proxy_user_reverse_sites_field")
      refute has_element?(view, "#create_proxy_user_method_api_key")
      refute has_element?(view, "#create_proxy_user_method_jwt")
      assert has_element?(view, "#create_proxy_user_methods_hint")

      submit_create(view, %{
        "display_name" => "Nothing",
        "method_password" => "false",
        "method_ip" => "false",
        "method_client_cert" => "false"
      })

      assert has_element?(view, "#create-proxy-user-error", "at least one")
      assert tenant_proxy_users(tenant) == []
    end

    test "edit refuses dropping every method and leaves stored sites alone", %{
      conn: conn,
      tenant: tenant
    } do
      site_id = Ecto.UUID.generate()

      user = create_proxy_user(tenant, %{all_reverse_sites: true, reverse_site_ids: [site_id]})

      view = open_tab(conn, tenant)
      open_edit_modal(view, user)
      refute has_element?(view, "#edit_proxy_user_reverse_sites_field")

      view
      |> form("form#edit-proxy-user-form", %{
        "edit_proxy_user_form" => %{"method_password" => "false"}
      })
      |> render_submit()

      assert has_element?(view, "#edit-proxy-user-error", "at least one")

      view
      |> element("form#edit-proxy-user-form")
      |> render_submit(%{
        "edit_proxy_user_form" => %{
          "display_name" => "Renamed",
          "method_password" => "true",
          "all_reverse_sites" => "false",
          "reverse_site_ids" => [""]
        }
      })

      reloaded = reload_user(user, tenant)
      assert reloaded.display_name == "Renamed"
      assert reloaded.all_reverse_sites == true
      assert reloaded.reverse_site_ids == [site_id]
    end
  end

  # The code block's text, without the markup around it.
  defp key_text(html) do
    html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()
  end
end
