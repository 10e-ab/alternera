defmodule Alternera.Conformance.ProbeUpstream do
  @moduledoc """
  Origin for the `http11probe` suites: a raw `:gen_tcp` HTTP/1.1 server
  that implements the probe's four-route contract and **never refuses
  anything**.

      GET /echo    200, body = one `Name: value\\n` line per received header
      GET /cookie  200, body = one `k=v\\n` line per `;`-separated cookie pair
      POST <other> 200, body = the request body verbatim
      anything     200, body = "OK"

  Those four routes are what every reference server in Http11Probe's
  published grid implements (`src/Servers/*/`), so a run here is
  comparable with the grid's numbers.

  ## Why it must never answer 4xx/5xx

  Measured 2026-08-23, with a Bandit plug serving exactly the same four
  routes: **eleven** cases scored as OUR pass because *Bandit* answered
  `400` to a request the proxy had forwarded — obsolete line folding,
  `Content-Length: +5`, `Host: a:8080/path`, a bare CR in a header value,
  a NUL in a header value, comma-joined `Host` headers. Three of them are
  open HTTP Garden findings by name.

  A normative suite whose verdict depends on the origin's strictness is
  the differential suite all over again: it grades whoever is strictest in
  the chain, not us. So this origin answers `200` to everything it can
  read, and the only way a "400 or close" case can go green is the proxy
  refusing.

  A lenient origin cannot manufacture a false PASS. It can turn a
  `400 or 2xx` case (RFC-May) green — those are May-level precisely
  because both answers are allowed.

  ## Framing, and why it closes when unsure

  Requests are framed leniently: the head ends at the first `\\r\\n\\r\\n`
  or `\\n\\n`; a header line splits at its first `:` (a line without one
  becomes a name with an empty value); the body is `Content-Length` when
  exactly one *well-formed* `content-length` header parses as a decimal,
  else chunked when a well-formed `transfer-encoding` names `chunked`,
  else empty.

  "Well-formed" means the name matches **without trimming**:
  `Content-Length ` (the space-before-colon probe), `Content_Length` and
  `Content\\tLength` deliberately do NOT count as framing headers, so the
  proxy's decision about them is what the case measures.

  When framing is in any doubt — a `Content-Length` that will not parse,
  a chunk size that is not hex, a size beyond `#{8 * 1024 * 1024}` bytes,
  a body that stops arriving — the connection still gets its `200`, and
  is then **closed**. The proxy pools upstream connections; an origin
  that guessed wrong and stayed open would mis-frame the NEXT request and
  corrupt a later case's verdict. Closing bounds the damage to one
  connection.

  ## Header names are echoed byte-verbatim

  `NORM-SP-BEFORE-COLON-CL` sends `Content-Length : 5` and scores the
  echo: the malformed name appearing verbatim is a WARN, the same value
  under the standard name is a FAIL ("the server normalized it"). Http11Probe
  parses the echo body by taking everything before the first `:` as the
  name, with no trimming — so trimming names here would turn every
  preserved-name case into a normalized-name failure that the proxy never
  committed.

  Runs in the RUNNER's BEAM (`mix run --no-start`), never in the proxy's.
  """

  use GenServer

  require Logger

  @server_header "http11probe-upstream"
  @framing_header "X-Probe-Framing"

  # Generous, but bounded: the probe's oversize cases (a 64 KiB chunk
  # extension, a 16-hex-digit chunk size, an 8 KiB header) must not make
  # this fixture allocate without limit, and the proxy refuses most of
  # them before they get here anyway.
  @max_head_bytes 256 * 1024
  @max_body_bytes 8 * 1024 * 1024

  # How long to wait for body bytes that were promised but have not
  # arrived. Comfortably under the probe's own 5 s per-test timeout, so a
  # stalled body still produces a response the probe can score rather
  # than a `TimedOut` this fixture caused. `start/1` takes
  # `:body_read_timeout_ms` so the fixture's own tests need not wait it out.
  @body_read_timeout_ms 2_000

  # An idle pooled connection is normal between tests; the whole run is
  # ~90 s, so a minute of silence means the peer is gone and the socket
  # can be reclaimed.
  @idle_timeout_ms 60_000

  @type opts :: [
          ip: :inet.ip_address(),
          port: :inet.port_number(),
          name: GenServer.name(),
          body_read_timeout_ms: pos_integer()
        ]

  @doc "The `Server` header every response carries, and the runner's proof of authorship."
  @spec server_header() :: String.t()
  def server_header, do: @server_header

  @doc """
  The header this origin sets when it could not frame a request and closed
  rather than guess. See `framing_header/1` in the source for why a
  closing origin can turn a proxy's leniency into a pass.
  """
  @spec framing_header() :: String.t()
  def framing_header, do: @framing_header

  @doc """
  Starts the origin linked to the caller. `:ip` defaults to `127.0.0.1`
  and `:port` to `0` (an ephemeral port, see `port/1`).
  `:body_read_timeout_ms` (default #{@body_read_timeout_ms}) is how long a
  started head or a promised body may stall before the origin answers
  anyway and closes.
  """
  @spec start_link(opts()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, name_opts)
  end

  @doc """
  Like `start_link/1` but unlinked: a bind failure comes back as
  `{:error, {:listen_failed, ip, port, reason}}` instead of also killing
  the caller. The runner uses this — `127.0.0.5` not being bound is an
  operator message, not a crash.
  """
  @spec start(opts()) :: GenServer.on_start()
  def start(opts \\ []) do
    {name_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start(__MODULE__, opts, name_opts)
  end

  @doc "The port the origin is listening on."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(server), do: GenServer.call(server, :port)

  @doc """
  How many requests the origin has answered since it started, or
  `:dead` if it is no longer running.

  A run whose origin died part-way through reports every later case as a
  `502` the proxy produced, which reads like a wall of findings. The
  runner checks this rather than trusting that a fixture stayed up.
  """
  @spec request_count(GenServer.server()) :: non_neg_integer() | :dead
  def request_count(server) do
    GenServer.call(server, :request_count)
  catch
    :exit, _reason -> :dead
  end

  @doc "Whether the origin is still serving."
  @spec alive?(GenServer.server()) :: boolean()
  def alive?(server) when is_pid(server), do: Process.alive?(server)
  def alive?(server), do: GenServer.whereis(server) != nil

  @doc "Stops the origin and every connection it is carrying."
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    GenServer.stop(server, :normal)
  catch
    # Cleanup must never be the thing that fails a run.
    :exit, _reason -> :ok
  end

  # ── GenServer ─────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    listen_port = Keyword.get(opts, :port, 0)
    read_timeout = Keyword.get(opts, :body_read_timeout_ms, @body_read_timeout_ms)

    listen_opts = [
      :binary,
      ip: ip,
      active: false,
      reuseaddr: true,
      backlog: 64,
      nodelay: true
    ]

    case :gen_tcp.listen(listen_port, listen_opts) do
      {:ok, listen_socket} ->
        {:ok, port} = :inet.port(listen_socket)
        server = self()
        acceptor = spawn_link(fn -> accept_loop(listen_socket, server, read_timeout) end)

        {:ok, %{listen: listen_socket, port: port, acceptor: acceptor, requests: 0}}

      {:error, reason} ->
        {:stop, {:listen_failed, ip, listen_port, reason}}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}
  def handle_call(:request_count, _from, state), do: {:reply, state.requests, state}

  @impl true
  def handle_info(:answered, state), do: {:noreply, %{state | requests: state.requests + 1}}

  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state) do
    if reason in [:normal, :shutdown] do
      {:noreply, state}
    else
      Logger.error("[ProbeUpstream] acceptor exited: #{inspect(reason)}")
      {:stop, {:acceptor_exited, reason}, state}
    end
  end

  def handle_info({:EXIT, _connection, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{listen: listen_socket}) do
    :gen_tcp.close(listen_socket)
    :ok
  end

  # ── acceptor ──────────────────────────────────────────────────────────

  defp accept_loop(listen_socket, server, read_timeout) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        pid = spawn(fn -> serve(socket, server, read_timeout) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept_loop(listen_socket, server, read_timeout)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        # The client under test is a hostility tester: it abandons
        # connections mid-handshake on purpose, and the kernel reports
        # that as `:econnaborted` on accept. Exiting here killed the
        # origin part-way through a run (measured 2026-08-23), and every
        # case after it became a `502` that read like a PROXY finding.
        # Only a closed listen socket ends this loop.
        Logger.debug("[ProbeUpstream] accept: #{inspect(reason)}")
        if reason in [:emfile, :enfile], do: Process.sleep(10)
        accept_loop(listen_socket, server, read_timeout)
    end
  end

  # ── one connection ────────────────────────────────────────────────────

  # Deliberately NOT linked to the server: a connection that dies must
  # never take the origin down mid-run, and the listen socket closing is
  # what ends the run.
  defp serve(socket, server, read_timeout) do
    receive do
      :go -> :ok
    end

    loop(socket, "", server, read_timeout)
  end

  defp loop(socket, buffer, server, read_timeout) do
    case read_head(socket, buffer, read_timeout) do
      {:ok, head, rest} ->
        request = parse_head(head)
        {body, body_framing, rest} = read_body(socket, rest, request, read_timeout)

        response = respond(request, body)
        send(server, :answered)

        keep_alive? = body_framing == :certain and keep_alive?(request)
        :gen_tcp.send(socket, render(response, keep_alive?, body_framing))

        if keep_alive? do
          loop(socket, rest, server, read_timeout)
        else
          close(socket)
        end

      # Bytes arrived but never became a head. The proxy is waiting for
      # something, so answer rather than stall it into a timeout of our
      # making, then close because the stream cannot be resynchronised.
      {:incomplete, _partial} ->
        send(server, :answered)
        :gen_tcp.send(socket, render(%{status: 200, body: "OK"}, false, :uncertain))
        close(socket)

      :closed ->
        close(socket)
    end
  end

  defp close(socket) do
    :gen_tcp.shutdown(socket, :write)
    :gen_tcp.close(socket)
    :ok
  end

  # ── head ──────────────────────────────────────────────────────────────

  defp read_head(socket, buffer, read_timeout) do
    case head_terminator(buffer) do
      {index, length} ->
        {:ok, binary_part(buffer, 0, index), binary_slice(buffer, (index + length)..-1//1)}

      nil when byte_size(buffer) > @max_head_bytes ->
        {:incomplete, buffer}

      nil ->
        timeout = if buffer == "", do: @idle_timeout_ms, else: read_timeout

        case :gen_tcp.recv(socket, 0, timeout) do
          {:ok, data} -> read_head(socket, buffer <> data, read_timeout)
          {:error, _closed_or_timeout} when buffer == "" -> :closed
          {:error, _closed_or_timeout} -> {:incomplete, buffer}
        end
    end
  end

  @doc false
  # The earliest of `\r\n\r\n` and `\n\n`, as `{index, terminator length}`.
  # Bare-LF requests are part of the corpus, and whether the proxy
  # normalises them is the measurement — so both endings are accepted
  # here and neither is repaired.
  def head_terminator(buffer) do
    crlf = :binary.match(buffer, "\r\n\r\n")
    lf = :binary.match(buffer, "\n\n")

    case {crlf, lf} do
      {:nomatch, :nomatch} -> nil
      {{i, l}, :nomatch} -> {i, l}
      {:nomatch, {i, l}} -> {i, l}
      {{i, l}, {j, _}} when i <= j -> {i, l}
      {_, {j, l}} -> {j, l}
    end
  end

  @doc false
  # `%{method, target, version, headers}` where `headers` is a list of
  # `{name, value}` with the NAME EXACTLY AS RECEIVED (see the moduledoc)
  # and the value stripped of surrounding OWS, which is what every
  # reference echo does.
  def parse_head(head) do
    # Split on LF and drop one trailing CR per line, so a head that ended
    # `\r\n\n` does not leave a bare CR glued to its last value. Empty
    # lines can only be that kind of artifact — a real one would have
    # ended the head.
    [request_line | header_lines] =
      head
      |> String.split("\n")
      |> Enum.map(&String.replace_suffix(&1, "\r", ""))

    {method, target, version} = parse_request_line(request_line)

    %{
      method: method,
      target: target,
      version: version,
      headers: header_lines |> Enum.reject(&(&1 == "")) |> Enum.map(&parse_header_line/1)
    }
  end

  defp parse_request_line(line) do
    case String.split(line, " ", trim: true) do
      [method, target, version | _] -> {method, target, version}
      [method, target] -> {method, target, "HTTP/1.1"}
      [method] -> {method, "/", "HTTP/1.1"}
      [] -> {"", "/", "HTTP/1.1"}
    end
  end

  defp parse_header_line(line) do
    case :binary.split(line, ":") do
      [name, value] -> {name, String.trim(value, " ") |> String.trim("\t")}
      [name] -> {name, ""}
    end
  end

  # ── body ──────────────────────────────────────────────────────────────

  # `{body, :certain | :uncertain, leftover}`. `:uncertain` means the
  # connection must not be reused (see the moduledoc).
  defp read_body(socket, buffer, request, read_timeout) do
    case body_framing(request) do
      {:length, n} when n <= @max_body_bytes -> read_exactly(socket, buffer, n, read_timeout)
      {:length, _too_big} -> {buffer, :uncertain, ""}
      :chunked -> read_chunked(socket, buffer, [], read_timeout)
      :none -> {"", :certain, buffer}
      :unknown -> {buffer, :uncertain, ""}
    end
  end

  @doc false
  # Only headers whose name matches EXACTLY (case-insensitively, no
  # trimming) frame a body. `Content-Length ` with a space before the
  # colon, `Content_Length` and `Content\tLength` are echoed like any
  # other header and frame nothing — the proxy's treatment of them is the
  # thing under test.
  def body_framing(%{headers: headers}) do
    lengths = header_values(headers, "content-length")
    encodings = header_values(headers, "transfer-encoding")

    cond do
      Enum.any?(encodings, &(String.downcase(&1) =~ "chunked")) -> :chunked
      encodings != [] -> :unknown
      lengths == [] -> :none
      true -> content_length(lengths)
    end
  end

  defp content_length(lengths) do
    parsed = lengths |> Enum.map(&parse_decimal/1) |> Enum.uniq()

    case parsed do
      [n] when is_integer(n) -> {:length, n}
      _ambiguous_or_unparseable -> :unknown
    end
  end

  # Strict on purpose: `+5`, `-0`, `5 ` and `0x5` are exactly the values
  # whose handling the suite measures, so this fixture refuses to guess
  # at them and closes the connection instead.
  # `Integer.parse/1` accepts a leading `+`, which would frame
  # `Content-Length: +5` as 5 — the exact value HTTP Garden finding F1 is
  # about. Digits only, nothing else.
  defp parse_decimal(value) do
    if Regex.match?(~r/^[0-9]+$/, value), do: String.to_integer(value), else: :error
  end

  defp header_values(headers, lowercase_name) do
    for {name, value} <- headers, String.downcase(name) == lowercase_name, do: value
  end

  defp read_exactly(_socket, buffer, n, _read_timeout) when byte_size(buffer) >= n do
    {binary_part(buffer, 0, n), :certain, binary_slice(buffer, n..-1//1)}
  end

  defp read_exactly(socket, buffer, n, read_timeout) do
    case :gen_tcp.recv(socket, 0, read_timeout) do
      {:ok, data} -> read_exactly(socket, buffer <> data, n, read_timeout)
      {:error, _closed_or_timeout} -> {buffer, :uncertain, ""}
    end
  end

  defp read_chunked(socket, buffer, acc, read_timeout) do
    case read_line(socket, buffer, read_timeout) do
      {:ok, line, rest} ->
        case chunk_size(line) do
          {:ok, 0} ->
            # Trailers, then the terminating blank line. Anything less
            # tidy than that ends the connection rather than being
            # guessed at.
            case skip_trailers(socket, rest, read_timeout) do
              {:ok, rest} -> {IO.iodata_to_binary(acc), :certain, rest}
              :uncertain -> {IO.iodata_to_binary(acc), :uncertain, ""}
            end

          {:ok, size} when size <= @max_body_bytes ->
            case read_exactly(socket, rest, size + 2, read_timeout) do
              {chunk, :certain, rest} ->
                read_chunked(socket, rest, [acc, binary_part(chunk, 0, size)], read_timeout)

              {partial, :uncertain, _} ->
                {IO.iodata_to_binary([acc, partial]), :uncertain, ""}
            end

          _too_big_or_not_hex ->
            {IO.iodata_to_binary(acc), :uncertain, ""}
        end

      _incomplete_or_closed ->
        {IO.iodata_to_binary(acc), :uncertain, ""}
    end
  end

  @doc false
  # The leading hex digits of a chunk-size line, ignoring any extension.
  # A line that does not START with a hex digit is not a size — `+5`,
  # ` 5`, `\t5`, `-1` and `0x5` all land here, and each is a case the
  # suite scores against the PROXY.
  def chunk_size(line) do
    case Regex.run(~r/^([0-9A-Fa-f]+)/, line) do
      [_, digits] -> {:ok, String.to_integer(digits, 16)}
      nil -> :error
    end
  end

  defp skip_trailers(socket, buffer, read_timeout) do
    case read_line(socket, buffer, read_timeout) do
      {:ok, "", rest} -> {:ok, rest}
      {:ok, _trailer, rest} -> skip_trailers(socket, rest, read_timeout)
      _incomplete_or_closed -> :uncertain
    end
  end

  defp read_line(socket, buffer, read_timeout) do
    case :binary.match(buffer, "\n") do
      {index, 1} ->
        line = buffer |> binary_part(0, index) |> String.trim_trailing("\r")
        {:ok, line, binary_slice(buffer, (index + 1)..-1//1)}

      :nomatch when byte_size(buffer) > @max_head_bytes ->
        :incomplete

      :nomatch ->
        case :gen_tcp.recv(socket, 0, read_timeout) do
          {:ok, data} -> read_line(socket, buffer <> data, read_timeout)
          {:error, _closed_or_timeout} -> :incomplete
        end
    end
  end

  # ── routing ───────────────────────────────────────────────────────────

  defp respond(request, body) do
    case {request.method, path(request.target)} do
      {"HEAD", _} -> %{status: 200, body: :none}
      {_, "/echo"} -> %{status: 200, body: echo_headers(request.headers)}
      {_, "/cookie"} -> %{status: 200, body: echo_cookies(request.headers)}
      {"POST", _} -> %{status: 200, body: body}
      _ -> %{status: 200, body: "OK"}
    end
  end

  @doc false
  # Path only: the query is dropped and an absolute-form target keeps
  # only its path, so `http://host/echo` and `/echo?x=1` route like
  # `/echo` — which is what every reference server's router does.
  def path(target) do
    target
    |> strip_scheme_and_authority()
    |> String.split(["?", "#"], parts: 2)
    |> hd()
  end

  defp strip_scheme_and_authority(target) do
    case Regex.run(~r{^[A-Za-z][A-Za-z0-9+.-]*://[^/]*(/.*)?$}, target) do
      [_, path] -> path
      [_] -> "/"
      nil -> target
    end
  end

  # Names verbatim, values as parsed. The probe scores this text.
  defp echo_headers(headers) do
    Enum.map_join(headers, "", fn {name, value} -> "#{name}: #{value}\n" end)
  end

  defp echo_cookies(headers) do
    headers
    |> header_values("cookie")
    |> Enum.join("; ")
    |> String.split(";")
    |> Enum.map(&String.trim_leading(&1, " "))
    |> Enum.flat_map(fn pair ->
      case :binary.split(pair, "=") do
        [name, value] when name != "" -> ["#{name}=#{value}\n"]
        _ -> []
      end
    end)
    |> IO.iodata_to_binary()
  end

  # ── response ──────────────────────────────────────────────────────────

  defp keep_alive?(%{version: version, headers: headers}) do
    connection = headers |> header_values("connection") |> Enum.map(&String.downcase/1)

    cond do
      Enum.any?(connection, &(&1 =~ "close")) -> false
      version == "HTTP/1.0" -> Enum.any?(connection, &(&1 =~ "keep-alive"))
      true -> true
    end
  end

  # A HEAD response carries no body and no length: `COMP-HEAD-NO-BODY` is
  # scored on the body being empty, and a `Content-Length` with nothing
  # behind it is the one shape that could desynchronise the proxy's
  # pooled connection.
  defp render(%{status: status, body: :none}, keep_alive?, framing) do
    head(status, 0, keep_alive?, framing)
  end

  defp render(%{status: status, body: body}, keep_alive?, framing) do
    head(status, byte_size(body), keep_alive?, framing) <> body
  end

  defp head(status, length, keep_alive?, framing) do
    "HTTP/1.1 #{status} OK\r\n" <>
      "Server: #{@server_header}\r\n" <>
      "Date: #{imf_fixdate()}\r\n" <>
      framing_header(framing) <>
      "Content-Type: text/plain\r\n" <>
      "Content-Length: #{length}\r\n" <>
      "Connection: #{if keep_alive?, do: "keep-alive", else: "close"}\r\n\r\n"
  end

  # RFC 9110 §6.6.1: an origin server with a clock MUST send `Date`, and
  # `COMP-DATE-HEADER` scores it. Every reference server in the published
  # grid sends one, so an origin that did not would put a red against the
  # PROXY for something the fixture omitted.
  defp imf_fixdate do
    Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S GMT")
  end

  # Says so on the wire when this origin could not frame the request and
  # closed instead of guessing.
  #
  # The tool accepts "closed without answering the next request" as a
  # correct outcome, so an origin that closes can turn "the proxy accepted
  # a `+0` chunk size and carried on" into a PASS. Measured on
  # `SMUG-CHUNK-INVALID-SIZE-DESYNC`, 2026-08-23: Fail with a strict
  # origin that kept the connection, Pass with this one.
  #
  # The verdict is the tool's and is not touched. This header is how the
  # report can mark such a pass `origin-unframed` instead of counting it
  # silently.
  defp framing_header(:certain), do: ""
  defp framing_header(:uncertain), do: "#{@framing_header}: uncertain\r\n"
end
