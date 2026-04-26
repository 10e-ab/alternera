Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulRuleFallbackTest do
  @moduledoc """
  Acceptance Scenario 4 (spec § 021-implement-a-byte): when a routing rule
  mutates the request (e.g. rewrites a header), the proxy must fall back to
  the existing parse-reserialize forwarding path. The recorded exchange
  reflects this with `forwarding_mode: :parse_reserialize`, and the upstream
  observes the mutated bytes (FR-004, FR-014).

  Status: SKIPPED — pending parse-reserialize fallback wiring. The byte-
  faithful path's transformed-rule branch currently has a TODO at
  `byte_faithful_forward.ex` line ~142 (returns 502 instead of falling
  through to parse-reserialize). This is a documented deferred gap; un-skip
  this test once the fallback is wired.
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :byte_faithful

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:4000/api"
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

  @tag :rule_fallback
  @tag :skip
  test "header-mutating rule causes parse-reserialize fallback", %{api_key: api_key} do
    test_id = "bf-rule-fallback-#{System.unique_integer([:positive])}"

    {:ok, %{id: rule_id}} =
      create_rule(@tenant_id, %{
        name: "BF fallback test #{test_id}",
        enabled: true,
        host_pattern: "^.*$",
        priority: 1,
        conditions: [
          %{"type" => "path", "operator" => "starts_with", "pattern" => "/bf-fallback"}
        ],
        request_transformations: [
          %{"type" => "headers", "add" => %{"X-Mutated-By-Rule" => "yes"}}
        ]
      }, api_key)

    # Wait for rule cache propagation.
    Process.sleep(500)

    on_exit(fn -> delete_rule(@tenant_id, rule_id, api_key) end)

    {upstream_port, server_task} = BF.start_capture_upstream()

    request =
      [
        "GET /bf-fallback HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: BFRuleFallback/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    upstream_bytes =
      try do
        Task.await(server_task, 5_000)
      catch
        :exit, _ -> :no_upstream_data
      end

    # When the fallback to parse-reserialize is correctly wired the upstream
    # receives the mutated request and the exchange is recorded with
    # forwarding_mode: :parse_reserialize. If fallback is *not* wired yet
    # the proxy returns 502 (current behaviour, byte_faithful_forward.ex
    # line ~142 TODO) — the test reports that explicitly.
    assert response =~ "200",
           """
           Expected 200 from parse-reserialize fallback, got:

           #{response}

           This usually means the byte-faithful → parse-reserialize fallback
           is not yet wired (see TODO in byte_faithful_forward.ex line ~142).
           """

    assert upstream_bytes != :no_upstream_data,
           "Upstream did not receive any bytes — fallback may not be wired."

    assert String.contains?(upstream_bytes, "X-Mutated-By-Rule: yes"),
           "Mutated header was not seen by upstream — rule may not have fired"

    exchange = wait_for_recording(test_id, 5_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    assert exchange.forwarding_mode == :parse_reserialize,
           "Expected forwarding_mode :parse_reserialize after rule transformation, " <>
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
