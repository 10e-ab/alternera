defmodule ReactiveProxy.Proxy.Streaming.H2ConnectorSsrfTest do
  @moduledoc """
  Feature 026 twin of `H1ConnectionSsrfTest` for the HTTP/2 connector: a
  `reverse_trusted?` open skips the client-SSRF guard, a forward open does not.

  Split out of `H2ConnectorTest` (which is `async: true`) and deliberately
  `async: false` — see `H1ConnectionSsrfTest` for why emptying the VM-global
  `:ssrf_connect_allowlist` cannot happen inside an async module.
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H2Connector

  setup do
    # Empty allowlist → SsrfProtection blocks loopback/private addresses.
    prev = Application.get_env(:reactive_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:reactive_proxy, :ssrf_connect_allowlist, [])
    on_exit(fn -> Application.put_env(:reactive_proxy, :ssrf_connect_allowlist, prev) end)
    :ok
  end

  describe "reverse-trusted SSRF bypass (feature 026)" do
    test "reverse_trusted? open skips SSRF on a loopback upstream (empty allowlist)" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      # Accept then close — not a real H2 server. We only assert the SSRF gate
      # was skipped, so the result must be anything EXCEPT :ssrf_blocked (a
      # later handshake error is fine and expected).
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

    test "forward open to a loopback upstream is SSRF-blocked (no contamination)" do
      result =
        H2Connector.open("127.0.0.1", 9, :http,
          connect_timeout_ms: 200,
          handshake_timeout_ms: 200
        )

      assert {:error, {:ssrf_blocked, _}} = result
    end
  end
end
