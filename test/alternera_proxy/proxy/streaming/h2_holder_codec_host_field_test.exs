defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecHostFieldTest do
  @moduledoc """
  A `host` field next to `:authority` on a reverse HTTP/2 stream (finding
  REV-9 of `docs/PROXY_SECURITY_REVIEW.md`).

  The stream is admitted, routed and matched by `:authority`. A `host` field
  naming something else used to travel to an HTTP/2 upstream beside it under
  the `:preserve` policy, so the upstream was handed two names. The codec
  now sets it to `:authority` before anything reads the head, as it does on
  the forward door.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H2HolderCodec

  @reverse %{
    reverse: %{
      site_id: "site",
      fixed_upstream: %{scheme: :http, host: "origin.internal", port: 8080},
      host_header_policy: :preserve,
      forward_headers: true
    },
    upstream_authority_override: nil
  }

  defp head(extra) do
    [
      {":method", "GET"},
      {":scheme", "https"},
      {":authority", "site.test"},
      {":path", "/x"}
    ] ++ extra
  end

  test "a host field that contradicts :authority is set to it" do
    resolved =
      H2HolderCodec.test_resolve_forward_target(@reverse, head([{"host", "other.example"}]))

    assert {"host", "site.test"} in resolved
    refute {"host", "other.example"} in resolved
    assert {":authority", "site.test"} in resolved
  end

  test "a head with no host field, or an agreeing one, is left as it is" do
    assert H2HolderCodec.test_resolve_forward_target(@reverse, head([])) == head([])

    agreeing = head([{"host", "site.test"}, {"accept", "*/*"}])
    assert H2HolderCodec.test_resolve_forward_target(@reverse, agreeing) == agreeing
  end

  test "a reverse stream's :path is never read as a target" do
    absolute = List.keyreplace(head([]), ":path", 0, {":path", "http://other.example/x"})

    assert H2HolderCodec.test_resolve_forward_target(@reverse, absolute) == absolute
  end
end
