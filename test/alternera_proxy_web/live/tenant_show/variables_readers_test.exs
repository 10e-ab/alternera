defmodule AlterneraProxyWeb.TenantShow.VariablesReadersTest do
  @moduledoc """
  The Variables tab marks the global variables a plugin host of the
  tenant reads (its entry's `variables`, `Pipelines.VariableReaders`):
  a badge per host on the row, a delete confirmation naming the host, and
  the names a host reads that the tenant does not define above the table.
  The host is a Camel pool at `min: 0` whose member cannot start, so no
  JVM runs.

  async: false — the pool registers in the Camel kind's registry, which
  every test shares.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Testing.Variable

  @name "erp-readers"

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant(%{slug: "readers-#{unique_id}"})

    admin =
      create_user(%{
        email: "var-readers-admin-#{unique_id}@test.com",
        name: "Var Readers Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    entry = %{
      name: @name,
      tenant: tenant.slug,
      pool: %{min: 0, max: 1},
      variables: ["ERP_SCHEMA", "secret.ERP_PASSWORD"]
    }

    start_supervised!(CamelHostRun.unstartable(PluginHosts.pool_child(Camel, entry, tenant.id)))

    {:ok, tenant: tenant, admin: admin}
  end

  defp create_global(tenant, key, secret?) do
    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: key, value: "value-#{key}", is_global: true, is_secret: secret?},
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  test "a variable a host reads carries its badge, and one it reads but no one defined is listed",
       %{conn: conn, tenant: tenant, admin: admin} do
    schema = create_global(tenant, "ERP_SCHEMA", false)
    other = create_global(tenant, "OTHER", false)
    # Plain, so it is not the host's secret.ERP_PASSWORD.
    create_global(tenant, "ERP_PASSWORD", false)

    {:ok, view, _html} =
      live(log_in_user(conn, admin), "/tenants/#{tenant.id}?tenants_tab=variables")

    assert view |> element("#variable-readers-#{schema.id}") |> render() =~ "Camel host #{@name}"
    refute has_element?(view, "#variable-readers-#{other.id}")

    assert view |> element("#delete-variable-#{schema.id}") |> render() =~
             "Camel host #{@name} reads this variable"

    assert view |> element("#delete-variable-#{other.id}") |> render() =~
             "Are you sure you want to delete this variable?"

    assert view |> element("#missing-variables") |> render() =~ "secret.ERP_PASSWORD"
    refute has_element?(view, "#missing-variable-ERP_SCHEMA")
  end

  test "a create says what a host still lacks", %{conn: conn, tenant: tenant, admin: admin} do
    {:ok, view, _html} =
      live(log_in_user(conn, admin), "/tenants/#{tenant.id}?tenants_tab=variables")

    view |> element("button", "New Variable") |> render_click()

    view
    |> form("#variable-form", %{"variable_form" => %{"key" => "ERP_SCHEMA", "value" => "dbo"}})
    |> render_submit()

    assert_push_event(view, "notification", %{message: message})

    assert message =~
             "Camel host #{@name} still lacks secret.ERP_PASSWORD and starts once it is defined"

    refute message =~ "restarts"
  end

  test "a save says what it means to the hosts that read the variable",
       %{conn: conn, tenant: tenant, admin: admin} do
    schema = create_global(tenant, "ERP_SCHEMA", false)
    create_global(tenant, "ERP_PASSWORD", true)

    {:ok, view, _html} =
      live(log_in_user(conn, admin), "/tenants/#{tenant.id}?tenants_tab=variables")

    save = fn form ->
      view |> element("#edit-variable-#{schema.id}") |> render_click()
      view |> form("#variable-form", %{"variable_form" => form}) |> render_submit()
      assert_push_event(view, "notification", %{message: message})
      message
    end

    # A description alone changes nothing a host reads.
    html = save.(%{"key" => "ERP_SCHEMA", "value" => "value-ERP_SCHEMA", "description" => "d"})
    assert html =~ "Variable updated"
    refute html =~ "restarts with the new value"

    html = save.(%{"key" => "ERP_SCHEMA", "value" => "sales", "description" => "d"})
    assert html =~ "Camel host #{@name} restarts with the new value"

    html = save.(%{"key" => "ERP_SCHEMA_OLD", "value" => "sales", "description" => "d"})
    assert html =~ "Camel host #{@name} no longer finds ERP_SCHEMA and stops"
    refute html =~ "restarts with the new value"
  end
end
