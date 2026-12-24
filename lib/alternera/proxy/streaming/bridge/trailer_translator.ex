defmodule Alternera.Proxy.Streaming.Bridge.TrailerTranslator do
  @moduledoc """
  Bidirectional trailer translation between H2 trailing HEADERS and H1
  chunked trailing headers. Pure functions, no I/O.

  Hop-by-hop headers (RFC 7230 §6.1) are dropped on the boundary in both
  directions, matching `HeaderTranslator`'s semantics. Pseudo-headers (names
  starting with `:`) are also dropped: RFC 7540 §8.1.3 forbids them in trailing
  HEADERS, so a buggy/adversarial upstream emitting e.g. `:status` in a trailer
  must not surface as a literal `":status"` H1 trailer line. Names are
  lowercased on the H2 side per HPACK convention.

  See `specs/024-streaming-bridging/contracts/h2-to-h1-translator.md`.
  """

  alias Alternera.Proxy.Streaming.Bridge.HeaderTranslator

  @type trailer_pair :: {String.t(), String.t()}

  # RFC 7230 §4.1.2: message framing, routing, request-modifier, authentication,
  # and payload-processing fields MUST NOT be generated in a trailer. The
  # framing pair (`content-length` / `transfer-encoding`) is the security-
  # critical case: serialized into the H1 chunked trailer block (or a trailing
  # H2 HEADERS frame) it lets a lenient downstream re-derive framing from the
  # trailer and desync — a response-splitting / request-smuggling variant. We
  # strip the set in BOTH directions. (`transfer-encoding`/`te`/`trailer` are
  # also caught by the hop-by-hop drop; listed here as the explicit single
  # source of truth.)
  # Lives in `H1Grammar` so the H1 -> H1 refusal and this strip set cannot
  # drift. The two answers differ on purpose: here we are rewriting the trailer
  # section into the other protocol and can drop a field; H1 -> H1 replays raw
  # bytes and therefore refuses instead.
  @forbidden_trailer_fields Alternera.Proxy.Streaming.H1Grammar.forbidden_trailer_fields()

  @doc """
  Translate H2 trailing HEADERS into H1 chunked trailer headers.
  """
  @spec h2_trailers_to_chunked([trailer_pair()]) :: [trailer_pair()]
  def h2_trailers_to_chunked(h2_trailers) do
    hop_set = HeaderTranslator.compute_hop_set(h2_trailers)

    h2_trailers
    # Also drop any pair with CR/LF/NUL in name or value: serialize/1 emits
    # these verbatim as `[k, ": ", v, "\r\n"]`, so an upstream value containing
    # `\r\n` would inject an extra line into the H1 chunked trailer block.
    # An upstream's HTTP/2 trailers enter here as its HPACK block spelled
    # them (a client's passed `HeaderTranslator.validate_trailers/1`): each
    # name is lower-cased once, for the checks and for the pair that leaves.
    |> Enum.flat_map(fn {k, v} ->
      lower = Alternera.HeaderUtils.entering_name(k)

      if String.starts_with?(lower, ":") or lower in hop_set or
           lower in @forbidden_trailer_fields or
           HeaderTranslator.forbidden_octet?(k) or HeaderTranslator.forbidden_octet?(v),
         do: [],
         else: [{lower, v}]
    end)
  end

  @doc """
  Translate H1 chunked trailer headers into H2 trailing HEADERS pairs.
  """
  @spec chunked_trailers_to_h2([trailer_pair()]) :: [trailer_pair()]
  def chunked_trailers_to_h2(h1_trailers) do
    hop_set = HeaderTranslator.compute_hop_set(h1_trailers)

    h1_trailers
    # Also reject CR/LF/NUL before the values reach HPACK on the H2 side
    # (RFC 9113 §8.2.1); a strict upstream would GOAWAY(PROTOCOL_ERROR) the
    # shared holder.
    # The names are `H1ChunkedDecoder`'s, lower-cased where the trailer
    # section was parsed: taken as they are.
    |> Enum.reject(fn {k, v} ->
      String.starts_with?(k, ":") or k in hop_set or
        k in @forbidden_trailer_fields or
        HeaderTranslator.forbidden_octet?(k) or HeaderTranslator.forbidden_octet?(v)
    end)
  end
end
