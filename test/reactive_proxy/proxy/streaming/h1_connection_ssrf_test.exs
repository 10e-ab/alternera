defmodule ReactiveProxy.Proxy.Streaming.H1ConnectionSsrfTest do
  @moduledoc """
  Feature 026: a `reverse_trusted?` H1 conn dials its site's operator-configured
  fixed upstream and therefore skips the client-SSRF guard; a forward conn to
  the same address must still be blocked.

  Split out of `H1ConnectionTest` (which is `async: true`) and deliberately
  `async: false`: exercising the guard means emptying
  `:ssrf_connect_allowlist`, and application env is VM-global. Held async,
  this setup blocked loopback dials in whatever unrelated async test happened
  to overlap — `SsrfProtection.validate_connection("127.0.0.1", _)` answered
  `{:error, :loopback_address}` there too, so e.g. `WebSocketUpgradeTest` never
  reached its own upstream listener and timed out. ExUnit runs sync modules
  only after every async module has finished, which closes that window.
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H1Connection

  setup do
    # Empty allowlist → SsrfProtection blocks loopback/private addresses.
    # (dev/test config normally allowlists 127.0.0.1, which would hide the bug.)
    prev = Application.get_env(:reactive_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:reactive_proxy, :ssrf_connect_allowlist, [])
    on_exit(fn -> Application.put_env(:reactive_proxy, :ssrf_connect_allowlist, prev) end)
    :ok
  end

  defp loopback_listener do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    {listener, port}
  end

  describe "reverse-trusted SSRF bypass (feature 026)" do
    test "a reverse_trusted? conn reaches a loopback upstream despite an empty allowlist" do
      {listener, port} = loopback_listener()

      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 1_000)
        Process.sleep(200)
        :gen_tcp.close(sock)
      end)

      conn =
        H1Connection.new(
          host: "127.0.0.1",
          port: port,
          scheme: :http,
          reverse_trusted?: true,
          connect_timeout_ms: 500
        )

      assert {:ok, _conn} = H1Connection.connect(conn)
    end

    test "a forward conn to the same loopback upstream is still SSRF-blocked (no contamination)" do
      {_listener, port} = loopback_listener()

      conn =
        H1Connection.new(host: "127.0.0.1", port: port, scheme: :http, connect_timeout_ms: 500)

      assert {:error, {:ssrf_blocked, _}, _conn} = H1Connection.connect(conn)
    end
  end
end
