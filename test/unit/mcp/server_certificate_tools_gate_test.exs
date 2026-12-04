defmodule Alternera.Mcp.ServerCertificateToolsGateTest do
  @moduledoc """
  The MCP server-certificate tools: `list_server_certificates` and
  `get_server_certificate` answer a tenant admin, and
  `delete_server_certificate` still requires the tenant_admin role.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Mcp.ReverseProxyTools
  alias Alternera.SSL.ServerCertificate
  alias Alternera.TestHelpers

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(action, args, tenant, role \\ :tenant_admin) do
    ReverseProxyTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(tenant, role), tenant: tenant.id)
    |> Ash.run_action()
  end

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  test "list and get answer", %{tenant: tenant} do
    assert {:ok, %{server_certificates: [], count: 0}} =
             run(:list_server_certificates, %{}, tenant)

    assert {:error, error} =
             run(:get_server_certificate, %{certificate_id: Ash.UUID.generate()}, tenant)

    assert Exception.message(error) =~ "Server certificate not found"
  end

  test "delete_server_certificate requires the tenant_admin role", %{
    tenant: tenant
  } do
    cert = create_cert!(tenant)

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
