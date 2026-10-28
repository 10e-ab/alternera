# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineRewriteTest do
  @moduledoc """
  The Rewrite plugin through the live proxy (spec 047, T048: FR-010), in
  every door × evaluation mode × HTTP/1.1 and HTTP/2:

    1. Request headers: add, set, modify and remove.
    2. The path: prefix, strip_prefix and rewrite.
    3. The query: add, modify and remove.
    4. Response headers (On send): add and remove.
    5. Placeholders: `${method}`, `${path}`, `${client_ip}`,
       `${request_id}`, `${timestamp}` and `${var.x}`.
    6. `rewrite_url` sends the request to another upstream — at the reverse
       door it wins over the site's fixed upstream.
    7. A `rewrite_url` to an address the SSRF guard refuses is refused.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_rewrite_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Rewrite")

    rewrite = fn id, rewrites -> %{"id" => id, "plugin" => "rewrite", "settings" => %{"rewrites" => rewrites}} end

    H.create_pipeline!(ctx, "headers", "/rw-headers", %{
      on_receive: [
        rewrite.("headers", [
          %{
            "type" => "headers",
            "add" => %{"X-Added" => "a"},
            "set" => %{"X-Set" => "s"},
            "modify" => %{"X-Mod" => "after"},
            "remove" => ["X-Drop"]
          }
        ])
      ]
    })

    H.create_pipeline!(ctx, "prefix", "/rw-prefix", %{
      on_receive: [rewrite.("prefix", [%{"type" => "path", "action" => "prefix", "value" => "/api"}])]
    })

    H.create_pipeline!(ctx, "strip", "/rw-strip", %{
      on_receive: [rewrite.("strip", [%{"type" => "path", "action" => "strip_prefix", "value" => "/rw-strip"}])]
    })

    H.create_pipeline!(ctx, "path rewrite", "/rw-path", %{
      on_receive: [rewrite.("path", [%{"type" => "path", "action" => "rewrite", "value" => "/rewritten/echo"}])]
    })

    H.create_pipeline!(ctx, "query", "/rw-query", %{
      on_receive: [
        rewrite.("query", [
          %{"type" => "query", "add" => %{"added" => "1"}, "modify" => %{"mod" => "after"}, "remove" => ["drop"]}
        ])
      ]
    })

    H.create_pipeline!(ctx, "response headers", "/rw-response", %{
      on_send: [rewrite.("response", [%{"type" => "headers", "add" => %{"X-Resp" => "r"}, "remove" => ["X-Pipeline-Upstream"]}])]
    })

    H.create_pipeline!(ctx, "placeholders", "/rw-placeholders", %{
      on_receive: [
        H.script(~s{return "from-var"}, %{"target" => %{"in" => "vars", "name" => "x"}}),
        rewrite.("placeholders", [
          %{
            "type" => "headers",
            "set" => %{
              "X-Method" => "${method}",
              "X-Path" => "${path}",
              "X-Client" => "${client_ip}",
              "X-Request" => "${request_id}",
              "X-Time" => "${timestamp}",
              "X-Var" => "${var.x}"
            }
          }
        ])
      ]
    })

    H.create_pipeline!(ctx, "ssrf", "/rw-ssrf", %{
      on_receive: [rewrite.("ssrf", [%{"type" => "rewrite_url", "target_url" => "http://169.254.169.254/latest/meta-data"}])]
    })

    {:ok, ctx}
  end

  defp echo!(ctx, response) do
    assert response.error == nil, "#{ctx.label}: #{inspect(response.error)}"
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"
    Jason.decode!(response.body)
  end

  test "1. request headers: add, set, modify, remove", ctx do
    response =
      PipelineMatrix.send!(ctx,
        path: "/rw-headers/echo",
        headers: [{"x-mod", "before"}, {"x-drop", "gone"}, {"x-keep", "kept"}]
      )

    headers = echo!(ctx, response)["headers"]
    assert headers["x-added"] == ["a"]
    assert headers["x-set"] == ["s"]
    assert headers["x-mod"] == ["after"]
    assert headers["x-keep"] == ["kept"]
    refute Map.has_key?(headers, "x-drop")

    H.assert_outcome(H.execution!(ctx, response.test_id), "headers", "applied")
  end

  test "2. the path: prefix, strip_prefix, rewrite", ctx do
    assert echo!(ctx, PipelineMatrix.send!(ctx, path: "/rw-prefix/echo"))["path"] == "/api/rw-prefix/echo"
    assert echo!(ctx, PipelineMatrix.send!(ctx, path: "/rw-strip/echo"))["path"] == "/echo"
    assert echo!(ctx, PipelineMatrix.send!(ctx, path: "/rw-path/anything"))["path"] == "/rewritten/echo"
  end

  test "3. the query: add, modify, remove", ctx do
    echo = echo!(ctx, PipelineMatrix.send!(ctx, path: "/rw-query/echo?mod=before&drop=x&keep=y"))
    query = URI.decode_query(echo["query"])

    assert query == %{"added" => "1", "mod" => "after", "keep" => "y"}
  end

  test "4. response headers: add and remove", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rw-response/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert PipelineClient.header(response, "x-resp") == "r"
    assert PipelineClient.header(response, "x-pipeline-upstream") == nil
  end

  test "5. placeholders", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rw-placeholders/echo?q=1")
    headers = echo!(ctx, response)["headers"]

    assert headers["x-method"] == ["GET"]
    assert hd(headers["x-path"]) =~ "/rw-placeholders/echo"
    assert [client] = headers["x-client"]
    assert {:ok, _} = :inet.parse_address(String.to_charlist(client))
    assert [request_id] = headers["x-request"]
    assert request_id != ""
    assert [timestamp] = headers["x-time"]
    assert timestamp != ""
    assert headers["x-var"] == ["from-var"]
  end

  test "6. rewrite_url sends the request to another upstream", ctx do
    {:ok, _} = TestServer.start(scheme: :http)
    TestServer.add("/other", via: :get, to: &Plug.Conn.send_resp(&1, 200, "second upstream"))

    path = "/rw-url-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}"

    H.create_pipeline!(ctx, "url #{path}", path, %{
      on_receive: [
        %{"plugin" => "rewrite", "settings" => %{"rewrites" => [%{"type" => "rewrite_url", "target_url" => TestServer.url("/other")}]}}
      ]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "second upstream"
  end

  test "7. a rewrite_url to a refused address is refused", ctx do
    response = PipelineMatrix.send!(ctx, path: "/rw-ssrf/echo")

    refute response.status == 200, "#{ctx.label}: the SSRF guard let a metadata address through"
    assert PipelineClient.header(response, "x-pipeline-upstream") == nil
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
