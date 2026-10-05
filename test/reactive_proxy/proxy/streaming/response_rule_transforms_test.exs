defmodule ReactiveProxy.Proxy.Streaming.ResponseRuleTransformsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.ResponseRuleTransforms

  # Rule shape mirrors what the translators receive in `:applied_rules`:
  # maps with a `:response_transformations` key, already filtered to those
  # carrying non-empty transformations (RoutingRuleTransformer reads
  # `rule.response_transformations`).
  defp rule(transformations), do: %{response_transformations: transformations}

  describe "apply/2 — no-rules passthrough" do
    test "empty rule list returns the header list verbatim" do
      headers = [
        {"Content-Type", "text/html"},
        {"Set-Cookie", "a=1"},
        {"Set-Cookie", "b=2"}
      ]

      assert ResponseRuleTransforms.apply(headers, []) == headers
    end
  end

  # Finding H1-8 of `docs/PROXY_SECURITY_REVIEW.md`. The body is relayed with
  # the framing the upstream's head announced, so a rule that changed
  # `Content-Length` or `Transfer-Encoding` in the head the client gets made
  # the two disagree. The request side pins the same two fields.
  describe "apply/2 — framing headers are not a rule's to change" do
    @framed [
      {"Content-Type", "text/html"},
      {"Content-Length", "42"}
    ]

    test "a rule cannot remove, change or add Content-Length" do
      for transformations <- [
            %{headers: %{remove: ["content-length"]}},
            %{headers: %{modify: %{"content-length" => "0"}}},
            %{headers: %{set: %{"Content-Length" => "7"}}}
          ] do
        assert ResponseRuleTransforms.apply(@framed, [rule(transformations)]) == @framed
      end

      unframed = [{"Content-Type", "text/html"}]
      rules = [rule(%{headers: %{set: %{"content-length" => "7"}}})]

      assert ResponseRuleTransforms.apply(unframed, rules) == unframed
    end

    test "a rule cannot add or remove Transfer-Encoding" do
      rules = [rule(%{headers: %{set: %{"transfer-encoding" => "chunked"}}})]
      assert ResponseRuleTransforms.apply(@framed, rules) == @framed

      chunked = [{"Transfer-Encoding", "chunked"}]
      rules = [rule(%{headers: %{remove: ["transfer-encoding"]}})]
      assert ResponseRuleTransforms.apply(chunked, rules) == chunked
    end

    test "what the same rule does to other headers still applies" do
      rules = [
        rule(%{headers: %{remove: ["content-length"], set: %{"x-injected" => "yes"}}})
      ]

      assert ResponseRuleTransforms.apply(@framed, rules) == @framed ++ [{"x-injected", "yes"}]
    end
  end

  describe "apply/2 — duplicate preservation" do
    test "duplicate Set-Cookie headers survive a rule touching another header" do
      headers = [
        {"Set-Cookie", "session=abc; Path=/"},
        {"Set-Cookie", "theme=dark; Path=/"},
        {"Content-Type", "text/html"}
      ]

      rules = [rule(%{headers: %{set: %{"x-injected" => "yes"}}})]

      result = ResponseRuleTransforms.apply(headers, rules)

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

    test "a rule changing a duplicated header updates the FIRST occurrence only" do
      headers = [
        {"Set-Cookie", "a=1"},
        {"Set-Cookie", "b=2"}
      ]

      rules = [rule(%{headers: %{modify: %{"set-cookie" => "rewritten=1"}}})]

      result = ResponseRuleTransforms.apply(headers, rules)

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

      # Rule names a header by a different casing than the wire form.
      rules = [rule(%{headers: %{modify: %{"CONTENT-TYPE" => "application/json"}}})]

      result = ResponseRuleTransforms.apply(headers, rules)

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

      rules = [
        rule(%{
          headers: %{
            set: %{"cache-control" => "max-age=60"},
            remove: ["x-remove-me"],
            add: %{"x-added" => "new"}
          }
        })
      ]

      result = ResponseRuleTransforms.apply(headers, rules)

      assert result == [
               {"Content-Type", "text/html"},
               {"Cache-Control", "max-age=60"},
               {"ETag", "\"abc\""},
               {"x-added", "new"}
             ]
    end

    test "a rule setting a header to its existing value leaves the list untouched" do
      headers = [
        {"Content-Type", "text/html"},
        {"Set-Cookie", "a=1"},
        {"Set-Cookie", "b=2"}
      ]

      rules = [rule(%{headers: %{set: %{"content-type" => "text/html"}}})]

      # Value unchanged → key is not "changed" → originals (duplicates and
      # casing included) pass through verbatim.
      assert ResponseRuleTransforms.apply(headers, rules) == headers
    end
  end
end
