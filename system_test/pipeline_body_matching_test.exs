Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyMatchingTest do
  @moduledoc """
  Pipelines that match on the request body, against a live proxy, over
  HTTP/1.1 and h2c.

  With the tenant's `body_matching_enabled` on, the proxy applies the pipelines
  to the request head first and reads the body only when a pipeline whose other
  conditions hold has a body condition (`Pipelines.BodyMatch`). The pipelines
  are then applied again with the body, and mocks are matched on the same
  body, read once. With the setting off a body condition never holds.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  require Logger

  alias AlterneraProxy.SystemTest.{ProtocolRequestHelper, RemoteTelemetry, SystemTestHelper}

  @tenant_id AlterneraProxy.SystemTest.StreamingRawUpstreamHelper.system_test_tenant_id()
  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  @pipeline_path "/pipeline-body-match"
  @mock_path "/pipeline-body-match-mock"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup(@tenant_id, api_key)

    {:ok, pipeline} =
      create(
        "pipelines",
        "pipeline",
        %{
          name: "mark bodies holding a needle",
          host_pattern: "*",
          priority: 1,
          continue: true,
          conditions: [
            %{type: "path", operator: "starts_with", pattern: @pipeline_path},
            %{type: "request_body_json", json_path: "$.kind", expected_value: "needle"}
          ],
          request_transformations: [%{type: "headers", add: %{"X-Needle" => "yes"}}]
        },
        api_key
      )

    {:ok, mock} =
      create(
        "tests",
        "test",
        %{
          name: "mock for marked requests",
          type: "mock",
          priority: 1,
          status_code: 200,
          conditions: %{
            "path" => %{"type" => "path", "operator" => "equals", "pattern" => @mock_path},
            "body" => %{"type" => "request_body", "operator" => "contains", "value" => "needle"}
          },
          response_text_body: "mocked"
        },
        api_key
      )

    on_exit(fn ->
      delete("pipelines", pipeline.id, api_key)
      delete("tests", mock.id, api_key)
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{body_matching_enabled: false})
    end)

    Process.sleep(500)
    {:ok, api_key: api_key}
  end

  setup do
    {:ok, _pid} = TestServer.start(scheme: :http)

    handler_id = "pipeline-body-match-#{:erlang.unique_integer([:positive])}"
    RemoteTelemetry.attach(handler_id, [[:alternera_proxy, :streaming, :body_inspection, :buffered]])
    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    :ok
  end

  defp allow_body_matching(on?) do
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{
        body_matching_enabled: on?,
        body_match_max_bytes: 65_536
      })

    Process.sleep(200)
  end

  # An upstream route that reports the headers and body it received.
  defp capture_upstream(path) do
    parent = self()

    TestServer.add(path,
      via: :post,
      to: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:upstream, conn.req_headers, body})
        Plug.Conn.send_resp(conn, 200, "upstream")
      end
    )

    TestServer.url(path)
  end

  defp post(protocol, url, body) do
    {:ok, response, _test_id} =
      ProtocolRequestHelper.make_request(
        protocol: protocol,
        method: :post,
        url: url,
        headers: [{"content-type", "application/json"}],
        body: body
      )

    response
  end

  defp upstream_received do
    assert_receive {:upstream, headers, body}, 5_000
    {headers, body}
  end

  defp buffered_events do
    RemoteTelemetry.drain(300)
    |> Enum.filter(fn {event, _m, md} ->
      event == [:alternera_proxy, :streaming, :body_inspection, :buffered] and
        md[:tenant_id] == @tenant_id
    end)
  end

  for protocol <- [:http1, :h2c] do
    describe "over #{protocol}" do
      @describetag protocol: protocol

      setup %{protocol: protocol} do
        if protocol == :h2c do
          tenant = SystemTestHelper.get_system_test_tenant()
          {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)

          on_exit(fn ->
            SystemTestHelper.update_tenant_inbound_protocol(
              SystemTestHelper.get_system_test_tenant(),
              :http1
            )
          end)
        end

        :ok
      end

      test "body matching off: the pipeline's body condition does not hold", %{protocol: protocol} do
        allow_body_matching(false)
        url = capture_upstream("#{@pipeline_path}/off")

        assert post(protocol, url, ~s({"kind":"needle"})).status == 200

        {headers, body} = upstream_received()
        refute List.keymember?(headers, "x-needle", 0)
        assert body == ~s({"kind":"needle"})
      end

      test "a body that holds the needle makes the pipeline fire; the body reaches the upstream",
           %{protocol: protocol} do
        allow_body_matching(true)
        url = capture_upstream("#{@pipeline_path}/hit")

        assert post(protocol, url, ~s({"kind":"needle"})).status == 200

        {headers, body} = upstream_received()
        assert {"x-needle", "yes"} in headers
        assert body == ~s({"kind":"needle"})
        assert [_ | _] = buffered_events()
      end

      test "a body without it does not", %{protocol: protocol} do
        allow_body_matching(true)
        url = capture_upstream("#{@pipeline_path}/miss")

        assert post(protocol, url, ~s({"kind":"hay"})).status == 200

        {headers, body} = upstream_received()
        refute List.keymember?(headers, "x-needle", 0)
        assert body == ~s({"kind":"hay"})
      end

      test "a request no body pipeline can match is not read", %{protocol: protocol} do
        allow_body_matching(true)
        url = capture_upstream("/pipeline-body-elsewhere")

        assert post(protocol, url, ~s({"kind":"needle"})).status == 200

        {headers, _body} = upstream_received()
        refute List.keymember?(headers, "x-needle", 0)
        assert buffered_events() == []
      end

      test "the body read for the pipelines decides the mock too, read once", %{protocol: protocol} do
        allow_body_matching(true)
        # No upstream route: the mock answers. The mock's path also starts
        # with the pipeline's prefix, so the pipeline reads the body first.
        response = post(protocol, TestServer.url(@mock_path), ~s({"kind":"needle"}))

        assert response.status == 200
        assert response.body == "mocked"
        assert [_] = buffered_events()
      end
    end
  end

  defp create(collection, type, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{@tenant_id}/#{collection}"
    attrs = if type == "pipeline", do: SystemTestHelper.with_steps(attrs), else: attrs
    attrs = Map.merge(%{tenant_id: @tenant_id, enabled: true}, attrs)
    body = Jason.encode!(%{data: %{type: type, attributes: attrs}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: resp}} ->
        Logger.error("Failed to create #{type}: status=#{status}, body=#{inspect(resp)}")
        {:error, resp}

      {:error, error} ->
        Logger.error("Failed to create #{type}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete(collection, id, api_key) do
    Req.delete("#{@phoenix_base_url}/tenants/#{@tenant_id}/#{collection}/#{id}",
      headers: auth_headers(api_key)
    )

    :ok
  end

  defp cleanup(tenant_id, api_key) do
    for collection <- ["pipelines", "tests"] do
      case Req.get("#{@phoenix_base_url}/tenants/#{tenant_id}/#{collection}",
             headers: auth_headers(api_key)
           ) do
        {:ok, %{status: 200, body: %{"data" => items}}} ->
          Enum.each(items, fn %{"id" => id} -> delete(collection, id, api_key) end)

        _ ->
          :ok
      end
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
