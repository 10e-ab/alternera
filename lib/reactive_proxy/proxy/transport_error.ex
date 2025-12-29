defmodule ReactiveProxy.Proxy.TransportError do
  @moduledoc """
  Represents transport-level errors in proxy operations.

  This replaces Req.TransportError for cleaner error handling.
  """

  defexception [:reason]

  @type t :: %__MODULE__{reason: term()}

  @impl true
  def message(%__MODULE__{reason: reason}) do
    format_reason(reason)
  end

  # Connection/DNS errors
  defp format_reason(:timeout), do: "Connection timeout"
  defp format_reason(:nxdomain), do: "DNS resolution failed"
  defp format_reason(:econnrefused), do: "Connection refused"
  defp format_reason(:ehostunreach), do: "Host unreachable"
  defp format_reason(:enetunreach), do: "Network unreachable"
  defp format_reason(:enotconn), do: "Not connected"
  defp format_reason(:closed), do: "Connection closed"
  defp format_reason(:eaddrnotavail), do: "Address not available"
  defp format_reason(:pool_timeout), do: "Connection pool exhausted"

  # TLS/SSL errors
  defp format_reason({:tls_alert, {:certificate_expired, _}}), do: "SSL certificate expired"
  defp format_reason({:tls_alert, {:certificate_revoked, _}}), do: "SSL certificate revoked"
  defp format_reason({:tls_alert, {:unknown_ca, _}}), do: "SSL certificate from unknown CA"
  defp format_reason({:tls_alert, {:bad_certificate, _}}), do: "Bad SSL certificate"
  defp format_reason({:tls_alert, {:handshake_failure, _}}), do: "SSL handshake failed"
  defp format_reason({:tls_alert, {alert, _}}), do: "SSL error: #{alert}"

  # Wrapped errors - unwrap and format the inner reason directly
  defp format_reason({:connection_failed, %Mint.TransportError{reason: reason}}),
    do: format_reason(reason)

  defp format_reason({:connection_failed, reason}),
    do: format_reason(reason)

  defp format_reason(%Mint.TransportError{reason: reason}),
    do: format_reason(reason)

  # Fallbacks
  defp format_reason(reason) when is_atom(reason), do: "#{reason}"
  defp format_reason(reason), do: inspect(reason)
end
