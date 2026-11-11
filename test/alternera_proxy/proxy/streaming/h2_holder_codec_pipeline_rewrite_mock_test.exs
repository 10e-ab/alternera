defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecPipelineRewriteMockTest do
  # H2 half of the `rewrite_host` matching regression (see
  # `h1_pool_forwarder_pipeline_rewrite_mock_test.exs`): mock/spy matching must run
  # against the client's ORIGINAL `:scheme`/`:authority`, not the ones a
  # pipeline rewrote before forwarding.
  #
  # Drives `run_test_executor/4` directly — the identity override is the whole
  # behavior under test, and the codec's socket-level path is covered
  # elsewhere.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.Streaming.Bridge.HeaderTranslator
  alias AlterneraProxy.Proxy.Streaming.H2HolderCodec
  alias AlterneraProxy.Testing.{Test, TestMatcher}

  setup do
    tenant = create_tenant()

    {:ok, _mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "GET app.test /mockme",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => %{
            "type" => "url",
            "pattern" => "https://app.test/mockme",
            "operator" => "equals_without_query",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: ~s({"served":"mock"}),
        response_headers: %{"content-type" => "application/json"}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

    original = [
      {":method", "GET"},
      {":scheme", "https"},
      {":authority", "app.test"},
      {":path", "/mockme"}
    ]

    # What a `rewrite_host` pipeline leaves behind: the upstream target.
    rewritten = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:8112"},
      {":path", "/mockme"}
    ]

    state = %{tenant_id: tenant.id, client_ip: "127.0.0.1"}

    {:ok, state: state, original: original, rewritten: rewritten}
  end

  test "matches on the original :authority when the pipeline rewrote it", ctx do
    assert {:mock, _response} =
             H2HolderCodec.run_test_executor(ctx.state, ctx.rewritten, <<>>, ctx.original)
  end

  test "the rewritten target alone does not match (pre-fix behavior)", ctx do
    assert :no_mock = H2HolderCodec.run_test_executor(ctx.state, ctx.rewritten, <<>>)
  end

  # `rewrite_host` with a port leaves `host: "127.0.0.1:8112"` AND
  # `port: 8112` on the request. The rebuilt `:authority` appended the port a
  # second time ("127.0.0.1:8112:8112"), which `extract_upstream_target/2`
  # cannot parse, so every stream the pipeline matched was refused.
  describe "a rewrite_host target with a port" do
    test "becomes an :authority carrying the port once" do
      original = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "app.test"},
        {":path", "/x"}
      ]

      step = %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [%{"type" => "rewrite_host", "target_host" => "127.0.0.1:8112"}]
        }
      }

      pipeline =
        Map.merge(%{id: "p", name: "h", tenant_id: nil}, Runner.prepare(%{on_receive: [step]}))

      %Runner.Result{message: mutated} =
        Runner.run_request(pipeline, %{
          method: "GET",
          scheme: "https",
          host: "app.test",
          port: 443,
          path: "/x",
          url: "https://app.test/x",
          headers: %{"host" => "app.test"}
        })

      built = H2HolderCodec.pipeline_request_to_h2_headers(mutated, original)

      assert {":authority", "127.0.0.1:8112"} in built
    end
  end

  describe "pipeline-authored header names" do
    test "are lowercased before they hit the H2 wire and the validator" do
      # RFC 9113 §8.2.1: field names on the wire MUST be lowercase, and
      # `HeaderTranslator.validate_request/1` now runs on the POST-transform
      # list. A pipeline spelled `X-Trace-Id` therefore reset every matching H2
      # request (direct path and H2→H1 bridge alike) while the same pipeline
      # worked fine over HTTP/1.1.
      mutated = %{
        method: "GET",
        scheme: :https,
        host: "app.test",
        port: 443,
        path: "/x",
        headers: %{"X-Trace-Id" => "abc", "accept" => "*/*"}
      }

      original = [{":method", "GET"}, {"accept", "*/*"}]

      built = H2HolderCodec.pipeline_request_to_h2_headers(mutated, original)

      regular = Enum.reject(built, fn {k, _} -> String.starts_with?(k, ":") end)

      assert {"x-trace-id", "abc"} in regular
      assert Enum.all?(regular, fn {k, _} -> String.downcase(k) == k end)
      assert HeaderTranslator.validate_request(built) == :ok
    end
  end

  test "unrewritten requests are unaffected", ctx do
    assert {:mock, _response} =
             H2HolderCodec.run_test_executor(ctx.state, ctx.original, <<>>, ctx.original)

    assert {:mock, _response} = H2HolderCodec.run_test_executor(ctx.state, ctx.original, <<>>)
  end

  test "restores the original :path too (path-rewriting pipeline)", ctx do
    # A `rewrite_url`/`path` pipeline rewrote BOTH the authority and the path.
    # The mock's URL condition (`/mockme`) is keyed to the original path, which
    # H2 recording preserves — matching must revert to it as well.
    path_rewritten = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", "127.0.0.1:8112"},
      {":path", "/internal/rewritten/target"}
    ]

    assert {:mock, _response} =
             H2HolderCodec.run_test_executor(ctx.state, path_rewritten, <<>>, ctx.original)

    assert :no_mock = H2HolderCodec.run_test_executor(ctx.state, path_rewritten, <<>>)
  end
end
