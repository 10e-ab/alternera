# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ExchangeDispositionTest do
  @moduledoc """
  Feature 038 — exchange termination — against the LIVE proxy on :8888.

  Drives raw HTTP/1.1 through the forward proxy to local scripted upstreams
  and asserts the recorded row says WHO ended the exchange, WHERE, WHY, and
  how many of the advertised bytes reached the client (quickstart scenarios
  1–4 and 6; the HTTP/2 RST_STREAM scenario is covered at the codec level in
  `test/reactive_proxy/proxy/streaming/h2_holder_codec_termination_test.exs`).

  Run with: ./system_test/run_system_test.sh system_test/exchange_termination_test.exs
  Requires: proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.TestIdentity

  @proxy_host String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1"))
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  @big 1_000_000

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    :ok
  end

  setup do
    %{tenant: SystemTestHelper.get_system_test_tenant()}
  end

  # ── upstream ──────────────────────────────────────────────────────────

  # A scripted local upstream: `script.(sock, parent)` runs once the proxy's
  # connection is accepted. Returns the port.
  defp start_upstream(script) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 10_000) do
        {:ok, sock} ->
          :gen_tcp.close(listener)
          script.(sock, parent)
          :gen_tcp.close(sock)

        _ ->
          :ok
      end
    end)

    port
  end

  defp read_head(sock, acc \\ <<>>) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, 10_000) do
        {:ok, bytes} -> read_head(sock, acc <> bytes)
        err -> err
      end
    end
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  # ── client (raw, through the proxy) ───────────────────────────────────

  defp connect_proxy do
    tcp_opts = [:binary, active: false] ++ TestIdentity.bind_opts(:primary)
    {:ok, sock} = :gen_tcp.connect(@proxy_host, @proxy_port, tcp_opts, 10_000)
    sock
  end

  defp request_head(method, port, path, extra \\ "") do
    "#{method} http://127.0.0.1:#{port}#{path} HTTP/1.1\r\n" <>
      "Host: 127.0.0.1:#{port}\r\n" <>
      TestIdentity.proxy_auth_line(:primary) <>
      "Connection: close\r\n" <> extra <> "\r\n"
  end

  # RST rather than FIN, so the proxy's next write or read on the connection
  # fails at once instead of after one buffered write.
  defp abort_client(sock) do
    :inet.setopts(sock, linger: {true, 0})
    :gen_tcp.close(sock)
  end

  defp unique_path(label), do: "/termination/#{label}/#{System.unique_integer([:positive])}"

  defp await_row(tenant, path) do
    row =
      SystemTestHelper.wait_for_exchange(
        tenant.id,
        fn ex -> String.ends_with?(ex.url || "", path) end,
        timeout: 10_000
      )

    assert row, "no exchange row recorded for #{path}"
    row
  end

  # ── scenarios ─────────────────────────────────────────────────────────

  describe "quickstart" do
    test "1. client gone while awaiting the head ⇒ 200, client aborted, 0 of N delivered",
         %{tenant: tenant} do
      path = unique_path("pre-head")

      port =
        start_upstream(fn sock, parent ->
          {:ok, _} = read_head(sock)
          send(parent, :upstream_has_request)
          Process.sleep(700)

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: #{@big}\r\n\r\n" <> :binary.copy("x", 65_536)
          )

          Process.sleep(200)
        end)

      client = connect_proxy()
      :ok = :gen_tcp.send(client, request_head("GET", port, path))
      assert_receive :upstream_has_request, 10_000
      abort_client(client)

      row = await_row(tenant, path)
      assert row.status_code == 200
      assert row.termination == :client_aborted
      assert row.termination_phase == :awaiting_response_head
      assert row.termination_reason == :inbound_send_failed
      assert row.response_advertised_bytes == @big
      assert row.response_delivered_bytes == 0
    end

    test "2. client gone mid-body ⇒ client aborted, response body, delivered < advertised",
         %{tenant: tenant} do
      path = unique_path("mid-body")

      port =
        start_upstream(fn sock, parent ->
          {:ok, _} = read_head(sock)
          :ok = :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: #{@big}\r\n\r\n")
          send(parent, :head_sent)

          Enum.reduce_while(1..40, :ok, fn _, _ ->
            Process.sleep(25)

            case :gen_tcp.send(sock, :binary.copy("y", 25_000)) do
              :ok -> {:cont, :ok}
              _ -> {:halt, :ok}
            end
          end)
        end)

      client = connect_proxy()
      :ok = :gen_tcp.send(client, request_head("GET", port, path))
      assert_receive :head_sent, 10_000
      assert {:ok, first} = :gen_tcp.recv(client, 0, 5_000)
      assert first =~ "HTTP/1.1 200"
      abort_client(client)

      row = await_row(tenant, path)
      assert row.status_code == 200
      assert row.termination == :client_aborted
      assert row.termination_phase == :response_body
      assert row.response_advertised_bytes == @big
      assert row.response_delivered_bytes < @big
    end

    test "3. upstream closes mid-body ⇒ real status, upstream aborted, response body", %{
      tenant: tenant
    } do
      path = unique_path("upstream-cut")

      port =
        start_upstream(fn sock, _parent ->
          {:ok, _} = read_head(sock)

          :ok =
            :gen_tcp.send(
              sock,
              "HTTP/1.1 200 OK\r\nContent-Length: #{@big}\r\n\r\n" <> :binary.copy("z", 65_536)
            )

          Process.sleep(50)
        end)

      client = connect_proxy()
      :ok = :gen_tcp.send(client, request_head("GET", port, path))
      assert drain(client) =~ "HTTP/1.1 200"

      row = await_row(tenant, path)
      assert row.status_code == 200
      assert row.termination == :upstream_aborted
      assert row.termination_phase == :response_body
      assert row.termination_reason == :upstream_closed
    end

    test "4. client drops mid-upload ⇒ NO status, client aborted, request body — not a 502", %{
      tenant: tenant
    } do
      path = unique_path("upload")

      port =
        start_upstream(fn sock, parent ->
          {:ok, _} = read_head(sock)
          send(parent, :upstream_has_head)
          _ = drain(sock)
        end)

      client = connect_proxy()

      :ok =
        :gen_tcp.send(
          client,
          request_head("POST", port, path, "Content-Length: #{@big}\r\n") <>
            :binary.copy("u", 10_000)
        )

      assert_receive :upstream_has_head, 10_000
      Process.sleep(100)
      abort_client(client)

      row = await_row(tenant, path)
      assert row.status_code == nil
      assert row.termination == :client_aborted
      assert row.termination_phase == :request_body
      assert row.termination_reason == :inbound_recv_failed
    end

    test "6. a complete exchange ⇒ NO termination, pair agrees with the body size", %{
      tenant: tenant
    } do
      path = unique_path("ok")

      port =
        start_upstream(fn sock, _parent ->
          {:ok, _} = read_head(sock)
          :ok = :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        end)

      client = connect_proxy()
      :ok = :gen_tcp.send(client, request_head("GET", port, path))
      received = drain(client)
      assert received =~ "HTTP/1.1 200"
      assert String.ends_with?(received, "ok")

      row = await_row(tenant, path)
      assert row.status_code == 200
      assert row.termination == nil
      assert row.termination_phase == nil
      assert row.termination_reason == nil
      assert row.response_delivered_bytes == 2
      assert row.response_advertised_bytes == 2
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
