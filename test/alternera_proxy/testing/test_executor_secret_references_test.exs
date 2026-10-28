defmodule AlterneraProxy.Testing.TestExecutorSecretReferencesTest do
  @moduledoc """
  A mock created from an exchange whose pipeline sent a secret holds the
  reference in its condition, `{{secret.NAME}}`, compared as text. On live
  traffic the step stamped the reference with the exchange's token
  (`Pipelines.WireSecrets`); the request a mock is matched against is
  unstamped first, so the condition still matches.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Testing.{Test, TestExecutor, TestMatcher}

  setup do
    tenant = create_tenant()
    on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)

    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "GET https://partner.example.com/orders",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      response_text_body: "mocked",
      response_headers: %{"content-type" => "text/plain"},
      conditions: %{
        "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
        "1" => %{
          "type" => "header",
          "name" => "authorization",
          "operator" => "equals",
          "value" => "Bearer {{secret.TOKEN}}"
        }
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant}
  end

  defp request(tenant, authorization) do
    %{
      method: "GET",
      url: "https://partner.example.com/orders",
      host: "partner.example.com",
      path: "/orders",
      query_string: "",
      query_params: %{},
      scheme: "https",
      port: 443,
      client_ip: "127.0.0.1",
      headers: %{"authorization" => authorization},
      body: "",
      tenant_id: tenant.id
    }
  end

  test "a condition holding the reference matches the request the step stamped", %{
    tenant: tenant
  } do
    stamped = "Bearer " <> WireSecrets.stamp("TOKEN", WireSecrets.new_token())

    assert {:ok, response} = TestExecutor.execute(request(tenant, stamped), tenant.id)
    assert response.body == "mocked"

    assert {:error, _} = TestExecutor.execute(request(tenant, "Bearer other"), tenant.id)
  end
end
