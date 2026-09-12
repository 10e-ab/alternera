defmodule ReactiveProxy.Proxy.Streaming.RetryPolicy do
  @moduledoc """
  Which requests the HTTP/1.1 forwarder may re-send after the upstream
  failed to answer them: the tenant's `retry_policy`, or a routing rule's
  `retry_policy` override for the requests it matches.

  A policy names a method set (RFC 9110 §9.2):

  * `:disabled` — nothing is re-sent.
  * `:safe` — safe methods only: GET, HEAD, OPTIONS, TRACE.
  * `:idempotent` — the safe methods plus PUT and DELETE.
  * `:all_methods` — every method, POST and PATCH included.

  The policy is one of two conditions. The other, which no policy relaxes,
  is that no request body was forwarded: the proxy streams bodies and does
  not buffer them, so a request whose body already went upstream cannot be
  repeated. `:all_methods` therefore re-sends a bodyless POST and never a
  POST with a body.

  Only a request the upstream *received* is subject to the policy: the
  timeout or transport error on the response head after the request was
  sent. Re-dialling when the first write to a pooled keep-alive socket
  fails is not a retry in this sense, since the upstream never saw the
  request, and it happens under every policy.
  """

  @type t :: :disabled | :safe | :idempotent | :all_methods

  @policies [:disabled, :safe, :idempotent, :all_methods]

  @safe_methods ~w(GET HEAD OPTIONS TRACE)
  @idempotent_methods @safe_methods ++ ~w(PUT DELETE)

  @doc "The four policies, in order of how much they allow."
  @spec policies() :: [t()]
  def policies, do: @policies

  @doc """
  Whether `policy` lets a request with `method` be re-sent. The method is
  compared as sent; HTTP methods are case-sensitive, and the forwarder
  only ever passes an upper-case token here.
  """
  @spec permits?(t(), String.t()) :: boolean()
  def permits?(:disabled, _method), do: false
  def permits?(:safe, method), do: method in @safe_methods
  def permits?(:idempotent, method), do: method in @idempotent_methods
  def permits?(:all_methods, _method), do: true
end
