defmodule AlterneraProxy.Proxy.ReplayExecutorDirectTest do
  @moduledoc """
  `:direct` replay dials the upstream from the application host, so it passes
  the SSRF guard first and connects to what the guard answered with, keeping
  the URL's host for the `Host` header.
  """

  # async: false — the second case empties `:ssrf_connect_allowlist`, which
  # is VM-global application env (see `H1ConnectionSsrfTest`).
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.ReplayExecutor

  setup do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          {:ok, request} = :gen_tcp.recv(sock, 0, 5_000)
          send(test, {:upstream_request, request})
          :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    on_exit(fn -> :gen_tcp.close(listener) end)
    %{port: port}
  end

  defp attrs(port) do
    %{
      method: "GET",
      url: "http://127.0.0.1:#{port}/direct",
      headers: [{"Accept", "*/*"}],
      body: nil,
      client_protocol: "HTTP/1.1",
      mode: :direct
    }
  end

  test "reaches an allowlisted upstream and names it in Host", ctx do
    assert {:ok, %{status: 200, body: "ok"}} =
             ReplayExecutor.replay(attrs(ctx.port), timeout: 5_000)

    assert_receive {:upstream_request, request}, 1_000
    assert request =~ "GET /direct HTTP/1.1"
    assert request =~ ~r/host: 127\.0\.0\.1:#{ctx.port}/i
  end

  test "ALTERNERA-PROXY-* headers are sent like any other", ctx do
    attrs = %{attrs(ctx.port) | headers: [{"ALTERNERA-PROXY-TEST-ID", "cart-42"}]}

    assert {:ok, %{status: 200}} = ReplayExecutor.replay(attrs, timeout: 5_000)

    assert_receive {:upstream_request, request}, 1_000
    assert request =~ "ALTERNERA-PROXY-TEST-ID: cart-42"
  end

  # INT-11 in docs/PROXY_SECURITY_REVIEW.md. The listener of `setup` answers
  # with a two-byte body.
  test "a response body over the limit ends the replay with an error", ctx do
    assert {:error, message} =
             ReplayExecutor.replay(attrs(ctx.port), timeout: 5_000, max_body_bytes: 1)

    assert message ==
             "Upstream error: the response body is larger than 1 bytes and was not read further"
  end

  test "an upstream the guard refuses is not dialed", ctx do
    previous = Application.get_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    on_exit(fn -> Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, previous) end)

    assert {:error, "Destination not permitted"} =
             ReplayExecutor.replay(attrs(ctx.port), timeout: 5_000)

    refute_receive {:upstream_request, _request}, 200
  end
end
