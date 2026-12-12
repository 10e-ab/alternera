defmodule AlterneraWeb.TenantShow.ClientsTabEnvironmentTest do
  @moduledoc """
  The Environment of a client (`Client.environment_id`): the select
  of the create and edit modals, the Environment section of the Workbench's
  client tab, and the Environment column of the list. Every
  environment needs the `:environments` licence but the tenant's built-in
  Saved one: without it they offer Saved alone, and a save leaves a stored
  environment the licence no longer covers alone.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.Licensing
  alias Alternera.Testing.Environment
  alias AlterneraWeb.Workbench.ClientItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    staging = create_environment(tenant, "Staging", "#F59E0B")
    production = create_environment(tenant, "Production", "#EF4444")

    {:ok,
     conn: log_in_user(conn, admin), tenant: tenant, staging: staging, production: production}
  end

  defp license_environments(on?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :environments, on?))
  end

  defp create_environment(tenant, name, color) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: name, color: color})
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=clients")
    view
  end

  defp tenant_clients(tenant) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user, tenant),
    do: Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)

  defp open_edit_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#edit-client-#{user.id}")
    end)

    view |> element("#edit-client-#{user.id}") |> render_click()
    assert has_element?(view, "form#edit-client-form")
  end

  defp submit_edit(view, params) do
    view
    |> form("form#edit-client-form", %{"edit_client_form" => params})
    |> render_submit()
  end

  describe "licensed" do
    setup do
      license_environments(true)
      :ok
    end

    test "create offers None and the environments in their order, and stores the pick", %{
      conn: conn,
      tenant: tenant,
      staging: staging,
      production: production
    } do
      view = open_tab(conn, tenant)
      view |> element("#new-client") |> render_click()

      assert has_element?(view, "#create_client_environment option[value='']", "None")

      html = view |> element("#create_client_environment") |> render()
      {staging_at, _} = :binary.match(html, staging.id)
      {production_at, _} = :binary.match(html, production.id)
      assert staging_at < production_at

      view
      |> form("form#create-client-form", %{
        "create_client_form" => %{
          "display_name" => "Staging client",
          "environment_id" => staging.id
        }
      })
      |> render_submit()

      assert [user] = tenant_clients(tenant)
      assert user.environment_id == staging.id
    end

    test "an edit shows the stored environment and None clears it", %{
      conn: conn,
      tenant: tenant,
      staging: staging
    } do
      user = create_client(tenant, %{environment_id: staging.id})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      assert has_element?(
               view,
               "#edit_client_environment option[value='#{staging.id}'][selected]"
             )

      submit_edit(view, %{"environment_id" => ""})

      assert reload_user(user, tenant).environment_id == nil
    end

    test "an edit sets an environment", %{conn: conn, tenant: tenant, production: production} do
      user = create_client(tenant, %{})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      submit_edit(view, %{"environment_id" => production.id})

      assert reload_user(user, tenant).environment_id == production.id
    end

    test "the list names each client's environment", %{
      conn: conn,
      tenant: tenant,
      staging: staging
    } do
      in_staging = create_client(tenant, %{environment_id: staging.id})
      in_none = create_client(tenant, %{})
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#client-environment-#{in_staging.id}", "Staging")
      end)

      assert has_element?(
               view,
               "#client-environment-#{in_staging.id} [style*='#F59E0B']"
             )

      assert has_element?(view, "#client-environment-#{in_none.id}", "—")
    end
  end

  describe "unlicensed" do
    setup do
      license_environments(false)
      :ok
    end

    test "the select offers Saved alone, and an edit keeps the stored environment", %{
      conn: conn,
      tenant: tenant,
      staging: staging
    } do
      {:ok, saved} = Environment.saved(tenant.id)
      user = create_client(tenant, %{environment_id: staging.id})
      view = open_tab(conn, tenant)

      # The list names it, marked, as the select does.
      assert_eventually(fn ->
        assert has_element?(
                 view,
                 "#client-environment-#{user.id}",
                 "needs the environments licence"
               )
      end)

      open_edit_modal(view, user)

      assert has_element?(
               view,
               "#edit_client_environment option[value='#{saved.id}']",
               "Saved"
             )

      assert has_element?(
               view,
               "#edit_client_environment option[value='#{staging.id}']",
               "needs the environments licence"
             )

      submit_edit(view, %{"display_name" => "Renamed"})

      assert %{display_name: "Renamed", environment_id: environment_id} =
               reload_user(user, tenant)

      assert environment_id == staging.id
    end

    test "a client can be sent to Saved", %{conn: conn, tenant: tenant} do
      {:ok, saved} = Environment.saved(tenant.id)
      user = create_client(tenant, %{})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      submit_edit(view, %{"environment_id" => saved.id})

      assert %{environment_id: environment_id} = reload_user(user, tenant)
      assert environment_id == saved.id

      assert_eventually(fn ->
        assert has_element?(view, "#client-environment-#{user.id}", "Saved")
      end)
    end
  end

  describe "the Workbench's client tab" do
    setup %{tenant: tenant} do
      set_feature_flag(:workbench_enabled, true)
      {:ok, client: create_client(tenant, %{display_name: "Billing service"})}
    end

    defp mount_workbench(conn, key) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => key})
      view
    end

    test "sets and clears the environment", %{
      conn: conn,
      tenant: tenant,
      client: client,
      production: production
    } do
      license_environments(true)
      view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

      assert has_element?(view, "#p0-client-nav-environment")

      view
      |> form("#p0-client-environment-form", %{
        "user" => %{"environment_id" => production.id}
      })
      |> render_change()

      view |> element("#wb-client-save") |> render_click()
      assert reload_user(client, tenant).environment_id == production.id

      view
      |> form("#p0-client-environment-form", %{"user" => %{"environment_id" => ""}})
      |> render_change()

      view |> element("#wb-client-save") |> render_click()
      assert reload_user(client, tenant).environment_id == nil
    end

    test "offers Saved alone without the licence", %{
      conn: conn,
      tenant: tenant,
      client: client
    } do
      license_environments(false)
      {:ok, saved} = Environment.saved(tenant.id)
      view = mount_workbench(conn, ClientItem.key(tenant.id, client.id))

      assert has_element?(view, "#p0-client-permissions-form")
      assert has_element?(view, "#p0-client-environment")

      assert [{"", "None"}, {saved.id, "Saved"}] ==
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#p0-client-environment-select option")
               |> Enum.map(
                 &{LazyHTML.attribute(&1, "value") |> hd(), String.trim(LazyHTML.text(&1))}
               )
    end
  end
end
