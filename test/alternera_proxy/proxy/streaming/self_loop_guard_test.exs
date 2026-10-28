defmodule AlterneraProxy.Proxy.Streaming.SelfLoopGuardTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.SelfLoopGuard

  setup do
    reverse = Application.get_env(:alternera_proxy, :reverse_proxy, [])

    forward_port =
      Application.get_env(:alternera_proxy, :proxy, [])[:port] ||
        Application.get_env(:alternera_proxy, :proxy_defaults, [])[:port] || 8888

    %{
      forward_port: forward_port,
      tls_port: Keyword.get(reverse, :tls_port, 8443),
      http_port: Keyword.get(reverse, :http_port, 8080)
    }
  end

  describe "points_to_self?/2" do
    test "the forward proxy port is a self-loop regardless of host", ctx do
      assert SelfLoopGuard.points_to_self?("example.com", ctx.forward_port)
      assert SelfLoopGuard.points_to_self?("10.0.0.5", ctx.forward_port)
      assert SelfLoopGuard.points_to_self?("127.0.0.1", ctx.forward_port)
    end

    test "reverse ingress ports are a self-loop ONLY when the host is loopback", ctx do
      assert SelfLoopGuard.points_to_self?("127.0.0.1", ctx.tls_port)
      assert SelfLoopGuard.points_to_self?("localhost", ctx.http_port)
      assert SelfLoopGuard.points_to_self?("::1", ctx.tls_port)
      assert SelfLoopGuard.points_to_self?("127.0.0.5", ctx.http_port)
    end

    test "loopback matching is case-insensitive (no LOCALHOST bypass)", ctx do
      assert SelfLoopGuard.points_to_self?("LOCALHOST", ctx.tls_port)
      assert SelfLoopGuard.points_to_self?("Localhost", ctx.http_port)
    end

    test "a legitimate external upstream on 8080/8443 is NOT blocked", ctx do
      refute SelfLoopGuard.points_to_self?("internal-api.corp", ctx.http_port)
      refute SelfLoopGuard.points_to_self?("10.0.0.5", ctx.tls_port)
    end

    test "unrelated ports are never a self-loop" do
      refute SelfLoopGuard.points_to_self?("127.0.0.1", 443)
      refute SelfLoopGuard.points_to_self?("localhost", 9999)
    end

    test "a non-integer port is safe" do
      refute SelfLoopGuard.points_to_self?("127.0.0.1", nil)
    end
  end
end
