Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingPipelineHostRewriteTlsTest do
  @moduledoc """
  A `rewrite_host` pipeline must, end-to-end through the real proxy:

    1. REDIRECT the upstream connection to the rewritten host:port (not just
       change the `Host` header), and
    2. PRESERVE the inbound HTTPS scheme when the rewrite target is a TLS
       listener on a non-"x443" port (e.g. a local gateway HTTPS listener on
       8112).

  Regression for a customer's `erp.local:443 -> localhost:81xx` pipelines. Two bugs
  were in play:
    * the rewrite changed only the Host header while the proxy kept dialing the
      original host (`:econnrefused` against erp.local:443), and
    * once that was fixed, `rewrite_host` downgraded internal non-443 targets to
      plaintext http, so the proxy spoke plaintext to a TLS upstream and the
      connection was closed (Bad Gateway / 502).

  This test inbound-connects HTTPS via CONNECT-MITM to a DEAD port (nothing
  listening) and relies solely on the pipeline to redirect the upstream to a live
  TLS capture server on a random non-443 port. A 200 + captured request bytes
  proves both the redirect and that the proxy spoke TLS to the rewritten target.

  Run with: elixir system_test/streaming_pipeline_host_rewrite_tls_test.exs
  Requires: proxy on PROXY_PORT (8888), Phoenix on PHOENIX_PORT (4000).
  """
  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_pipelines(@tenant_id, api_key)
    on_exit(fn -> cleanup_all_pipelines(@tenant_id, api_key) end)

    {:ok, api_key: api_key}
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    # Accept the self-signed cert the test TLS upstream presents on localhost
    # (skips upstream cert verification for that host — does NOT disable MITM).
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  test "rewrite_host redirects to a TLS upstream on a non-443 port and preserves https",
       %{api_key: api_key} do
    test_id = "pipeline-host-rewrite-tls-#{System.unique_integer([:positive])}"

    # The "local gateway" stand-in: a TLS listener on a random (non-443) port that
    # captures the request bytes and answers 200.
    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    # Inbound CONNECT target — a dead port (nothing listening). If the rewrite
    # failed to redirect the upstream connection, the proxy would dial this dead
    # port and 502; a 200 from the live TLS upstream proves the redirect.
    dead_port = unused_port()

    {:ok, %{id: pipeline_id}} =
      create_pipeline(
        @tenant_id,
        %{
          name: "host rewrite tls #{test_id}",
          enabled: true,
          host_pattern: "*",
          priority: 1,
          conditions: [
            %{"type" => "path", "operator" => "starts_with", "pattern" => "/host-rewrite-tls"}
          ],
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "localhost:#{upstream_port}"}
          ]
        },
        api_key
      )

    Process.sleep(500)
    on_exit(fn -> delete_pipeline(@tenant_id, pipeline_id, api_key) end)

    request =
      [
        "GET /host-rewrite-tls HTTP/1.1\r\n",
        "Host: localhost:#{dead_port}\r\n",
        "User-Agent: PipelineHostRewriteTls/1.0\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    # Inbound HTTPS via CONNECT-MITM to the DEAD target; the pipeline rewrites the
    # upstream to the live TLS listener.
    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", dead_port)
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
           "Expected 200 from the TLS upstream after host rewrite, got:\n\n#{response}"

    assert is_binary(upstream_bytes),
           "TLS upstream received no request — the rewrite did not redirect to it, or the " <>
             "proxy connected in plaintext to the TLS port. Got: #{inspect(upstream_bytes)}"

    assert String.contains?(upstream_bytes, "GET /host-rewrite-tls"),
           "TLS upstream did not receive the forwarded request line"
  end

  defp unused_port do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    port
  end

  defp create_pipeline(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"
    attrs_with_tenant = attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id)

    body =
      Jason.encode!(%{
        data: %{type: "pipeline", attributes: attrs_with_tenant}
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        pipeline_id = get_in(response_body, ["data", "id"])
        {:ok, %{id: pipeline_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create pipeline: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp cleanup_all_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => pipelines}}} ->
        Enum.each(pipelines, fn %{"id" => id} -> delete_pipeline(tenant_id, id, api_key) end)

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
