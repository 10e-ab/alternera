defmodule AlterneraProxy.Proxy.Streaming.H2HostOverrideTest do
  @moduledoc """
  When a forward-door HTTP/2 stream's `host` field names its target (finding
  H2-6 of `docs/PROXY_SECURITY_REVIEW.md`): the one rule `Http2Handler` asks
  for a connection's first stream and `H2HolderCodec` for every stream.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H2HostOverride
  alias AlterneraProxy.Settings.Defaults

  defp own, do: "127.0.0.1:#{Defaults.server_port()}"

  describe "for_stream/3 on a cleartext entry point" do
    test "a host that differs from :authority names the target" do
      for entry_point <- [:h2_cleartext, :h2_upgrade] do
        assert H2HostOverride.for_stream(entry_point, "relay.example:9999", "a.example") ==
                 "a.example"
      end
    end

    test "a host that agrees with :authority, or none, names nothing" do
      assert H2HostOverride.for_stream(:h2_cleartext, "a.example", "a.example") == nil
      assert H2HostOverride.for_stream(:h2_cleartext, "a.example", nil) == nil
      assert H2HostOverride.for_stream(:h2_cleartext, "a.example", "") == nil
    end

    test "a host on the proxy's own port is not used" do
      assert H2HostOverride.for_stream(:h2_cleartext, "relay.example:9999", own()) == nil
    end
  end

  describe "for_stream/3 on the MITM entry point" do
    test "a differing host names nothing: :authority is the origin there" do
      assert H2HostOverride.for_stream(:h2_alpn, "origin.example", "other.example") == nil
    end

    test "unless :authority carries the proxy's own port" do
      assert H2HostOverride.for_stream(:h2_alpn, own(), "a.example") == "a.example"
      assert H2HostOverride.for_stream(nil, own(), "a.example") == "a.example"
    end
  end

  describe "points_to_self?/1" do
    test "is decided by the port alone" do
      assert H2HostOverride.points_to_self?(own())
      assert H2HostOverride.points_to_self?("anything.example:#{Defaults.server_port()}")
      refute H2HostOverride.points_to_self?("127.0.0.1")
      refute H2HostOverride.points_to_self?("127.0.0.1:1")
      refute H2HostOverride.points_to_self?(nil)
    end
  end
end
