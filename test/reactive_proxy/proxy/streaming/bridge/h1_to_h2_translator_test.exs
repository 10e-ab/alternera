defmodule ReactiveProxy.Proxy.Streaming.Bridge.H1ToH2TranslatorTest do
  @moduledoc """
  Contract test for `H1ToH2Translator` (feature 024 T041).

  Drives the translator against a real Bandit HTTP/2 upstream + a real
  `H2ConnectionHolder`. The test acts as the H1 inbound peer — it owns a
  loopback socket pair, hands one end to the translator, then reads the
  H1 response bytes off the other end.
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.{H2HolderRegistry}
  alias ReactiveProxy.Proxy.Streaming.Bridge.H1ToH2Translator

  setup do
    # Drain registry between tests.
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      if Process.alive?(pid) do
        try do
          GenServer.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    :ok
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-method", conn.method)
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.send_resp(200, "h2-upstream-echoed:" <> body)
    end
  end

  # Streams the response (no Content-Length). For a HEAD request the H2
  # upstream emits response HEADERS with END_STREAM and no body — the exact
  # "HEAD response without Content-Length" case the framing fix targets.
  defmodule HeadNoCLPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn = Plug.Conn.put_resp_content_type(conn, "text/plain")
      conn = Plug.Conn.send_chunked(conn, 200)
      # Actually emit a chunk so Bandit keeps the response in chunked mode
      # (an empty send_chunked is optimized to `content-length: 0`). The H2
      # response then carries NO content-length; for a HEAD request the body
      # is suppressed, yielding the no-Content-Length HEAD case under test.
      {:ok, conn} = Plug.Conn.chunk(conn, "would-be-body")
      conn
    end
  end

  defp start_bandit(plug \\ EchoPlug) do
    {:ok, pid} =
      Bandit.start_link(
        plug: plug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1],
        http_2_options: [default_local_settings: [max_concurrent_streams: 500]]
      )

    listener_pid =
      Supervisor.which_children(pid)
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {{_, port}, _} = {ThousandIsland.Listener.listener_info(listener_pid), nil}
    {pid, port}
  end

  defp loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  # Recv response bytes until end-of-headers or chunked terminator detected.
  defp recv_until(sock, terminator, timeout_ms) do
    recv_until_loop(sock, terminator, <<>>, timeout_ms)
  end

  defp recv_until_loop(sock, terminator, acc, timeout_ms) do
    if String.contains?(acc, terminator) do
      acc
    else
      case :gen_tcp.recv(sock, 0, timeout_ms) do
        {:ok, bytes} -> recv_until_loop(sock, terminator, acc <> bytes, timeout_ms)
        {:error, :closed} -> acc
        {:error, _} -> acc
      end
    end
  end

  describe "happy path — H1→H2 exchange" do
    test "GET request bridges to H2 upstream; response flows back as chunked H1" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"GET", "/bridge-h1-get", "HTTP/1.1"}

      h1_headers = [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"accept", "text/plain"},
        {"user-agent", "h1-h2-translator-test/1"}
      ]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: "tenant-h1-to-h2",
          request_end_stream?: true,
          owner_pid: self()
        )

      ref = handle.ref

      # Read response. Bandit returns Content-Length-framed responses for
      # small bodies, so wait for "h2-upstream-echoed:" in the body section.
      raw = recv_until(test_sock, "h2-upstream-echoed:", 5_000)

      assert String.starts_with?(raw, "HTTP/1.1 200")
      assert String.contains?(raw, "x-method: GET\r\n")
      assert String.contains?(raw, "x-path: /bridge-h1-get\r\n")
      assert raw =~ "h2-upstream-echoed:"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 200, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
    end

    test "POST request body flows through to H2 upstream" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"POST", "/bridge-h1-post", "HTTP/1.1"}

      h1_headers = [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"content-type", "text/plain"},
        {"content-length", "12"}
      ]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: "tenant-h1-to-h2-post",
          request_body: "bridge-data!",
          request_end_stream?: true,
          owner_pid: self()
        )

      ref = handle.ref

      raw = recv_until(test_sock, "h2-upstream-echoed:bridge-data!", 5_000)

      assert String.starts_with?(raw, "HTTP/1.1 200")
      assert raw =~ "h2-upstream-echoed:bridge-data!"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 200, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
    end

    test "HEAD response without Content-Length is framed bodyless, not chunked" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit(HeadNoCLPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"HEAD", "/bridge-h1-head", "HTTP/1.1"}
      h1_headers = [{"host", "127.0.0.1:#{upstream_port}"}]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: "tenant-h1-to-h2-head",
          request_end_stream?: true,
          owner_pid: self()
        )

      ref = handle.ref

      # A HEAD response has no body, so the bytes end at the head terminator.
      raw = recv_until(test_sock, "\r\n\r\n", 5_000)

      assert String.starts_with?(raw, "HTTP/1.1 200")
      # The fix: a HEAD response is bodyless regardless of missing
      # Content-Length — no spurious Transfer-Encoding: chunked + 0\r\n\r\n.
      refute raw =~ ~r/transfer-encoding/i

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 200, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
    end
  end

  describe "spy body-buffer abort preserves the evaluated spy_result" do
    test "inbound close during the buffered spy flush still records spy_result" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"GET", "/bridge-spy-abort", "HTTP/1.1"}
      h1_headers = [{"host", "127.0.0.1:#{upstream_port}"}, {"accept", "text/plain"}]

      # A response-body assertion engages the spy buffer: the translator holds the
      # head, accumulates the body, then flushes head+body+terminator in one write
      # — the exact leg whose inbound-close abort used to discard the evaluated
      # spy result.
      spy_info = %{
        test_id: "spy-abort-test",
        test_name: "spy abort",
        tenant_id: "tenant-h1-to-h2-spy-abort",
        assertions: %{
          "assertions" => [
            %{
              "type" => "response_body",
              "operator" => "contains",
              "value" => "h2-upstream-echoed"
            }
          ]
        }
      }

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: "tenant-h1-to-h2-spy-abort",
          request_end_stream?: true,
          owner_pid: self(),
          request_seq: 1,
          spy_info: spy_info
        )

      ref = handle.ref

      # Close the inbound socket NOW. The translator never reads it — it only
      # writes during the spy-buffer flush — so the upstream round-trip still
      # completes and the spy still evaluates, but the flush's inbound_send fails
      # deterministically, driving the {:inbound_closed, _, state} abort path.
      :gen_tcp.close(server_sock)
      :gen_tcp.close(test_sock)

      assert_receive {:h1_to_h2_translator, ^ref, {:exchange_done, summary}}, 5_000

      # The exchange aborted (inbound closed)...
      refute summary.reason == :complete,
             "expected an inbound-close abort, got reason: #{inspect(summary.reason)}"

      # ...but the regression this locks: the summary STILL carries the evaluated
      # spy_result. Pre-fix the catch aborted with the pre-flush snapshot, so
      # spy_result was nil and no test_executions row was persisted.
      assert is_map(summary.spy_result),
             "aborted spy flush must still record the evaluated spy_result, got: " <>
               inspect(summary.spy_result)

      assert summary.spy_result.spy_info.test_id == "spy-abort-test"
    end
  end
end
