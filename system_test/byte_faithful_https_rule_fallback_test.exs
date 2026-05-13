Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulHttpsRuleFallbackTest do
  @moduledoc """
  T057a verification: when a routing rule mutates the request inside an
  HTTPS-via-CONNECT-MITM tunnel, the proxy must fall back to the
  parse-reserialize SSL handler and the upstream must observe the mutated
  bytes (FR-004, FR-014 over TLS).

  Mirrors `byte_faithful_rule_fallback_test.exs` for the HTTPS path.
  Before T057a, the SSL byte-faithful dispatcher logged and closed on
  fallback; this test pins the wired-up behaviour.
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :byte_faithful

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_rules(@tenant_id, api_key)

    on_exit(fn -> cleanup_all_rules(@tenant_id, api_key) end)

    {:ok, api_key: api_key}
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  test "header-mutating rule causes parse-reserialize fallback over HTTPS", %{api_key: api_key} do
    test_id = "bf-https-rule-fallback-#{System.unique_integer([:positive])}"

    {:ok, %{id: rule_id}} =
      create_rule(@tenant_id, %{
        name: "BF HTTPS fallback test #{test_id}",
        enabled: true,
        host_pattern: "^.*$",
        priority: 1,
        conditions: [
          %{"type" => "path", "operator" => "starts_with", "pattern" => "/bf-https-fallback"}
        ],
        request_transformations: [
          %{"type" => "headers", "add" => %{"X-Mutated-By-Rule" => "yes"}}
        ]
      }, api_key)

    Process.sleep(500)

    on_exit(fn -> delete_rule(@tenant_id, rule_id, api_key) end)

    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    request =
      [
        "GET /bf-https-fallback HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: BFHttpsRuleFallback/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", upstream_port)
    :ok = :ssl.send(ssl_sock, request)
    response = BF.recv_tls_response(ssl_sock, 5_000)
    :ssl.close(ssl_sock)

    upstream_bytes =
      try do
        Task.await(server_task, 5_000)
      catch
        :exit, _ -> :no_upstream_data
      end

    assert response =~ "200",
           """
           Expected 200 from parse-reserialize fallback over HTTPS, got:

           #{response}

           This usually means T057a (SSL fallback wiring) is not active or
           parse-reserialize SSL handling failed for the replayed bytes.
           """

    assert upstream_bytes != :no_upstream_data,
           "Upstream did not receive any bytes — HTTPS fallback may not be wired."

    assert is_binary(upstream_bytes),
           "TLS upstream did not return captured bytes. Got: #{inspect(upstream_bytes)}"

    assert String.contains?(upstream_bytes, "X-Mutated-By-Rule: yes"),
           "Mutated header was not seen by HTTPS upstream — rule may not have fired"

    exchange = wait_for_recording(test_id, 5_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    assert exchange.forwarding_mode == :parse_reserialize,
           "Expected forwarding_mode :parse_reserialize after rule transformation over HTTPS, " <>
             "got #{inspect(exchange.forwarding_mode)}"
  end

  defp wait_for_recording(test_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(test_id, deadline)
  end

  defp do_wait(test_id, deadline) do
    case query_by_test_id(test_id) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(100)
          do_wait(test_id, deadline)
        else
          nil
        end

      ex ->
        ex
    end
  end

  defp query_by_test_id(test_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^@tenant_id)
         |> Ash.Query.filter(
           fragment("? @> ?", request_headers, ^%{"x-test-request-id" => test_id})
         )
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [ex]} -> ex
      _ -> nil
    end
  end

  defp create_rule(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"
    attrs_with_tenant = Map.put(attrs, :tenant_id, tenant_id)

    body =
      Jason.encode!(%{
        data: %{type: "routing_rule", attributes: attrs_with_tenant}
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        rule_id = get_in(response_body, ["data", "id"])
        {:ok, %{id: rule_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create rule: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create rule: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp cleanup_all_rules(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => rules}}} ->
        Enum.each(rules, fn %{"id" => id} -> delete_rule(tenant_id, id, api_key) end)

      _ ->
        :ok
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end
end

ExUnit.run()
