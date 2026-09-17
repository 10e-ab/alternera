defmodule ReactiveProxy.Mcp.ServerCertificateToolsGateTest do
  @moduledoc """
  The MCP server-certificate write tools refused calls without the
  `reverse_proxy` licensed feature, but `list_server_certificates` and
  `get_server_certificate` answered regardless. All five tools now share the
  gate.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.ReverseProxyTools
  alias ReactiveProxy.TestHelpers

  defp actor, do: %{__metadata__: %{api_key: %{role: :tenant_admin}}}

  defp run(action, args, tenant) do
    ReverseProxyTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(), tenant: tenant.id)
    |> Ash.run_action()
  end

  defp put_reverse_proxy_feature(enabled) do
    global = Application.get_env(:reactive_proxy, :features, %{})

    ReactiveProxy.Licensing.put_test_override(
      :features,
      Map.put(global, :reverse_proxy, enabled)
    )
  end

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  test "list and get answer while the feature is licensed", %{tenant: tenant} do
    put_reverse_proxy_feature(true)

    assert {:ok, %{server_certificates: [], count: 0}} =
             run(:list_server_certificates, %{}, tenant)

    assert {:error, error} =
             run(:get_server_certificate, %{certificate_id: Ash.UUID.generate()}, tenant)

    assert Exception.message(error) =~ "Server certificate not found"
  end

  test "list and get refuse without the feature", %{tenant: tenant} do
    put_reverse_proxy_feature(false)

    assert {:error, error} = run(:list_server_certificates, %{}, tenant)
    assert Exception.message(error) =~ "feature_not_licensed"

    assert {:error, error} =
             run(:get_server_certificate, %{certificate_id: Ash.UUID.generate()}, tenant)

    assert Exception.message(error) =~ "feature_not_licensed"
  end
end
