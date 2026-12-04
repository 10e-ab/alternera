defmodule Alternera.Conformance.ProbeUpstreamTest do
  @moduledoc """
  The http11probe origin's contract. Three things it must never get
  wrong, because each one silently rewrites the suite's verdicts:

    * it never answers 4xx/5xx — a strict origin's refusal, forwarded by
      the proxy, scores as the PROXY's pass (11 cases, measured);
    * it echoes header names byte-verbatim — the Normalization cases score
      a trimmed name as "the server normalized it";
    * it closes rather than guess at a body it cannot frame — the proxy
      pools upstream connections, so a wrong guess corrupts a LATER case.
  """
  use ExUnit.Case, async: true

  alias Alternera.Conformance.ProbeUpstream

  # `start/1`, not `start_link/1`: a linked origin dies with the test
  # process (gen_server terminates on a parent EXIT before `handle_info`
  # sees it), and `on_exit` then races a corpse. Unlinked is also what the
  # runner uses.
  #
  # The origin's 2 s stall timeout (a started head, a promised body) is
  # cut to 200 ms here: the tests prove WHAT it does when a read stalls,
  # and waiting the production value out cost two seconds a case.
  @read_timeout_ms 200

  setup do
    {:ok, origin} = ProbeUpstream.start(body_read_timeout_ms: @read_timeout_ms)
    on_exit(fn -> if Process.alive?(origin), do: ProbeUpstream.stop(origin) end)
    %{origin: origin, port: ProbeUpstream.port(origin)}
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000)
    socket
  end

  defp request(port, payload) do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, payload)
    response = recv_response(socket, "")
    :gen_tcp.close(socket)
    response
  end

  # Reads one whole response: every response this origin sends carries a
  # `Content-Length` (0 for HEAD), so the read ends as soon as the body is
  # in rather than after a quiet spell. Whatever has already arrived behind
  # it is kept too, so a second response the origin should not have sent
  # still shows up in `body/1`. Stops early on a close or a 5 s stall.
  defp recv_response(socket, acc) do
    if complete_response?(acc) do
      case :gen_tcp.recv(socket, 0, 0) do
        {:ok, data} -> recv_response(socket, acc <> data)
        {:error, _closed_or_nothing_yet} -> acc
      end
    else
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, data} -> recv_response(socket, acc <> data)
        {:error, _closed_or_timeout} -> acc
      end
    end
  end

  defp complete_response?(acc) do
    with [head, body] <- :binary.split(acc, "\r\n\r\n"),
         [_, length] <- Regex.run(~r/\r\nContent-Length: (\d+)\r\n/i, head <> "\r\n") do
      byte_size(body) >= String.to_integer(length)
    else
      _ -> false
    end
  end

  # Distinguishes the two ways a read ends. Once `recv` has returned
  # `{:error, :closed}` the socket is closed locally and a second read
  # gives `:enotconn`, so "did it close?" has to be answered here rather
  # than by reading again afterwards.
  defp recv_until_stop(socket, acc, quiet_ms) do
    case :gen_tcp.recv(socket, 0, quiet_ms) do
      {:ok, data} -> recv_until_stop(socket, acc <> data, quiet_ms)
      {:error, :closed} -> {acc, :closed}
      {:error, _timeout} -> {acc, :quiet}
    end
  end

  defp status(response), do: response |> String.split("\r\n") |> hd()

  defp body(response) do
    case :binary.split(response, "\r\n\r\n") do
      [_head, body] -> body
      [_head] -> ""
    end
  end

  defp header(response, name) do
    response
    |> String.split("\r\n\r\n")
    |> hd()
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case :binary.split(line, ": ") do
        [key, value] -> if String.downcase(key) == String.downcase(name), do: value
        _ -> nil
      end
    end)
  end

  describe "the four routes" do
    test "anything unrouted answers 200 OK", %{port: port} do
      response = request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n")

      assert status(response) == "HTTP/1.1 200 OK"
      assert body(response) == "OK"
    end

    test "/echo returns one line per received header", %{port: port} do
      response =
        request(port, "GET /echo HTTP/1.1\r\nHost: probe\r\nX-Test: value\r\n\r\n")

      assert body(response) == "Host: probe\nX-Test: value\n"
    end

    test "/cookie splits pairs on ; and strips one leading space", %{port: port} do
      response =
        request(port, "GET /cookie HTTP/1.1\r\nHost: probe\r\nCookie: a=1; b=2\r\n\r\n")

      assert body(response) == "a=1\nb=2\n"
    end

    test "POST elsewhere echoes the body verbatim", %{port: port} do
      response =
        request(port, "POST /submit HTTP/1.1\r\nHost: probe\r\nContent-Length: 5\r\n\r\nhello")

      assert body(response) == "hello"
    end

    test "the query string and an absolute-form target still route", %{port: port} do
      assert body(request(port, "GET /echo?x=1 HTTP/1.1\r\nHost: probe\r\n\r\n")) =~ "Host: probe"

      assert body(request(port, "GET http://probe/echo HTTP/1.1\r\nHost: probe\r\n\r\n")) =~
               "Host: probe"
    end

    test "HEAD answers 2xx with no body at all", %{port: port} do
      response = request(port, "HEAD / HTTP/1.1\r\nHost: probe\r\n\r\n")

      assert status(response) == "HTTP/1.1 200 OK"
      assert body(response) == ""
      assert header(response, "content-length") == "0"
    end
  end

  describe "never refuses" do
    # Each payload below is one a strict origin answers 400 to, and each
    # 400 would have been scored as the PROXY refusing.
    for {name, payload} <- [
          {"obsolete line folding", "GET / HTTP/1.1\r\nHost: probe\r\nX: a\r\n b\r\n\r\n"},
          {"a header line with no colon", "GET / HTTP/1.1\r\nHost: probe\r\nBroken\r\n\r\n"},
          {"an empty header name", "GET / HTTP/1.1\r\nHost: probe\r\n: empty\r\n\r\n"},
          {"a space before the colon", "GET / HTTP/1.1\r\nHost: probe\r\nX : v\r\n\r\n"},
          {"a NUL in a header value", "GET / HTTP/1.1\r\nHost: probe\r\nX: a\0b\r\n\r\n"},
          {"a bare CR in a header value", "GET / HTTP/1.1\r\nHost: probe\r\nX: a\rb\r\n\r\n"},
          {"a control character in a value",
           "GET / HTTP/1.1\r\nHost: probe\r\nX: a\x01b\r\n\r\n"},
          {"two Host headers", "GET / HTTP/1.1\r\nHost: probe\r\nHost: other\r\n\r\n"},
          {"no Host header at all", "GET / HTTP/1.1\r\n\r\n"},
          {"an unknown method", "FOOBAR / HTTP/1.1\r\nHost: probe\r\n\r\n"},
          {"an asterisk target", "GET * HTTP/1.1\r\nHost: probe\r\n\r\n"},
          {"a leading-zero version", "GET / HTTP/01.1\r\nHost: probe\r\n\r\n"},
          {"a non-ASCII target", "GET /caf\xc3\xa9 HTTP/1.1\r\nHost: probe\r\n\r\n"},
          {"bare LF line endings", "GET / HTTP/1.1\nHost: probe\n\n"}
        ] do
      test "answers 200 to #{name}", %{port: port} do
        assert status(request(port, unquote(payload))) == "HTTP/1.1 200 OK"
      end
    end

    test "answers 200 even when the head never terminates", %{port: port} do
      # The proxy is waiting for us; a fixture that stalled here would
      # manufacture the very `TimedOut` verdicts the suite scores.
      response = request(port, "GET / HTTP/1.1\r\nHost: probe\r\nX: unterminated")

      assert status(response) == "HTTP/1.1 200 OK"
    end
  end

  describe "every response is attributable" do
    test "carries the Server header the report attributes by", %{port: port} do
      assert header(request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n"), "server") ==
               ProbeUpstream.server_header()

      assert header(request(port, "HEAD / HTTP/1.1\r\nHost: probe\r\n\r\n"), "server") ==
               ProbeUpstream.server_header()
    end
  end

  describe "the response headers a real origin sends" do
    test "carries an IMF-fixdate Date, which COMP-DATE-HEADER scores", %{port: port} do
      # RFC 9110 §6.6.1 makes this a MUST for origin servers, and every
      # reference server in the published grid sends one. Omitting it put
      # a red against the PROXY for something the fixture left out.
      date = header(request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n"), "date")

      assert date =~ ~r/^[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT$/
    end

    test "carries a Content-Type, which COMP-CONTENT-TYPE scores", %{port: port} do
      assert header(request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n"), "content-type") ==
               "text/plain"
    end
  end

  describe "header names are echoed byte-verbatim" do
    # Http11Probe reads the echo body as "everything before the first
    # colon is the name". Trimming here would report `Content-Length : 5`
    # as `Content-Length`, which the Normalization cases score as the
    # server having NORMALIZED a malformed name — a red the proxy never
    # earned.
    test "a space before the colon survives", %{port: port} do
      response =
        request(
          port,
          "POST /echo HTTP/1.1\r\nHost: probe\r\nContent-Length: 11\r\n" <>
            "Content-Length : 5\r\n\r\nhello world"
        )

      assert body(response) =~ "Content-Length : 5\n"
      assert body(response) =~ "Content-Length: 11\n"
    end

    test "an underscore and a tab in the name survive", %{port: port} do
      response =
        request(
          port,
          "POST /echo HTTP/1.1\r\nHost: probe\r\nContent-Length: 11\r\n" <>
            "Content_Length: 99\r\nContent\tLength: 98\r\n\r\nhello world"
        )

      assert body(response) =~ "Content_Length: 99\n"
      assert body(response) =~ "Content\tLength: 98\n"
    end

    test "uppercase names are not folded", %{port: port} do
      response =
        request(port, "GET /echo HTTP/1.1\r\nHost: probe\r\nTRANSFER-ENCODING: gzip\r\n\r\n")

      assert body(response) =~ "TRANSFER-ENCODING: gzip\n"
    end

    test "a colon-less line becomes a name with an empty value", %{port: port} do
      response = request(port, "GET /echo HTTP/1.1\r\nHost: probe\r\nBroken\r\n\r\n")

      assert body(response) =~ "Broken: \n"
    end
  end

  describe "body framing" do
    test "reads a Content-Length body and keeps the connection alive", %{port: port} do
      socket = connect(port)

      :ok =
        :gen_tcp.send(socket, "POST / HTTP/1.1\r\nHost: probe\r\nContent-Length: 5\r\n\r\nhello")

      first = recv_response(socket, "")
      assert body(first) == "hello"
      assert header(first, "connection") == "keep-alive"

      # Same connection, second request: proof the first body was consumed
      # exactly and nothing spilled into the next parse.
      :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n")
      assert body(recv_response(socket, "")) == "OK"
      :gen_tcp.close(socket)
    end

    test "decodes a chunked body, extensions and trailers included", %{port: port} do
      response =
        request(
          port,
          "POST / HTTP/1.1\r\nHost: probe\r\nTransfer-Encoding: chunked\r\n\r\n" <>
            "5;ext=v\r\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: t\r\n\r\n"
        )

      assert body(response) == "hello world"
      assert header(response, "connection") == "keep-alive"
    end

    test "an uppercase hex chunk size is a chunk size", %{port: port} do
      response =
        request(
          port,
          "POST / HTTP/1.1\r\nHost: probe\r\nTransfer-Encoding: chunked\r\n\r\n" <>
            "A\r\n0123456789\r\n0\r\n\r\n"
        )

      assert body(response) == "0123456789"
    end

    test "only an exactly-named header frames the body", %{port: port} do
      # `Content-Length ` names nothing here; the body is framed by the
      # well-formed `Content-Length: 11` and `hello world` comes back
      # whole. If the malformed name had won, this would read 5 bytes and
      # leave `world` to poison the next request.
      response =
        request(
          port,
          "POST / HTTP/1.1\r\nHost: probe\r\nContent-Length: 11\r\n" <>
            "Content-Length : 5\r\n\r\nhello world"
        )

      assert body(response) == "hello world"
    end
  end

  describe "closes rather than guess" do
    for {name, payload} <- [
          {"a Content-Length that will not parse",
           "POST / HTTP/1.1\r\nHost: probe\r\nContent-Length: +5\r\n\r\nhello"},
          {"two different Content-Lengths",
           "POST / HTTP/1.1\r\nHost: probe\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello"},
          {"a chunk size that is not hex",
           "POST / HTTP/1.1\r\nHost: probe\r\nTransfer-Encoding: chunked\r\n\r\n+5\r\nhello\r\n0\r\n\r\n"},
          {"a chunk size beyond the cap",
           "POST / HTTP/1.1\r\nHost: probe\r\nTransfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFF\r\nx\r\n"},
          {"an unknown transfer coding",
           "POST / HTTP/1.1\r\nHost: probe\r\nTransfer-Encoding: cheese\r\n\r\nhello"}
        ] do
      test "answers 200 then closes on #{name}", %{port: port} do
        socket = connect(port)
        :ok = :gen_tcp.send(socket, unquote(payload))
        {response, why} = recv_until_stop(socket, "", 2_500)

        assert status(response) == "HTTP/1.1 200 OK"
        assert header(response, "connection") == "close"
        # It ended because the origin closed, not because it went quiet
        # with the connection still open.
        assert why == :closed
        :gen_tcp.close(socket)
      end
    end

    test "says on the wire that it could not frame the request", %{port: port} do
      # The tool credits a close as a correct outcome, so this header is
      # the only way a pass earned by the FIXTURE closing can be told
      # apart from one the proxy earned by refusing.
      unframed =
        request(port, "POST / HTTP/1.1\r\nHost: probe\r\nContent-Length: +5\r\n\r\nhello")

      assert header(unframed, ProbeUpstream.framing_header()) == "uncertain"

      framed = request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n")
      assert header(framed, ProbeUpstream.framing_header()) == nil
    end

    test "a body that stops arriving still gets its response", %{port: port} do
      socket = connect(port)

      :ok =
        :gen_tcp.send(socket, "POST / HTTP/1.1\r\nHost: probe\r\nContent-Length: 100\r\n\r\nhi")

      # The origin answers once its body read runs out (@read_timeout_ms
      # here), and then closes, so the wait normally ends there on `:closed`.
      # The 8 s ceiling is margin for a loaded machine, not an expected wait.
      {response, why} = recv_until_stop(socket, "", 8_000)
      assert status(response) == "HTTP/1.1 200 OK"
      assert header(response, "connection") == "close"
      assert why == :closed
      :gen_tcp.close(socket)
    end

    test "an explicit Connection: close is honoured", %{port: port} do
      socket = connect(port)
      :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: probe\r\nConnection: close\r\n\r\n")

      {response, why} = recv_until_stop(socket, "", 500)
      assert header(response, "connection") == "close"
      assert why == :closed
      :gen_tcp.close(socket)
    end

    test "HTTP/1.0 without keep-alive closes, with it stays open", %{port: port} do
      assert header(request(port, "GET / HTTP/1.0\r\nHost: probe\r\n\r\n"), "connection") ==
               "close"

      assert header(
               request(port, "GET / HTTP/1.0\r\nHost: probe\r\nConnection: keep-alive\r\n\r\n"),
               "connection"
             ) == "keep-alive"
    end
  end

  describe "pure helpers" do
    test "head_terminator/1 takes the earlier of CRLFCRLF and LFLF" do
      assert ProbeUpstream.head_terminator("GET /\r\n\r\nbody") == {5, 4}
      assert ProbeUpstream.head_terminator("GET /\n\nbody") == {5, 2}
      assert ProbeUpstream.head_terminator("GET /\r\nX: 1\n\nbody") == {11, 2}
      assert ProbeUpstream.head_terminator("GET /\r\n") == nil
    end

    test "chunk_size/1 reads leading hex and ignores the extension" do
      assert ProbeUpstream.chunk_size("5") == {:ok, 5}
      assert ProbeUpstream.chunk_size("a;ext=v") == {:ok, 10}
      assert ProbeUpstream.chunk_size("FF") == {:ok, 255}
      assert ProbeUpstream.chunk_size("+5") == :error
      assert ProbeUpstream.chunk_size(" 5") == :error
      assert ProbeUpstream.chunk_size("\t5") == :error
      assert ProbeUpstream.chunk_size("-1") == :error
      assert ProbeUpstream.chunk_size("") == :error
    end

    test "body_framing/1 ignores malformed framing-header names" do
      assert ProbeUpstream.body_framing(parse("Content-Length: 5")) == {:length, 5}
      assert ProbeUpstream.body_framing(parse("content-length: 5")) == {:length, 5}
      assert ProbeUpstream.body_framing(parse("Content-Length : 5")) == :none
      assert ProbeUpstream.body_framing(parse("Content_Length: 5")) == :none
      assert ProbeUpstream.body_framing(parse("Transfer-Encoding: chunked")) == :chunked
      assert ProbeUpstream.body_framing(parse("TRANSFER-ENCODING: chunked")) == :chunked
      assert ProbeUpstream.body_framing(parse("Transfer_Encoding: chunked")) == :none
      assert ProbeUpstream.body_framing(parse("Content-Length: +5")) == :unknown
      assert ProbeUpstream.body_framing(parse("Transfer-Encoding: cheese")) == :unknown
      assert ProbeUpstream.body_framing(parse("Host: probe")) == :none
    end

    test "body_framing/1 prefers chunked when both are present" do
      head = parse("Content-Length: 5\r\nTransfer-Encoding: chunked")
      assert ProbeUpstream.body_framing(head) == :chunked
    end

    test "path/1 strips the query, the fragment and the authority" do
      assert ProbeUpstream.path("/echo") == "/echo"
      assert ProbeUpstream.path("/echo?x=1") == "/echo"
      assert ProbeUpstream.path("/echo#frag") == "/echo"
      assert ProbeUpstream.path("http://host:8080/echo?x=1") == "/echo"
      assert ProbeUpstream.path("http://host") == "/"
      assert ProbeUpstream.path("*") == "*"
    end

    test "parse_head/1 keeps names verbatim and trims values" do
      head = ProbeUpstream.parse_head("GET /x HTTP/1.1\r\nX-A :  v \r\nX-B")

      assert head.method == "GET"
      assert head.target == "/x"
      assert head.version == "HTTP/1.1"
      assert head.headers == [{"X-A ", "v"}, {"X-B", ""}]
    end

    test "parse_head/1 drops the CR a \\r\\n\\n head leaves behind" do
      # `read_head/2` hands over everything before the terminator, so a
      # head ending CRLF-LF ends in a bare CR. Gluing that onto the last
      # value would make every bare-LF case echo a phantom byte.
      head = ProbeUpstream.parse_head("GET / HTTP/1.1\r\nX-A: v\r")

      assert head.headers == [{"X-A", "v"}]
    end
  end

  describe "surviving a hostile client" do
    test "an abandoned connection does not take the acceptor down", %{origin: origin, port: port} do
      # The probe abandons connections on purpose, and the kernel reports
      # that to `accept` as `:econnaborted`. Exiting on it killed the
      # origin part-way through a live run (measured 2026-08-23) and every
      # case after it became a 502 that read like a PROXY finding.
      for _ <- 1..60 do
        {:ok, socket} =
          :gen_tcp.connect(
            ~c"127.0.0.1",
            port,
            [:binary, active: false, linger: {true, 0}],
            2_000
          )

        # RST rather than FIN, as abruptly as the socket API allows.
        :gen_tcp.close(socket)
      end

      assert ProbeUpstream.alive?(origin)
      assert status(request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n")) == "HTTP/1.1 200 OK"
    end

    test "a connection that dies mid-request does not take the acceptor down", %{
      origin: origin,
      port: port
    } do
      for _ <- 1..30 do
        socket = connect(port)
        :gen_tcp.send(socket, "POST / HTTP/1.1\r\nHost: probe\r\nContent-Length: 100\r\n\r\nhi")
        :gen_tcp.close(socket)
      end

      assert ProbeUpstream.alive?(origin)
      assert status(request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n")) == "HTTP/1.1 200 OK"
    end

    test "request_count/1 and stop/1 report rather than raise on a dead origin" do
      {:ok, origin} = ProbeUpstream.start()
      ProbeUpstream.stop(origin)

      refute ProbeUpstream.alive?(origin)
      assert ProbeUpstream.request_count(origin) == :dead
      # Cleanup runs in an `after`; raising there would replace the real
      # error with a GenServer exit.
      assert ProbeUpstream.stop(origin) == :ok
    end
  end

  describe "the request counter" do
    test "counts what the origin answered, so a runner can prove it was reached", %{
      origin: origin,
      port: port
    } do
      assert ProbeUpstream.request_count(origin) == 0
      request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n")
      request(port, "GET / HTTP/1.1\r\nHost: probe\r\n\r\n")

      assert ProbeUpstream.request_count(origin) == 2
    end
  end

  defp parse(headers), do: ProbeUpstream.parse_head("GET / HTTP/1.1\r\n" <> headers)
end
