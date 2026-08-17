defmodule ReactiveProxy.Proxy.Streaming.Http1Head do
  @moduledoc """
  The HTTP/1.x request-head grammar shared by every component that has to
  decide "can these bytes ever become a servable request?".

  Two callers must agree byte-for-byte or the proxy misbehaves:

    * `H1PoolForwarder` — the path that actually serves the head.
    * `HttpProxyServer.peek_request_headers/1` — the auth peek that runs
      BEFORE dispatch to find `proxy-authorization`.

  When the peek is stricter than the forwarder it refuses heads the proxy
  would happily serve; when it is more lenient it holds heads the forwarder
  would reject. Feature 030 (D15) hit the second form, and the first fix
  kept the two in step by copying the forwarder's private helpers. Copies
  drift, so the grammar lives here instead and parity is by construction —
  the same reason rule matching shares `ConditionEvaluator`.
  """

  @doc """
  True when the first line is COMPLETE and can never begin a servable
  request, so waiting for more bytes is pointless.

  Two ways that happens:

    * The line is terminated by a bare LF. Head reading everywhere in this
      stack splits on `\\r\\n\\r\\n`, so an LF-only head never completes no
      matter how many bytes arrive — RFC 9112 permits a recipient to accept
      bare LF, this stack does not, and pretending otherwise leaves the
      client waiting out the whole head deadline for a 400 it could have
      had immediately.
    * The line carries no `HTTP/x.y` version token (an HTTP/0.9-shaped
      request). `:erlang.decode_packet` accepts `GET /x\\r\\n` as HTTP/0.9
      and then waits forever for headers that the client will never send.
  """
  @spec malformed_first_line?(binary()) :: boolean()
  def malformed_first_line?(buffer) do
    case first_line_terminator(buffer) do
      :incomplete -> false
      :lf -> true
      {:crlf, pos} -> not http_versioned_request_line?(binary_part(buffer, 0, pos))
    end
  end

  @doc """
  Split a head's header block into `{downcased_key, value}` pairs.

  Deliberately lenient: a line without a colon is DROPPED rather than
  fatal, because that is what the serving path does. Keys are downcased so
  callers can look up `"proxy-authorization"` regardless of client casing.
  """
  @spec parse_headers(binary()) :: [{binary(), binary()}]
  def parse_headers(bin), do: bin |> header_lines() |> parse_header_lines()

  @doc """
  The non-empty lines of a header block.

  Exposed separately so a caller that needs to know how many lines the
  client actually sent — a header-count limit, say — can count them
  BEFORE `parse_header_lines/1` drops the colon-less ones.
  """
  @spec header_lines(binary()) :: [binary()]
  def header_lines(bin), do: String.split(bin, "\r\n", trim: true)

  @doc """
  Parse already-split header lines. See `parse_headers/1`.
  """
  @spec parse_header_lines([binary()]) :: [{binary(), binary()}]
  def parse_header_lines(lines) do
    Enum.flat_map(lines, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] -> [{String.downcase(String.trim(k)), String.trim(v)}]
        _ -> []
      end
    end)
  end

  @doc """
  True when the request line carries an `HTTP/x.y` version token.
  """
  @spec http_versioned_request_line?(binary()) :: boolean()
  def http_versioned_request_line?(line) do
    case String.split(line, " ", parts: 3) do
      [_method, _target, "HTTP/" <> _] -> true
      _ -> false
    end
  end

  # Locate the end of the first line by the first LF, then classify how it
  # was terminated. Matching on LF (not CRLF) is what lets the bare-LF case
  # be recognised at all: searching for "\r\n" in an LF-only head simply
  # never matches, which is exactly how such heads used to reach the head
  # deadline.
  defp first_line_terminator(buffer) do
    case :binary.match(buffer, "\n") do
      :nomatch -> :incomplete
      {0, 1} -> :lf
      {pos, 1} -> if binary_part(buffer, pos - 1, 1) == "\r", do: {:crlf, pos - 1}, else: :lf
    end
  end
end
