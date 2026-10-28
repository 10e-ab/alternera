defmodule AlterneraProxy.Mcp.ServerCertificateToolsGateTest do
  @moduledoc """
  The MCP server-certificate write tools refused calls without the
  `reverse_proxy` licensed feature, but `list_server_certificates` and
  `get_server_certificate` answered regardless. All five tools now share the
  gate — except `delete_server_certificate`, which is deliberately exempt
  (see `AlterneraProxy.Mcp.ReverseProxyTools.delete_server_certificate` and
  `AlterneraProxy.SSL.ServerCertificate`'s policy block): deleting a
  certificate moves the tenant toward the free-tier default and must stay
  possible after a licence lapse.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.ReverseProxyTools
  alias AlterneraProxy.SSL.ServerCertificate
  alias AlterneraProxy.TestHelpers

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(action, args, tenant, role \\ :tenant_admin) do
    ReverseProxyTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(tenant, role), tenant: tenant.id)
    |> Ash.run_action()
  end

  defp put_reverse_proxy_feature(enabled) do
    global = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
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

  test "delete_server_certificate answers regardless of the feature (unlike list/get)", %{
    tenant: tenant
  } do
    put_reverse_proxy_feature(true)
    cert = create_cert!(tenant)

    put_reverse_proxy_feature(false)

    assert {:ok, %{deleted: true}} =
             run(:delete_server_certificate, %{certificate_id: cert.id}, tenant)
  end

  test "delete_server_certificate still requires the tenant_admin role when unlicensed", %{
    tenant: tenant
  } do
    put_reverse_proxy_feature(true)
    cert = create_cert!(tenant)

    put_reverse_proxy_feature(false)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(:delete_server_certificate, %{certificate_id: cert.id}, tenant, :test_admin)
  end

  defp create_cert!(tenant) do
    today = Date.utc_today()
    validity = {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, 365))}
    hostname = "gate-#{System.unique_integer([:positive])}.example.com"

    suite =
      :public_key.pkix_test_data(%{
        root: [{:key, {:rsa, 2048, 65_537}}],
        peer: [
          {:key, {:rsa, 2048, 65_537}},
          {:validity, validity},
          {:extensions,
           [{:Extension, {2, 5, 29, 17}, false, [{:dNSName, String.to_charlist(hostname)}]}]}
        ]
      })

    {key_type, key_der} = suite[:key]

    ServerCertificate
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Gate cert #{System.unique_integer([:positive])}",
        cert_pem: :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}]),
        key_pem: :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
