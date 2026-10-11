# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineSecretVariablesTest do
  @moduledoc """
  Tenant variables in pipeline steps through the live proxy (HTTP/1.1):

    1. A Rewrite step sets a header from a secret (`Bearer
       {{secret.KEY}}`), a header from a plain variable (`{{ENV}}`) and a
       query parameter from the secret. The upstream receives the values;
       the recorded exchange holds the references where they went
       (`request_headers`, `query_params`, `forwarded_url`), with the
       tenant's redaction switched off, and the value nowhere.
    2. A step referencing a variable the tenant does not define fails the
       exchange closed (502 `pipeline_failed`), and nothing reaches the
       upstream: the literal `{{…}}` text is never sent.
    3. A `{{secret.KEY}}` the client writes itself, in a header and the
       query, reaches the upstream as the text it wrote, beside a
       pipeline that sends the secret in another header: only a step's
       reference, stamped with the exchange's token, is resolved.

  The upstream in 1 echoes what it received, so its response body holds
  the value: an upstream echo is recorded as it came (a documented limit),
  and the check covers the request side.

  The header names are not on the default masking list, so the API
  returns the stored values as they are.

  Variables are keyed `SYSTEST_PV_…` and pipelines named `Test: Secret vars
  …`; both are swept on entry and exit. A tenant in compiled mode is
  recompiled after every pipeline change.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secret_variables_test.exs
  """

  use ExUnit.Case, async: false

  require Logger

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @name_prefix "Test: Secret vars"
  @key_prefix "SYSTEST_PV_"
  @secret_value "pv-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    {:ok, mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)
    compiled? = String.starts_with?(mode, "compiled")

    sweep(tenant.id, api_key, compiled?)

    ctx = %{tenant: tenant, api_key: api_key, compiled?: compiled?}
    create_variable!(ctx, "KEY", @secret_value, true)
    create_variable!(ctx, "ENV", "staging", false)

    on_exit(fn -> sweep(tenant.id, api_key, compiled?) end)

    {:ok, ctx}
  end

  test "1. a secret reaches the upstream and is recorded as its reference", ctx do
    {:ok, _} = TestServer.start(scheme: :http)

    create_pipeline!(ctx, "rewrite", "/pv-secret", [
      %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [
            %{
              "type" => "headers",
              "set" => %{
                "X-Partner-Token" => "Bearer {{secret.#{@key_prefix}KEY}}",
                "X-Partner-Env" => "{{#{@key_prefix}ENV}}"
              }
            },
            %{"type" => "query", "add" => %{"pkey" => "{{secret.#{@key_prefix}KEY}}"}}
          ]
        }
      }
    ])

    TestServer.add("/pv-secret",
      via: :get,
      to: fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        body =
          Jason.encode!(%{
            token: Plug.Conn.get_req_header(conn, "x-partner-token"),
            env: Plug.Conn.get_req_header(conn, "x-partner-env"),
            pkey: conn.query_params["pkey"]
          })

        Plug.Conn.send_resp(conn, 200, body)
      end
    )

    {response, test_id} =
      SystemTestHelper.make_proxy_request(to: TestServer.url("/pv-secret?page=2"))

    assert response.status == 200, "the request must reach the TestServer, got #{response.status}"

    received = Jason.decode!(response.body)
    assert received["token"] == ["Bearer #{@secret_value}"]
    assert received["env"] == ["staging"]
    assert received["pkey"] == @secret_value

    exchange = recorded!(ctx.tenant.id, test_id)

    # The request side only: the upstream here echoes the token in its
    # response body, which is recorded as it came (a documented limit).
    request_side =
      Map.take(exchange, [:url, :forwarded_url, :request_headers, :query_params, :original_request])

    refute inspect(request_side, limit: :infinity, printable_limit: :infinity) =~ @secret_value,
           "the secret's value was recorded: #{inspect(request_side)}"

    assert header(exchange.request_headers, "x-partner-token") ==
             "Bearer {{secret.#{@key_prefix}KEY}}"

    assert header(exchange.request_headers, "x-partner-env") == "staging"
    assert URI.decode_www_form(exchange.forwarded_url || "") =~ "pkey={{secret.#{@key_prefix}KEY}}"
  end

  test "2. a variable the tenant does not define fails closed and sends nothing", ctx do
    {:ok, _} = TestServer.start(scheme: :http)

    create_pipeline!(ctx, "missing", "/pv-missing", [
      %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [
            %{"type" => "headers", "set" => %{"X-Partner-Token" => "{{#{@key_prefix}NOT_DEFINED}}"}}
          ]
        }
      }
    ])

    # No route is registered: a request reaching the TestServer would fail
    # the test there.
    {response, _test_id} = SystemTestHelper.make_proxy_request(to: TestServer.url("/pv-missing"))

    assert response.status == 502
    assert response.body =~ "pipeline_failed"
  end

  test "3. a reference the client writes reaches the upstream as its text", ctx do
    {:ok, _} = TestServer.start(scheme: :http)
    reference = "{{secret.#{@key_prefix}KEY}}"

    create_pipeline!(ctx, "client", "/pv-client", [
      %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [
            %{"type" => "headers", "set" => %{"X-Partner-Token" => "Bearer #{reference}"}}
          ]
        }
      }
    ])

    TestServer.add("/pv-client",
      via: :get,
      to: fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        body =
          Jason.encode!(%{
            token: Plug.Conn.get_req_header(conn, "x-partner-token"),
            client: Plug.Conn.get_req_header(conn, "x-client-token"),
            ckey: conn.query_params["ckey"]
          })

        Plug.Conn.send_resp(conn, 200, body)
      end
    )

    {response, _test_id} =
      SystemTestHelper.make_proxy_request(
        to: TestServer.url("/pv-client?ckey=" <> URI.encode_www_form(reference)),
        headers: [{"x-client-token", reference}]
      )

    assert response.status == 200, "the request must reach the TestServer, got #{response.status}"

    received = Jason.decode!(response.body)
    assert received["token"] == ["Bearer #{@secret_value}"]
    assert received["client"] == [reference]
    assert received["ckey"] == reference
  end

  ## helpers

  defp header(headers, name) do
    Enum.find_value(headers || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  defp recorded!(tenant_id, test_id) do
    found = SystemTestHelper.wait_for_exchange_by_test_id(tenant_id, test_id, timeout: 5_000)
    assert found != nil, "exchange #{test_id} was not recorded"
    found
  end

  defp create_variable!(ctx, suffix, value, secret?) do
    attrs = %{
      key: @key_prefix <> suffix,
      value: value,
      is_secret: secret?,
      is_global: true,
      tenant_id: ctx.tenant.id
    }
    url = "#{@phoenix_base_url}/tenants/#{ctx.tenant.id}/variables"
    body = Jason.encode!(%{data: %{type: "variable", attributes: attrs}})

    case Req.post(url, body: body, headers: auth_headers(ctx.api_key), retry: false) do
      {:ok, %{status: status}} when status in [200, 201] -> :ok
      other -> flunk("failed to create variable #{attrs.key}: #{inspect(other)}")
    end
  end

  defp create_pipeline!(ctx, name, path_prefix, steps) do
    attrs = %{
      name: "#{@name_prefix} #{name}",
      enabled: true,
      host_pattern: "^localhost.*$",
      priority: 1,
      tenant_id: ctx.tenant.id,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => path_prefix}],
      on_receive: steps
    }

    url = "#{@phoenix_base_url}/tenants/#{ctx.tenant.id}/pipelines"
    body = Jason.encode!(%{data: %{type: "pipeline", attributes: attrs}})

    id =
      case Req.post(url, body: body, headers: auth_headers(ctx.api_key), retry: false) do
        {:ok, %{status: status, body: resp}} when status in [200, 201] ->
          get_in(resp, ["data", "id"])

        other ->
          flunk("failed to create pipeline #{attrs.name}: #{inspect(other)}")
      end

    propagate(ctx.tenant.id, ctx.compiled?)
    id
  end

  defp propagate(tenant_id, compiled?) do
    if compiled? do
      case SystemTestHelper.compile_and_activate_pipelines(tenant_id) do
        {:ok, _} -> :ok
        {:error, reason} -> raise "failed to recompile pipelines: #{inspect(reason)}"
      end
    end

    SystemTestHelper.invalidate_pipelines_cache(tenant_id)
    Process.sleep(400)
  end

  defp sweep(tenant_id, api_key, compiled?) do
    deleted = sweep_collection(tenant_id, api_key, "pipelines", "name", @name_prefix)
    sweep_collection(tenant_id, api_key, "variables", "key", @key_prefix)
    if deleted > 0, do: propagate(tenant_id, compiled?)
  end

  defp sweep_collection(tenant_id, api_key, collection, field, prefix) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/#{collection}"

    case Req.get(url, headers: auth_headers(api_key), retry: false) do
      {:ok, %{status: 200, body: body}} ->
        (body["data"] || [])
        |> Enum.filter(&String.starts_with?(get_in(&1, ["attributes", field]) || "", prefix))
        |> Enum.map(fn item ->
          case Req.delete("#{url}/#{item["id"]}", headers: auth_headers(api_key), retry: false) do
            {:ok, %{status: s}} when s in [200, 204, 404] ->
              :ok

            other ->
              Logger.error("Failed to delete #{collection} #{item["id"]}: #{inspect(other)}")
          end
        end)
        |> length()

      other ->
        Logger.error("Failed to list #{collection} for cleanup: #{inspect(other)}")
        0
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
