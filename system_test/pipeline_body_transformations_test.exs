Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/db_verifier.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyTransformationsTest do
  @moduledoc """
  Pipeline body transformations, request and response, against a live
  proxy, over HTTP/1.1 and h2c.

  With the tenant's `body_transformations_enabled` on, a request or response
  a pipeline with a `body` transformation fired for is held, decoded, rewritten,
  compressed again with its own coding and sent on with a new length
  (`Streaming.BodyRewrite`). With the setting off, the body streams as it
  came and the pipeline's other transformations still apply.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  require Logger

  alias AlterneraProxy.Proxy.RewrittenBodies
  alias AlterneraProxy.SystemTest.{DbVerifier, ProtocolRequestHelper, SystemTestHelper}

  @tenant_id AlterneraProxy.SystemTest.StreamingRawUpstreamHelper.system_test_tenant_id()
  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup(@tenant_id, api_key)

    pipelines = [
      pipeline("request append", "/xform-req-append", %{
        request_transformations: [
          %{type: "headers", add: %{"X-Pipelined" => "yes"}},
          %{type: "body", action: "append", value: " world"}
        ]
      }),
      pipeline("request json_set", "/xform-req-json", %{
        request_transformations: [
          %{type: "body", action: "json_set", field: "kind", value: ~s("rewritten")}
        ]
      }),
      pipeline("response json_remove", "/xform-resp-json", %{
        response_transformations: [%{type: "body", action: "json_remove", field: "secret"}]
      }),
      pipeline("response json_rename", "/xform-resp-rename", %{
        response_transformations: [
          %{type: "body", action: "json_rename", field: "user.name", to: "user.full_name"},
          %{type: "body", action: "json_rename", field: "id", to: "meta.id"}
        ]
      }),
      pipeline("response regex", "/xform-resp-regex", %{
        response_transformations: [
          %{type: "body", action: "regex_replace", pattern: "secret", replacement: "*****"}
        ]
      }),
      # A record script (046 3c): each(record) per element, streamed.
      pipeline("response records", "/xform-resp-records", %{
        on_send: [
          %{
            plugin: "script",
            settings: %{
              language: "lua",
              source: """
              function each(r)
                if r.n % 2 == 0 then return nil end
                return obj("id", r.n)
              end
              """
            }
          }
        ]
      })
    ]

    ids =
      for attrs <- pipelines do
        {:ok, %{id: id}} = create("pipelines", "pipeline", attrs, api_key)
        id
      end

    on_exit(fn ->
      Enum.each(ids, &delete("pipelines", &1, api_key))
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{body_transformations_enabled: false})
    end)

    Process.sleep(500)
    {:ok, api_key: api_key}
  end

  setup do
    {:ok, _pid} = TestServer.start(scheme: :http)
    :ok
  end

  defp pipeline(name, path_prefix, attrs) do
    Map.merge(
      %{
        name: name,
        host_pattern: "*",
        priority: 1,
        continue: true,
        conditions: [%{type: "path", operator: "starts_with", pattern: path_prefix}]
      },
      attrs
    )
  end

  defp allow_transformations(on?) do
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{body_transformations_enabled: on?})

    Process.sleep(200)
  end

  # An upstream route that reports what it received and answers with
  # `{status, headers, body}`.
  defp upstream(path, {status, headers, body}) do
    parent = self()

    TestServer.add(path,
      to: fn conn ->
        {:ok, received, conn} = Plug.Conn.read_body(conn)
        send(parent, {:upstream, conn.req_headers, received})

        headers
        |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)
        |> Plug.Conn.send_resp(status, body)
      end
    )

    TestServer.url(path)
  end

  defp upstream(path), do: upstream(path, {200, [], "upstream"})

  defp send_request(protocol, method, url, headers \\ [], body \\ nil) do
    {:ok, response, _test_id} =
      ProtocolRequestHelper.make_request(
        protocol: protocol,
        method: method,
        url: url,
        headers: headers,
        body: body
      )

    response
  end

  defp upstream_received do
    assert_receive {:upstream, headers, body}, 5_000
    {headers, body}
  end

  # The recorded exchange for `path`: the body columns hold what the client
  # and the upstream sent, `rewritten_bodies` what the pipelines made of it.
  defp recorded(path) do
    DbVerifier.wait_for_exchange(
      @tenant_id,
      fn ex -> URI.parse(ex.url || "").path == path and ex.rewritten_bodies != nil end,
      timeout: 10_000
    )
  end

  defp header(headers, name),
    do: Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)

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

      test "setting off: the request body goes through untouched, headers still apply",
           %{protocol: protocol} do
        allow_transformations(false)
        url = upstream("/xform-req-append/off")

        assert send_request(protocol, :post, url, [], "hello").status == 200

        {headers, body} = upstream_received()
        assert body == "hello"
        assert header(headers, "x-pipelined") == "yes"
      end

      # An append alone streams (`Runner.plan_body/4`): the body is not
      # held, so it goes on without a length, re-framed as it passes.
      test "a request body is streamed through an append, without a length",
           %{protocol: protocol} do
        allow_transformations(true)
        url = upstream("/xform-req-append/on")

        assert send_request(protocol, :post, url, [], "hello").status == 200

        {headers, body} = upstream_received()
        assert body == "hello world"
        assert header(headers, "content-length") == nil
      end

      test "a record script maps a large array record by record", %{protocol: protocol} do
        allow_transformations(true)
        records = for n <- 1..5_000, do: %{"n" => n, "pad" => String.duplicate("p", 40)}
        body = Jason.encode!(records)

        url =
          upstream(
            "/xform-resp-records/#{protocol}",
            {200, [{"content-type", "application/json"}], body}
          )

        response = send_request(protocol, :get, url)
        assert response.status == 200

        assert Jason.decode!(response.body) ==
                 for(n <- 1..5_000, rem(n, 2) == 1, do: %{"id" => n})
      end

      test "a gzip request body is decoded, rewritten and compressed again",
           %{protocol: protocol} do
        allow_transformations(true)
        url = upstream("/xform-req-json/gzip")
        gzipped = :zlib.gzip(~s({"kind":"old","n":1}))

        assert send_request(
                 protocol,
                 :post,
                 url,
                 [{"content-type", "application/json"}, {"content-encoding", "gzip"}],
                 gzipped
               ).status == 200

        {headers, body} = upstream_received()
        assert header(headers, "content-encoding") == "gzip"
        assert :zlib.gunzip(body) == ~s({"kind":"rewritten","n":1})
        assert header(headers, "content-length") == Integer.to_string(byte_size(body))
      end

      test "the recording keeps the request body as sent and as rewritten",
           %{protocol: protocol} do
        allow_transformations(true)
        path = "/xform-req-append/recorded-#{protocol}"
        url = upstream(path)

        assert send_request(protocol, :post, url, [], "hello").status == 200
        assert {_headers, "hello world"} = upstream_received()

        exchange = recorded(path)
        assert DbVerifier.get_request_body(exchange) == "hello"
        assert {:ok, "hello world", _content_type} = RewrittenBodies.read(exchange, :request)
        refute RewrittenBodies.rewritten?(exchange, :response)
      end

      test "the recording keeps the response body as sent and as rewritten",
           %{protocol: protocol} do
        allow_transformations(true)
        path = "/xform-resp-json/recorded-#{protocol}"

        url =
          upstream(path, {200, [{"content-type", "application/json"}], ~s({"keep":1,"secret":"s"})})

        assert send_request(protocol, :get, url).body == ~s({"keep":1})

        exchange = recorded(path)
        assert DbVerifier.get_response_body(exchange) == ~s({"keep":1,"secret":"s"})

        assert {:ok, ~s({"keep":1}), "application/json"} =
                 RewrittenBodies.read(exchange, :response)
      end

      test "a request without a body is sent as it is", %{protocol: protocol} do
        allow_transformations(true)
        url = upstream("/xform-req-append/get")

        assert send_request(protocol, :get, url).status == 200
        assert {_headers, ""} = upstream_received()
      end

      test "a response body is rewritten and sent with its new length", %{protocol: protocol} do
        allow_transformations(true)

        url =
          upstream(
            "/xform-resp-json/plain",
            {200, [{"content-type", "application/json"}], ~s({"keep":1,"secret":"s"})}
          )

        response = send_request(protocol, :get, url)
        assert response.status == 200
        assert response.body == ~s({"keep":1})
        assert header(response.headers, "content-length") == "10"
      end

      test "a response field is renamed in place, and another moved", %{protocol: protocol} do
        allow_transformations(true)

        url =
          upstream(
            "/xform-resp-rename/plain",
            {200, [{"content-type", "application/json"}],
             ~s({"id":7,"user":{"name":"Ada","age":36}})}
          )

        response = send_request(protocol, :get, url)
        assert response.status == 200
        assert response.body == ~s({"user":{"full_name":"Ada","age":36},"meta":{"id":7}})
        assert header(response.headers, "content-length") == "#{byte_size(response.body)}"
      end

      test "a gzip response is decoded, rewritten and compressed again", %{protocol: protocol} do
        allow_transformations(true)

        url =
          upstream(
            "/xform-resp-regex/gzip",
            {200, [{"content-encoding", "gzip"}], :zlib.gzip("the secret is out")}
          )

        response = send_request(protocol, :get, url)
        assert response.status == 200
        assert header(response.headers, "content-encoding") == "gzip"
        assert :zlib.gunzip(response.body) == "the ***** is out"
      end

      test "a 206 response is not rewritten", %{protocol: protocol} do
        allow_transformations(true)

        url =
          upstream(
            "/xform-resp-regex/partial",
            {206, [{"content-range", "bytes 0-5/20"}], "secret"}
          )

        response = send_request(protocol, :get, url)
        assert response.status == 206
        assert response.body == "secret"
      end

      test "setting off: the response body goes through untouched", %{protocol: protocol} do
        allow_transformations(false)
        url = upstream("/xform-resp-regex/off", {200, [], "a secret"})

        response = send_request(protocol, :get, url)
        assert response.body == "a secret"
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
