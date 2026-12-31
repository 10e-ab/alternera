defmodule Alternera.Proxy.ProxyProtocolTest do
  @moduledoc """
  The PROXY protocol v1 reader (finding FWD-4 of
  `docs/PROXY_SECURITY_REVIEW.md`): the line is bounded at the 107 bytes the
  protocol allows, and the source it returns is an address of the family the
  line names, in the form a socket's own peer address takes.
  """
  use ExUnit.Case, async: true

  import Alternera.H2TestClient, only: [loopback_pair: 0]

  alias Alternera.Proxy.ProxyProtocol

  setup do
    {client, server} = loopback_pair()

    on_exit(fn ->
      :gen_tcp.close(client)
      :gen_tcp.close(server)
    end)

    %{client: client, server: server}
  end

  defp read(ctx, bytes) do
    :ok = :gen_tcp.send(ctx.client, bytes)
    ProxyProtocol.read_header(ctx.server)
  end

  describe "a well-formed header" do
    test "gives the IPv4 source", ctx do
      assert {:ok, "203.0.113.7"} =
               read(ctx, "PROXY TCP4 203.0.113.7 10.0.0.1 56324 8888\r\n")
    end

    test "gives the IPv6 source in the form a peer address takes", ctx do
      assert {:ok, "2001:db8::1"} =
               read(ctx, "PROXY TCP6 2001:DB8:0:0:0:0:0:1 2001:db8::2 56324 8888\r\n")
    end

    # What a balancer listening on a dual-stack socket names an IPv4 client.
    test "gives an IPv4-mapped source in its IPv4 form", ctx do
      assert {:ok, "203.0.113.7"} =
               read(ctx, "PROXY TCP6 ::ffff:203.0.113.7 ::ffff:10.0.0.1 56324 8888\r\n")
    end

    test "gives an IPv4-mapped source written in hexadecimal in its IPv4 form", ctx do
      assert {:ok, "203.0.113.7"} =
               read(ctx, "PROXY TCP6 ::FFFF:CB00:7107 ::ffff:a00:1 56324 8888\r\n")
    end

    test "is read up to its line end and no further", ctx do
      assert {:ok, "203.0.113.7"} =
               read(ctx, "PROXY TCP4 203.0.113.7 10.0.0.1 56324 8888\r\nGET / HTTP/1.1\r\n")

      assert {:ok, "GET / HTTP/1.1\r\n"} = :gen_tcp.recv(ctx.server, 0, 1_000)
    end

    test "may be as long as the protocol allows", ctx do
      full = "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"

      assert {:ok, ^full} = read(ctx, "PROXY TCP6 #{full} #{full} 65535 65535\r\n")
    end
  end

  describe "a header that names no client" do
    test "is read, whatever follows the word UNKNOWN", ctx do
      assert {:ok, :unknown} = read(ctx, "PROXY UNKNOWN\r\n")

      assert {:ok, :unknown} =
               read(ctx, "PROXY UNKNOWN 203.0.113.7 10.0.0.1 56324 8888\r\nGET / HTTP/1.1\r\n")

      assert {:ok, "GET / HTTP/1.1\r\n"} = :gen_tcp.recv(ctx.server, 0, 1_000)
    end
  end

  describe "a source that is not an address of the named family" do
    for {label, line} <- [
          {"a word", "PROXY TCP4 not-an-ip 10.0.0.1 1 2\r\n"},
          {"an octet out of range", "PROXY TCP4 999.0.113.7 10.0.0.1 1 2\r\n"},
          {"a short form", "PROXY TCP4 127.1 10.0.0.1 1 2\r\n"},
          {"an IPv6 address on a TCP4 line", "PROXY TCP4 2001:db8::1 10.0.0.1 1 2\r\n"},
          {"an IPv4 address on a TCP6 line", "PROXY TCP6 203.0.113.7 2001:db8::2 1 2\r\n"},
          {"bytes that are not text", "PROXY TCP4 \xff\xfe 10.0.0.1 1 2\r\n"}
        ] do
      test "is refused: #{label}", ctx do
        assert {:error, :invalid_proxy_header} = read(ctx, unquote(line))
      end
    end
  end

  describe "a line that does not end" do
    test "is given up on at the protocol's 107 bytes", ctx do
      assert {:error, :invalid_proxy_header} = read(ctx, "PROXY " <> String.duplicate("a", 300))

      # Six bytes of signature and a hundred of line were read to find that
      # out; the rest was left in the socket.
      assert {:ok, rest} = :gen_tcp.recv(ctx.server, 0, 1_000)
      assert byte_size(rest) == 200
    end

    test "is given up on a second after its signature, however it trickles in", ctx do
      client = ctx.client

      sender =
        spawn_link(fn ->
          for <<byte <- "PROXY TCP4 203.0.113.7 10.0.0.1">> do
            :gen_tcp.send(client, <<byte>>)
            Process.sleep(if byte == ?\s, do: 300, else: 60)
          end
        end)

      {elapsed_us, result} = :timer.tc(fn -> ProxyProtocol.read_header(ctx.server, 5_000) end)
      Process.unlink(sender)
      Process.exit(sender, :kill)

      assert result == {:error, :invalid_proxy_header}
      # 360 ms for the signature and a second for the line; one wait per byte
      # would have gone on for as long as the bytes came.
      assert elapsed_us < 2_500_000
    end
  end

  describe "traffic that is not a PROXY header" do
    test "is left in the socket as it arrived", ctx do
      request = "GET / HTTP/1.1\r\n"

      assert {:error, :no_proxy_header} = read(ctx, request)
      assert {:ok, ^request} = :gen_tcp.recv(ctx.server, byte_size(request), 1_000)
    end
  end
end
