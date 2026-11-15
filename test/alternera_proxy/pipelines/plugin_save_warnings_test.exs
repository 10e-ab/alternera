defmodule AlterneraProxy.Pipelines.PluginSaveWarningsTest do
  @moduledoc """
  The warnings plugins give when a pipeline is saved
  (`Pipelines.PluginSaveWarnings`), through `Pipelines.Validation` as the
  editor and the MCP tools reach it. The Camel step's own check runs
  against a real host in `Plugins.CamelWrittenTest`; here its host is
  configured but not running, which the step says in a warning.

  async: false — the Camel hosts are configured through the application env.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Pipelines.Validation

  @upstream %{"id" => "upstream", "type" => "upstream"}

  @document """
  - route:
      from:
        uri: direct:main
        steps:
          - setBody:
              constant: hi
  """

  setup do
    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    tenant = AlterneraProxy.TestHelpers.create_tenant()
    # The tenant's host, which does not run: its member cannot start.
    entry = %{name: "erp", tenant: tenant.slug, pool: %{min: 0, max: 1}, written_routes: %{}}
    Application.put_env(:alternera_plugin_camel, :hosts, [entry])

    start_supervised!(
      AlterneraProxy.CamelHostRun.unstartable(
        AlterneraProxy.PluginHosts.pool_child(AlterneraProxy.Plugins.Camel, entry, tenant.id)
      )
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    {:ok, tenant_id: tenant.id}
  end

  defp camel(settings),
    do: %{"id" => "erp-call", "plugin" => "camel", "settings" => settings}

  defp validate(tenant_id, before) do
    Validation.validate(
      %{
        name: "orders",
        host_pattern: "api.shop.example",
        before: before,
        implementation: [@upstream]
      },
      tenant_id: tenant_id
    )
  end

  defp checked(result), do: Enum.filter(result.warnings, &(&1 =~ "routes written here"))

  test "a step whose host cannot check its routes warns, and the pipeline is still valid", %{
    tenant_id: t
  } do
    result =
      validate(t, [camel(%{"host" => "erp", "route" => "main", "definition" => @document})])

    assert result.valid

    assert [
             "Step erp-call: the routes written here could not be checked: the host could not start"
           ] =
             checked(result)
  end

  test "a draft checked on every edit leaves the plugins' checks out", %{tenant_id: t} do
    result =
      Validation.validate(
        %{
          name: "orders",
          host_pattern: "api.shop.example",
          before: [camel(%{"host" => "erp", "route" => "main", "definition" => @document})],
          implementation: [@upstream]
        },
        tenant_id: t,
        plugin_checks: false
      )

    assert result.valid
    assert [] = checked(result)
  end

  test "a step calling a host route, or a disabled one, is not checked", %{tenant_id: t} do
    assert [] = t |> validate([camel(%{"host" => "erp", "route" => "greet"})]) |> checked()

    disabled =
      Map.put(
        camel(%{"host" => "erp", "route" => "main", "definition" => @document}),
        "enabled",
        false
      )

    assert [] = t |> validate([disabled]) |> checked()
  end
end
