defmodule Alternera.Conformance.H2cPreflight do
  @moduledoc """
  One raw h2c exchange, from the runner's own BEAM, through whatever chain
  the caller points it at: connection preface, empty SETTINGS, wait for the
  ACK, then a single `GET /` and its response status.

  It exists because "the port is open" proves nothing about a relay chain.
  `H2specRunner`'s forward branch reaches the proxy through a
  `LoopbackRelay` and the proxy reaches the origin by name, and every link
  in that chain has its own way of being wrong — an unauthenticated source
  closes with zero bytes, a tenant that disallows `h2c` answers
  `GOAWAY(HTTP_1_1_REQUIRED)`, a missing `/etc/hosts` entry or SSRF
  allowlist entry becomes a `502`. Each shape is returned distinctly so the
  caller can name the prerequisite instead of reporting "it did not work".

  The SETTINGS ACK half is finding **F13**'s reproduction kept as a test
  (`docs/CONFORMANCE_FINDINGS.md`, `docs/design/H2SPEC_FORWARD_PLAN.md` §3): h2spec
  will not send a single HEADERS frame until the server ACKs its SETTINGS,
  so a door that never does turns every case into a timeout. That regressing
  is exactly what `:no_settings_ack` catches, before 147 cases pay 3 seconds
  each for it.

  Deliberately hand-rolled rather than driven through a client library: a
  preflight that shares a client with the code under test cannot tell the
  difference between "the chain works" and "the client compensated".
  """

  import Bitwise

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  @data 0x0
  @headers 0x1
  @rst_stream 0x3
  @settings 0x4
  @ping 0x6
  @goaway 0x7

  @flag_ack 0x1
  @flag_end_stream 0x1
  @flag_end_headers 0x4

  @stream_id 1

  @typedoc """
  What the exchange did. Anything but `{:ok, _}` names a link in the chain.
  """
  @type outcome ::
          {:ok, %{status: pos_integer(), headers: [{binary(), binary()}]}}
          | {:error, failure()}

  @type failure ::
          {:connect, term()}
          | :closed_before_ack
          | {:goaway_before_ack, non_neg_integer()}
          | :no_settings_ack
          | {:closed_before_response, term()}
          | {:goaway, non_neg_integer()}
          | {:rst_stream, non_neg_integer()}
          | {:no_status, [{binary(), binary()}]}
          | {:hpack, term()}
          | {:frame, binary()}

  @type opts :: [
          host: String.t(),
          port: pos_integer(),
          authority: String.t(),
          path: String.t(),
          timeout_ms: pos_integer()
        ]

  @doc """
  Runs the exchange against `host:port`, asking for `path` with
  `:authority`. `timeout_ms` (default 2000) bounds BOTH waits — the ACK and
  the response — because each is its own way of hanging.
  """
  @spec run(opts()) :: outcome()
  def run(opts) do
    host = opts |> Keyword.fetch!(:host) |> String.to_charlist()
    port = Keyword.fetch!(opts, :port)
    timeout = Keyword.get(opts, :timeout_ms, 2_000)

    case :gen_tcp.connect(host, port, [:binary, active: false, packet: :raw], timeout) do
      {:ok, socket} ->
        try do
          exchange(socket, opts, timeout)
        after
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        {:error, {:connect, reason}}
    end
  end

  defp exchange(socket, opts, timeout) do
    :ok = :gen_tcp.send(socket, [@preface, frame(@settings, 0, 0, "")])

    with {:ok, buffer} <- await_settings_ack(socket, timeout, <<>>),
         :ok <- send_request(socket, opts) do
      await_response(socket, timeout, buffer)
    end
  end

  # ── the handshake ─────────────────────────────────────────────────────

  # RFC 9113 §6.5.3: the ACK must be immediate, so a client is entitled to
  # wait for it before opening a stream. h2spec does exactly that.
  defp await_settings_ack(socket, timeout, buffer) do
    case next_frame(socket, timeout, buffer) do
      {:ok, {@settings, flags, _stream, _payload}, rest} when (flags &&& @flag_ack) != 0 ->
        {:ok, rest}

      {:ok, {@settings, _flags, _stream, _payload}, rest} ->
        # Our own ACK of the server's SETTINGS: owed, and cheap.
        :ok = :gen_tcp.send(socket, frame(@settings, @flag_ack, 0, ""))
        await_settings_ack(socket, timeout, rest)

      {:ok, {@goaway, _flags, _stream, payload}, _rest} ->
        {:error, {:goaway_before_ack, goaway_code(payload)}}

      {:ok, {@ping, flags, _stream, payload}, rest} when (flags &&& @flag_ack) == 0 ->
        :ok = :gen_tcp.send(socket, frame(@ping, @flag_ack, 0, payload))
        await_settings_ack(socket, timeout, rest)

      {:ok, _other, rest} ->
        await_settings_ack(socket, timeout, rest)

      {:error, :closed, <<>>} ->
        # Zero bytes back: the door hung up without speaking H2 at all,
        # which is how the forward port refuses a source it cannot
        # authenticate.
        {:error, :closed_before_ack}

      {:error, _reason, _partial} ->
        {:error, :no_settings_ack}
    end
  end

  # ── the request ───────────────────────────────────────────────────────

  defp send_request(socket, opts) do
    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", Keyword.fetch!(opts, :authority)},
      {":path", Keyword.get(opts, :path, "/")}
    ]

    {block, _table} = HPAX.encode(:no_store, headers, HPAX.new(4_096))

    :gen_tcp.send(
      socket,
      frame(@headers, @flag_end_headers ||| @flag_end_stream, @stream_id, block)
    )
  end

  defp await_response(socket, timeout, buffer) do
    case next_frame(socket, timeout, buffer) do
      {:ok, {@headers, _flags, _stream, payload}, _rest} ->
        decode_status(payload)

      {:ok, {@goaway, _flags, _stream, payload}, _rest} ->
        {:error, {:goaway, goaway_code(payload)}}

      {:ok, {@rst_stream, _flags, _stream, <<code::32>>}, _rest} ->
        {:error, {:rst_stream, code}}

      {:ok, {@settings, _flags, _stream, _payload}, rest} ->
        await_response(socket, timeout, rest)

      {:ok, {@data, _flags, _stream, _payload}, rest} ->
        await_response(socket, timeout, rest)

      {:ok, _other, rest} ->
        await_response(socket, timeout, rest)

      {:error, reason, _partial} ->
        {:error, {:closed_before_response, reason}}
    end
  end

  defp decode_status(block) do
    case HPAX.decode(block, HPAX.new(4_096)) do
      {:ok, headers, _table} ->
        case List.keyfind(headers, ":status", 0) do
          {_, status} ->
            case Integer.parse(status) do
              {code, _} -> {:ok, %{status: code, headers: headers}}
              :error -> {:error, {:no_status, headers}}
            end

          nil ->
            {:error, {:no_status, headers}}
        end

      {:error, reason} ->
        {:error, {:hpack, reason}}
    end
  end

  # ── framing ───────────────────────────────────────────────────────────

  @doc false
  def frame(type, flags, stream_id, payload) do
    payload = IO.iodata_to_binary(payload)
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # Reads until one whole frame is in hand, carrying the remainder forward
  # — a single recv can deliver half a frame or three of them.
  defp next_frame(socket, timeout, buffer) do
    case buffer do
      <<len::24, type::8, flags::8, _r::1, stream::31, rest::binary>>
      when byte_size(rest) >= len ->
        <<payload::binary-size(^len), more::binary>> = rest
        {:ok, {type, flags, stream, payload}, more}

      _partial ->
        case :gen_tcp.recv(socket, 0, timeout) do
          {:ok, data} -> next_frame(socket, timeout, buffer <> data)
          {:error, reason} -> {:error, reason, buffer}
        end
    end
  end

  defp goaway_code(<<_last::32, code::32, _debug::binary>>), do: code
  defp goaway_code(_payload), do: 0
end
