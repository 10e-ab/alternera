defmodule Alternera.Accounts.CorrelationHeaderName do
  @moduledoc """
  Which header names a tenant may give as its correlation header
  (`correlation_header`, read by `Proxy.CorrelationHeader`): any but those
  that cannot carry one request's id, or whose value must not be copied to a
  searchable column.
  """

  # Credentials, what frames the message or states the hop, and the trace.
  @refused ~w(authorization proxy-authorization cookie set-cookie x-api-key api-key apikey
              x-auth-token x-access-token x-csrf-token x-amz-security-token host connection
              content-length content-type transfer-encoding te trailer upgrade keep-alive
              expect forwarded x-real-ip x-original-url x-original-host x-rewrite-url
              x-request-start traceparent tracestate)

  @refused_prefixes ~w(alternera- x-forwarded-)

  @doc """
  Whether `name`, lower case, may not be the correlation header.

      iex> Alternera.Accounts.CorrelationHeaderName.refused?("cookie")
      true
      iex> Alternera.Accounts.CorrelationHeaderName.refused?("x-correlation-id")
      false
  """
  @spec refused?(String.t()) :: boolean()
  def refused?(name) when is_binary(name),
    do: name in @refused or String.starts_with?(name, @refused_prefixes)
end
