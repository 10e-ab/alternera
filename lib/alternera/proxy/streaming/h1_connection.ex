defmodule Alternera.Proxy.Streaming.H1Connection do
  @moduledoc """
  Passive socket-holder for one upstream HTTP/1.1 connection. The hot
  path runs as a struct + pure functions — no GenServer — so socket
  I/O happens inside the calling process (codec) without crossing
  process boundaries. Used as the worker payload behind `H1ConnectionPool`
  via `NimblePool` checkout.

  Contract: `specs/023-streaming-proxy/contracts/h1-connection-pool.md`.

  Design history: cut #1 wrapped this in a poolboy-managed GenServer.
  Each request paid 5-7 GenServer.call roundtrips on top of cross-process
  socket I/O — measured ~17% throughput regression vs the legacy
  ByteFaithfulForward path. Cut #2 (this version) drops the GenServer:
  the struct is handed to the caller via `NimblePool.checkout!/4` and
  every operation is a normal function call. Same external contract for
  the codec.

  ## Body framing

  Per response, derived from the headers in `recv_response_head/2`:

    * `:none` — 1xx / 204 / 304 / `Content-Length: 0` → no body to recv
    * `:content_length` — exactly N bytes
    * `:chunked` — read until terminator
    * `:close_delimited` — read until peer close. The conn is marked
      `discard?` so `confirm_drain/1` returns `:discard`, instructing
      the codec to drop it from the pool.
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.Streaming.H1ChunkedDecoder
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Proxy.Streaming.Http1Head
  alias Alternera.Proxy.Streaming.UpstreamTlsResumption
  alias Alternera.Proxy.TlsInfoExtractor
  alias Alternera.SelfLoopGuard
  alias Alternera.SSL.CertificateVerifier
  alias Alternera.SSL.KeyExchange
  alias Alternera.SSL.KeyExchangePolicy
  alias Alternera.SsrfProtection

  @recv_timeout_default 60_000
  @max_headers_size 64 * 1024
  @cl_chunk_size 64 * 1024
  @connect_timeout_default 10_000

  # Post-handshake alert-drain window for dials that presented a client
  # certificate (feature 028, research R3): under TLS 1.3, client-auth
  # rejection arrives AFTER :ssl.connect returns {:ok, _}. Paid at most
  # once per fresh identity dial; pooled reuse never re-runs it.
  @client_auth_drain_ms 100

  defstruct [
    :socket,
    :transport,
    :tenant_id,
    :host,
    :port,
    :scheme,
    :connect_opts,
    :response_status,
    # ConnectionRecorder id for the outbound row (UUIDv7 binary). Set
    # on first successful connect; used by `close/1` to mark the row
    # as disconnected.
    :outbound_record_id,
    # The connection's key exchange as a `key_exchange` pipeline condition
    # compares it (`SSL.KeyExchange.condition_value/1`), set at connect:
    # the codec puts it on the exchange before the response steps.
    :key_exchange,
    request_count: 0,
    # The process that owns the socket (`hand_to/2`), nil before the dial. A
    # pooled connection's owner is its pool, also while a caller uses it.
    socket_owner: nil,
    # Whether the idle socket is set to tell its owner of a close (`watch/1`).
    watched?: false,
    # Last-known kernel byte counters ({bytes_sent, bytes_received} map),
    # refreshed at pool checkin. close/1 falls back to this when the socket
    # is already dead at close time (upstream closed first) — otherwise
    # those connections would record 0 bytes.
    byte_stats_snapshot: %{},
    phase: :idle,
    request_body_mode: :none,
    response_body_mode: :none,
    response_body_remaining: 0,
    recv_buffer: <<>>,
    drained?: true,
    discard?: false,
    # Trailer headers from the most recent chunked response, as
    # `[{lowercased_name, value}]` in arrival order. Empty when the
    # response wasn't chunked or had no trailers. Reset on each request;
    # consumed by the caller (e.g. `H1PoolForwarder`) and fed into the
    # recording accumulator via `capture_response_trailers/2`.
    response_trailers: [],
    # The most recent response head's spelling map, `%{lower_case_name =>
    # name_as_the_upstream_sent_it}`, built by the parse that lower-cased
    # the names (`Http1Head.parse_header_lines_with_case/1`). The forwarder
    # spells a recorded or rebuilt head from it instead of lower-casing the
    # raw head's names again.
    response_header_case: %{},
    init_error: nil,
    # Monotonic ms timestamp of when this connection was last returned to
    # the pool (set on checkin). `nil` means "never pooled yet" — i.e. a
    # brand-new worker on its first checkout. Used to (a) refuse reuse of a
    # connection idle longer than the tenant's `http1_idle_timeout_ms`
    # (a middlebox may have silently reaped it without a FIN), and (b) let
    # the forwarder distinguish a reused connection from a fresh one so it
    # can retry an idempotent request on a half-open-connection timeout.
    idle_since_ms: nil,
    # When the next dial must be done, in monotonic ms (`put_dial_deadline/2`),
    # or `nil`. Bounds the TCP connect, the wait for a TLS connect gate slot
    # and the handshake, each below its own timeout; cleared by the dial.
    dial_deadline: nil
  ]

  @type t :: %__MODULE__{}
  @type result(t) :: {:ok, t} | {:error, term()}

  ## ── construction ──────────────────────────────────────────────────────

  @doc """
  Build a new connection struct. Two modes:

    * **Inject** — pass `:upstream_socket` (and `:upstream_transport`).
      Used by tests with loopback peers. Socket is already open; caller
      is responsible for `controlling_process` if relevant.
    * **Connect** — pass `:host`, `:port`, `:scheme`, optionally
      `:tls_opts` and `:connect_timeout_ms`. The actual connect is
      DEFERRED to the first I/O operation (lazy). This lets a pool spawn
      multiple workers eagerly without all of them racing to connect.

  Returns the struct or `{:error, :missing_connect_args}` if neither
  mode is satisfied.
  """
  @spec new(keyword()) :: t() | {:error, :missing_connect_args}
  def new(opts) do
    cond do
      Keyword.has_key?(opts, :upstream_socket) ->
        %__MODULE__{
          socket: Keyword.fetch!(opts, :upstream_socket),
          transport: Keyword.get(opts, :upstream_transport, :tcp),
          tenant_id: Keyword.get(opts, :tenant_id),
          host: Keyword.get(opts, :host),
          port: Keyword.get(opts, :port),
          scheme: Keyword.get(opts, :scheme, :http),
          connect_opts: opts
        }

      is_binary(Keyword.get(opts, :host)) and is_integer(Keyword.get(opts, :port)) and
          Keyword.get(opts, :scheme) in [:http, :https] ->
        %__MODULE__{
          socket: nil,
          transport: :tcp,
          tenant_id: Keyword.get(opts, :tenant_id),
          host: Keyword.fetch!(opts, :host),
          port: Keyword.fetch!(opts, :port),
          scheme: Keyword.get(opts, :scheme, :http),
          connect_opts: opts
        }

      true ->
        {:error, :missing_connect_args}
    end
  end

  ## ── send: request head + body ────────────────────────────────────────

  @doc """
  Sends the request head and, in the same write, `body`: the start of the
  request body the caller already has, or nothing.

  One write rather than two because over TLS every write is a call to the
  connection's sender process, which costs more than encrypting the bytes.
  Never wait for body bytes to pass here: a client that sends its head first
  may be waiting for the upstream's answer to it.

  An error means the upstream did not get all of it, so the caller may send
  the same head and `body` again on another connection.
  """
  @spec send_request_head(t(), iodata(), iodata(), binary()) ::
          {:ok, t()} | {:error, term(), t()}
  def send_request_head(%__MODULE__{} = conn, request_line, headers, body \\ <<>>) do
    case ensure_connected(conn) do
      {:ok, conn} ->
        req_mode = scan_request_body_mode(headers)
        head = IO.iodata_to_binary([request_line, headers])
        payload = if body == <<>>, do: head, else: [head, body]

        case do_send(conn, payload) do
          :ok ->
            {:ok,
             %{
               conn
               | phase: if(body == <<>>, do: :request_head_sent, else: :request_body),
                 request_body_mode: req_mode,
                 drained?: false,
                 response_body_mode: :none,
                 response_body_remaining: 0,
                 response_status: nil,
                 # Reset per request so a prior chunked response's trailers on a
                 # pooled connection don't leak into request N+1's recording (the
                 # :none/:content_length recv paths never clear this field).
                 response_trailers: [],
                 request_count: conn.request_count + 1
             }}

          {:error, reason} ->
            {:error, classify_stream_error(reason, conn), %{conn | discard?: true}}
        end

      {:error, reason, conn} ->
        {:error, reason, conn}
    end
  end

  @spec send_body_chunk(t(), iodata()) :: {:ok, t()} | {:error, term(), t()}
  def send_body_chunk(%__MODULE__{} = conn, bytes) do
    case do_send(conn, bytes) do
      :ok -> {:ok, %{conn | phase: :request_body}}
      {:error, reason} -> {:error, classify_stream_error(reason, conn), %{conn | discard?: true}}
    end
  end

  @spec send_body_eof(t(), nil | iodata()) :: {:ok, t()} | {:error, term(), t()}
  def send_body_eof(%__MODULE__{request_body_mode: :chunked} = conn, trailers) do
    terminator = if trailers, do: ["0\r\n", trailers, "\r\n"], else: "0\r\n\r\n"

    case do_send(conn, IO.iodata_to_binary(terminator)) do
      :ok -> {:ok, %{conn | phase: :request_done}}
      {:error, reason} -> {:error, classify_stream_error(reason, conn), %{conn | discard?: true}}
    end
  end

  def send_body_eof(%__MODULE__{} = conn, _trailers), do: {:ok, %{conn | phase: :request_done}}

  # Mark the request body complete WITHOUT writing a chunked terminator.
  #
  # For callers that forward a chunked body verbatim (raw passthrough mode —
  # the client's `0\r\n\r\n` terminator is already part of the forwarded
  # bytes). `send_body_eof/2` would write a second terminator, which poisons
  # the keep-alive connection: the upstream parses the stray `0\r\n\r\n` as
  # the start of the next request's method (`405 HTTP Method : 0\r\n\r\npost
  # is not allowed`).
  @spec finish_raw_body(t()) :: {:ok, t()}
  def finish_raw_body(%__MODULE__{} = conn), do: {:ok, %{conn | phase: :request_done}}

  ## ── recv: response head ──────────────────────────────────────────────

  @spec recv_response_head(t(), pos_integer()) ::
          {:ok, status :: pos_integer(), headers :: [{binary(), binary()}], raw :: binary(), t()}
          | {:error, term(), t()}
  def recv_response_head(%__MODULE__{} = conn, timeout_ms \\ 30_000) do
    case read_headers_section(conn, timeout_ms) do
      {:ok, raw_headers, leftover, conn} ->
        case parse_response_head(raw_headers) do
          {:ok, status, version, headers, header_case} ->
            conn = %{conn | response_header_case: header_case}

            case determine_response_body(status, headers) do
              {:error, reason} ->
                # Refuse-what-we-cannot-faithfully-represent, response
                # direction: the raw head is relayed to the client verbatim,
                # so a Content-Length/Transfer-Encoding we would have to
                # parse leniently to frame is a framing split between us and
                # the client (client-direction keep-alive desync / response
                # smuggling). The caller answers 502.
                {:error, {:invalid_response_framing, reason}, %{conn | discard?: true}}

              {body_mode, remaining} ->
                recv_response_head_ok(
                  conn,
                  status,
                  version,
                  headers,
                  raw_headers,
                  leftover,
                  body_mode,
                  remaining
                )
            end

          {:error, reason} ->
            {:error, reason, %{conn | discard?: true}}
        end

      {:error, reason, conn} ->
        {:error, reason, %{conn | discard?: true}}
    end
  end

  defp recv_response_head_ok(
         conn,
         status,
         version,
         headers,
         raw_headers,
         leftover,
         body_mode,
         remaining
       ) do
    # W8.7: upstream announced it will close after this response
    # (`Connection: close`, or HTTP/1.0 without keep-alive) — the
    # worker must NOT re-enter the pool, or the next request on it
    # races the upstream FIN into a 502. `discard?` drives
    # `confirm_drain/1` → `:discard` → the pool drops the worker.
    # Interim (1xx) heads never carry connection disposition for
    # the final response — leave them alone.
    #
    # `101` is the exception: it is not interim but terminal, and past it the
    # upstream socket is no longer HTTP/1.1 framed — it is an H2 connection or
    # a tunnel. Returning such a worker to the pool hands the next request on
    # this tenant a socket the origin has stopped speaking H1 on, and any
    # frames the upstream coalesced after the `101` would be parsed as that
    # request's response head (cross-request response smuggling, the hazard
    # `mark_response_bodyless/1` guards for a bodyless response). The H1
    # forwarder strips `upgrade`/`http2-settings` so no upgrade should be
    # offered upstream at all; this retires the worker if one switches anyway.
    discard? =
      conn.discard? or status == 101 or
        (status not in 100..199 and
           not response_head_keep_alive?(version, headers))

    {:ok, status, headers, raw_headers,
     %{
       conn
       | phase: :response_head_recv,
         recv_buffer: leftover,
         response_status: status,
         response_body_mode: body_mode,
         response_body_remaining: remaining,
         discard?: discard?
     }}
  end

  # A drip-feeding upstream could emit interim 1xx responses indefinitely;
  # cap the skip loop so a misbehaving/malicious upstream can't drive
  # unbounded recursion (stack growth) or unbounded wall-clock (each
  # iteration resets the recv timeout). Same cap as the bridge's
  # `H2ToH1Translator.@max_interim_responses`.
  @max_interim_responses 8

  @doc """
  Like `recv_response_head/2`, but skips interim (1xx) response heads and
  returns the first FINAL (status >= 200) response.

  RFC 7231 §6.2: 1xx is interim — the final response follows on the same
  connection. Treating an unsolicited `100 Continue` or a `103 Early
  Hints` as the final response would leave the REAL response sitting in
  `recv_buffer`: the connection looks drained, gets checked back into the
  pool, and the next request on this worker reads the previous exchange's
  response as its own (cross-request response smuggling).

  Interim responses are DROPPED, not forwarded to the inbound client:

    * `Expect: 100-continue` is handled locally at the proxy's inbound
      boundary and the header is stripped before the request goes
      upstream, so any 1xx arriving here is unsolicited.
    * `103 Early Hints` is a pure optimization that RFC 8297 explicitly
      allows recipients to ignore, and RFC 9110 §15.2 permits a proxy to
      drop 1xx responses it does not forward.

  `101 Switching Protocols` is NOT skipped: it is terminal (the upstream
  switches protocols and never sends a >= 200 response), so looping on it
  would block until `timeout_ms`. Callers see the 101 as-is.

  After `@max_interim_responses` interim heads the connection is marked
  `discard?` and `{:error, :too_many_interim_responses, conn}` is
  returned.
  """
  @spec recv_response_head_skipping_interim(t(), pos_integer()) ::
          {:ok, status :: pos_integer(), headers :: [{binary(), binary()}], raw :: binary(), t()}
          | {:error, term(), t()}
  def recv_response_head_skipping_interim(%__MODULE__{} = conn, timeout_ms \\ 30_000) do
    do_recv_head_skipping_interim(conn, timeout_ms, 0)
  end

  defp do_recv_head_skipping_interim(conn, _timeout_ms, attempts)
       when attempts >= @max_interim_responses do
    {:error, :too_many_interim_responses, %{conn | discard?: true}}
  end

  defp do_recv_head_skipping_interim(conn, timeout_ms, attempts) do
    case recv_response_head(conn, timeout_ms) do
      {:ok, status, _headers, _raw, conn} when status in 100..199 and status != 101 ->
        do_recv_head_skipping_interim(conn, timeout_ms, attempts + 1)

      other ->
        other
    end
  end

  ## ── recv: response body → inbound socket ─────────────────────────────

  @spec recv_body_to(t(), term(), keyword()) ::
          {:ok, non_neg_integer(), t()} | {:error, term(), t()}
  def recv_body_to(%__MODULE__{} = conn, inbound, opts) do
    case recv_body_to(conn, inbound, nil, opts) do
      {:ok, total, _acc, conn} -> {:ok, total, conn}
      {:error, reason, _acc, conn} -> {:error, reason, conn}
    end
  end

  @doc """
  Fold variant of `recv_body_to/3` — threads an accumulator through the
  sink and tee so callers collect bytes in local state instead of a
  process-dictionary side channel.

    * `inbound` additionally accepts a 2-arity fold sink:
      `fn bytes, acc -> {:ok, acc} | {:error, term()} end`. Sockets and
      1-arity sinks still work (the acc passes through them untouched).
    * `opts[:tee]` additionally accepts a 2-arity fold tee:
      `fn bytes, acc -> acc end` — infallible, runs after a successful
      sink write, shares the same accumulator.
    * `opts[:head]` is the response head, for a socket `inbound`: it is
      written together with the body bytes that arrived with it, in one
      write, and alone when there are none, always before the upstream is
      read again. It is not counted in `total` and the tee does not see it.
      When that write fails the reason is
      `{:inbound_send_failed, {:head_unsent, reason}}`.

  Returns `{:ok, total, acc, conn} | {:error, reason, acc, conn}` — the
  acc rides back on the error shape too, so callers can record what was
  captured before the failure. When the sink itself errors, the acc is
  the value from before the failing call (the sink's error shape does
  not carry one).
  """
  @spec recv_body_to(t(), term(), acc, keyword()) ::
          {:ok, non_neg_integer(), acc, t()} | {:error, term(), acc, t()}
        when acc: term()
  def recv_body_to(%__MODULE__{} = conn, inbound, acc, opts) do
    case Keyword.pop(opts, :head) do
      {nil, opts} -> do_recv_body_to(conn, inbound, acc, opts)
      {head, opts} -> do_recv_body_to(conn, {:with_head, head, inbound}, acc, opts)
    end
  end

  defp do_recv_body_to(%{response_body_mode: :none} = conn, inbound, acc, _opts) do
    case forward(inbound, <<>>, nil, acc) do
      {:ok, acc} ->
        {:ok, 0, acc, %{conn | phase: :response_done, drained?: true}}

      {:error, reason} ->
        {:error, {:inbound_send_failed, reason}, acc, %{conn | discard?: true, drained?: false}}
    end
  end

  defp do_recv_body_to(%{response_body_mode: :content_length} = conn, inbound, acc, opts) do
    timeout = Keyword.get(opts, :timeout_ms, @recv_timeout_default)
    tee = Keyword.get(opts, :tee)
    do_recv_content_length(conn, inbound, tee, acc, timeout)
  end

  defp do_recv_body_to(%{response_body_mode: :chunked} = conn, inbound, acc, opts) do
    timeout = Keyword.get(opts, :timeout_ms, @recv_timeout_default)
    tee = Keyword.get(opts, :tee)
    unwrap? = Keyword.get(opts, :unwrap_chunked, false)
    do_recv_chunked(conn, inbound, tee, acc, timeout, unwrap?)
  end

  defp do_recv_body_to(%{response_body_mode: :close_delimited} = conn, inbound, acc, opts) do
    timeout = Keyword.get(opts, :timeout_ms, @recv_timeout_default)
    tee = Keyword.get(opts, :tee)
    do_recv_close_delimited(conn, inbound, tee, acc, timeout)
  end

  @doc """
  Mark the current response as bodyless regardless of what the framing
  headers said, completing the exchange without any body recv.

  Needed for `HEAD` responses: RFC 9110 §9.3.2 — the response MUST NOT
  carry a body even when `Content-Length` / `Transfer-Encoding` describe
  the body the corresponding `GET` would have had, and the connection
  doesn't know the request method, so `response_body_mode` may say
  `:content_length`/`:chunked` while zero body bytes will ever arrive.
  Callers that skip the body recv for such responses must still mark the
  conn drained (`send_request_head/4` set `drained?: false`) or
  `confirm_drain/1` refuses the pool check-in.

  Does NOT trust the upstream blindly: any bytes the upstream coalesced
  after the response head (`recv_buffer` leftover) are a protocol violation
  for a bodyless response — left in place, the next request reused on this
  pooled connection would parse them as its own response head (cross-request
  response smuggling, the same hazard the chunked-trailer leftover check
  guards against). Flag the conn `discard?` so `confirm_drain/1` retires it.
  """
  @spec mark_response_bodyless(t()) :: t()
  def mark_response_bodyless(%__MODULE__{} = conn) do
    %{
      conn
      | phase: :response_done,
        drained?: true,
        discard?: conn.discard? or conn.recv_buffer != <<>>,
        response_body_mode: :none,
        response_body_remaining: 0
    }
  end

  @doc """
  A response read off the wire, as a connection to read it from once more:
  `conn` as it stood when its head was read (`recv_response_head/2`), with
  the body's wire bytes `body` in its buffer and no socket, so reading the
  body takes it from the buffer and closing it closes nothing (`close/1`
  of a conn without a socket leaves its outbound row alone; the id stays
  for the recording). The H1 door answers a 401 it held for a token
  renewal from it when the renewal fails (`Proxy.AuthRenewal`).
  """
  @spec held(t(), binary()) :: t()
  def held(%__MODULE__{} = conn, body) when is_binary(body),
    do: %{conn | socket: nil, recv_buffer: body}

  ## ── drain semantics ──────────────────────────────────────────────────

  # A drained response with bytes still in `recv_buffer` means the upstream
  # sent past the response boundary. The pool serializes one request per
  # checkout, so nothing legitimate can be there: on reuse `do_read_headers`
  # would parse those bytes as the next request's response head. The chunked
  # path and `mark_response_bodyless/1` flag this themselves; checking the
  # buffer here covers every framing mode (content-length and
  # `Content-Length: 0` did not) and any added later.
  @spec confirm_drain(t()) :: :ok | :discard | {:error, :not_drained}
  def confirm_drain(%__MODULE__{drained?: false}), do: {:error, :not_drained}
  def confirm_drain(%__MODULE__{discard?: true}), do: :discard
  def confirm_drain(%__MODULE__{recv_buffer: <<>>}), do: :ok

  def confirm_drain(%__MODULE__{} = conn) do
    Logger.warning(
      "[H1Connection] #{byte_size(conn.recv_buffer)} bytes past the response boundary from " <>
        "#{conn.host}:#{conn.port} — discarding the connection instead of pooling it"
    )

    :discard
  end

  ## ── lifecycle ────────────────────────────────────────────────────────

  @spec close(t()) :: :ok
  def close(%__MODULE__{socket: nil}), do: :ok

  def close(%__MODULE__{socket: s, transport: t} = conn) do
    record_outbound_close(conn)
    close_socket(s, t)
  end

  defp record_outbound_close(%__MODULE__{outbound_record_id: nil}), do: :ok

  defp record_outbound_close(%__MODULE__{outbound_record_id: id} = conn) do
    # Wire byte counters live in the kernel per socket — read them BEFORE
    # close/1 closes the socket (this runs first). When the socket is
    # already dead (upstream closed first), fall back to the last snapshot
    # taken at pool checkin.
    byte_stats =
      case ConnectionRecorder.socket_byte_stats(conn.socket, conn.transport) do
        stats when map_size(stats) > 0 -> stats
        _ -> conn.byte_stats_snapshot
      end

    stats =
      Map.merge(
        %{tenant_id: conn.tenant_id, request_count: conn.request_count},
        byte_stats
      )

    ConnectionRecorder.record_outbound_close(id, :normal, stats)

    :ok
  end

  @doc """
  Makes `pid` the owner of the socket: the process whose end closes it and
  that hears of a close while the connection is watched. Only the owner can
  give it away. Nothing to do for a socket `pid` owns, or before the dial.

  Owning is not using: any process may send on and read from a passive
  socket, so a caller uses a pooled connection while its pool owns it.
  """
  @spec hand_to(t(), pid()) :: {:ok, t()} | {:error, term()}
  def hand_to(%__MODULE__{socket: nil} = conn, _pid), do: {:ok, conn}
  def hand_to(%__MODULE__{socket_owner: pid} = conn, pid), do: {:ok, conn}

  def hand_to(%__MODULE__{} = conn, pid) do
    with :ok <- transfer_to(conn, pid), do: {:ok, %{conn | socket_owner: pid}}
  end

  @doc """
  Transfer the upstream socket's controlling process to `pid`, without
  noting it in the conn (`hand_to/2` does).
  """
  @spec transfer_to(t(), pid()) :: :ok | {:error, term()}
  def transfer_to(%__MODULE__{socket: nil}, _pid), do: :ok

  def transfer_to(%__MODULE__{socket: s, transport: :tcp}, pid),
    do: :gen_tcp.controlling_process(s, pid)

  def transfer_to(%__MODULE__{socket: s, transport: :tls}, pid),
    do: :ssl.controlling_process(s, pid)

  @doc """
  Switch the underlying socket between passive (`false` — for caller's
  send/recv) and `{:active, :once}` (for the pool to receive
  `{:tcp_closed, _}` / `{:ssl_closed, _}` / `{:tcp_error, _, _}` /
  `{:ssl_error, _, _}` messages while the worker is idle in the pool).

  No-op for nil sockets.
  """
  @spec set_active(t(), false | :once | true) :: :ok | {:error, term()}
  def set_active(%__MODULE__{socket: nil}, _mode), do: :ok

  def set_active(%__MODULE__{socket: s, transport: :tcp}, mode),
    do: :inet.setopts(s, [{:active, mode}])

  def set_active(%__MODULE__{socket: s, transport: :tls}, mode),
    do: :ssl.setopts(s, [{:active, mode}])

  @doc """
  Sets the idle socket to tell its owner of a close, or of bytes nobody
  asked for (`{:active, :once}`, `close_message?/2`).
  """
  @spec watch(t()) :: {:ok, t()} | {:error, term()}
  def watch(%__MODULE__{socket: nil} = conn), do: {:ok, conn}
  def watch(%__MODULE__{watched?: true} = conn), do: {:ok, conn}

  def watch(%__MODULE__{} = conn) do
    with :ok <- set_active(conn, :once), do: {:ok, %{conn | watched?: true}}
  end

  @doc """
  Makes a watched socket passive again, which fails for a closed one and for
  one the upstream sent bytes on. Called by the socket's owner.
  """
  @spec unwatch(t()) :: {:ok, t()} | {:error, term()}
  def unwatch(%__MODULE__{watched?: false} = conn), do: {:ok, conn}

  # Bytes that arrived just before may wait in the owner's mailbox as a
  # message, where no read would find them.
  def unwatch(%__MODULE__{socket: socket} = conn) do
    with :ok <- set_active(conn, false) do
      receive do
        {tag, ^socket, bytes} when tag in [:tcp, :ssl] ->
          {:error, {:unread_bytes, byte_size(bytes)}}
      after
        0 -> {:ok, %{conn | watched?: false}}
      end
    end
  end

  @doc """
  Whether a connection taken from the pool may carry a request: a read that
  does not wait must find nothing. It finds a close the pool was not told
  of, and bytes the upstream sent after its last response, which the next
  client would otherwise be given as the head of its own. `:ok` for one not
  dialed yet.
  """
  @spec check_reuse(t()) :: :ok | {:error, term()}
  def check_reuse(%__MODULE__{socket: nil}), do: :ok

  def check_reuse(%__MODULE__{} = conn) do
    case do_recv_raw(conn, 0, 0) do
      {:error, :timeout} -> check_open(conn)
      {:ok, bytes} -> {:error, {:unread_bytes, byte_size(bytes)}}
      {:error, reason} -> {:error, reason}
    end
  end

  # A TLS connection process that saw its TCP connection close while nobody
  # read keeps that to itself: it ends at the next read that waits, and a read
  # with no time to wait times out instead (OTP 29). Its TCP socket is closed
  # by then, which the counters show without a call to that process.
  defp check_open(%__MODULE__{transport: :tcp}), do: :ok
  defp check_open(%__MODULE__{} = conn), do: if(open?(conn), do: :ok, else: {:error, :closed})

  @doc "Whether this side still has the socket open."
  @spec open?(t()) :: boolean()
  def open?(%__MODULE__{socket: nil}), do: false

  def open?(%__MODULE__{socket: socket, transport: :tcp}),
    do: match?({:ok, _}, :inet.getstat(socket, [:recv_cnt]))

  def open?(%__MODULE__{socket: socket, transport: :tls}),
    do: match?({:ok, _}, :ssl.getstat(socket, [:recv_cnt]))

  @doc """
  Stamp the connection as just returned to the pool (idle as of now).
  Called by the caller that returns it (`H1ConnectionPool`).
  """
  @spec mark_returned_to_pool(t()) :: t()
  def mark_returned_to_pool(%__MODULE__{} = conn) do
    # Post-request is the natural refresh point for the byte snapshot: the
    # socket is alive and the counters include the request just served.
    %{
      conn
      | idle_since_ms: System.monotonic_time(:millisecond),
        byte_stats_snapshot: refresh_byte_snapshot(conn)
    }
  end

  defp refresh_byte_snapshot(conn) do
    case ConnectionRecorder.socket_byte_stats(conn.socket, conn.transport) do
      stats when map_size(stats) > 0 -> stats
      _ -> conn.byte_stats_snapshot
    end
  end

  @doc """
  Milliseconds this connection has been idle in the pool since its last
  checkin, or `nil` if it has never been pooled (brand-new worker).
  """
  @spec idle_ms(t()) :: non_neg_integer() | nil
  def idle_ms(%__MODULE__{idle_since_ms: nil}), do: nil

  def idle_ms(%__MODULE__{idle_since_ms: t}),
    do: max(0, System.monotonic_time(:millisecond) - t)

  @doc """
  True if this connection was reused from the pool (served ≥1 prior
  request and sat idle), as opposed to a freshly-connected worker. Lets
  the forwarder retry an idempotent request on a timeout that is likely a
  silently-reaped half-open connection rather than a slow upstream.
  """
  @spec reused?(t()) :: boolean()
  def reused?(%__MODULE__{idle_since_ms: t}), do: t != nil

  @doc """
  Returns true if the message is a transport-close event for THIS
  conn's socket. Used by the NimblePool worker's `handle_info/2`
  callback to proactively drop workers whose upstream closed.
  """
  @spec close_message?(t(), term()) :: boolean()
  def close_message?(%__MODULE__{socket: sock}, {:tcp_closed, sock}), do: true
  def close_message?(%__MODULE__{socket: sock}, {:ssl_closed, sock}), do: true
  def close_message?(%__MODULE__{socket: sock}, {:tcp_error, sock, _}), do: true
  def close_message?(%__MODULE__{socket: sock}, {:ssl_error, sock, _}), do: true
  # Unsolicited data on an idle keep-alive connection is also a reason
  # to drop the worker — peer is misbehaving and we don't want to mix
  # those bytes into the next request's response read.
  def close_message?(%__MODULE__{socket: sock}, {:tcp, sock, _}), do: true
  def close_message?(%__MODULE__{socket: sock}, {:ssl, sock, _}), do: true
  def close_message?(_, _), do: false

  @doc """
  Eagerly establish the upstream connection on a not-yet-connected conn.
  Used by the pool's async worker init so the dial runs in a pool-owned
  task instead of inside a caller's checkout — a caller dialing while
  holding a pool worker turns slow handshakes into `pool_full` bursts
  (the 2026-07-09 H2→H1 bridge 503s). No-op for connected conns.
  """
  @spec connect(t()) :: {:ok, t()} | {:error, term(), t()}
  def connect(%__MODULE__{} = conn), do: ensure_connected(conn)

  @doc """
  Bounds the next dial of an unconnected `conn` by `deadline` (monotonic
  ms): its TCP connect, its wait for a TLS connect gate slot and its
  handshake end there at the latest, whatever their own timeouts allow.
  A Request step's call (`Proxy.ForwardCall`) dials under its deadline,
  so a dial that would outlast the call fails while the forward side can
  still answer and record it. No-op for a connected `conn` or a `nil`
  deadline; the dial clears it, so a pooled worker keeps none.
  """
  @spec put_dial_deadline(t(), integer() | nil) :: t()
  def put_dial_deadline(%__MODULE__{socket: nil} = conn, deadline) when is_integer(deadline),
    do: %{conn | dial_deadline: deadline}

  def put_dial_deadline(%__MODULE__{} = conn, _deadline), do: conn

  ## ── lazy connect ─────────────────────────────────────────────────────

  defp ensure_connected(%__MODULE__{socket: socket} = conn) when not is_nil(socket),
    do: {:ok, conn}

  defp ensure_connected(%__MODULE__{socket: nil, dial_deadline: deadline} = conn) do
    started_us = System.monotonic_time(:microsecond)
    conn = %{conn | dial_deadline: nil}

    case connect_upstream(Keyword.put(conn.connect_opts, :dial_deadline, deadline)) do
      {:ok, sock, transport, tcp_connect_us, preread} ->
        handshake_us = System.monotonic_time(:microsecond) - started_us
        record_id = record_outbound_open(conn, sock, transport, handshake_us, tcp_connect_us)
        emit_upstream_handshake(conn, transport, handshake_us, tcp_connect_us)

        {:ok,
         %{
           conn
           | socket: sock,
             socket_owner: self(),
             transport: transport,
             outbound_record_id: record_id,
             key_exchange: KeyExchange.condition_value(sock),
             # Bytes the client-auth alert drain read ahead of the first
             # response (unusual, but never dropped — see connect_tls).
             recv_buffer: conn.recv_buffer <> preread
         }}

      {:error, reason} ->
        Logger.warning(
          "[H1Connection] connect failed for #{conn.host}:#{conn.port} (#{inspect(reason)})"
        )

        {:error, reason, %{conn | discard?: true, init_error: reason}}
    end
  end

  ## ── outbound TLS handshake metric ────────────────────────────────────

  # The inbound side (the CONNECT interception handshake with the client) has
  # been metered all along as `[:alternera, :ssl, :client_handshake]`;
  # the outbound leg was only ever written to the connection row, so there was
  # no aggregate, percentile or timeline for what the proxy pays to reach an
  # upstream. `handshake_us` here is the WHOLE dial, so the TLS negotiation is
  # what is left after the TCP connect — the same quantity the inbound event
  # reports, which is what makes the two comparable.
  defp emit_upstream_handshake(conn, :tls, handshake_us, tcp_connect_us) do
    :telemetry.execute(
      [:alternera, :ssl, :upstream_handshake],
      %{duration_us: max(handshake_us - tcp_connect_us, 0)},
      %{tenant_id: conn.tenant_id, host: conn.host, port: conn.port, protocol: :http1}
    )

    :ok
  rescue
    _ -> :ok
  end

  # Plaintext upstreams negotiate nothing; emitting a zero would drag the
  # average toward a handshake that never happened.
  defp emit_upstream_handshake(_conn, _transport, _handshake_us, _tcp_connect_us), do: :ok

  ## ── outbound connection recording ─────────────────────────────────────

  defp record_outbound_open(conn, socket, transport, handshake_us, tcp_connect_us) do
    {tls_version, cipher_suite, alpn, session_resumed, key_exchange, offered} =
      tls_info(socket, transport)

    ConnectionRecorder.record_outbound_open(%{
      # Protocol-shape value the monitor / API consumers can filter on
      # (`http1` / `http2`). The streaming-substrate's pool implementation
      # is observable via telemetry; the connection row only needs the
      # wire protocol.
      pool_type: :http1,
      host: conn.host,
      port: conn.port,
      connection_type: connection_type_for(conn.scheme),
      tenant_id: conn.tenant_id,
      handshake_duration_us: handshake_us,
      tcp_connect_duration_us: tcp_connect_us,
      tls_version: tls_version,
      cipher_suite: cipher_suite,
      alpn_protocol: alpn,
      tls_session_resumed: session_resumed,
      key_exchange: key_exchange,
      key_exchange_offered: offered
    })
  end

  defp connection_type_for(:http), do: :http
  defp connection_type_for(:https), do: :https1

  defp tls_info(_socket, :tcp), do: {nil, nil, nil, nil, nil, nil}

  defp tls_info(socket, :tls) do
    case :ssl.connection_information(socket, [
           :protocol,
           :selected_cipher_suite,
           :alpn_negotiated_protocol,
           :session_resumption,
           :selected_group,
           :supported_groups
         ]) do
      {:ok, info} ->
        proto = info[:protocol] |> protocol_string()
        cipher = info[:selected_cipher_suite] |> cipher_string()
        alpn = info[:alpn_negotiated_protocol] |> alpn_string()

        resumed =
          TlsInfoExtractor.normalize_session_resumption(info[:session_resumption])

        {proto, cipher, alpn, resumed, KeyExchange.name(info[:selected_group]),
         KeyExchange.offered_names(info[:supported_groups])}

      _ ->
        {nil, nil, nil, nil, nil, nil}
    end
  end

  defp protocol_string(nil), do: nil
  defp protocol_string(:"tlsv1.3"), do: "TLSv1.3"
  defp protocol_string(:"tlsv1.2"), do: "TLSv1.2"
  defp protocol_string(other), do: to_string(other)

  defp cipher_string(nil), do: nil
  defp cipher_string(%{cipher: cipher}), do: to_string(cipher)
  defp cipher_string(other) when is_atom(other), do: to_string(other)
  defp cipher_string(_), do: nil

  defp alpn_string(nil), do: nil
  defp alpn_string(:undefined), do: nil
  defp alpn_string(b) when is_binary(b), do: b
  defp alpn_string(other), do: to_string(other)

  defp connect_upstream(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    scheme = Keyword.get(opts, :scheme, :http)
    deadline = Keyword.get(opts, :dial_deadline)

    timeout =
      opts
      |> Keyword.get(:connect_timeout_ms, @connect_timeout_default)
      |> within_deadline(deadline)

    # SECURITY (self-loop): refuse a target that points back at one of the
    # proxy's own listeners (forward port by port alone; reverse ingress ports
    # only when loopback — see SelfLoopGuard). This applies even to reverse
    # dials that skip the SSRF guard, so a reverse `fixed_upstream` of
    # loopback:8443 can't recurse into the reverse ingress's own listener.
    if SelfLoopGuard.points_to_self?(host, port) do
      Logger.warning("[H1Connection] refusing self-loop upstream #{host}:#{port}")
      {:error, {:self_loop, host, port}}
    else
      # SECURITY (SSRF): the streaming H1 pool resolves its upstream from the
      # client-controlled request target, so it must enforce the same SSRF guard
      # the CONNECT tunnel does — otherwise a request to a private/loopback/cloud-
      # metadata address would be forwarded unchecked.
      #
      # A reverse-proxy connection dials the site's `fixed_upstream`, which a
      # tenant admin typed, not the client. It gets the guard's reverse check
      # (`SsrfProtection.resolve_reverse_upstream/3`): loopback and private
      # upstreams are for the allowlist to admit, and a link-local or metadata
      # address is refused even there. `reverse_trusted?` is part of the H1
      # pool key (see H1ConnectionPool), so a forward request never reuses a
      # connection that was dialed under the reverse check. The self-loop
      # guard above applies to both. `:reserved` marks a plugin's own call
      # to a name it claims (`Alternera.ReservedUpstreams`).
      #
      # The dial goes to the addresses the guard checked (`targets`), never
      # to a second lookup of the name; `host` stays the name for SNI,
      # certificate verification and logging.
      ssrf_allowlist = SsrfProtection.allowlist()

      checked =
        SsrfProtection.resolve_upstream(
          host,
          port,
          Keyword.get(opts, :reverse_trusted?, false),
          allowlist: ssrf_allowlist
        )

      case checked do
        {:ok, targets} ->
          connect_by_scheme(scheme, host, targets, port, timeout, opts)

        {:error, reason} ->
          Logger.warning("[H1Connection] SSRF block #{host}:#{port}: #{inspect(reason)}")
          {:error, {:ssrf_blocked, reason}}
      end
    end
  end

  defp connect_by_scheme(:http, _host, targets, port, timeout, _opts),
    do: connect_tcp(targets, port, timeout)

  defp connect_by_scheme(:https, host, targets, port, timeout, opts) do
    tenant_id = Keyword.get(opts, :tenant_id)
    explicit_tls_opts = Keyword.get(opts, :tls_opts, [])
    expected_fp = Keyword.get(opts, :client_identity_fp)
    deadline = Keyword.get(opts, :dial_deadline)

    connect_tls(
      host,
      targets,
      port,
      {timeout, deadline},
      tenant_id,
      explicit_tls_opts,
      expected_fp
    )
  end

  # A timeout cut to what is left before `deadline`, at least 1 ms (a
  # zero would not wait at all, and the failure is a timeout either way).
  defp within_deadline(timeout, nil), do: timeout

  defp within_deadline(timeout, deadline),
    do: max(min(timeout, deadline - System.monotonic_time(:millisecond)), 1)

  # Socket options for every upstream dial, plain and TLS alike. They belong
  # on `:gen_tcp.connect/4`: `:ssl.connect/3` on an already-connected socket
  # drops transport options without an error. Until 2026-09-19 `nodelay`,
  # `sndbuf` and `recbuf` sat in the TLS option list and none of them took
  # effect — `:ssl.getopts/2` on a dialed socket read `nodelay: false` with
  # the OS default buffers (OTP 29, ssl 11.7.4) — and the plain dial never
  # asked for `nodelay` at all.
  #
  # `nodelay`: a request goes out as a head write followed by body writes
  # (and, chunked, a last-chunk write). With Nagle on, a write smaller than
  # one segment waits for the ACK of the one before it, and a Linux peer
  # that has nothing to send yet delays that ACK ~40 ms. Measured 2026-09-19
  # with this module in a Linux container, 200 keep-alive POSTs with a
  # 100-byte body against an origin that answers once it has the whole
  # request: median 42.1 ms per request without `nodelay` (plain and TLS
  # dial alike), 30-40 µs with it. macOS loopback ACKs at once, so the same
  # run costs ~75 µs vs ~50 µs there and the load test on a Mac cannot see
  # the difference (https Heavy with POST bodies: 32 ms median, 26.4k
  # reductions per request, either way).
  #
  # `buffer` (`read_buffer_bytes/0`): the most one read off the socket
  # delivers, 1,460 bytes by default on Linux and 9,216 on macOS. `:ssl`
  # reads its TCP socket in active mode, so with the default a 16 KiB TLS
  # record reached the connection process in two to twelve messages. Measured
  # 2026-12-30 on an 18-core Mac, 64 client connections, HTTPS both legs, no
  # pipeline, recording paused: 256 KB responses went from 6.7k to 10.0k
  # requests a second, 1 MB from 2.1k to 3.0k, 48 KB from 21.6k to 30.3k.
  # Small responses, plain HTTP and a single connection did not change, which
  # is why a trial with 50 MB downloads on 2026-09-19 found no gain. On the
  # 4-core Linux dev box a bare `:ssl` relay doubled (256 KB, 1.6k to 3.3k),
  # but the whole proxy, recording on, gained about 5%. It is
  # the driver's user-space buffer only: `sndbuf` and `recbuf` are left
  # alone, because an explicit SO_RCVBUF turns Linux receive autotuning off
  # and clamps the window to `net.core.rmem_max`.
  @tcp_connect_opts [
    :binary,
    {:active, false},
    {:packet, :raw},
    {:linger, {true, 0}},
    {:nodelay, true}
  ]

  @default_read_buffer_bytes 65_536

  defp tcp_connect_opts, do: [{:buffer, read_buffer_bytes()} | @tcp_connect_opts]

  # Installation-wide (`ALTERNERA_OUTBOUND_HTTP1_READ_BUFFER_BYTES`), read at
  # every dial.
  defp read_buffer_bytes do
    :alternera
    |> Application.get_env(:outbound, [])
    |> Keyword.get(:http1_read_buffer_bytes, @default_read_buffer_bytes)
  end

  defp connect_tcp(targets, port, timeout) do
    started = System.monotonic_time(:microsecond)

    case SsrfProtection.connect_tcp(targets, port, tcp_connect_opts(), timeout) do
      {:ok, socket} ->
        {:ok, socket, :tcp, System.monotonic_time(:microsecond) - started, <<>>}

      {:error, reason} ->
        {:error, {:connect_failed, reason}}
    end
  end

  # ── TLS connect gate ───────────────────────────────────────────────────
  #
  # Bounds how many `:ssl.connect` handshakes run concurrently NODE-WIDE.
  # Every outbound TLS connect serializes through OTP's singleton
  # `tls_connection_sup`, whose `start_child` blocks in `proc_lib:sync_start`
  # per child init. An unbounded cold-start herd (all pools lazy-connecting
  # at burst start) queued 1,500+ connect requests on that supervisor
  # (measured 2026-07-09), turning ~10ms handshakes into multi-second waits
  # while each caller held a checked-out H1 pool worker — the root cause of
  # the synchronized pool_full 503 bursts on the H2→H1 bridge scenarios.
  #
  # The gate is a public ETS table of slot rows keyed by holder PID (no
  # gating process — a process-based gate would recreate the very bottleneck
  # it fixes). Over the cap, callers wait in short sleeps until a slot frees
  # or the deadline passes; at the deadline they shed with the existing
  # `{:tls_connect_failed, _}` error shape. With the herd bounded, each
  # handshake stays fast, so the queue drains in well under the pool checkout
  # timeout instead of piling up behind slow, oversubscribed handshakes.
  #
  # Why pid-keyed rows and not an :atomics counter: a counter's release ran
  # in an `after` block, and `Process.exit(pid, :kill)` (which H2HolderCodec
  # sends to bridge translators on inbound RST_STREAM / teardown — exactly
  # while they may be blocked in `:ssl.connect` here) performs NO unwinding,
  # so `after` never ran and the slot leaked permanently; 48 leaked slots =
  # every outbound TLS dial sheds until node restart. With pid-keyed rows a
  # dead holder's slot is RECLAIMED by the waiters themselves: a caller that
  # finds the gate saturated sweeps rows whose pid is no longer alive before
  # sleeping (≤ cap rows, microseconds, and only paid under contention).
  #
  # The cap is node-wide because the supervisor it protects is. How the slots
  # are DIVIDED is per tenant, and only while tenants compete for them. Each
  # slot row carries its holder's tenant, and a caller that has to wait
  # stamps its tenant in a second table on every retry. A caller takes a free
  # slot unconditionally unless another tenant's stamp is fresh; then it
  # takes one only while its tenant holds no more than its share, the cap
  # divided by the tenants that hold or want slots. So a tenant alone gets
  # the whole cap, and a tenant whose dials sit in handshakes that never
  # complete cannot keep taking every slot that frees while another tenant
  # waits. A handshake in flight is never taken back: the first dial of a
  # tenant that arrives at a full gate still waits for one to end. The stamp
  # is a timestamp, not a count, so a waiter killed mid-wait leaves nothing
  # behind: its tenant stops counting as waiting when the stamp goes stale.
  @tls_gate_table :tls_connect_gate_slots
  @tls_gate_waiting_table :tls_connect_gate_waiting
  @tls_gate_retry_sleep_ms 15
  # A waiter restamps every retry sleep; a stamp older than a few of those
  # is a tenant that is no longer waiting.
  @tls_gate_waiting_fresh_ms 100

  @doc """
  Create the gate's slot table. Called once from `Application.start/2`
  (same pattern as `CertificateManager.init/0` etc.) so the table exists —
  owned by the long-lived application starter — before any traffic dials.
  """
  def init_tls_gate do
    for table <- [@tls_gate_table, @tls_gate_waiting_table],
        :ets.whereis(table) == :undefined do
      :ets.new(table, [
        :named_table,
        :set,
        :public,
        {:write_concurrency, true}
      ])
    end

    :ok
  end

  defp tls_connect_gate_max,
    do: Application.get_env(:alternera, :tls_connect_gate_max_concurrent, 48)

  # 20s, not the original 4s: a shed here surfaces as a client-visible 503,
  # while waiting only delays one request that the client is still happy to
  # wait for (load-test client patience 60s; production clients similar).
  # After any idle period every pooled upstream socket is dead (upstreams FIN
  # idle keep-alives — Bandit/ThousandIsland default 60s), so a traffic burst
  # makes EVERY checkout dial at once: up to pool_size × ports (~640)
  # handshakes, all serialized through OTP's singleton tls_connection_sup,
  # whose per-child service time degrades to ~8.5ms under load (measured
  # 2026-07-09). Draining a full cold herd takes 15–25s; a 4s cutoff turned
  # that transient into hundreds of 503s per tier start (the 2026-07-11
  # nightly https2_https1 failures), while every request it shed also landed
  # on a still-cold worker and re-joined the herd. Waiting is strictly
  # better: the herd converges, nominal tiers see a one-off latency hump
  # instead of errors, and genuine overload is still bounded upstream by
  # StreamBudget admission.
  defp tls_connect_gate_wait_ms,
    do: Application.get_env(:alternera, :tls_connect_gate_wait_ms, 20_000)

  # Public (`@doc false`) so the unit tests can pin the gate's cap/drain/shed
  # behavior without a real TLS upstream.
  #
  # Slot acquisition and `fun` execution are deliberately separated: only the
  # ETS bookkeeping is rescued (missing table → fail OPEN, dial ungated). A
  # rescue spanning `fun.()` would swallow an ArgumentError raised by
  # `:ssl.connect` itself and re-dial the same half-consumed socket ungated,
  # blaming a nonexistent boot-ordering problem.
  #
  # `tenant` is whose dial this is, for the tenant share; `nil` is a tenant
  # of its own. `until` (monotonic ms) ends the wait for a slot earlier than
  # `tls_connect_gate_wait_ms` when it comes first: a dial deadline.
  @doc false
  def with_tls_connect_gate(fun, tenant \\ nil, until \\ nil) do
    gate_deadline = System.monotonic_time(:millisecond) + tls_connect_gate_wait_ms()

    # Ended by `until`, the wait is the dial's to end, not a shed of the
    # gate's: no `:shed` event and no shed warning (`acquire_tls_gate/4`).
    deadline =
      if is_integer(until) and until < gate_deadline,
        do: {:dial, until},
        else: {:gate, gate_deadline}

    case acquire_tls_gate(tls_connect_gate_max(), deadline, tenant) do
      :acquired ->
        try do
          fun.()
        after
          release_tls_gate_slot()
        end

      :ungated ->
        fun.()

      {:error, :connect_gate_timeout} = shed ->
        shed
    end
  end

  defp acquire_tls_gate(max, {ended_by, deadline} = limit, tenant) do
    # Claim optimistically, then check: the insert makes this process's
    # claim visible before the size read, so concurrent claimers can
    # over-count (and back off) but never under-count past the cap.
    now = System.monotonic_time(:millisecond)
    :ets.insert(@tls_gate_table, {self(), now, tenant})
    count = :ets.info(@tls_gate_table, :size)

    cond do
      count <= max and within_tenant_share?(tenant, max, now) ->
        :acquired

      now >= deadline ->
        :ets.delete(@tls_gate_table, self())
        report_gate_timeout(ended_by, count - 1, max)
        {:error, :connect_gate_timeout}

      true ->
        :ets.delete(@tls_gate_table, self())
        stamp_tenant_waiting(tenant, now)
        reclaim_dead_gate_slots()
        Process.sleep(@tls_gate_retry_sleep_ms)
        acquire_tls_gate(max, limit, tenant)
    end
  rescue
    ArgumentError ->
      # Gate table missing (boot ordering / hot-reload edge). Fail OPEN —
      # an ungated dial preserves traffic; the gate is an optimization
      # against herds, not a correctness boundary.
      Logger.warning("[H1Connection] TLS connect gate table missing — dialing ungated")
      :ungated
  end

  defp report_gate_timeout(:gate, in_flight, max) do
    :telemetry.execute(
      [:alternera, :streaming, :tls_connect_gate, :shed],
      %{count: 1},
      %{in_flight: in_flight, max: max}
    )

    Logger.warning(
      "[H1Connection] TLS connect gate timed out after #{tls_connect_gate_wait_ms()}ms " <>
        "(#{in_flight} handshakes in flight, cap #{max}) — shedding connect"
    )
  end

  # The dial's deadline came first: the caller answers and logs it
  # (`H1PoolForwarder.answer_past_call_deadline/5`).
  defp report_gate_timeout(:dial, in_flight, max) do
    Logger.info(
      "[H1Connection] TLS connect gate had no slot before the dial's deadline " <>
        "(#{in_flight} handshakes in flight, cap #{max})"
    )
  end

  # The tenant share (see the gate's header). With no other tenant waiting
  # this is one select over a table that holds a row per tenant that ever
  # waited, and the answer is yes.
  defp within_tenant_share?(tenant, max, now) do
    case other_tenants_waiting(tenant, now) do
      [] ->
        true

      others ->
        holding = :ets.select(@tls_gate_table, [{{:_, :_, :"$1"}, [], [:"$1"]}])
        tenants = length(Enum.uniq([tenant | others] ++ holding))
        share = max(div(max + tenants - 1, tenants), 1)
        Enum.count(holding, &(&1 == tenant)) <= share
    end
  end

  # The waiting table can be missing where the slot table is not: a node
  # that loaded this code without restarting created only the slot table.
  # The gate then runs as it did before the share existed, node-wide only.
  defp other_tenants_waiting(tenant, now) do
    fresh_from = now - @tls_gate_waiting_fresh_ms

    :ets.select(@tls_gate_waiting_table, [
      {{:"$1", :"$2"}, [{:"/=", :"$1", {:const, tenant}}, {:>=, :"$2", fresh_from}], [:"$1"]}
    ])
  rescue
    ArgumentError -> []
  end

  defp stamp_tenant_waiting(tenant, now) do
    :ets.insert(@tls_gate_waiting_table, {tenant, now})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp release_tls_gate_slot do
    :ets.delete(@tls_gate_table, self())
    :ok
  rescue
    ArgumentError ->
      # Table vanished mid-handshake (hot-reload edge) — nothing to release,
      # and the dial result must not be masked by a bookkeeping crash.
      Logger.warning("[H1Connection] TLS connect gate table missing at slot release")
      :ok
  end

  # Sweep slot rows whose holder died without releasing (brutal kills skip
  # `after` blocks). Runs only in the saturated-waiter path; the table holds
  # at most ~cap rows, so the scan is microseconds.
  #
  # The snapshot goes stale while it is being walked: a holder that was mid
  # handshake when `tab2list` ran can release its slot, finish its exchange
  # and exit NORMALLY before its row is reached. `Process.alive?/1` alone then
  # reads that as a dead holder. So aliveness only nominates a row, and
  # `:ets.take/2` decides: a process that exited normally removed its own row
  # on the way out, the take finds nothing, and nothing is reclaimed or
  # reported. Only a row that is still there for a dead pid was leaked.
  #
  # One warning per sweep, never one per row. This runs in the path every
  # saturated dial waits in, and a per-row warning fed itself: each blocking
  # log call let more of the snapshot go stale, so under a cold-dial herd a
  # run with no kill at all logged thousands of "dead holder" lines (measured
  # 2026-09-19: 1,600 gated dials, 0 exits inside the gate, 2,003 warnings)
  # and the waiters paid for every one of them.
  #
  # Public (`@doc false`) so the unit tests can hand it a stale snapshot.
  @doc false
  @spec reclaim_dead_gate_slots([tuple()]) :: non_neg_integer()
  def reclaim_dead_gate_slots(rows \\ :ets.tab2list(@tls_gate_table)) do
    reclaimed =
      Enum.count(rows, fn row ->
        pid = elem(row, 0)
        not Process.alive?(pid) and :ets.take(@tls_gate_table, pid) != []
      end)

    if reclaimed > 0 do
      Logger.warning(
        "[H1Connection] reclaimed #{reclaimed} TLS gate slot(s) from dead holder(s) " <>
          "(killed mid-dial)"
      )
    end

    reclaimed
  end

  defp connect_tls(
         host,
         targets,
         port,
         {timeout, deadline},
         tenant_id,
         explicit_tls_opts,
         expected_fp
       ) do
    base_opts = [
      :binary,
      {:active, false},
      {:packet, :raw},
      {:alpn_advertised_protocols, ["http/1.1"]},
      {:server_name_indication, String.to_charlist(host)},
      {:versions, [:"tlsv1.3", :"tlsv1.2"]}
    ]

    case tenant_tls_opts(tenant_id, host) do
      {:ok, _tenant_opts, actual_fp} when actual_fp != expected_fp ->
        # The identity the store selects NOW differs from the one this
        # pool's key was computed from (config changed between acquire and
        # dial). Connecting would file a connection under the wrong key —
        # the exact interchange FR-010 forbids. Fail; the next request
        # re-selects and lands on the right pool.
        Logger.warning(
          "[H1Connection] client identity for #{host} changed between pool acquire " <>
            "and dial (expected #{inspect(expected_fp)}, now #{inspect(actual_fp)}) — " <>
            "refusing dial under a stale pool key"
        )

        {:error, {:client_identity_changed, expected_fp, actual_fp}}

      {:ok, tenant_opts, _actual_fp} ->
        # No session is resumed, whatever the options say: OTP's ticket
        # store and session cache are shared by every tenant and client
        # identity on the node (see `UpstreamTlsResumption`).
        # The tenant's options replace a base option of the same key
        # (`versions` under a key exchange policy): `:ssl` reads the first.
        opts =
          UpstreamTlsResumption.enforce(
            KeyExchangePolicy.over_base(base_opts, tenant_opts) ++ explicit_tls_opts
          )

        # Two-phase connect (TCP, then TLS upgrade) so the TCP connect time
        # is measured separately from TLS negotiation for the outbound row's
        # tcp_connect_duration_us. SNI, mode, and verification are all
        # explicit in `opts`; the transport options are NOT in there — the
        # upgrade ignores them, so they ride on the TCP dial
        # (see tcp_connect_opts/0).
        #
        # Only the TLS upgrade runs inside the connect gate: the gate bounds
        # pressure on OTP's singleton tls_connection_sup, which plain TCP
        # never touches — and doing TCP first keeps the gated section (and
        # thus gate occupancy per dial) as short as possible. On a gate shed
        # or TLS failure the TCP socket is closed, never leaked.
        started = System.monotonic_time(:microsecond)

        case SsrfProtection.connect_tcp(targets, port, tcp_connect_opts(), timeout) do
          {:ok, tcp_socket} ->
            tcp_us = System.monotonic_time(:microsecond) - started

            upgrade_to_tls(
              tcp_socket,
              host,
              opts,
              {timeout, deadline},
              tcp_us,
              expected_fp,
              tenant_id
            )

          {:error, reason} ->
            {:error, {:connect_failed, reason}}
        end

      {:error, reason} ->
        # SECURITY (fail-closed TLS): the tenant's TLS policy could not be
        # resolved — tenant missing / DB error / opts-build failure, NOT the
        # benign "no custom CA" case (that returns {:ok, verify_peer opts}).
        # Refuse the outbound connection rather than silently downgrading to
        # verify_none, restoring the fail-closed boundary the deleted Mint pool
        # enforced (a verify_none downgrade would MITM-expose the upstream leg).
        Logger.error(
          "[H1Connection] refusing outbound TLS to #{host}: tenant #{inspect(tenant_id)} " <>
            "TLS options unavailable (#{inspect(reason)})"
        )

        {:error, {:tls_verification_failed, reason}}
    end
  end

  # TLS upgrade of an established TCP socket.
  #
  # The TCP phase spends part of the single connect budget and this upgrade
  # gets the remainder — the pre-split one-call `:ssl.connect/4` bounded
  # BOTH phases by `timeout`, and giving each phase the full budget would
  # let one dial hold a checked-out pool worker for ~2× the configured
  # connect timeout. Gate wait is excluded: it is bounded separately by
  # tls_connect_gate_wait_ms, and a caller that waited for a slot still
  # deserves a real handshake window. A dial deadline (`put_dial_deadline/2`)
  # is the exception: the gate wait ends there too, and the handshake gets
  # what is left of it at most.
  defp upgrade_to_tls(tcp_socket, host, opts, {timeout, deadline}, tcp_us, expected_fp, tenant_id) do
    tls_timeout = timeout - div(tcp_us, 1000)

    gated =
      if tls_timeout > 0 do
        with_tls_connect_gate(
          fn -> :ssl.connect(tcp_socket, opts, within_deadline(tls_timeout, deadline)) end,
          tenant_id,
          deadline
        )
      else
        {:error, :timeout}
      end

    case gated do
      {:ok, socket} ->
        # TLS 1.3 delivers client-auth rejection AFTER :ssl.connect returns
        # {:ok, _} (verified on OTP 29 — research R3). Drain any pending
        # fatal alert BEFORE this socket can enter the pool; otherwise a
        # rejected identity becomes a pooled zombie that dies mid-request
        # as an unclassified :closed.
        case drain_client_auth_alert(socket, host, expected_fp) do
          {:ok, preread} -> {:ok, socket, :tls, tcp_us, preread}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        _ = :gen_tcp.close(tcp_socket)

        reason
        |> CertificateVerifier.scrub_connect_error()
        |> KeyExchangePolicy.explain_dial_error(opts)
        |> classify_tls_connect_error(host, expected_fp)
    end
  end

  # `nil` tenant carries no policy to resolve; keep the pre-existing behavior
  # (empty tenant opts, no identity). `get_ssl_options_with_identity/2`
  # already returns {:ok, _, _} | {:error, _}.
  defp tenant_tls_opts(nil, _host), do: {:ok, [], nil}

  defp tenant_tls_opts(tenant_id, host) do
    CertificateVerifier.get_ssl_options_with_identity(tenant_id, host)
  end

  # Post-handshake liveness check. With a presented identity
  # (contracts/identity_selection.md §3): give an in-flight rejection
  # alert a brief window to arrive. Cost: at most @client_auth_drain_ms
  # of added latency per FRESH identity dial (pooled reuse never re-runs
  # this). Healthy servers hit the :timeout branch; a server that already
  # sent bytes (unusual for H1 before any request) gets them stashed into
  # recv_buffer, never dropped.
  #
  # With NO identity, a full drain window would tax every plain TLS dial —
  # instead a ZERO-timeout poll harvests an alert that already arrived
  # (e.g. `certificate_required` from a server that demands client auth).
  # The common healthy case costs one non-blocking recv. Alerts that land
  # later are classified at the send/recv sites via
  # `classify_stream_error/2`.
  defp drain_client_auth_alert(socket, host, nil = _fp) do
    case :ssl.recv(socket, 0, 0) do
      {:error, :timeout} ->
        {:ok, <<>>}

      {:ok, data} ->
        {:ok, data}

      {:error, {:tls_alert, {:certificate_required, _}} = reason} ->
        log_client_cert_required(host, reason)
        _ = :ssl.close(socket)
        {:error, {:client_cert_required, host}}

      {:error, reason} ->
        # Socket already dead at dial time for a non-client-auth reason —
        # fail the dial rather than pooling a corpse.
        Logger.warning(
          "[H1Connection] fresh TLS connection to #{host} dead before first " <>
            "use (#{inspect(reason)})"
        )

        _ = :ssl.close(socket)
        {:error, {:tls_connect_failed, reason}}
    end
  end

  defp drain_client_auth_alert(socket, host, fp) do
    case :ssl.recv(socket, 0, @client_auth_drain_ms) do
      {:error, :timeout} ->
        {:ok, <<>>}

      {:ok, data} ->
        {:ok, data}

      {:error, reason} ->
        # Alert or close right after an identity-carrying handshake: the
        # upstream rejected the client certificate (TLS 1.3 late failure).
        Logger.warning(
          "[H1Connection] upstream #{host} rejected client certificate " <>
            "#{fp} after handshake (#{inspect(reason)})"
        )

        _ = :ssl.close(socket)
        {:error, {:client_cert_rejected, host, fp}}
    end
  end

  # No identity to present, and the server rejected the handshake with the
  # (TLS 1.3, unambiguous) "you must send a client certificate" alert:
  # attributable as a configuration gap, not a generic connect failure.
  defp classify_tls_connect_error({:tls_alert, {:certificate_required, _}} = reason, host, nil) do
    log_client_cert_required(host, reason)
    {:error, {:client_cert_required, host}}
  end

  # A TLS 1.2 upstream (or an eager 1.3 stack) can reject the client cert AT
  # :ssl.connect time — classify it the same way the drain does so the
  # failure is attributable regardless of protocol version (FR-012). Only
  # alerts the SERVER sent us about a certificate qualify; see
  # `client_cert_rejection_alert?/1`.
  defp classify_tls_connect_error({:tls_alert, _} = reason, host, fp) when not is_nil(fp) do
    if client_cert_rejection_alert?(reason) do
      Logger.warning(
        "[H1Connection] upstream #{host} rejected client certificate #{fp} " <>
          "during handshake (#{inspect(reason)})"
      )

      {:error, {:client_cert_rejected, host, fp}}
    else
      {:error, {:tls_connect_failed, reason}}
    end
  end

  defp classify_tls_connect_error(reason, _host, _fp),
    do: {:error, {:tls_connect_failed, reason}}

  @doc false
  # Does this alert mean "the PEER rejected our client certificate", as
  # opposed to "WE rejected the peer's server certificate"?
  #
  # Both directions surface as `{:tls_alert, {description, message}}` and
  # share descriptions (`certificate_expired`, `unknown_ca`, … apply to
  # either side's certificate), so the description alone cannot attribute
  # the failure — blaming the client cert for a failed verification of the
  # UPSTREAM's cert misdirects whoever debugs the resulting 502.
  #
  # OTP's own alert text carries the direction: an alert we RECEIVED reads
  # "received SERVER ALERT", one we generated reads "generated CLIENT
  # ALERT". Require both a received-from-server alert AND a
  # certificate-related description.
  def client_cert_rejection_alert?({:tls_alert, {description, message}}) do
    description in [
      :certificate_required,
      :bad_certificate,
      :unsupported_certificate,
      :certificate_revoked,
      :certificate_expired,
      :certificate_unknown,
      :unknown_ca,
      :access_denied,
      :decrypt_error
    ] and received_from_server?(message)
  end

  def client_cert_rejection_alert?(_reason), do: false

  defp received_from_server?(message) when is_list(message),
    do: message |> to_string() |> received_from_server?()

  defp received_from_server?(message) when is_binary(message),
    do: String.contains?(message, "received SERVER ALERT")

  defp received_from_server?(_message), do: false

  defp log_client_cert_required(host, reason) do
    Logger.warning(
      "[H1Connection] upstream #{host} demands a client certificate and none " <>
        "is configured for it (#{inspect(reason)}) — upload an upstream client " <>
        "certificate with a matching host pattern"
    )
  end

  # `:ssl.send`/`:ssl.recv` on a connection killed by a fatal TLS alert can
  # return bare `:closed`/`:einval` — but OTP keeps the alert REASON and
  # hands it to the next recv (verified on OTP 29: even after send got
  # `:closed`, a follow-up recv returns the stored alert). Harvest it with
  # a zero-timeout recv so an mTLS demand/rejection is classified instead
  # of surfacing as an anonymous transport error (which upper layers can
  # only turn into a generic failure or, worse, a timeout).
  defp classify_stream_error(reason, %__MODULE__{transport: :tls} = conn)
       when reason in [:closed, :einval] do
    case stored_tls_alert(conn.socket) do
      {:tls_alert, _} = alert -> classify_client_auth_alert(alert, conn) || reason
      nil -> reason
    end
  end

  defp classify_stream_error({:tls_alert, _} = alert, %__MODULE__{transport: :tls} = conn) do
    classify_client_auth_alert(alert, conn) || alert
  end

  defp classify_stream_error(reason, _conn), do: reason

  @doc """
  The fatal alert a TLS socket has stored but nobody has read yet, or `nil`.

  After the peer's alert and close race our own write, `send` (or a read)
  returns a bare `:closed` while the TLS process still holds the alert's
  reason; a zero-timeout `recv` hands it over. Shared with `H2Connector`,
  which hits the same race in its preface/SETTINGS exchange.
  """
  @spec stored_tls_alert(:ssl.sslsocket()) :: {:tls_alert, term()} | nil
  def stored_tls_alert(socket) do
    case :ssl.recv(socket, 0, 0) do
      {:error, {:tls_alert, _} = alert} -> alert
      _other -> nil
    end
  end

  defp classify_client_auth_alert({:tls_alert, {:certificate_required, _}} = alert, conn) do
    case identity_fp(conn) do
      nil ->
        log_client_cert_required(conn.host, alert)
        {:client_cert_required, conn.host}

      fp ->
        Logger.warning(
          "[H1Connection] upstream #{conn.host} rejected client certificate " <>
            "#{fp} (#{inspect(alert)})"
        )

        {:client_cert_rejected, conn.host, fp}
    end
  end

  defp classify_client_auth_alert(_other_alert, _conn), do: nil

  defp identity_fp(%__MODULE__{connect_opts: opts}) when is_list(opts),
    do: Keyword.get(opts, :client_identity_fp)

  defp identity_fp(_conn), do: nil

  ## ── transport helpers ────────────────────────────────────────────────

  defp do_send(%__MODULE__{socket: s, transport: :tcp}, data), do: :gen_tcp.send(s, data)
  defp do_send(%__MODULE__{socket: s, transport: :tls}, data), do: :ssl.send(s, data)

  # A held response (`held/2`) has no socket: what it has is in the buffer,
  # and its end is the close.
  defp do_recv_raw(%__MODULE__{socket: nil}, _n, _t), do: {:error, :closed}
  defp do_recv_raw(%__MODULE__{socket: s, transport: :tcp}, n, t), do: :gen_tcp.recv(s, n, t)
  defp do_recv_raw(%__MODULE__{socket: s, transport: :tls}, n, t), do: :ssl.recv(s, n, t)

  defp close_socket(s, :tcp), do: :gen_tcp.close(s)
  defp close_socket(s, :tls), do: :ssl.close(s)

  ## ── request body framing detection ───────────────────────────────────

  # Determine the outbound request body framing from the header block so
  # `send_body_eof/2` knows whether to emit a chunked terminator. Parse per
  # header LINE (field-name match) rather than substring-scanning the whole
  # block: a header *value* that happens to contain "transfer-encoding:" and
  # "chunked" (e.g. a tracing/debug header quoting another request) must not
  # flip a body-less request to :chunked, which would append a stray
  # `0\r\n\r\n` and poison the pooled keep-alive connection.
  @body_mode_headers ["transfer-encoding", "content-length"]

  defp scan_request_body_mode(headers) do
    headers
    |> IO.iodata_to_binary()
    |> :binary.split(HeaderUtils.crlf(), [:global])
    |> Enum.reduce_while(:none, fn line, acc ->
      case :binary.split(line, HeaderUtils.colon()) do
        [name, value] ->
          case HeaderUtils.lower_among(HeaderUtils.trim(name), @body_mode_headers) do
            "transfer-encoding" ->
              # chunked wins over any Content-Length (RFC 7230 §3.3.3)
              if String.contains?(HeaderUtils.lower_value(value), "chunked"),
                do: {:halt, :chunked},
                else: {:cont, acc}

            "content-length" ->
              {:cont, if(acc == :none, do: :content_length, else: acc)}

            _ ->
              {:cont, acc}
          end

        _ ->
          {:cont, acc}
      end
    end)
  end

  ## ── response head reading ────────────────────────────────────────────

  defp read_headers_section(conn, timeout_ms) do
    do_read_headers(conn, conn.recv_buffer, timeout_ms)
  end

  defp do_read_headers(conn, buffer, timeout_ms) do
    case :binary.match(buffer, "\r\n\r\n") do
      # Measured here as well as below: a head that completes in the read that
      # crosses the cap never reaches the `:nomatch` branch.
      {pos, 4} when pos + 4 > @max_headers_size ->
        {:error, :headers_too_large, conn}

      {pos, 4} ->
        headers = binary_part(buffer, 0, pos + 4)
        rest = binary_part(buffer, pos + 4, byte_size(buffer) - pos - 4)
        {:ok, headers, rest, %{conn | recv_buffer: <<>>}}

      :nomatch ->
        if byte_size(buffer) > @max_headers_size do
          {:error, :headers_too_large, conn}
        else
          case do_recv_raw(conn, 0, timeout_ms) do
            {:ok, bytes} ->
              do_read_headers(conn, buffer <> bytes, timeout_ms)

            {:error, reason} ->
              # No response head yet, so any error here is terminal for the
              # exchange — classify a client-auth alert (or harvest one
              # hiding behind a bare :closed) instead of passing it through
              # anonymously.
              {:error, classify_stream_error(reason, conn), conn}
          end
        end
    end
  end

  defp parse_response_head(raw) do
    case :binary.split(raw, HeaderUtils.crlf()) do
      [status_line, rest] ->
        case parse_status_line(status_line) do
          {:ok, status, version} ->
            headers_bin =
              if String.ends_with?(rest, "\r\n\r\n") do
                binary_part(rest, 0, byte_size(rest) - 2)
              else
                rest
              end

            # The raw head is relayed to the client verbatim, so a line this
            # side reads one way and the client another is a framing split:
            # a folded line is a header of its own here and a continuation
            # of the line above to a client that honours obs-fold. The rules
            # are the request side's (`Http1Head.invalid_field_line?/1`).
            # The values are trimmed of OWS only, not of `String.trim/1`'s
            # Unicode set: a `Content-Length: 5\u00A0` would otherwise frame
            # as 5 bytes here while the client reads the raw field its own
            # way. `Http1Head` owns that rule for both doors and directions.
            lines = Http1Head.header_lines(headers_bin)

            if Enum.any?(lines, &Http1Head.invalid_field_line?/1) do
              {:error, {:invalid_response_framing, :invalid_field_line}}
            else
              {headers, header_case} = Http1Head.parse_header_lines_with_case(lines)
              {:ok, status, version, headers, header_case}
            end

          err ->
            err
        end

      _ ->
        {:error, :invalid_status_line}
    end
  end

  # The line is relayed as the upstream wrote it, so one a client could
  # read another way is refused (`H1Grammar.status_line/1`).
  defp parse_status_line(line) do
    with :error <- H1Grammar.status_line(line), do: {:error, :invalid_status_line}
  end

  # W8.7: connection disposition of a response head, per RFC 9112 §9.3/§9.6.
  # `Connection` is a comma-separated token list; header names arrive
  # downcased from `parse_headers/1`, values as sent. HTTP/1.0 defaults to
  # close unless it explicitly opts into keep-alive; 1.1+ defaults to
  # keep-alive unless `close` is present.
  defp response_head_keep_alive?(version, headers) do
    tokens =
      headers
      |> Enum.filter(fn {k, _} -> k == "connection" end)
      |> Enum.flat_map(fn {_, v} -> :binary.split(v, HeaderUtils.comma(), [:global]) end)
      |> Enum.map(fn t -> t |> HeaderUtils.trim() |> HeaderUtils.lower_value() end)

    cond do
      "close" in tokens -> false
      String.starts_with?(version, "1.0") -> "keep-alive" in tokens
      true -> true
    end
  end

  defp determine_response_body(status, _headers)
       when status in 100..199
       when status == 204
       when status == 304,
       do: {:none, 0}

  # Refuse-what-we-cannot-faithfully-represent, response direction — the
  # same H1Grammar rules the request side enforces (`chunked` must be the
  # sole, final transfer coding; `Content-Length = 1*DIGIT`, one header).
  # `Integer.parse/1`'s leniency (`5xyz`, `5, 10`, `+5` all read as 5) and
  # substring-`chunked` classification framed the body from a reading the
  # client — which receives the same raw head verbatim — need not share.
  defp determine_response_body(_status, headers) do
    te_values = for {k, v} <- headers, k == "transfer-encoding", do: v
    cl_values = for {k, v} <- headers, k == "content-length", do: v

    cond do
      # Transfer-Encoding overrides Content-Length (RFC 9112 §6.3), and an
      # intermediary that forwards such a message has to remove the
      # Content-Length first. This one relays the head as it arrived, so the
      # client would get both and choose; the request side refuses the pair
      # with 400, and this is the same refusal.
      te_values != [] and cl_values != [] -> {:error, :transfer_encoding_and_content_length}
      te_values != [] -> response_te_body_mode(te_values)
      cl_values != [] -> response_cl_body_mode(cl_values)
      true -> {:close_delimited, 0}
    end
  end

  defp response_te_body_mode([te]) do
    case H1Grammar.chunked_coding(te) do
      :final ->
        {:chunked, 0}

      # Non-final or repeated chunked (RFC 9112 §6.1).
      :non_final ->
        {:error, :invalid_transfer_encoding}

      # A response whose Transfer-Encoding does not end in chunked is
      # delimited by connection close (RFC 9112 §6.3).
      :absent ->
        {:close_delimited, 0}

      :error ->
        {:error, :invalid_transfer_encoding}
    end
  end

  defp response_te_body_mode(_multiple), do: {:error, :invalid_transfer_encoding}

  defp response_cl_body_mode([cl]) do
    # OWS only (SP/HTAB) around the value is legitimate (RFC 9110 §5.5);
    # anything but digits inside it is not ours to guess about.
    case H1Grammar.content_length_value(cl) do
      {:ok, 0} -> {:none, 0}
      {:ok, n} -> {:content_length, n}
      :error -> {:error, :invalid_content_length}
    end
  end

  defp response_cl_body_mode(_multiple), do: {:error, :invalid_content_length}

  ## ── content-length recv loop ─────────────────────────────────────────

  defp do_recv_content_length(conn, inbound, tee, acc, timeout) do
    case forward_buffer_capped(conn, inbound, tee, acc, conn.response_body_remaining) do
      # Inbound client write failed (e.g. the client disconnected mid-exchange,
      # common when a slow/cold proxy makes load clients time out and close).
      # The buffered body is now undeliverable — abort and discard the conn
      # immediately. Previously `forward_buffer_capped` swallowed this as
      # `{0, conn, acc}`, so the caller computed `remaining = content_length`
      # and blocked on an upstream `recv` for body bytes that were ALREADY in
      # `recv_buffer` (and that the dead client could never receive anyway),
      # holding the StreamBudget claim + H1 pool worker for the full read
      # timeout. Under load those stuck exchanges piled up and starved
      # subsequent requests into timeouts.
      {:error, reason, acc} ->
        {:error, {:inbound_send_failed, reason}, acc, %{conn | discard?: true, drained?: false}}

      {forwarded_from_buf, conn, acc} ->
        remaining = conn.response_body_remaining - forwarded_from_buf
        inbound = past_head(inbound)

        case do_recv_cl_loop(conn, inbound, tee, acc, remaining, forwarded_from_buf, timeout) do
          {:ok, total, acc, conn} ->
            {:ok, total, acc,
             %{conn | phase: :response_done, drained?: true, response_body_remaining: 0}}

          {:error, reason, acc, conn} ->
            {:error, reason, acc, %{conn | discard?: true, drained?: false}}
        end
    end
  end

  defp do_recv_cl_loop(conn, _inbound, _tee, acc, 0, total, _timeout), do: {:ok, total, acc, conn}

  defp do_recv_cl_loop(conn, inbound, tee, acc, remaining, total, timeout) do
    chunk_size = min(remaining, @cl_chunk_size)

    case do_recv_raw(conn, chunk_size, timeout) do
      {:ok, bytes} ->
        case forward(inbound, bytes, tee, acc) do
          {:ok, acc} ->
            n = byte_size(bytes)
            do_recv_cl_loop(conn, inbound, tee, acc, remaining - n, total + n, timeout)

          {:error, reason} ->
            {:error, {:inbound_send_failed, reason}, acc, conn}
        end

      {:error, reason} ->
        {:error, reason, acc, conn}
    end
  end

  ## ── chunked recv loop ────────────────────────────────────────────────

  defp do_recv_chunked(conn, inbound, tee, acc, timeout, unwrap?) do
    decoder = H1ChunkedDecoder.new(unwrap: unwrap?)
    initial = conn.recv_buffer
    conn = %{conn | recv_buffer: <<>>, response_trailers: []}

    case feed_chunked(conn, inbound, tee, acc, decoder, initial, 0, timeout) do
      {:done, total, acc, leftover, trailers, conn} ->
        {:ok, total, acc,
         %{
           conn
           | phase: :response_done,
             drained?: true,
             recv_buffer: leftover,
             response_trailers: trailers,
             # Bytes after the chunked terminator mean the upstream sent past
             # the response boundary (a pipelined/injected extra response). The
             # pool serializes one request per checkout, so this connection must
             # NOT be reused: on reuse `do_read_headers` would start from this
             # leftover and parse attacker-controlled bytes as the next
             # response's head → cross-request response smuggling.
             discard?: conn.discard? or leftover != <<>>
         }}

      {:error, reason, acc, conn} ->
        {:error, reason, acc, %{conn | discard?: true, drained?: false}}
    end
  end

  defp feed_chunked(conn, inbound, tee, acc, decoder, bytes, total, timeout) do
    case H1ChunkedDecoder.feed(decoder, bytes) do
      {:done, consumed, leftover, trailers} ->
        case forward(inbound, consumed, tee, acc) do
          {:ok, acc} -> {:done, total + byte_size(consumed), acc, leftover, trailers, conn}
          {:error, reason} -> {:error, {:inbound_send_failed, reason}, acc, conn}
        end

      {:more, consumed, new_decoder} ->
        case forward(inbound, consumed, tee, acc) do
          {:ok, acc} ->
            case do_recv_raw(conn, 0, timeout) do
              {:ok, more_bytes} ->
                feed_chunked(
                  conn,
                  past_head(inbound),
                  tee,
                  acc,
                  new_decoder,
                  more_bytes,
                  total + byte_size(consumed),
                  timeout
                )

              {:error, reason} ->
                {:error, reason, acc, conn}
            end

          {:error, reason} ->
            {:error, {:inbound_send_failed, reason}, acc, conn}
        end

      {:error, reason} ->
        invalid_chunked(conn, inbound, acc, reason)
    end
  end

  # A head still to be written goes out first: the status is the upstream's,
  # and the client sees its body cut off.
  defp invalid_chunked(conn, inbound, acc, reason) do
    case forward(inbound, <<>>, nil, acc) do
      {:ok, acc} -> {:error, reason, acc, conn}
      {:error, reason} -> {:error, {:inbound_send_failed, reason}, acc, conn}
    end
  end

  ## ── close-delimited recv loop ────────────────────────────────────────

  defp do_recv_close_delimited(conn, inbound, tee, acc, timeout) do
    buffered = conn.recv_buffer

    case forward(inbound, buffered, tee, acc) do
      # Same abort-on-dead-client fix as the content-length path: don't
      # swallow the inbound failure and keep reading from upstream.
      {:error, reason} ->
        {:error, {:inbound_send_failed, reason}, acc, %{conn | discard?: true, drained?: false}}

      {:ok, acc} ->
        conn = %{conn | recv_buffer: <<>>}
        inbound = past_head(inbound)

        case do_recv_close_loop(conn, inbound, tee, acc, byte_size(buffered), timeout) do
          {:ok, total, acc, conn} ->
            {:ok, total, acc, %{conn | phase: :response_done, drained?: true, discard?: true}}

          {:error, reason, acc, conn} ->
            {:error, reason, acc, %{conn | discard?: true, drained?: false}}
        end
    end
  end

  defp do_recv_close_loop(conn, inbound, tee, acc, total, timeout) do
    case do_recv_raw(conn, 0, timeout) do
      {:ok, bytes} ->
        case forward(inbound, bytes, tee, acc) do
          {:ok, acc} ->
            do_recv_close_loop(conn, inbound, tee, acc, total + byte_size(bytes), timeout)

          {:error, reason} ->
            {:error, {:inbound_send_failed, reason}, acc, conn}
        end

      {:error, :closed} ->
        {:ok, total, acc, conn}

      {:error, reason} ->
        {:error, reason, acc, conn}
    end
  end

  ## ── shared inbound forwarding ────────────────────────────────────────

  defp forward_buffer_capped(conn, inbound, tee, acc, cap) do
    take = min(byte_size(conn.recv_buffer), cap)
    to_forward = binary_part(conn.recv_buffer, 0, take)
    rest = binary_part(conn.recv_buffer, take, byte_size(conn.recv_buffer) - take)

    case forward(inbound, to_forward, tee, acc) do
      {:ok, acc} -> {take, %{conn | recv_buffer: rest}, acc}
      # Propagate inbound-send failure instead of swallowing it as `{0, ...}`.
      # The caller (`do_recv_content_length`) treats this as a hard abort —
      # see the comment there for the stall this prevents.
      {:error, reason} -> {:error, reason, acc}
    end
  end

  # The first write of a response whose head is still to be sent
  # (`recv_body_to/4`'s `:head`); what follows goes to `past_head/1`.
  defp forward({:with_head, head, inbound}, bytes, tee, acc) do
    case do_inbound_send(inbound, [head, bytes], acc) do
      {:ok, acc} when bytes == <<>> -> {:ok, acc}
      {:ok, acc} -> {:ok, run_tee(tee, bytes, acc)}
      # All or nothing: the port driver takes a write whole, however little
      # of it the client reads, and a send timeout is the wait for an earlier
      # write to drain, before any of this one was taken.
      {:error, reason} -> {:error, {:head_unsent, reason}}
    end
  end

  defp forward(_inbound, <<>>, _tee, acc), do: {:ok, acc}

  defp forward(inbound, bytes, tee, acc) do
    case do_inbound_send(inbound, bytes, acc) do
      {:ok, acc} -> {:ok, run_tee(tee, bytes, acc)}
      err -> err
    end
  end

  defp past_head({:with_head, _head, inbound}), do: inbound
  defp past_head(inbound), do: inbound

  # The tee is a side-channel observer of forwarded bytes; it runs only
  # after a successful sink write. 1-arity tees are fire-and-forget;
  # 2-arity tees fold over the same accumulator as the sink.
  defp run_tee(nil, _bytes, acc), do: acc

  defp run_tee(tee, bytes, acc) when is_function(tee, 1) do
    tee.(bytes)
    acc
  end

  defp run_tee(tee, bytes, acc) when is_function(tee, 2), do: tee.(bytes, acc)

  # Inbound socket may be `:gen_tcp` (plaintext), `:ssl` (CONNECT-MITM
  # tunnel), or — for cross-protocol bridging — a 1-arity function that
  # consumes each body chunk and returns `:ok | {:error, term()}`. The
  # function shape lets the H2-to-H1 bridge translator intercept response
  # chunks and frame them as H2 DATA without H1Connection knowing about H2.
  # A 2-arity function is a fold sink: it receives the accumulator and
  # returns `{:ok, acc} | {:error, term()}`.
  defp do_inbound_send(fun, bytes, acc) when is_function(fun, 2) do
    fun.(bytes, acc)
  end

  defp do_inbound_send(fun, bytes, acc) when is_function(fun, 1) do
    case fun.(bytes) do
      :ok -> {:ok, acc}
      err -> err
    end
  end

  defp do_inbound_send(socket, bytes, acc)
       when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    case :ssl.send(socket, bytes) do
      :ok -> {:ok, acc}
      err -> err
    end
  end

  defp do_inbound_send(socket, bytes, acc) do
    case :gen_tcp.send(socket, bytes) do
      :ok -> {:ok, acc}
      err -> err
    end
  end
end
