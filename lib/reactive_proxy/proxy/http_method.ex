defmodule ReactiveProxy.Proxy.HttpMethod do
  @moduledoc """
  Safe HTTP-method string → atom conversion. Whitelisted to prevent
  atom-table exhaustion from malicious input. Lifted out of the
  (now-deleted) `MintPoolHttpClient`.
  """

  @known_methods %{
    "GET" => :GET,
    "HEAD" => :HEAD,
    "POST" => :POST,
    "PUT" => :PUT,
    "DELETE" => :DELETE,
    "CONNECT" => :CONNECT,
    "OPTIONS" => :OPTIONS,
    "TRACE" => :TRACE,
    "PATCH" => :PATCH
  }

  @spec method_to_atom(String.t() | atom()) :: atom()
  def method_to_atom(method) when is_atom(method), do: method

  def method_to_atom(method) when is_binary(method) do
    Map.get(@known_methods, String.upcase(method), :UNKNOWN)
  end
end
