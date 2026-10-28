# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineTransformTest do
  @moduledoc """
  The Transform plugin through the live proxy (spec 047, T049: FR-011), in
  every door × evaluation mode × HTTP/1.1, h2c and HTTP/2, with the
  tenant's body transformations on:

    1. Every body action on the request body: replace, append, prepend,
       regex_replace, json_set (a nested field), json_remove, json_merge.
    2. A response body action (On send `json_set`).
    3. A source and target: a request header copied into the query, and a
       query parameter into a header.
    4. On send reading the request body: copied into a response header.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_transform_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @actions %{
    "replace" => %{"action" => "replace", "value" => "replaced"},
    "append" => %{"action" => "append", "value" => "+tail"},
    "prepend" => %{"action" => "prepend", "value" => "head+"},
    "regex" => %{"action" => "regex_replace", "pattern" => "[0-9]+", "replacement" => "#"},
    "json-set" => %{"action" => "json_set", "field" => "user.name", "value" => ~s("Ada")},
    "json-remove" => %{"action" => "json_remove", "field" => "user.password"},
    "json-merge" => %{"action" => "json_merge", "value" => ~s({"debug": true})}
  }

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 Transform")

    previous = SystemTestHelper.get_system_test_tenant().body_transformations_enabled
    {:ok, _} = SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: true})
    on_exit(fn -> SystemTestHelper.update_tenant_via_api(ctx.tenant.id, %{body_transformations_enabled: previous}) end)

    for {name, action} <- @actions do
      H.create_pipeline!(ctx, name, "/tf-#{name}", %{on_receive: [H.transform([action])]})
    end

    H.create_pipeline!(ctx, "response", "/tf-response", %{
      on_send: [H.transform([%{"action" => "json_set", "field" => "added", "value" => ~s("by on send")}])]
    })

    H.create_pipeline!(ctx, "copies", "/tf-copies", %{
      on_receive: [
        H.transform([], %{
          "source" => %{"in" => "request_headers", "name" => "X-From"},
          "target" => %{"in" => "query", "name" => "from_header"}
        }),
        H.transform([], %{
          "source" => %{"in" => "query", "name" => "q"},
          "target" => %{"in" => "request_headers", "name" => "X-From-Query"}
        })
      ]
    })

    H.create_pipeline!(ctx, "request body on send", "/tf-req-body", %{
      on_send: [
        H.transform([], %{
          "source" => %{"in" => "request_body"},
          "target" => %{"in" => "response_headers", "name" => "X-Req-Body"}
        })
      ]
    })

    {:ok, ctx}
  end

  defp sent_body!(ctx, path, body, content_type \\ "text/plain") do
    response =
      PipelineMatrix.send!(ctx, method: "POST", path: path, headers: [{"content-type", content_type}], body: body)

    assert response.status == 200, "#{ctx.label} #{path}: #{response.status} #{inspect(response.error)} #{response.body}"
    Jason.decode!(response.body)["body"]
  end

  test "1. every body action on the request", ctx do
    assert sent_body!(ctx, "/tf-replace/echo", "original") == "replaced"
    assert sent_body!(ctx, "/tf-append/echo", "body") == "body+tail"
    assert sent_body!(ctx, "/tf-prepend/echo", "body") == "head+body"
    assert sent_body!(ctx, "/tf-regex/echo", "a1b22c333") == "a#b#c#"

    json = ~s({"user":{"name":"x","password":"p","id":1}})
    assert Jason.decode!(sent_body!(ctx, "/tf-json-set/echo", json, "application/json"))["user"]["name"] == "Ada"

    removed = Jason.decode!(sent_body!(ctx, "/tf-json-remove/echo", json, "application/json"))
    refute Map.has_key?(removed["user"], "password")
    assert removed["user"]["id"] == 1

    assert Jason.decode!(sent_body!(ctx, "/tf-json-merge/echo", ~s({"a":1}), "application/json")) == %{"a" => 1, "debug" => true}
  end

  test "2. a response body action", ctx do
    response = PipelineMatrix.send!(ctx, path: "/tf-response/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert Jason.decode!(response.body)["added"] == "by on send"
  end

  test "3. source and target: header to query, query to header", ctx do
    response = PipelineMatrix.send!(ctx, path: "/tf-copies/echo?q=from-query", headers: [{"x-from", "from-header"}])
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    echo = Jason.decode!(response.body)
    assert URI.decode_query(echo["query"])["from_header"] == "from-header"
    assert echo["headers"]["x-from-query"] == ["from-query"]
  end

  test "4. On send reads the request body", ctx do
    response = PipelineMatrix.send!(ctx, method: "POST", path: "/tf-req-body/echo", body: "the request body")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert PipelineClient.header(response, "x-req-body") == "the request body"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
