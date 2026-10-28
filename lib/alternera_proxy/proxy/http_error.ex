defmodule AlterneraProxy.Proxy.HTTPError do
  @moduledoc """
  HTTP protocol error exception.

  A lightweight replacement for Req.HTTPError to eliminate the Req dependency
  from the proxy hot path. Handles common HTTP protocol errors like invalid
  request targets, URI too long, header too large, and invalid headers.
  """

  defexception [:reason]

  @type reason ::
          {:invalid_request_target, binary()}
          | {:request_uri_too_long, binary()}
          | {:header_too_large, binary()}
          | {:invalid_header, binary()}
          | term()

  @type t :: %__MODULE__{reason: reason()}

  @impl true
  def message(%__MODULE__{reason: reason}) do
    format_reason(reason)
  end

  defp format_reason({:invalid_request_target, uri}) do
    "invalid request target: #{inspect(uri)}"
  end

  defp format_reason({:request_uri_too_long, uri}) do
    "request URI too long: #{String.slice(inspect(uri), 0, 100)}..."
  end

  defp format_reason({:header_too_large, header}) do
    "header too large: #{inspect(header)}"
  end

  defp format_reason({:invalid_header, header}) do
    "invalid header: #{inspect(header)}"
  end

  defp format_reason(reason) do
    "HTTP error: #{inspect(reason)}"
  end
end
