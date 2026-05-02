defmodule ReactiveProxy.Proxy.Streaming.H1Codec do
  @moduledoc """
  HTTP/1.1 streaming codec — thin orchestration layer over the re-anchored
  parser + body tee modules.

  Contract: `specs/023-streaming-proxy/contracts/h1-codec.md`

  This module wraps `ReactiveProxy.Proxy.Streaming.Http1RequestParser`
  (request line + header parsing, preserves raw bytes) and exposes a
  synchronous-feed event API:

      state = H1Codec.new(opts)
      {tag, payload, state} = H1Codec.feed(state, bytes)

  Emitted events (tagged tuples):

  - `{:request, parsed, state}` — once headers are complete. `parsed`
    surfaces `:method`, `:target`, `:version`, `:headers`, `:raw_headers`,
    `:keep_alive?`, plus the underlying parser fields.
  - `{:body_chunk, chunk, state}` — for every chunk of body bytes consumed
    (Content-Length-bounded or chunked-decoded). Streaming: emitted as
    bytes arrive, no full-body buffering.
  - `{:trailers, trailers, state}` — verbatim trailer block after a
    chunked body's terminating `0\\r\\n` sequence.
  - `{:done, summary, state}` — the request (and its body, if any) is
    fully consumed. `summary` includes `:bytes_consumed`, `:keep_alive?`.
  - `{:more, state}` — partial input, no events to emit yet.

  The codec consumes pipelined input: feeding bytes that span multiple
  sequential keep-alive requests will emit one `:request` event per
  request found in the stream.

  ## InspectionBuffer integration

  TODO(T044): wire `ReactiveProxy.Proxy.Streaming.InspectionBuffer.feed/2`
  into the body-chunk emission path here. The buffer is allocated by the
  forwarder when the tenant's inspection budget allows it. When present,
  every `{:body_chunk, chunk, _}` event must also be fed to the buffer
  (decompressed if applicable). When absent, body chunks pass through
  to the forwarder + recorder unchanged. The hook lives at the body-chunk
  emission site below — search for `# TODO(T044)`.

  ## Body forwarding (T043)

  The codec parses but does not itself drive socket I/O. The forwarder
  (T043) holds the inbound + outbound sockets and decides what to do
  with each emitted event:

  - `:request`         → upstream connection setup + write of `raw_request_line + raw_headers`
  - `:body_chunk`      → write to upstream socket (verbatim, including chunk framing)
                         AND tee to InspectionBuffer + Recorder
  - `:trailers`        → write trailer bytes verbatim to upstream
  - `:done`            → optionally return inbound socket to listener pool

  The body-tee module (`Streaming.Http1BodyTee`) is the lower-level
  helper used by the forwarder for the I/O loop; this codec only deals
  with parsing-as-side-effect and event emission.
  """

  alias ReactiveProxy.Proxy.Streaming.Http1RequestParser

  @typedoc "Opaque codec state."
  @opaque t :: %__MODULE__{}

  defstruct phase: :parsing,
            parser: nil,
            framing: nil,
            content_length_remaining: 0,
            chunked_state: :awaiting_size,
            chunk_remaining: 0,
            buffer: <<>>,
            keep_alive?: true,
            bytes_consumed: 0

  @doc """
  Create a new codec state.

  Options are reserved for future use (e.g. `:max_request_line`,
  `:max_headers`, recorder sinks).
  """
  @spec new(keyword) :: t
  def new(_opts \\ []) do
    %__MODULE__{parser: Http1RequestParser.new()}
  end

  @doc """
  Feed bytes into the codec. Returns either a single tagged event tuple
  `{tag, payload, state}` (for the most recent event) or `{:more, state}`
  if no event was produced.

  When multiple events are produced in a single feed (e.g. headers + body
  bytes both fit in one packet), the codec emits them across successive
  `feed/2` calls — the caller drives the loop by calling `feed/2` again
  with `<<>>` until `{:more, state}` is returned.

  This is the minimum surface required to pass the contract tests; a
  fuller batched-event API can be layered on top later.
  """
  @spec feed(t, binary) ::
          {:events, [tuple], t}
          | {:more, t}
          | {:error, term, t}
  def feed(state, bytes) when is_binary(bytes) do
    drive(state, bytes, [])
  end

  defp drive(state, bytes, acc) do
    case step(state, bytes) do
      {:more, new_state} when acc == [] ->
        {:more, new_state}

      {:more, new_state} ->
        {:events, Enum.reverse(acc), new_state}

      {:error, reason, new_state} ->
        {:error, reason, new_state}

      {tag, payload, new_state} ->
        # Continue draining with no further input until we hit :more
        drive(new_state, <<>>, [{tag, payload} | acc])
    end
  end

  defp step(%__MODULE__{phase: {:pending_request, parsed, framing, keep_alive?}} = state, bytes)
       when is_binary(bytes) do
    new_state = %{
      state
      | phase: framing_to_phase(framing),
        framing: framing,
        content_length_remaining: framing_length(framing),
        chunked_state: :awaiting_size,
        chunk_remaining: 0,
        keep_alive?: keep_alive?,
        buffer: state.buffer <> bytes
    }

    {:request, parsed, new_state}
  end

  defp step(%__MODULE__{phase: :parsing} = state, bytes) when is_binary(bytes) do
    case Http1RequestParser.feed(state.parser, bytes) do
      {:incomplete, parser} ->
        {:more, %{state | parser: parser}}

      {:complete, parsed, rest} ->
        framing = Http1RequestParser.body_framing(parsed)
        keep_alive? = compute_keep_alive(parsed)

        public_parsed = build_public_request(parsed, keep_alive?)

        new_state = %{
          state
          | phase: framing_to_phase(framing),
            framing: framing,
            content_length_remaining: framing_length(framing),
            chunked_state: :awaiting_size,
            chunk_remaining: 0,
            buffer: rest,
            keep_alive?: keep_alive?,
            bytes_consumed: state.bytes_consumed + byte_size(bytes) - byte_size(rest)
        }

        {:request, public_parsed, new_state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp step(%__MODULE__{phase: :no_body} = state, bytes) do
    # Nothing to consume; treat extra bytes as pipelined input for the
    # next request iteration. The forwarder is responsible for either
    # rebooting the codec for the next request or returning the socket.
    new_state = %{state | buffer: state.buffer <> bytes, phase: :emitting_done}
    {:done, done_summary(new_state), reset_for_next_request(new_state)}
  end

  defp step(%__MODULE__{phase: :length_body} = state, bytes) do
    chunk = state.buffer <> bytes
    state = %{state | buffer: <<>>}

    cond do
      state.content_length_remaining == 0 ->
        {:done, done_summary(state), reset_for_next_request(state)}

      byte_size(chunk) == 0 ->
        {:more, state}

      byte_size(chunk) <= state.content_length_remaining ->
        new_state = %{
          state
          | content_length_remaining: state.content_length_remaining - byte_size(chunk),
            bytes_consumed: state.bytes_consumed + byte_size(chunk)
        }

        # TODO(T044): InspectionBuffer.feed(buffer, chunk)
        {:body_chunk, chunk, new_state}

      true ->
        # Excess bytes: the prefix is body, the tail is pipelined input
        body_size = state.content_length_remaining
        <<body::binary-size(body_size), tail::binary>> = chunk

        new_state = %{
          state
          | content_length_remaining: 0,
            buffer: tail,
            bytes_consumed: state.bytes_consumed + body_size
        }

        # TODO(T044): InspectionBuffer.feed(buffer, body)
        {:body_chunk, body, new_state}
    end
  end

  defp step(%__MODULE__{phase: :chunked_body} = state, bytes) do
    feed_chunked(%{state | buffer: state.buffer <> bytes})
  end

  defp step(%__MODULE__{phase: :complete} = state, _bytes) do
    # Codec is finished and not keep-alive; further input is the caller's
    # responsibility (e.g. discard or close).
    {:more, state}
  end

  # --- chunked decoder (parsing-only; emits raw byte chunks for forwarding) ---

  defp feed_chunked(%__MODULE__{chunked_state: :awaiting_size, buffer: buffer} = state) do
    case extract_line(buffer) do
      {:ok, line, rest} ->
        size_part =
          line
          |> String.trim_trailing("\r\n")
          |> String.split(";", parts: 2)
          |> List.first()

        case Integer.parse(size_part || "", 16) do
          {0, _} ->
            # Last-chunk; transition to trailers
            new_state = %{state | chunked_state: :awaiting_trailers, buffer: rest}
            feed_chunked(new_state)

          {n, _} when n > 0 ->
            # Emit the size line as a body_chunk so the forwarder writes
            # it verbatim to upstream (preserving chunk framing per FR-002).
            new_state = %{
              state
              | chunked_state: :reading_chunk,
                chunk_remaining: n,
                buffer: rest
            }

            # TODO(T044): InspectionBuffer is fed the *decoded* chunk bodies,
            # not the framing — the forwarder reconstructs decoded bytes
            # by stripping size lines + CRLF terminators.
            {:body_chunk, line, new_state}

          _ ->
            {:error, :invalid_chunk_size, state}
        end

      :more ->
        {:more, state}
    end
  end

  defp feed_chunked(%__MODULE__{chunked_state: :reading_chunk, buffer: buffer} = state) do
    rem = state.chunk_remaining

    cond do
      byte_size(buffer) == 0 ->
        {:more, state}

      byte_size(buffer) >= rem + 2 ->
        # Have full chunk bytes + trailing CRLF
        <<body::binary-size(rem), "\r\n", rest::binary>> = buffer

        new_state = %{
          state
          | chunked_state: :awaiting_size,
            chunk_remaining: 0,
            buffer: rest,
            bytes_consumed: state.bytes_consumed + rem + 2
        }

        # Emit body + the CRLF so the forwarder writes verbatim
        # TODO(T044): feed only `body` (without CRLF) to InspectionBuffer
        {:body_chunk, body <> "\r\n", new_state}

      byte_size(buffer) >= rem ->
        # Have all chunk body bytes but not the trailing CRLF yet
        {:more, state}

      true ->
        # Partial chunk body — emit what we have, defer remaining
        avail = byte_size(buffer)

        new_state = %{
          state
          | chunk_remaining: rem - avail,
            buffer: <<>>,
            bytes_consumed: state.bytes_consumed + avail
        }

        {:body_chunk, buffer, new_state}
    end
  end

  defp feed_chunked(%__MODULE__{chunked_state: :awaiting_trailers, buffer: buffer} = state) do
    case collect_trailer_block(buffer, <<>>) do
      {:ok, trailers, rest} ->
        new_state = %{
          state
          | chunked_state: :done,
            buffer: rest,
            phase: :complete,
            bytes_consumed: state.bytes_consumed + byte_size(trailers)
        }

        {:trailers, trailers, new_state}

      :more ->
        {:more, state}
    end
  end

  # --- helpers ---

  defp framing_to_phase(:no_body), do: :no_body
  defp framing_to_phase({:length, _}), do: :length_body
  defp framing_to_phase(:chunked), do: :chunked_body

  defp framing_length({:length, n}), do: n
  defp framing_length(_), do: 0

  defp compute_keep_alive(%{http_version: {1, 1}, connection_tokens: tokens}) do
    not Enum.member?(tokens, :close)
  end

  defp compute_keep_alive(%{http_version: {1, 0}, connection_tokens: tokens}) do
    Enum.member?(tokens, :"keep-alive")
  end

  defp compute_keep_alive(_), do: true

  defp build_public_request(parsed, keep_alive?) do
    parsed
    |> Map.put(:target, parsed.path)
    |> Map.put(:version, parsed.http_version)
    |> Map.put(:method, normalize_method_string(parsed.method))
    |> Map.put(:method_atom, parsed.method)
    |> Map.put(:keep_alive?, keep_alive?)
    |> Map.put(:keep_alive, keep_alive?)
  end

  defp normalize_method_string(method) when is_atom(method), do: Atom.to_string(method)
  defp normalize_method_string(method) when is_binary(method), do: method

  defp done_summary(state) do
    %{
      bytes_consumed: state.bytes_consumed,
      keep_alive?: state.keep_alive?,
      pipelined_buffer: state.buffer
    }
  end

  defp reset_for_next_request(state) do
    # If keep-alive and there are pipelined bytes, set up a fresh parser
    # with the leftover. Otherwise leave the codec in :complete.
    if state.keep_alive? do
      %__MODULE__{
        parser: Http1RequestParser.new(),
        phase: :parsing,
        bytes_consumed: state.bytes_consumed,
        buffer: <<>>
      }
      |> then(fn fresh ->
        if state.buffer == <<>>, do: fresh, else: feed_carry(fresh, state.buffer)
      end)
    else
      %{state | phase: :complete}
    end
  end

  # When pipelined bytes exist after a request completes, immediately
  # feed them into a fresh parser so the next feed/2 call surfaces the
  # next :request event without further input.
  defp feed_carry(fresh_state, bytes) do
    case Http1RequestParser.feed(fresh_state.parser, bytes) do
      {:incomplete, parser} ->
        %{fresh_state | parser: parser}

      {:complete, parsed, rest} ->
        framing = Http1RequestParser.body_framing(parsed)
        keep_alive? = compute_keep_alive(parsed)

        # Preserve pre-parsed request as a pending event the next feed/2
        # call will surface. We do this by stashing it under a special phase.
        %{
          fresh_state
          | phase:
              {:pending_request, build_public_request(parsed, keep_alive?), framing, keep_alive?},
            buffer: rest
        }

      {:error, _reason} ->
        # Defer error to the next explicit feed so callers see it
        # alongside their own input.
        %{fresh_state | buffer: bytes}
    end
  end

  defp extract_line(buffer) do
    case :binary.match(buffer, "\r\n") do
      {pos, 2} ->
        line_size = pos + 2
        <<line::binary-size(line_size), rest::binary>> = buffer
        {:ok, line, rest}

      :nomatch ->
        :more
    end
  end

  # Trailer block ends with an empty CRLF line. Accumulate raw bytes
  # (including the terminating CRLF) for verbatim forwarding (FR-003).
  defp collect_trailer_block(buffer, acc) do
    case extract_line(buffer) do
      {:ok, "\r\n", rest} ->
        {:ok, acc <> "\r\n", rest}

      {:ok, line, rest} ->
        collect_trailer_block(rest, acc <> line)

      :more ->
        :more
    end
  end
end
