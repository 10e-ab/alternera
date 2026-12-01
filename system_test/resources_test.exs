# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/proxy_probe.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ResourcesTest do
  @moduledoc """
  Resource packages over REST and MCP against a live proxy (spec 069, T046;
  quickstart steps 8–9).

  Prerequisites:
  - a proxy built with the finance package registered
    (`config :alternera_proxy, :resource_domains, [AlterneraProxy.Resources.Finance]`
    in `config/plugins.exs`) and migrated (`mix alternera.resources.migrate`);
  - a licence that includes `resources`;
  - the System Test tenant and its key (`.system_test_api_key`).

  Point it at a playground with `PHOENIX_PORT` and `API_BASE_URL`. The test
  removes the records it creates. Against a proxy without the finance
  package the file is skipped (`ProxyProbe.finance_skip/0`).
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.SystemTest.ProxyProbe
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  if reason = ProxyProbe.finance_skip(), do: @moduletag(skip: reason)

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url System.get_env("API_BASE_URL", "http://localhost:#{@phoenix_port}")

  setup_all do
    {_proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless phoenix_running, do: raise("Phoenix server must be running on port #{@phoenix_port}")
    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    # A code no earlier run left behind: three letters from the run.
    code = for _ <- 1..3, into: "", do: <<Enum.random(?A..?Z)>>
    %{tenant: tenant, api_key: api_key, code: code}
  end

  defp base(tenant, resource),
    do: "#{@base_url}/api/json/tenants/#{tenant.id}/resources/finance/#{resource}"

  defp json_api(method, url, api_key, body \\ nil) do
    opts = [
      method: method,
      url: url,
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/vnd.api+json"},
        {"content-type", "application/vnd.api+json"}
      ],
      retry: false
    ]

    opts = if body, do: Keyword.put(opts, :body, Jason.encode!(body)), else: opts
    resp = Req.request!(opts)

    body =
      if is_binary(resp.body) and resp.body != "", do: Jason.decode!(resp.body), else: resp.body

    %{resp | body: body}
  end

  defp mcp(tool, arguments, api_key) do
    resp =
      Req.post!("#{@base_url}/mcp",
        json: %{
          jsonrpc: "2.0",
          id: System.unique_integer([:positive]),
          method: "tools/call",
          params: %{name: tool, arguments: %{input: arguments}}
        },
        headers: [{"authorization", "Bearer #{api_key}"}],
        retry: false
      )

    assert resp.status == 200, "MCP #{tool}: #{resp.status} #{inspect(resp.body)}"
    resp.body
  end

  defp mcp_text(body) do
    case body do
      %{"result" => %{"content" => [%{"text" => text} | _]}} -> text
      %{"error" => error} -> inspect(error)
      other -> inspect(other)
    end
  end

  describe "REST" do
    test "creates, filters, updates and deletes a currency", %{
      tenant: tenant,
      api_key: key,
      code: code
    } do
      created =
        json_api(:post, base(tenant, "currency"), key, %{
          "data" => %{
            "type" => "finance.currency",
            "attributes" => %{"code" => code, "name" => "Test #{code}"}
          }
        })

      assert created.status == 201, inspect(created.body)
      id = created.body["data"]["id"]

      try do
        listed = json_api(:get, base(tenant, "currency") <> "?filter[code]=#{code}", key)
        assert listed.status == 200
        assert [%{"id" => ^id, "type" => "finance.currency"}] = listed.body["data"]

        invalid =
          json_api(:post, base(tenant, "currency"), key, %{
            "data" => %{
              "type" => "finance.currency",
              "attributes" => %{"code" => "bad", "name" => "x"}
            }
          })

        assert invalid.status == 400

        assert Enum.any?(
                 invalid.body["errors"],
                 &(&1["source"]["pointer"] == "/data/attributes/code")
               )

        patched =
          json_api(:patch, base(tenant, "currency") <> "/#{id}", key, %{
            "data" => %{
              "type" => "finance.currency",
              "id" => id,
              "attributes" => %{"decimals" => 0}
            }
          })

        assert patched.status == 200
        assert patched.body["data"]["attributes"]["decimals"] == 0
      after
        deleted = json_api(:delete, base(tenant, "currency") <> "/#{id}", key)
        assert deleted.status == 200
      end

      assert json_api(:get, base(tenant, "currency") <> "/#{id}", key).status == 404
    end

    test "a referenced unit answers 409 on delete", %{tenant: tenant, api_key: key, code: code} do
      post = fn attrs ->
        json_api(:post, base(tenant, "unit_of_measure"), key, %{
          "data" => %{"type" => "finance.unit_of_measure", "attributes" => attrs}
        })
      end

      base_unit = post.(%{"code" => "#{code}-BASE", "name" => "Base"})
      assert base_unit.status == 201
      base_id = base_unit.body["data"]["id"]

      child = post.(%{"code" => "#{code}-CHILD", "name" => "Child", "base_unit_id" => base_id})
      assert child.status == 201
      child_id = child.body["data"]["id"]

      refused = json_api(:delete, base(tenant, "unit_of_measure") <> "/#{base_id}", key)
      assert refused.status == 409
      assert [%{"code" => "referenced"} | _] = refused.body["errors"]

      assert json_api(:delete, base(tenant, "unit_of_measure") <> "/#{child_id}", key).status ==
               200

      assert json_api(:delete, base(tenant, "unit_of_measure") <> "/#{base_id}", key).status ==
               200
    end

    test "the routes are in the OpenAPI document" do
      spec = Req.get!("#{@base_url}/api/json/open_api", retry: false).body
      spec = if is_binary(spec), do: Jason.decode!(spec), else: spec
      assert Map.has_key?(spec["paths"], "/tenants/{tenant_id}/resources/finance/currency")
    end
  end

  describe "MCP" do
    test "list_resources names the finance resources", %{api_key: key} do
      text = "list_resources" |> mcp(%{}, key) |> mcp_text()

      for name <- ~w(finance.currency finance.unit_of_measure finance.vat_code) do
        assert text =~ name, "#{name} missing from #{text}"
      end
    end

    test "creates and queries records, and refuses an action the resource does not expose", %{
      tenant: tenant,
      api_key: key,
      code: code
    } do
      created =
        "create_resource_record"
        |> mcp(
          %{resource: "finance.unit_of_measure", fields: %{code: "#{code}-MCP", name: "Via MCP"}},
          key
        )
        |> mcp_text()

      assert created =~ "#{code}-MCP", created

      queried =
        "query_resource_records"
        |> mcp(%{resource: "finance.unit_of_measure", filter: %{code: "#{code}-MCP"}}, key)
        |> mcp_text()

      assert queried =~ "Via MCP", queried

      refused =
        "delete_resource_record"
        |> mcp(%{resource: "finance.unit_of_measure", key: "#{code}-MCP"}, key)
        |> mcp_text()

      assert refused =~ "not_exposed", refused

      # Clean up over REST, which exposes delete.
      listed = json_api(:get, base(tenant, "unit_of_measure") <> "?filter[code]=#{code}-MCP", key)
      [%{"id" => id}] = listed.body["data"]
      assert json_api(:delete, base(tenant, "unit_of_measure") <> "/#{id}", key).status == 200
    end
  end
end

ExUnit.run()
