defmodule AlterneraProxy.Proxy.Streaming.H2ConnectorSsrfTest do
  @moduledoc """
  Feature 026 twin of `H1ConnectionSsrfTest` for the HTTP/2 connector: a
  `reverse_trusted?` open gets the SSRF guard's reverse check (loopback only
  through the allowlist, link-local never), a forward open the client check.

  Split out of `H2ConnectorTest` (which is `async: true`) and deliberately
  `async: false` — see `H1ConnectionSsrfTest` for why changing the VM-global
  `:ssrf_connect_allowlist` cannot happen inside an async module.
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.H2Connector

  setup do
    # Empty allowlist → SsrfProtection blocks loopback/private addresses.
    prev = Application.get_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    on_exit(fn -> Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, prev) end)
    :ok
  end

  describe "the reverse upstream check (feature 026)" do
    test "a reverse_trusted? open to a loopback upstream is refused with an empty allowlist" do
      result =
        H2Connector.open("127.0.0.1", 9, :http,
          reverse_trusted?: true,
          connect_timeout_ms: 200,
          handshake_timeout_ms: 200
        )

      assert {:error, {:ssrf_blocked, :loopback_address}} = result
    end

    test "a reverse_trusted? open reaches a loopback upstream the allowlist admits" do
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, ["127.0.0.1"])

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      # Accept then close — not a real H2 server. Only the guard is asserted
      # on, so the result must be anything EXCEPT :ssrf_blocked (a later
      # handshake error is fine and expected).
      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 1_000)
        :gen_tcp.close(sock)
      end)

      result =
        H2Connector.open("127.0.0.1", port, :http,
          reverse_trusted?: true,
          connect_timeout_ms: 500,
          handshake_timeout_ms: 500
        )

      refute match?({:error, {:ssrf_blocked, _}}, result)
    end

    test "a reverse_trusted? open to a link-local upstream is refused even when allowlisted" do
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, ["169.254.10.1"])

      result =
        H2Connector.open("169.254.10.1", 80, :http,
          reverse_trusted?: true,
          connect_timeout_ms: 200,
          handshake_timeout_ms: 200
        )

      assert {:error, {:ssrf_blocked, :link_local}} = result
    end

    test "a forward open to a loopback upstream is SSRF-blocked" do
      result =
        H2Connector.open("127.0.0.1", 9, :http,
          connect_timeout_ms: 200,
          handshake_timeout_ms: 200
        )

      assert {:error, {:ssrf_blocked, _}} = result
    end
  end
end
