Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingNoInspectionBufferTest do
  @moduledoc """
  When the proxy reads a request body before matching a test, and when it
  streams from the first byte instead.

  The tenant carries a header-mutating pipeline, a URL-only mock and a mock with
  a body condition on `/orders`. A request body is read before matching only
  when the tenant has `body_matching_enabled` on AND the request's head
  already satisfies the test with the body condition
  (`AlterneraProxy.Testing.BodyMatch`):

    * setting off (the default): nothing is read, even on `/orders`.
    * setting on, a path no body test can match: nothing is read.
    * setting on, `/orders`: the body is read, and the mock matches on it.

  Telemetry is observed via `RemoteTelemetry`, which attaches on the proxy
  node and forwards events to this process. A plain local
  `:telemetry.attach` would never see the events (they fire on the proxy
  node), which would make the "no buffered event" assertion vacuous.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  require Logger

  alias AlterneraProxy.SystemTest.RemoteTelemetry
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()
  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  # Header pipeline is scoped to its own path so it does NOT fire on the requests
  # below — that keeps the body byte-equality assertion exact.
  @header_pipeline_path "/streaming-clean-header"

  @body_mock_path "/orders"
  @needle "streaming-body-match-needle"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()

    # Start from a clean slate: a header-mutating pipeline, a URL-based mock, and
    # one mock with a body condition.
    cleanup_all_pipelines(@tenant_id, api_key)
    cleanup_all_tests(@tenant_id, api_key)

    {:ok, pipeline} =
      create_pipeline(
        @tenant_id,
        %{
          name: "streaming-clean header pipeline",
          host_pattern: "*",
          conditions: [%{type: "path", operator: "equals", pattern: @header_pipeline_path}],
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

    {:ok, body_mock} =
      create_mock(
        @tenant_id,
        %{
          name: "streaming body-condition mock",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "equals", "pattern" => @body_mock_path},
            "request_body" => %{
              "type" => "request_body",
              "operator" => "contains",
              "value" => @needle
            }
          },
          status_code: 200,
          response_text_body: ~s({"mock":"body"})
        },
        api_key
      )

    set_body_matching(false)

    on_exit(fn ->
      delete_pipeline(@tenant_id, pipeline.id, api_key)
      delete_test(@tenant_id, mock.id, api_key)
      delete_test(@tenant_id, body_mock.id, api_key)
      # The tenant is shared with every other system test file.
      set_body_matching(false)
    end)

    {:ok, api_key: api_key}
  end

  defp set_body_matching(enabled) do
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{
        body_matching_enabled: enabled,
        body_match_max_bytes: 65_536
      })

    :ok
  end

  setup do
    handler_id = "streaming-no-buffer-#{System.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [
        [:alternera_proxy, :streaming, :body_inspection, :buffered],
        [:alternera_proxy, :streaming, :body_inspection, :skipped]
      ]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    :ok
  end

  test "body matching off: nothing is read, even where a body condition would match" do
    assert_streams_unread(@body_mock_path, @needle <> String.duplicate("x", 10_000))
  end

  test "body matching on: a request no body test can match streams from byte 1" do
    set_body_matching(true)
    on_exit(fn -> set_body_matching(false) end)

    # The body holds the needle; the path is what rules the body test out.
    assert_streams_unread("/noop", @needle <> String.duplicate("x", 10_000))
  end

  test "body matching on: the body of a request a body test can match is read and matched" do
    set_body_matching(true)
    on_exit(fn -> set_body_matching(false) end)

    body = ~s({"kind":"#{@needle}"})

    request =
      IO.iodata_to_binary([
        "POST #{@body_mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:9\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "Connection: close\r\n",
        "\r\n",
        body
      ])

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    # Port 9 is nobody's upstream: only the mock can have answered.
    assert response =~ ~s({"mock":"body"}), "expected the body mock, got: #{inspect(response)}"

    buffered =
      for {[:alternera_proxy, :streaming, :body_inspection, :buffered], _, meta} <-
            RemoteTelemetry.drain(500),
          to_string(meta[:tenant_id]) == @tenant_id,
          do: meta

    assert length(buffered) == 1, "expected one buffered body, got: #{inspect(buffered)}"
  end

  defp assert_streams_unread(path, body) do
    {upstream_port, server_task} = BF.start_capture_upstream(body_bytes: byte_size(body))

    test_id = "streaming-no-buffer-#{System.unique_integer([:positive])}"

    request =
      [
        "POST #{path} HTTP/1.1\r\n",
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

    # Body byte-equality: client bytes reach upstream verbatim (no pipeline fires
    # on these paths, so the request is forwarded unchanged).
    assert upstream_bytes == request, """
    Body byte-equality violated.
    sent_size=#{byte_size(request)} got_size=#{byte_size(upstream_bytes)}
    """

    # Critical assertion: the body was not read for matching, so neither a
    # :buffered nor a :skipped event fired on the proxy node for this exchange.
    events = RemoteTelemetry.drain(500)

    relevant =
      Enum.filter(events, fn
        {[:alternera_proxy, :streaming, :body_inspection, :buffered], _, _} -> true
        {[:alternera_proxy, :streaming, :body_inspection, :skipped], _, _} -> true
        _ -> false
      end)

    assert relevant == [], """
    Expected NO body inspection telemetry for POST #{path}, got: #{inspect(relevant)}
    """
  end

  ## Fixture helpers --------------------------------------------------------

  defp create_pipeline(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    attrs_with_defaults =
      Map.merge(%{tenant_id: tenant_id, enabled: true, priority: 1}, SystemTestHelper.with_steps(attrs))

    body = Jason.encode!(%{data: %{type: "pipeline", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: resp}} ->
        Logger.error("Failed to create pipeline: status=#{status}, body=#{inspect(resp)}")
        {:error, resp}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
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

  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"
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
