defmodule AlterneraWeb.WorkbenchClientItemTest do
  @moduledoc """
  A client's editor as a Workbench tab (`Workbench.ClientItem`): it
  edits and saves the client, creates one from `client:<tenant>:new` and
  takes the saved client's key, asks before closing over unsaved changes,
  adds credentials at once and deletes the client. The
  Clients tab's rows keep only Edit, Pause and Delete.

  As in `workbench_pipeline_history_item_test.exs`, the hook's events are
  pushed with `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias Alternera.Accounts.{
    Client,
    ClientApiKey,
    ClientJwtSubject,
    ProxyIpAddress,
    TrustedIssuer
  }

  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ClientItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()

    admin =
      create_user(%{
        email: "wb-client-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    client = create_client(tenant, %{display_name: "Billing service"})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, client: client}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp reload(client, tenant),
    do: Ash.get!(Client, client.id, tenant: tenant.id, authorize?: false)

  test "edits a client and saves it", %{conn: conn, tenant: tenant, client: client} do
    view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

    assert has_element?(view, "#workbench-tab-0-select", "Billing service")
    assert has_element?(view, "#p0-client-username", client.username)
    refute has_element?(view, "#wb-client-discard:not([disabled])")

    view
    |> form("#p0-client-permissions-form", %{"user" => %{"test_control_headers" => "true"}})
    |> render_change()

    assert has_element?(view, "#wb-client-discard:not([disabled])")

    view |> element("#wb-client-save") |> render_click()

    assert reload(client, tenant).test_control_headers
    refute has_element?(view, "#wb-client-discard:not([disabled])")
  end

  test "the section list jumps to each section, Delete in red", %{
    conn: conn,
    tenant: tenant,
    client: client
  } do
    view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

    html = render(view)

    # Overrides is shown only where its licence allows.
    for id <- ~w(sign-in access permissions usage delete) do
      assert html =~ ~s(id="p0-client-#{id}"), "no section #{id}"

      assert has_element?(
               view,
               ~s(#p0-client-nav-#{id}[phx-click*="alternera:scroll-into-view"][phx-click*="#p0-client-#{id}"])
             )
    end

    assert has_element?(view, "#p0-client-nav-delete.text-red-700")
  end

  test "Discard puts the form back", %{conn: conn, tenant: tenant, client: client} do
    view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

    view
    |> form("#p0-client-name-form", %{"user" => %{"display_name" => "Renamed"}})
    |> render_change()

    view |> element("#wb-client-discard") |> render_click()

    refute has_element?(view, "#wb-client-discard:not([disabled])")
    assert has_element?(view, ~s(#p0-client-display-name[value="Billing service"]))
    assert reload(client, tenant).display_name == "Billing service"
  end

  test "creates a client and takes its key", %{conn: conn, tenant: tenant} do
    view = mount_workbench(conn, ClientItem.key(tenant.id, :new))

    assert has_element?(view, "#workbench-tab-0-select", "New client")

    view
    |> form("#p0-client-name-form", %{"user" => %{"display_name" => "Payments"}})
    |> render_change()

    view |> element("#wb-client-save") |> render_click()

    [created] =
      Client
      |> Ash.Query.filter(tenant_id == ^tenant.id and display_name == "Payments")
      |> Ash.read!(authorize?: false, tenant: tenant.id)

    assert has_element?(view, "#workbench-tab-0-select", "Payments")

    assert has_element?(
             view,
             "#" <> Workbench.item_dom_id(ClientItem.key(tenant.id, created.id))
           )

    # The password the create made is shown once.
    assert has_element?(view, "#p0-client-reveal", created.username)
  end

  test "Save with no sign-in method is refused", %{conn: conn, tenant: tenant} do
    view = mount_workbench(conn, ClientItem.key(tenant.id, :new))

    view
    |> form("#p0-client-method-method_password", %{"user" => %{"method_password" => "false"}})
    |> render_change()

    view |> element("#wb-client-save") |> render_click()

    assert has_element?(view, "#p0-client-error", "at least one sign-in method")
  end

  test "Close asks first over unsaved changes", %{
    conn: conn,
    tenant: tenant,
    client: client
  } do
    view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

    view
    |> form("#p0-client-name-form", %{"user" => %{"display_name" => "Renamed"}})
    |> render_change()

    view |> element("#workbench-close") |> render_click()
    assert has_element?(view, "#wb-client-close-question")

    view |> element("#wb-client-keep-editing") |> render_click()
    refute has_element?(view, "#wb-client-close-question")

    view |> element("#workbench-close") |> render_click()
    view |> element("#wb-client-discard-close") |> render_click()

    refute has_element?(view, "#workbench-tab-0-select")
    assert reload(client, tenant).display_name == "Billing service"
  end

  # On an installation with several tenants only a super admin may claim
  # an address (`clients_tab_ip_claim_test.exs`).
  test "adds an IP address at once", %{tenant: tenant} do
    super_admin = create_user(%{is_super_admin: true})
    conn = log_in_user(build_conn(), super_admin)
    client = create_client(tenant, %{auth_methods: [:ip]})
    ip = "10.#{rem(System.unique_integer([:positive]), 250)}.79.#{:rand.uniform(250)}"
    view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

    assert has_element?(view, "#p0-client-no-ip")

    view
    |> form("#p0-client-add-ip", %{"ip" => ip, "description" => "build box"})
    |> render_submit()

    assert [%{ip_address: ^ip}] =
             ProxyIpAddress
             |> Ash.Query.filter(client_id == ^client.id)
             |> Ash.read!(authorize?: false, tenant: tenant.id)

    refute has_element?(view, "#p0-client-no-ip")
  end

  test "Delete removes the client and closes the tab", %{
    conn: conn,
    tenant: tenant,
    client: client
  } do
    view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

    view |> element("#p0-client-delete-button") |> render_click()

    assert {:error, _not_found} =
             Ash.get(Client, client.id, tenant: tenant.id, authorize?: false)

    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "a key for another tenant's user does not open", %{conn: conn, client: client} do
    other = create_tenant()
    view = mount_workbench(conn, ClientItem.key(other.id, client.id))

    refute has_element?(view, "#workbench-tab-0-select")
  end

  describe "passwords" do
    test "Regenerate makes a new password and shows it once", %{
      conn: conn,
      tenant: tenant,
      client: client
    } do
      before = reload(client, tenant).password_hash
      view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

      refute has_element?(view, "#p0-client-reveal")
      view |> element("#p0-client-regenerate-password") |> render_click()

      assert has_element?(view, "#p0-client-reveal", client.username)
      refute reload(client, tenant).password_hash == before

      view |> element("#p0-client-dismiss-reveal") |> render_click()
      refute has_element?(view, "#p0-client-reveal")
    end

    test "turning Password on for a client without one makes one on Save", %{
      conn: conn,
      tenant: tenant
    } do
      client = create_client(tenant, %{auth_methods: [:ip]})
      view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

      refute has_element?(view, "#p0-client-regenerate-password")

      view
      |> form("#p0-client-method-method_password", %{
        "user" => %{"method_password" => "true"}
      })
      |> render_change()

      view |> element("#wb-client-save") |> render_click()

      assert :password in reload(client, tenant).auth_methods
      assert has_element?(view, "#p0-client-reveal", client.username)
      assert has_element?(view, "#p0-client-regenerate-password")
    end
  end

  describe "client authentication" do
    test "offers usage plans by name and saves the one picked", %{
      conn: conn,
      tenant: tenant,
      client: client
    } do
      plan =
        Alternera.Accounts.UsagePlan
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: tenant.id, name: "Partner plan", rate_requests: 5, rate_per_seconds: 10},
          tenant: tenant.id
        )
        |> Ash.create!(authorize?: false)

      view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

      assert has_element?(
               view,
               ~s(#p0-client-usage-plan option[value="#{plan.id}"]),
               "Partner plan"
             )

      view
      |> form("#p0-client-usage-plan-form", %{"user" => %{"usage_plan_id" => plan.id}})
      |> render_change()

      view |> element("#wb-client-save") |> render_click()

      assert reload(client, tenant).usage_plan_id == plan.id
    end

    test "creates an API key, shows it once, turns it off and deletes it", %{
      conn: conn,
      tenant: tenant
    } do
      client = create_client(tenant, %{auth_methods: [:password, :api_key]})
      key = ClientItem.key(tenant.id, client.id)
      view = mount_workbench(conn, key)

      view
      |> form("#p0-client-create-api-key", %{"api_key" => %{"name" => "ci"}})
      |> render_submit()

      [api_key] =
        ClientApiKey
        |> Ash.Query.filter(client_id == ^client.id)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert api_key.name == "ci"
      assert has_element?(view, "#p0-client-new-api-key-value-code", "alternera_ck_")
      assert has_element?(view, "#p0-client-api-key-#{api_key.id}")

      # Another tab drawn and this one again: the key is not shown again.
      render_hook(view, "open", %{"item" => ClientItem.key(tenant.id, :new)})
      view |> element("#workbench-tab-0-select") |> render_click()
      refute has_element?(view, "#p0-client-new-api-key")

      view |> element("#p0-client-toggle-api-key-#{api_key.id}") |> render_click()
      refute Ash.get!(ClientApiKey, api_key.id, tenant: tenant.id, authorize?: false).active
      assert has_element?(view, "#p0-client-api-key-state-#{api_key.id}", "Off")

      view |> element("#p0-client-delete-api-key-#{api_key.id}") |> render_click()

      assert {:error, _gone} =
               Ash.get(ClientApiKey, api_key.id, tenant: tenant.id, authorize?: false)

      refute has_element?(view, "#p0-client-api-key-#{api_key.id}")
    end

    test "adds a client ID and secret it already uses, and never shows the secret", %{
      conn: conn,
      tenant: tenant
    } do
      client = create_client(tenant, %{auth_methods: [:password, :api_key]})
      view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))
      secret = "s3cr3t-of-the-old-platform"
      pair = %{"name" => "orders", "existing_id" => "orders-app", "secret" => "short"}

      html =
        view
        |> form("#p0-client-add-client-secret", %{"client_secret" => pair})
        |> render_submit()

      assert has_element?(view, "#p0-client-client-secret-error", "16 to 500 characters")
      assert has_element?(view, "#p0-client-client-secret-id[value=orders-app]")
      refute html =~ "short"

      html =
        view
        |> form("#p0-client-add-client-secret", %{"client_secret" => %{pair | "secret" => secret}})
        |> render_submit()

      refute html =~ secret

      assert [key] =
               ClientApiKey
               |> Ash.Query.filter(client_id == ^client.id)
               |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert key.existing_client_id == "orders-app"
      assert has_element?(view, "#p0-client-api-key-#{key.id} code", "orders-app")
      refute has_element?(view, "#p0-client-client-secret-id[value=orders-app]")
      refute has_element?(view, "#p0-client-client-secret-error")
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

      client = create_client(tenant, %{auth_methods: [:password, :jwt]})
      view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

      view
      |> form("#p0-client-create-jwt-subject", %{
        "jwt_subject" => %{"trusted_issuer_id" => issuer.id, "subject" => "billing-service"}
      })
      |> render_submit()

      [subject] =
        ClientJwtSubject
        |> Ash.Query.filter(client_id == ^client.id)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert subject.subject == "billing-service"
      assert has_element?(view, "#p0-client-jwt-subject-#{subject.id}", "billing-service")

      view |> element("#p0-client-delete-jwt-subject-#{subject.id}") |> render_click()

      assert [] =
               ClientJwtSubject
               |> Ash.Query.filter(client_id == ^client.id)
               |> Ash.read!(authorize?: false, tenant: tenant.id)

      refute has_element?(view, "#p0-client-jwt-subject-#{subject.id}")
    end
  end

  test "the Clients tab's rows keep only Edit, Pause and Delete", %{
    conn: conn,
    tenant: tenant,
    client: client
  } do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=clients")

    assert_eventually(fn -> assert has_element?(view, "#edit-client-#{client.id}") end)
    assert has_element?(view, "#toggle-client-#{client.id}")
    assert has_element?(view, "#delete-client-#{client.id}")
    refute has_element?(view, "#regenerate-client-#{client.id}")
    refute has_element?(view, "#manage-api-keys-#{client.id}")

    # No Workbench runs beside a page under test: the open is queued for
    # the Workbench hook, in the page's tenant's key.
    view |> element("#edit-client-#{client.id}") |> render_click()

    assert_push_event(view, "workbench:open", %{
      item: "client:" <> _rest = key
    })

    assert key == ClientItem.key(tenant.id, client.id)
  end
end
