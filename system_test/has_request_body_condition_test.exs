Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.HasRequestBodyConditionTest do
  @moduledoc """
  The `has_request_body` condition, on a pipeline and on a mock.

  Both are evaluated before the request body has arrived, so the proxy
  answers from what the request head declares: a Content-Length above zero
  or a chunked transfer coding. Body matching stays off throughout; the
  condition does not need it.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  require Logger

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()
  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  @pipeline_path "/has-body-pipeline"
  @mock_path "/has-body-mock"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_pipelines(@tenant_id, api_key)
    cleanup_all_tests(@tenant_id, api_key)

    pipelines =
      for {value, header} <- [{"true", "X-With-Body"}, {"false", "X-Without-Body"}] do
        {:ok, pipeline} =
          create_pipeline(
            @tenant_id,
            %{
              name: "has_request_body #{value}",
              host_pattern: "*",
              continue: true,
              conditions: [
                %{type: "path", operator: "equals", pattern: @pipeline_path},
                %{type: "boolean", field: "has_request_body", value: value}
              ],
              request_transformations: [%{type: "headers", add: %{header => "yes"}}]
            },
            api_key
          )

        pipeline
      end

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "has_request_body mock",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "equals", "pattern" => @mock_path},
            "boolean" => %{"type" => "boolean", "field" => "has_request_body", "value" => true}
          },
          status_code: 200,
          response_text_body: ~s({"mock":"has-body"})
        },
        api_key
      )

    on_exit(fn ->
      Enum.each(pipelines, &delete_pipeline(@tenant_id, &1.id, api_key))
      delete_test(@tenant_id, mock.id, api_key)
    end)

    # Let the pipeline and test caches pick the fixtures up.
    Process.sleep(500)

    {:ok, api_key: api_key}
  end

  defp framing(:content_length, body), do: {"Content-Length: #{byte_size(body)}\r\n", body}

  defp framing(:chunked, body) do
    size = Integer.to_string(byte_size(body), 16)
    {"Transfer-Encoding: chunked\r\n", size <> "\r\n" <> body <> "\r\n0\r\n\r\n"}
  end

  defp framing(:none, _body), do: {"", ""}

  defp send_request(method, path, framing, body \\ "") do
    {upstream_port, server_task} =
      BF.start_capture_upstream(
        body_bytes: if(framing == :content_length, do: byte_size(body), else: 0)
      )

    {framing_header, wire_body} = framing(framing, body)

    request =
      IO.iodata_to_binary([
        "#{method} #{path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        framing_header,
        "Connection: close\r\n",
        "\r\n",
        wire_body
      ])

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    {response, server_task}
  end

  defp upstream_saw(server_task) do
    case Task.yield(server_task, 5_000) || Task.shutdown(server_task) do
      {:ok, bytes} when is_binary(bytes) -> bytes
      other -> flunk("upstream did not receive the request: #{inspect(other)}")
    end
  end

  describe "a pipeline" do
    test "sees a request with a Content-Length as having a body" do
      {_response, server_task} = send_request("POST", @pipeline_path, :content_length, "data")
      upstream = upstream_saw(server_task)

      assert upstream =~ "X-With-Body: yes"
      refute upstream =~ "X-Without-Body"
      assert String.ends_with?(upstream, "data")
    end

    test "sees a request with a chunked body as having a body" do
      {_response, server_task} = send_request("POST", @pipeline_path, :chunked, "data")
      upstream = upstream_saw(server_task)

      assert upstream =~ "X-With-Body: yes"
      refute upstream =~ "X-Without-Body"
    end

    test "sees a request without a body as having none" do
      {_response, server_task} = send_request("GET", @pipeline_path, :none)
      upstream = upstream_saw(server_task)

      assert upstream =~ "X-Without-Body: yes"
      refute upstream =~ "X-With-Body"
    end

    test "sees Content-Length: 0 as having none" do
      {_response, server_task} = send_request("POST", @pipeline_path, :content_length, "")
      upstream = upstream_saw(server_task)

      assert upstream =~ "X-Without-Body: yes"
      refute upstream =~ "X-With-Body"
    end
  end

  describe "a mock" do
    test "matches a request with a body, without body matching turned on" do
      settings = SystemTestHelper.get_tenant_settings(@tenant_id)
      assert settings.body_matching_enabled == false

      {response, server_task} = send_request("POST", @mock_path, :content_length, "data")
      Task.shutdown(server_task, :brutal_kill)

      assert response =~ ~s({"mock":"has-body"}), "expected the mock, got: #{inspect(response)}"
    end

    test "does not match a request without a body" do
      {response, server_task} = send_request("GET", @mock_path, :none)
      upstream = upstream_saw(server_task)

      refute response =~ "has-body"
      assert upstream =~ "GET #{@mock_path}"
    end
  end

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
