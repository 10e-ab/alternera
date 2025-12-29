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

  defp format_reason(:timeout), do: "Connection timeout"
  defp format_reason(:nxdomain), do: "DNS resolution failed"
  defp format_reason(:econnrefused), do: "Connection refused"
  defp format_reason(:ehostunreach), do: "Host unreachable"
  defp format_reason(:enotconn), do: "Not connected"
  defp format_reason(:closed), do: "Connection closed"

  defp format_reason({:connection_failed, %Mint.TransportError{reason: reason}}),
    do: "Connection failed: #{format_reason(reason)}"

  defp format_reason({:connection_failed, reason}),
    do: "Connection failed: #{format_reason(reason)}"

  defp format_reason(%Mint.TransportError{reason: reason}),
    do: format_reason(reason)

  defp format_reason(reason) when is_atom(reason), do: "#{reason}"
  defp format_reason(reason), do: inspect(reason)
end
