defmodule Alternera.Integration.ConnectHeadFragmentsTest do
  @moduledoc """
  A `CONNECT` on the plain leg whose head arrives in several TCP segments is
  the same request as one that arrives whole.

  The parse front door used to drop the header lines it already had when the
  blank line was still to come, and read the rest from the socket alone: a
  `Proxy-Authorization` in the first segment was lost and the client got 407.

  Also here: a passthrough tunnel names the client the PROXY protocol header
  names, not the load balancer that sent it.
  """

  # async: false: starts the forward listener under its registered name and
  # writes application env.
  use Alternera.DataCase, async: false

  import Alternera.SecureIngressTestHelpers
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  @client_ip "203.0.113.7"

  setup do
    tenant = set_tenant!(create_tenant(), %{ignored_hosts: ["127.0.0.1"]})
    client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})

    # Most tests accept nothing here: the queue holds every tunnel one opens.
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, backlog: 64])

    {:ok, upstream_port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    %{port: port} = start_forward_proxy!()

    %{
      tenant: tenant,
      port: port,
      listener: listener,
      upstream_port: upstream_port,
      request_line: "CONNECT 127.0.0.1:#{upstream_port} HTTP/1.1\r\n",
      auth: basic_auth_header(client.username, client.__metadata__[:plaintext_password])
    }
  end

  # Sends each piece as a segment of its own and returns the socket.
  defp send_pieces(ctx, pieces) do
    sock = tcp_connect!(ctx.port)
    :ok = :inet.setopts(sock, nodelay: true)
    on_exit(fn -> :gen_tcp.close(sock) end)

    pieces
    |> Enum.intersperse(:gap)
    |> Enum.each(fn
      :gap -> Process.sleep(100)
      piece -> :ok = :gen_tcp.send(sock, piece)
    end)

    sock
  end

  defp answer(sock) do
    assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
    response
  end

  describe "a CONNECT head in several segments" do
    test "keeps the header lines of the first when cut between two lines", ctx do
      sock = send_pieces(ctx, [ctx.request_line <> ctx.auth <> "\r\n", "Host: a\r\n\r\n"])
      assert answer(sock) =~ "HTTP/1.1 200"
    end

    test "joins a header line cut in the middle", ctx do
      {head, tail} = String.split_at(ctx.auth, 25)
      sock = send_pieces(ctx, [ctx.request_line <> head, tail <> "\r\nHost: a\r\n\r\n"])
      assert answer(sock) =~ "HTTP/1.1 200"
    end

    test "is whole when the cut is inside the blank line", ctx do
      for {first, rest} <- [{"\r", "\n\r\n"}, {"\r\n", "\r\n"}, {"\r\n\r", "\n"}] do
        sock = send_pieces(ctx, [ctx.request_line <> ctx.auth <> first, rest])
        assert answer(sock) =~ "HTTP/1.1 200"
      end
    end

    test "leaves what follows the head to the tunnel", ctx do
      sock =
        send_pieces(ctx, [ctx.request_line <> ctx.auth <> "\r\n", "Host: a\r\n\r\nfirst bytes"])

      assert {:ok, upstream} = :gen_tcp.accept(ctx.listener, 5_000)
      assert answer(sock) =~ "HTTP/1.1 200"
      assert {:ok, "first bytes"} = :gen_tcp.recv(upstream, 0, 4_000)
    end

    test "reads a header with no space after its colon", ctx do
      auth = String.replace(ctx.auth, ": ", ":", global: false)
      sock = send_pieces(ctx, [ctx.request_line, auth <> "\r\n\r\n"])
      assert answer(sock) =~ "HTTP/1.1 200"
    end

    test "authenticates whatever the case of the credential's header name", ctx do
      for name <- ["PROXY-AUTHORIZATION", "Proxy-authorization", "proxy-authorization"] do
        auth = String.replace(ctx.auth, "Proxy-Authorization", name)
        assert auth =~ name

        for pieces <- [
              [ctx.request_line, auth <> "\r\n\r\n"],
              [ctx.request_line <> auth <> "\r\n\r\n"]
            ] do
          assert answer(send_pieces(ctx, pieces)) =~ "HTTP/1.1 200"
        end
      end
    end

    test "is answered 407 when it has no header at all", ctx do
      for pieces <- [[ctx.request_line <> "\r\n"], [ctx.request_line, "\r\n"]] do
        assert answer(send_pieces(ctx, pieces)) =~ "HTTP/1.1 407"
      end
    end
  end

  describe "the limits of a CONNECT head in several segments" do
    @describetag :capture_log

    test "count the lines of every segment", ctx do
      lines = String.duplicate("X-A: 1\r\n", 60)
      assert answer(send_pieces(ctx, [ctx.request_line <> lines, lines])) =~ "HTTP/1.1 431"
    end

    test "measure a line that has not ended", ctx do
      half = String.duplicate("a", 5_000)
      assert answer(send_pieces(ctx, [ctx.request_line <> "X-A: " <> half, half])) =~ " 431 "
    end

    test "bound the head as a whole", ctx do
      lines = String.duplicate("X-A: #{String.duplicate("a", 8_000)}\r\n", 5)
      assert answer(send_pieces(ctx, [ctx.request_line <> lines, lines])) =~ "HTTP/1.1 431"
    end
  end

  describe "a passthrough tunnel behind a PROXY protocol front" do
    setup do
      original = Application.get_env(:alternera, :proxy_protocol_enabled, false)
      Application.put_env(:alternera, :proxy_protocol_enabled, true)
      on_exit(fn -> Application.put_env(:alternera, :proxy_protocol_enabled, original) end)
    end

    defp proxied_connect(ctx) do
      send_pieces(ctx, [
        "PROXY TCP4 #{@client_ip} 192.0.2.1 40000 8888\r\n" <>
          ctx.request_line <> ctx.auth <> "\r\n\r\n"
      ])
    end

    test "is counted under the client's address", ctx do
      test_pid = self()
      handler = "connect-head-fragments-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:alternera, :passthrough, :connection],
        fn _event, _measurements, metadata, _config -> send(test_pid, {:counted, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert answer(proxied_connect(ctx)) =~ "HTTP/1.1 200"
      tenant_id = ctx.tenant.id
      assert_receive {:counted, %{tenant_id: ^tenant_id, client_ip: @client_ip}}, 5_000
    end

    test "names the client in the log line of a refused dial", ctx do
      # The suite logs nothing below its own level.
      level = Logger.level()
      Logger.configure(level: :error)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          without_ssrf_allowlist(fn -> assert answer(proxied_connect(ctx)) =~ " 403 " end)
        end)

      assert log =~ ~s(from "#{@client_ip}")
    end
  end
end
