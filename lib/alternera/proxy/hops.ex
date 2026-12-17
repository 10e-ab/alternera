defmodule Alternera.Proxy.Hops do
  @moduledoc """
  The hop count a reverse site's request carries to its upstream, so a site
  whose upstream is the proxy itself is stopped after a few rounds.

  `Alternera.SelfLoopGuard` catches a site upstream that names a loopback
  address and one of the reverse ports. It cannot catch one that names
  the node's own public hostname or address (or a balancer in front of
  it): to the reverse door that request is a new client's. So the reverse
  door writes `Alternera-Hops` on every request it sends to a site's
  upstream, the count it received plus one, and refuses with 508 Loop
  Detected a request that arrives with 8 or more.

  The count is read from the head as it arrived, before any pipeline step
  could change it, and the proxy's value replaces whatever the head holds
  when it goes upstream. A client can only raise its own count, which
  makes its own request refused sooner: sending a lower count, or none,
  is the same as a first hop, and each round through the proxy adds one
  again. Several lines, or a value that is not a number, count as their
  largest number, or 0.
  """

  alias Alternera.HeaderUtils

  @header "alternera-hops"
  @limit 8

  @doc "The header's name, lower case."
  @spec header() :: String.t()
  def header, do: @header

  @doc "The count at which a request is refused."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc """
  The count `headers` (lower-cased names, as a head is parsed or an
  HTTP/2 header list decoded) arrived with: the largest valid value, or 0.
  """
  @spec inbound([{String.t(), String.t()}]) :: non_neg_integer()
  def inbound(headers) when is_list(headers) do
    Enum.reduce(headers, 0, fn
      {name, value}, count when is_binary(name) and is_binary(value) ->
        if HeaderUtils.lower?(name, @header), do: max(count, parse(value)), else: count

      _other, count ->
        count
    end)
  end

  def inbound(_headers), do: 0

  @doc "Whether a request that arrived with `count` is refused (508)."
  @spec loop?(non_neg_integer()) :: boolean()
  def loop?(count), do: count >= @limit

  @doc "The value the proxy writes upstream for a request that arrived with `count`."
  @spec outbound(non_neg_integer()) :: String.t()
  def outbound(count), do: Integer.to_string(min(count, @limit) + 1)

  @doc """
  `headers` (an HTTP/2 or bridge header list) with every line of the
  header replaced by the proxy's one, appended.
  """
  @spec put([{String.t(), String.t()}], non_neg_integer()) :: [{String.t(), String.t()}]
  def put(headers, count) do
    Enum.reject(headers, fn {name, _value} -> HeaderUtils.lower?(name, @header) end) ++
      [{@header, outbound(count)}]
  end

  # Digits only: anything else is no count. A run longer than three digits
  # is at least the limit, read without building the number, so a
  # header-sized run costs no bignum per request.
  defp parse(value) do
    trimmed = String.trim(value)

    cond do
      not digits?(trimmed) -> 0
      byte_size(trimmed) > 3 -> @limit
      true -> min(String.to_integer(trimmed), @limit)
    end
  end

  defp digits?(""), do: false
  defp digits?(value), do: for(<<c <- value>>, reduce: true, do: (ok -> ok and c in ?0..?9))
end
