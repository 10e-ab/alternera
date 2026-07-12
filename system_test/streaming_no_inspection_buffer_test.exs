Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingNoInspectionBufferTest do
  @moduledoc """
  T023 — Acceptance Scenario 8c (spec § 023-streaming-proxy).

  Given a tenant has only header-mutating rules and URL-based mocks (no
  body-touching configuration), when any request flows through the proxy,
  then the proxy streams from the first byte with no inspection buffer.
  The derived `body_inspection_required` flag is `false` for this tenant.

  The `streaming-clean` fixture is configured in `setup_all`: the tenant is
  cleared of all rules/tests, then given exactly one header-mutating rule
  and one URL-based mock — no body matchers, predicates, or body-mutating
  rules — so `body_inspection_required` is derived as false.

  Telemetry is observed via `RemoteTelemetry`, which attaches on the proxy
  node and forwards events to this process. A plain local
  `:telemetry.attach` would never see the events (they fire on the proxy
  node), which would make the "no buffered event" assertion vacuous.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  require Logger

  alias ReactiveProxy.Settings.TenantFlags
  alias ReactiveProxy.SystemTest.Bootstrap
  alias ReactiveProxy.SystemTest.RemoteTelemetry
  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()
  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  # Header rule is scoped to its own path so it does NOT fire on the /noop
  # request below — that keeps the body byte-equality assertion exact while
  # still giving the tenant a header-mutating rule for flag derivation.
  @header_rule_path "/streaming-clean-header"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()

    # `streaming-clean` fixture: start from a clean slate, then add ONLY a
    # header-mutating rule and a URL-based mock. Neither reads the body, so
    # derived `body_inspection_required` is false and no inspection buffer is
    # allocated for requests on this tenant.
    cleanup_all_rules(@tenant_id, api_key)
    cleanup_all_tests(@tenant_id, api_key)

    {:ok, rule} =
      create_routing_rule(
        @tenant_id,
        %{
          name: "streaming-clean header rule",
          host_pattern: "*",
          conditions: [%{type: "path", operator: "equals", pattern: @header_rule_path}],
          enabled: true,
          priority: 1,
          request_transformations: [
            %{type: "headers", add: %{"X-Tenant-Id" => "42"}}
          ]
        },
        api_key
      )

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "streaming-clean url mock",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "equals", "pattern" => "/health"}
          },
          status_code: 200,
          response_text_body: ~s({"status":"ok"})
        },
        api_key
      )

    on_exit(fn ->
      delete_rule(@tenant_id, rule.id, api_key)
      delete_test(@tenant_id, mock.id, api_key)
    end)

    # Force a synchronous TenantFlags refresh on the proxy node so the derived
    # flag deterministically reflects our streaming-clean fixture
    # (body_inspection_required: false). A prior test file may have left the
    # flag true, and destroys during cleanup skip the after-transaction
    # refresh; recompute from the current DB and write the proxy-node ETS the
    # buffer-allocation path reads.
    flags = force_refresh_flags()

    unless Map.get(flags, :body_inspection_required) == false do
      raise "streaming-clean fixture: expected body_inspection_required=false, got #{inspect(flags)}"
    end

    {:ok, api_key: api_key}
  end

  setup do
    handler_id = "streaming-no-buffer-#{System.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [
        [:reactive_proxy, :streaming, :body_inspection, :buffered],
        [:reactive_proxy, :streaming, :body_inspection, :skipped]
      ]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    :ok
  end

  test "header rule + URL mock only: no buffered telemetry, body streams from byte 1" do
    {upstream_port, server_task} = BF.start_capture_upstream(body_bytes: 100_000)

    test_id = "streaming-no-buffer-#{System.unique_integer([:positive])}"
    # 100 KB body — well under any plausible cap. If a buffer were allocated,
    # we'd see a :buffered event. We assert NO :buffered event fires. The
    # request path (/noop) does not match the header rule, so the body streams
    # to upstream verbatim.
    body = :crypto.strong_rand_bytes(100_000)

    request =
      [
        "POST /noop HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingNoBuffer/1.0\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 15_000)

    # Body byte-equality: client bytes reach upstream verbatim (no rule fires
    # on /noop, so the request is forwarded unchanged).
    assert upstream_bytes == request, """
    Body byte-equality violated.
    sent_size=#{byte_size(request)} got_size=#{byte_size(upstream_bytes)}
    """

    # Critical assertion: no inspection buffer was allocated, so neither a
    # :buffered nor a :skipped event fired on the proxy node for this exchange.
    events = RemoteTelemetry.drain(500)

    relevant =
      Enum.filter(events, fn
        {[:reactive_proxy, :streaming, :body_inspection, :buffered], _, _} -> true
        {[:reactive_proxy, :streaming, :body_inspection, :skipped], _, _} -> true
        _ -> false
      end)

    assert relevant == [], """
    Expected NO body inspection telemetry for tenant with body_inspection_required=false,
    got: #{inspect(relevant)}
    """
  end

  test "tenant settings show body_inspection_required: false" do
    settings = SystemTestHelper.get_tenant_settings(@tenant_id)

    # Read derived flag — its presence/value drives inspection-buffer
    # allocation (FR-029c).
    flag = read_flag(settings)

    assert flag == false, """
    Expected body_inspection_required: false for the streaming-clean fixture
    (header-rule + URL-mock only configuration). Got: #{inspect(flag)}.
    Tenant settings: #{inspect(settings)}
    """
  end

  ## Fixture helpers --------------------------------------------------------

  defp read_flag(settings) do
    cond do
      is_map(settings) and Map.has_key?(settings, :body_inspection_required) ->
        Map.get(settings, :body_inspection_required)

      is_map(settings) and Map.has_key?(settings, "body_inspection_required") ->
        Map.get(settings, "body_inspection_required")

      true ->
        :missing
    end
  end

  # Recompute + persist the tenant's derived streaming flags on the proxy node,
  # returning the fresh flags map. Bypasses the async/CRUD-triggered refresh so
  # setup is deterministic regardless of prior-file cleanup.
  defp force_refresh_flags do
    Bootstrap.start_distributed()

    case :rpc.call(proxy_node(), TenantFlags, :refresh_for_tenant, [@tenant_id]) do
      {:ok, flags} -> flags
      other -> raise "TenantFlags.refresh_for_tenant failed: #{inspect(other)}"
    end
  end

  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"reactive_proxy@127.0.0.1"
      val -> String.to_atom(val)
    end
  end

  defp create_routing_rule(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    attrs_with_defaults =
      Map.merge(%{tenant_id: tenant_id, enabled: true, priority: 1}, attrs)

    body = Jason.encode!(%{data: %{type: "routing_rule", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: resp}} ->
        Logger.error("Failed to create routing rule: status=#{status}, body=#{inspect(resp)}")
        {:error, resp}

      {:error, error} ->
        Logger.error("Failed to create routing rule: #{inspect(error)}")
        {:error, error}
    end
  end

  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body = Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: resp}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(resp)}")
        {:error, resp}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"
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

  defp cleanup_all_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => tests}}} ->
        Enum.each(tests, fn %{"id" => id} -> delete_test(tenant_id, id, api_key) end)

      _ ->
        :ok
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"},
      {"accept", "application/vnd.api+json"}
    ]
  end
end

ExUnit.run()
