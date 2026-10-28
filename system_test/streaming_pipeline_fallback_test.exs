Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingPipelineFallbackTest do
  @moduledoc """
  When a pipeline mutates the request (e.g. rewrites a header), the
  proxy must apply the mutation, deliver mutated bytes to the upstream,
  and record the exchange. With feature 023's streaming substrate +
  feature 024 T081/T084 cleanup the unified `:streaming` path now
  serves header-mutating pipelines end-to-end — the legacy
  `:parse_reserialize` fallback is gone (T074 retired the path; T084
  retired the enum value).
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound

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

  @tag :pipeline_fallback
  test "header-mutating pipeline serves via streaming path", %{api_key: api_key} do
    test_id = "bf-pipeline-fallback-#{System.unique_integer([:positive])}"

    {:ok, %{id: pipeline_id}} =
      create_pipeline(
        @tenant_id,
        %{
          name: "BF fallback test #{test_id}",
          enabled: true,
          host_pattern: "*",
          priority: 1,
          conditions: [
            %{"type" => "path", "operator" => "starts_with", "pattern" => "/bf-fallback"}
          ],
          request_transformations: [
            %{"type" => "headers", "add" => %{"X-Mutated-By-Pipeline" => "yes"}}
          ]
        },
        api_key
      )

    # Wait for pipeline cache propagation.
    Process.sleep(500)

    on_exit(fn -> delete_pipeline(@tenant_id, pipeline_id, api_key) end)

    {upstream_port, server_task} = BF.start_capture_upstream()

    request =
      [
        "GET /bf-fallback HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: BFPipelineFallback/1.0\r\n",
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

    assert response =~ "200",
           "Expected 200 from streaming path with header-mutating pipeline, got:\n\n#{response}"

    assert upstream_bytes != :no_upstream_data,
           "Upstream did not receive any bytes — streaming path may have refused the request."

    assert String.contains?(upstream_bytes, "X-Mutated-By-Pipeline: yes"),
           "Mutated header was not seen by upstream — pipeline may not have fired"

    exchange = wait_for_recording(test_id, 5_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    # forwarding_mode removed; assert the H1→H1 topology (a fallback to a bridge
    # would show upstream HTTP/2). The H1 pool path is the sole H1 path after T107.
    assert exchange.client_protocol == "HTTP/1.1" and
             exchange.upstream_protocol == "HTTP/1.1",
           "Expected H1→H1 topology after header-mutating pipeline, got " <>
             "client=#{inspect(exchange.client_protocol)} upstream=#{inspect(exchange.upstream_protocol)}"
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
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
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
