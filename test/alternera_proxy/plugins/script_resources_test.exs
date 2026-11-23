defmodule AlterneraProxy.Plugins.ScriptResourcesTest do
  @moduledoc """
  Lua's `resources.get` (spec 069, T052) against the proxy's host and the
  finance package's records: a hit as a table, a miss as nil, another
  failure as `resource_error`, and the licence. Not async: the script runs
  in a sandbox worker, which reads the database through the shared
  sandbox connection.
  """
  # async: false — the script's sandbox worker shares the test's connection.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Plugins.PluginHost
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxy.ScriptStep

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    {:ok, _} =
      Records.create(Registry.get("finance.vat_code"), %{tenant_id: tenant.id, actor: admin}, %{
        code: "SE25",
        rate: "25",
        country_code: "SE"
      })

    %{tenant: tenant.id}
  end

  defp run(tenant, source) do
    {:ok, opts} =
      ScriptStep.init(%{"direction" => "response", "language" => "lua", "source" => source})

    context = %{
      tenant_id: tenant,
      pipeline_id: "00000000-0000-0000-0000-000000000001",
      pipeline_name: "script",
      step: 1,
      phase: :response_body,
      content_type: "application/json"
    }

    {result, _log} = with_log(fn -> ScriptStep.run("{}", opts, context, []) end)
    result
  end

  test "a hit is a table of the record", %{tenant: t} do
    assert {:ok, "SE25 SE", _summary} =
             run(
               t,
               ~s|local v = resources.get("finance.vat_code", "SE25") return v.code .. " " .. v.country_code|
             )
  end

  test "a miss is nil", %{tenant: t} do
    assert {:ok, "nil", _summary} =
             run(t, ~s|return tostring(resources.get("finance.vat_code", "NOPE"))|)
  end

  test "an unknown resource fails the step with resource_error", %{tenant: t} do
    assert {:error, "resource_error", message} =
             run(t, ~s|return resources.get("finance.vat_cod", "SE25")|)

    assert message =~ "no resource finance.vat_cod"
  end

  # The test override is the calling process's, which the sandbox worker
  # does not see: the host is asked directly.
  test "without the :resources feature the host refuses", %{tenant: t} do
    assert {:ok, %{"code" => "SE25"}} = PluginHost.resource_get(t, "finance.vat_code", "SE25")

    Licensing.put_test_override(
      :features,
      Map.put(Map.new(Licensing.configured_features()), :resources, false)
    )

    assert {:error, :unlicensed} =
             PluginHost.resource_get(t, "finance.vat_code", "SE25")
  end
end
