# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineCacheStreamingTest do
  @moduledoc """
  The response cache with streamed bodies through the live proxy (spec 062
  S4, T067, quickstart §5), in every door × evaluation mode × HTTP/1.1,
  h2c and HTTP/2:

    1. An 8 MiB chunked body streams on a miss: the client's first byte
       comes before the upstream has sent the rest. The hit is
       byte-identical, recorded `answered_by: "cache"`, the upstream not
       called.
    2. A length-delimited body is kept and served back whole.
    3. Over the container's `max_body_bytes` the client still gets the
       whole body and nothing is kept: the next request calls again.
    4. A client that goes away mid-body leaves nothing stored.
    5. An upstream that resets mid-body leaves nothing stored.
    6. A streamed After step (a Transform append) shapes miss and hit
       alike; the stored copy is the upstream's, so the hit has the suffix
       once.
    7. A streamed After step that fails (a record script on a body cut off
       mid-array) leaves nothing stored.

  Every request uses a path of its own, which the default key holds, so
  the matrix rows never see each other's entries. The upstream counts the
  calls of one key by the test id the requests share
  (`PipelineUpstream.seen/2`); a hit that must be recorded has its own.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_cache_streaming_test.exs
  """

  alias AlterneraProxy.SystemTest.BodyGen
  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineMatrix
  alias AlterneraProxy.SystemTest.PipelineUpstream

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  @big 8_388_608
  @suffix "+X"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST062 Streamed cache")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    H.create_pipeline!(ctx, "/rcs", "/rcs/", %{implementation: [cache("rcs")]})

    H.create_pipeline!(ctx, "/rcs-small", "/rcs-small/", %{
      implementation: [cache("rcs-small", %{"limits" => %{"max_body_bytes" => 1_048_576}})]
    })

    H.create_pipeline!(ctx, "/rcs-after", "/rcs-after/", %{
      implementation: [cache("rcs-after")],
      after: [H.transform([%{"action" => "append", "value" => @suffix}])]
    })

    # A record script streams the array a record at a time and fails on a
    # body that stops being one.
    H.create_pipeline!(ctx, "/rcs-records", "/rcs-records/", %{
      implementation: [cache("rcs-records")],
      after: [H.script("function each(r) return r end")]
    })

    {:ok, ctx}
  end

  defp cache(id, extra \\ %{}) do
    Map.merge(
      %{"type" => "cache", "id" => id, "ttl" => 120, "steps" => [H.upstream_step() |> Map.put("id", "up")]},
      extra
    )
  end

  defp gen(prefix, bytes, kind, query \\ ""),
    do: "#{prefix}/#{System.unique_integer([:positive])}/gen/#{bytes}/9/#{kind}#{query}"

  defp calls(ctx, test_id), do: ctx.upstreams |> PipelineUpstream.seen(test_id) |> length()

  defp shared_id, do: "rcs-#{System.unique_integer([:positive])}"

  defp send!(ctx, opts), do: PipelineMatrix.send!(ctx, Keyword.put_new(opts, :read, :hash))

  defp ok!(ctx, response) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    response
  end

  test "1. a chunked 8 MiB miss streams; the hit is the same bytes", ctx do
    # The upstream pauses after 1 MiB: a client that has its first byte
    # before the pause ends was not made to wait for the whole body.
    path = gen("/rcs", @big, "binary", "?stall_after=1048576&stall_ms=1500")
    sha = BodyGen.sha256(@big, 9, :binary)

    miss = ok!(ctx, send!(ctx, path: path))
    assert miss.body_sha256 == sha
    timing = PipelineUpstream.timing(ctx.upstreams, miss.test_id)

    assert miss.first_byte_at < timing.sent_done_at,
           "#{ctx.label}: the first byte came #{timing.sent_done_at - miss.first_byte_at} ms " <>
             "before the upstream finished?"

    hit = ok!(ctx, send!(ctx, path: path))
    assert hit.body_sha256 == sha
    assert hit.body_bytes == @big
    assert PipelineClient.header(hit, "age") != nil
    assert calls(ctx, hit.test_id) == 0

    recorded = H.recorded!(ctx, hit.test_id)
    assert recorded.answered_by == "cache"
    assert recorded.upstream == "not_called"
  end

  test "2. a length-delimited body is kept and served back whole", ctx do
    path = gen("/rcs", 2_097_152, "binary", "?length=1")
    test_id = shared_id()
    miss = ok!(ctx, send!(ctx, path: path, test_id: test_id))
    hit = ok!(ctx, send!(ctx, path: path, test_id: test_id))
    assert hit.body_sha256 == miss.body_sha256
    assert hit.body_bytes == 2_097_152
    assert calls(ctx, test_id) == 1
  end

  test "3. over max_body_bytes the client gets it all and nothing is kept", ctx do
    path = gen("/rcs-small", @big, "binary")
    test_id = shared_id()
    first = ok!(ctx, send!(ctx, path: path, test_id: test_id))
    second = ok!(ctx, send!(ctx, path: path, test_id: test_id))
    assert first.body_bytes == @big
    assert second.body_sha256 == BodyGen.sha256(@big, 9, :binary)
    assert calls(ctx, test_id) == 2
  end

  test "4. a client that goes away mid-body leaves nothing stored", ctx do
    path = gen("/rcs", @big, "binary", "?stall_after=1048576&stall_ms=1000")
    test_id = shared_id()
    cut = send!(ctx, path: path, test_id: test_id, read_until: 65_536)
    assert cut.error == :read_cut, "#{ctx.label}: #{inspect(cut.error)}"
    # The upstream finishes after its pause; the copy was dropped before.
    Process.sleep(1_500)

    again = ok!(ctx, send!(ctx, path: path, test_id: test_id))
    assert again.body_bytes == @big
    assert calls(ctx, test_id) == 2
  end

  test "5. an upstream that resets mid-body leaves nothing stored", ctx do
    path = gen("/rcs", @big, "binary", "?reset_after=1048576")
    test_id = shared_id()
    broken = send!(ctx, path: path, test_id: test_id)
    assert broken.body_bytes < @big
    _again = send!(ctx, path: path, test_id: test_id)
    assert calls(ctx, test_id) == 2
  end

  test "6. a streamed After shapes miss and hit alike; the copy is the upstream's", ctx do
    path = gen("/rcs-after", 2_097_152, "binary")
    test_id = shared_id()
    miss = ok!(ctx, send!(ctx, path: path, test_id: test_id, read: :full))
    hit = ok!(ctx, send!(ctx, path: path, test_id: test_id, read: :full))

    # After appended once on each: the stored copy is the upstream's body.
    assert String.ends_with?(miss.body, @suffix)
    refute String.ends_with?(miss.body, @suffix <> @suffix)
    assert hit.body == miss.body
    assert byte_size(hit.body) == 2_097_152 + byte_size(@suffix)
    assert calls(ctx, test_id) == 1
  end

  test "7. a streamed After that fails leaves nothing stored", ctx do
    # The body ends properly, cut off mid-document: the Map step fails.
    path = gen("/rcs-records", 2_097_152, "json_array", "?truncate=100000")
    test_id = shared_id()
    _cut = send!(ctx, path: path, test_id: test_id)
    _again = send!(ctx, path: path, test_id: test_id)
    assert calls(ctx, test_id) == 2
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
