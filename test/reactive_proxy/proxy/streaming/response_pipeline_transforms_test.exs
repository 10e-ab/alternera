defmodule ReactiveProxy.Proxy.Streaming.ResponsePipelineTransformsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Proxy.Streaming.ResponsePipelineTransforms

  # Pipeline shape mirrors what the translators receive in `:applied_pipelines`:
  # maps with a `:response_transformations` list, already filtered to those
  # carrying non-empty transformations (Transform.Head reads
  # `pipeline.response_transformations`). The tests describe one header
  # transformation as `%{headers: %{set: …, remove: …}}`; this builds the
  # stored list form from it.
  defp pipeline(%{headers: header_ops}) do
    transformation = Map.put(header_ops, :type, "headers")

    %{
      id: "pipeline",
      steps:
        Runner.prepare([
          %{
            "plugin" => "rewrite",
            "settings" => %{"direction" => "response", "rewrites" => [transformation]}
          }
        ])
    }
  end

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
end
