defmodule Alternera.Proxy.Streaming.H2HolderCodecHostFieldTest do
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

  alias Alternera.Proxy.Streaming.H2HolderCodec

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

  describe "a reverse stream without :authority" do
    # It used to be admitted as the pinned site's without a look at its
    # `host`, which then reached an HTTP/2 upstream of a `:preserve` site as
    # the client wrote it, and no host-scoped pipeline matched the stream.
    # The site lookup is handed in: this test is async, and the named
    # `:reverse_proxy_vhosts` table is not one an async test may seed.
    # `H2HolderCodecReverseAdmissionTest` runs the real lookup end to end.
    setup do
      site_host = "site.host-field.test"
      other_host = "other.host-field.test"

      match = fn
        ^site_host -> {:ok, %{site_id: "site", tenant_id: "t"}}
        ^other_host -> {:ok, %{site_id: "other-site", tenant_id: "t"}}
        _unknown -> :no_match
      end

      {:ok, site_host: site_host, other_host: other_host, match: match}
    end

    defp no_authority(extra),
      do: [{":method", "GET"}, {":scheme", "https"}, {":path", "/x"}] ++ extra

    test "is admitted by its host field, which must be the pinned site's", ctx do
      assert :ok =
               H2HolderCodec.test_reverse_authority_admission(
                 @reverse,
                 no_authority([{"host", ctx.site_host}]),
                 ctx.match
               )

      other = ctx.other_host

      assert {:refuse, ^other, {:other_site, "other-site"}} =
               H2HolderCodec.test_reverse_authority_admission(
                 @reverse,
                 no_authority([{"host", other}]),
                 ctx.match
               )

      assert {:refuse, "unknown.host-field.test", :no_site_match} =
               H2HolderCodec.test_reverse_authority_admission(
                 @reverse,
                 no_authority([{"host", "unknown.host-field.test"}]),
                 ctx.match
               )
    end

    test "is refused when it has no host field either" do
      assert {:refuse, nil, :no_authority} =
               H2HolderCodec.test_reverse_authority_admission(@reverse, no_authority([]))

      assert {:refuse, nil, :no_authority} =
               H2HolderCodec.test_reverse_authority_admission(
                 @reverse,
                 [{":authority", ""} | no_authority([])]
               )
    end

    test "with :authority it is admitted by that, whatever host says", ctx do
      assert :ok =
               H2HolderCodec.test_reverse_authority_admission(
                 @reverse,
                 [{":authority", ctx.site_host} | no_authority([{"host", ctx.other_host}])],
                 ctx.match
               )
    end

    test "gets the admitted host as its :authority", ctx do
      resolved =
        H2HolderCodec.test_resolve_forward_target(
          @reverse,
          no_authority([{"host", ctx.site_host}, {"accept", "*/*"}])
        )

      assert [{":authority", ctx.site_host} | no_authority([])] ++
               [{"host", ctx.site_host}, {"accept", "*/*"}] == resolved
    end

    # Admission reads the first `host` field; a second one naming another
    # site must not travel on to a `:preserve` upstream.
    test "a second host field is given the admitted name too", ctx do
      resolved =
        H2HolderCodec.test_resolve_forward_target(
          @reverse,
          no_authority([{"host", ctx.site_host}, {"host", ctx.other_host}])
        )

      assert [{":authority", ctx.site_host} | no_authority([])] ++
               [{"host", ctx.site_host}, {"host", ctx.site_host}] == resolved
    end

    test "a forward connection is admitted as before" do
      assert :ok =
               H2HolderCodec.test_reverse_authority_admission(
                 %{reverse: nil},
                 no_authority([{"host", "anything.example"}])
               )
    end
  end

  test "a reverse stream's :path is never read as a target" do
    absolute = List.keyreplace(head([]), ":path", 0, {":path", "http://other.example/x"})

    assert H2HolderCodec.test_resolve_forward_target(@reverse, absolute) == absolute
  end
end
