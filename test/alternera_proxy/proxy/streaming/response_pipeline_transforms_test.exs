defmodule AlterneraProxy.Proxy.Streaming.ResponsePipelineTransformsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.Streaming.ResponsePipelineTransforms

  # Pipeline shape mirrors what the translators receive in `:applied_pipelines`:
  # a pipeline with its sections prepared (`Runner.prepare/2`). The tests
  # describe one header transformation as `%{headers: %{set: …, remove: …}}`;
  # this builds a Rewrite step in On send from it, with the string keys of
  # stored settings.
  defp pipeline(%{headers: header_ops}) do
    transformation =
      Map.new(header_ops, fn {key, value} -> {Atom.to_string(key), value} end)
      |> Map.put("type", "headers")

    sections(%{
      on_send: [
        %{"plugin" => "rewrite", "settings" => %{"rewrites" => [transformation]}}
      ]
    })
  end

  defp sections(sections), do: Map.merge(%{id: "pipeline"}, Runner.prepare(sections))

  describe "apply/2 — no-pipelines passthrough" do
    test "empty pipeline list returns the header list verbatim" do
      headers = [
        {"Content-Type", "text/html"},
        {"Set-Cookie", "a=1"},
        {"Set-Cookie", "b=2"}
      ]

      assert ResponsePipelineTransforms.apply(headers, []) == headers
    end
  end

  # Finding H1-8 of `docs/PROXY_SECURITY_REVIEW.md`. The body is relayed with
  # the framing the upstream's head announced, so a step that changed
  # `Content-Length` or `Transfer-Encoding` in the head the client gets made
  # the two disagree. The request side pins the same two fields.
  describe "apply/2 — framing headers are not a step's to change" do
    @framed [
      {"Content-Type", "text/html"},
      {"Content-Length", "42"}
    ]

    test "a step cannot remove, change or add Content-Length" do
      for transformations <- [
            %{headers: %{remove: ["content-length"]}},
            %{headers: %{modify: %{"content-length" => "0"}}},
            %{headers: %{set: %{"Content-Length" => "7"}}}
          ] do
        assert ResponsePipelineTransforms.apply(@framed, [pipeline(transformations)]) == @framed
      end

      unframed = [{"Content-Type", "text/html"}]
      pipelines = [pipeline(%{headers: %{set: %{"content-length" => "7"}}})]

      assert ResponsePipelineTransforms.apply(unframed, pipelines) == unframed
    end

    test "a step cannot add or remove Transfer-Encoding" do
      pipelines = [pipeline(%{headers: %{set: %{"transfer-encoding" => "chunked"}}})]
      assert ResponsePipelineTransforms.apply(@framed, pipelines) == @framed

      chunked = [{"Transfer-Encoding", "chunked"}]
      pipelines = [pipeline(%{headers: %{remove: ["transfer-encoding"]}})]
      assert ResponsePipelineTransforms.apply(chunked, pipelines) == chunked
    end

    test "what the same step does to other headers still applies" do
      pipelines = [
        pipeline(%{headers: %{remove: ["content-length"], set: %{"x-injected" => "yes"}}})
      ]

      assert ResponsePipelineTransforms.apply(@framed, pipelines) ==
               @framed ++ [{"x-injected", "yes"}]
    end
  end

  describe "apply/2 — duplicate preservation" do
    test "duplicate Set-Cookie headers survive a pipeline touching another header" do
      headers = [
        {"Set-Cookie", "session=abc; Path=/"},
        {"Set-Cookie", "theme=dark; Path=/"},
        {"Content-Type", "text/html"}
      ]

      pipelines = [pipeline(%{headers: %{set: %{"x-injected" => "yes"}}})]

      result = ResponsePipelineTransforms.apply(headers, pipelines)

      # Both Set-Cookie instances preserved verbatim, in order; the added
      # header is appended at the end (downcased, as the transformer map
      # round-trip produces).
      assert result == [
               {"Set-Cookie", "session=abc; Path=/"},
               {"Set-Cookie", "theme=dark; Path=/"},
               {"Content-Type", "text/html"},
               {"x-injected", "yes"}
             ]
    end

    test "a pipeline changing a duplicated header updates the FIRST occurrence only" do
      headers = [
        {"Set-Cookie", "a=1"},
        {"Set-Cookie", "b=2"}
      ]

      pipelines = [pipeline(%{headers: %{modify: %{"set-cookie" => "rewritten=1"}}})]

      result = ResponsePipelineTransforms.apply(headers, pipelines)

      # The transformer saw the first-wins value ("a=1") and changed it; the
      # second instance must NOT be collapsed away.
      assert result == [
               {"Set-Cookie", "rewritten=1"},
               {"Set-Cookie", "b=2"}
             ]
    end
  end

  describe "apply/2 — casing preservation" do
    test "original header-name casing is preserved for untouched and changed keys" do
      headers = [
        {"Content-Type", "text/html"},
        {"X-Custom-CASING", "keep-me"}
      ]

      # Pipeline names a header by a different casing than the wire form.
      pipelines = [pipeline(%{headers: %{modify: %{"CONTENT-TYPE" => "application/json"}}})]

      result = ResponsePipelineTransforms.apply(headers, pipelines)

      assert result == [
               {"Content-Type", "application/json"},
               {"X-Custom-CASING", "keep-me"}
             ]
    end
  end

  describe "apply/2 — only changed keys adopted" do
    test "untouched headers pass through verbatim; changed/removed/added applied" do
      headers = [
        {"Content-Type", "text/html"},
        {"Cache-Control", "no-store"},
        {"X-Remove-Me", "gone-1"},
        {"X-Remove-Me", "gone-2"},
        {"ETag", "\"abc\""}
      ]

      pipelines = [
        pipeline(%{
          headers: %{
            set: %{"cache-control" => "max-age=60"},
            remove: ["x-remove-me"],
            add: %{"x-added" => "new"}
          }
        })
      ]

      result = ResponsePipelineTransforms.apply(headers, pipelines)

      assert result == [
               {"Content-Type", "text/html"},
               {"Cache-Control", "max-age=60"},
               {"ETag", "\"abc\""},
               {"x-added", "new"}
             ]
    end

    test "a pipeline setting a header to its existing value leaves the list untouched" do
      headers = [
        {"Content-Type", "text/html"},
        {"Set-Cookie", "a=1"},
        {"Set-Cookie", "b=2"}
      ]

      pipelines = [pipeline(%{headers: %{set: %{"content-type" => "text/html"}}})]

      # Value unchanged → key is not "changed" → originals (duplicates and
      # casing included) pass through verbatim.
      assert ResponsePipelineTransforms.apply(headers, pipelines) == headers
    end
  end

  describe "apply_recorded/4 — the response status" do
    @status_step %{
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "response_headers", "name" => "X-Status"},
        "target" => %{"in" => "response_status"}
      }
    }

    test "the steps see the status and status/2 reads the one a step wrote" do
      headers = [{"Content-Type", "text/plain"}, {"X-Status", "418"}]
      exchange = Runner.exchange(nil)

      {_headers, _outcomes, exchange} =
        ResponsePipelineTransforms.apply_recorded(
          headers,
          [sections(%{on_send: [@status_step]})],
          exchange,
          200
        )

      assert ResponsePipelineTransforms.status(exchange, 200) == 418
    end

    test "without a write the status stays" do
      {_headers, _outcomes, exchange} =
        ResponsePipelineTransforms.apply_recorded(
          [{"Content-Type", "text/plain"}],
          [pipeline(%{headers: %{set: %{"X-A" => "1"}}})],
          Runner.exchange(nil),
          503
        )

      assert ResponsePipelineTransforms.status(exchange, 503) == 503
      assert ResponsePipelineTransforms.status(Runner.exchange(nil), 204) == 204
    end
  end

  describe "apply_recorded/4 charges the response head phase" do
    test "a phase that ran charges the exchange" do
      {_headers, _outcomes, exchange} =
        ResponsePipelineTransforms.apply_recorded(
          [{"Content-Type", "text/plain"}],
          [pipeline(%{headers: %{set: %{"X-A" => "1"}}})],
          Runner.exchange(nil),
          200
        )

      assert %{response: us, request_body: nil, response_body: nil} = exchange.phase_us
      assert is_integer(us) and us >= 0
    end

    test "no pipelines, no phase: nothing is charged" do
      {_headers, _outcomes, exchange} =
        ResponsePipelineTransforms.apply_recorded(
          [{"Content-Type", "text/plain"}],
          [],
          Runner.exchange(nil),
          200
        )

      refute Map.has_key?(exchange, :phase_us)
    end
  end
end
