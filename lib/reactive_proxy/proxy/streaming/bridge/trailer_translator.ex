defmodule ReactiveProxy.Proxy.Streaming.Bridge.TrailerTranslator do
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

  alias ReactiveProxy.Proxy.Streaming.Bridge.HeaderTranslator

  @type trailer_pair :: {String.t(), String.t()}

  @doc """
  Translate H2 trailing HEADERS into H1 chunked trailer headers.
  """
  @spec h2_trailers_to_chunked([trailer_pair()]) :: [trailer_pair()]
  def h2_trailers_to_chunked(h2_trailers) do
    hop_set = HeaderTranslator.compute_hop_set(h2_trailers)

    h2_trailers
    |> Enum.reject(fn {k, _} ->
      lower = String.downcase(k)
      String.starts_with?(lower, ":") or lower in hop_set
    end)
    |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
  end

  @doc """
  Translate H1 chunked trailer headers into H2 trailing HEADERS pairs.
  """
  @spec chunked_trailers_to_h2([trailer_pair()]) :: [trailer_pair()]
  def chunked_trailers_to_h2(h1_trailers) do
    hop_set = HeaderTranslator.compute_hop_set(h1_trailers)

    h1_trailers
    |> Enum.reject(fn {k, _} ->
      lower = String.downcase(k)
      String.starts_with?(lower, ":") or lower in hop_set
    end)
    |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
  end
end
