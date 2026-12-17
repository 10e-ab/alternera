defmodule Alternera.Proxy.UpstreamFailure do
  @moduledoc """
  Shared classification and description of upstream dial/handshake
  failures, so every forwarding path (H1 pool, H2 holder, H2→H1 bridge,
  WebSocket upgrade) tells the client, the `http_exchanges` row, and the
  `certificate_errors` monitor the SAME, real reason — instead of a
  generic "Bad Gateway"/"upstream_unreachable" while the specific cause
  sits only in the logs.

  Two layers:

    * `classify_tls_error/1` — maps a TLS handshake failure to the
      `certificate_errors.error_type` vocabulary + a human message.
      (Moved from `H1PoolForwarder` so the WebSocket path doesn't have
      to depend on an HTTP forwarder for classification.)
    * `describe/1` / `dial_failure_body/3` — short client-facing
      descriptions for 502 bodies. Unknown reasons intentionally
      collapse to "upstream unreachable" — `inspect/1` of arbitrary
      internal terms must not leak to external clients.
  """

  @type error_type ::
          :unknown_ca
          | :hostname_mismatch
          | :expired
          | :self_signed
          | :unknown

  @doc """
  Classify an upstream-side TLS handshake failure into the error_type
  values stored in `certificate_errors.error_type`. The legacy parse-
  reserialize path uses the same simple-name set (no `alert_*` prefix —
  those are for the client→proxy direction). One classifier keeps the
  vocabulary in sync across the H1 pool, the H2 holder connect path, and
  the WebSocket upgrade path, so monitor filters / alerts work uniformly.
  """
  @spec classify_tls_error(term()) :: {error_type(), String.t()}
  def classify_tls_error({:tls_alert, {:unknown_ca, _}}),
    do: {:unknown_ca, "Certificate signed by unknown authority"}

  def classify_tls_error({:tls_alert, {:bad_certificate, msg}}) do
    msg_str = to_string(msg)

    cond do
      String.contains?(msg_str, "hostname_check_failed") ->
        {:hostname_mismatch, "Certificate does not match the requested hostname"}

      String.contains?(msg_str, "selfsigned_peer") ->
        {:self_signed, "Self-signed certificate rejected"}

      String.contains?(msg_str, "unknown_ca") ->
        {:unknown_ca, "Certificate signed by unknown authority"}

      true ->
        {:unknown, "Bad certificate: #{msg_str}"}
    end
  end

  def classify_tls_error({:tls_alert, {:certificate_expired, _}}),
    do: {:expired, "Certificate has expired"}

  def classify_tls_error({:tls_alert, {:handshake_failure, msg}}) do
    msg_str = to_string(msg)

    cond do
      String.contains?(msg_str, "selfsigned_peer") ->
        {:self_signed, "Self-signed certificate rejected"}

      String.contains?(msg_str, "unknown_ca") ->
        {:unknown_ca, "Certificate signed by unknown authority"}

      true ->
        {:unknown, "TLS handshake failed: #{msg_str}"}
    end
  end

  def classify_tls_error({:tls_alert, alert}),
    do: {:unknown, "TLS alert: #{inspect(alert)}"}

  def classify_tls_error(reason),
    do: {:unknown, "TLS handshake failed: #{inspect(reason)}"}

  @doc """
  Short human description of an upstream connect/transport failure for
  client-facing error bodies. Unwraps the wrapper tuples the connect
  paths produce; unknown shapes collapse to "upstream unreachable"
  rather than leaking `inspect/1` of internal terms to clients.
  """
  @spec describe(term()) :: String.t()
  def describe({:tls_connect_failed, inner}), do: describe(inner)
  def describe({:connect_failed, inner}), do: describe(inner)
  def describe({:pool_acquire, inner}), do: describe(inner)
  def describe({:holder_acquire_failed, inner}), do: describe(inner)

  def describe({:tls_alert, _} = reason) do
    {_type, message} = classify_tls_error(reason)
    "TLS handshake failed - #{message}"
  end

  def describe({:key_exchange_refused, :no_post_quantum_group}),
    do:
      "this proxy's runtime offers no post-quantum key exchange, which the tenant's " <>
        "key exchange policy requires"

  def describe({:key_exchange_refused, _alert}),
    do:
      "the server refused a handshake that offered only a post-quantum key exchange, " <>
        "which the tenant's key exchange policy requires"

  def describe({:tls_version_refused, _alert}),
    do: "the server cannot use TLS 1.3, which the tenant's minimum TLS version requires"

  def describe(:econnrefused), do: "connection refused"
  def describe(:nxdomain), do: "DNS name not found"
  def describe(:etimedout), do: "connection timed out"
  def describe(:timeout), do: "connection timed out"
  def describe(:connect_timeout), do: "connection timed out"
  def describe(:ehostunreach), do: "host unreachable"
  def describe(:enetunreach), do: "network unreachable"
  def describe(:econnreset), do: "connection reset by upstream"
  def describe(:closed), do: "connection closed by upstream"
  def describe(:tls_closed), do: "connection closed by upstream"
  def describe(:settings_timeout), do: "HTTP/2 SETTINGS exchange timed out"
  # F14: reachable, but it speaks HTTP/1.1 only; the 502 must not call it
  # unreachable. Cached or fresh, the same words.
  def describe(:h2c_answered_http1),
    do: "upstream answered the HTTP/2 cleartext (h2c) preface with HTTP/1.1"

  def describe({:alpn_no_h2_cached, :h2c_answered_http1}),
    do: describe(:h2c_answered_http1)

  # SsrfProtection blocks hosts it cannot resolve (fail-closed), but the
  # client-facing reason must be the DNS failure, not the block that follows
  def describe({:ssrf_blocked, :dns_resolution_failed}), do: "DNS resolution failed"
  def describe({:ssrf_blocked, _}), do: "request blocked by SSRF protection"

  def describe({:tls_verification_failed, _}),
    do: "tenant TLS verification configuration unavailable"

  def describe({:tls_opts_unavailable, _}),
    do: "tenant TLS verification configuration unavailable"

  def describe(_reason), do: "upstream unreachable"

  @doc """
  Client-facing 502 body for a failed upstream dial. TLS handshake
  failures carry the classified certificate reason; transport failures
  carry the `describe/1` phrase. Callers record the SAME string into the
  exchange row so the monitor matches the wire.
  """
  @spec dial_failure_body(String.t(), :inet.port_number() | integer(), term()) :: String.t()
  def dial_failure_body(host, port, reason) do
    case unwrap(reason) do
      {:tls_alert, _} = alert ->
        {_type, message} = classify_tls_error(alert)
        "TLS handshake failed for #{host}:#{port} - #{message}"

      {kind, _alert} = reason when kind in [:key_exchange_refused, :tls_version_refused] ->
        "TLS handshake failed for #{host}:#{port} - #{describe(reason)}"

      # F14: the connect succeeded and the origin answered; it speaks only
      # HTTP/1.1. "Connect failed" would name the wrong step.
      reason when reason in [:h2c_answered_http1, {:alpn_no_h2_cached, :h2c_answered_http1}] ->
        "Upstream #{host}:#{port} speaks HTTP/1.1 only - #{describe(reason)}"

      other ->
        "Upstream connect failed for #{host}:#{port} - #{describe(other)}"
    end
  end

  defp unwrap({:tls_connect_failed, inner}), do: unwrap(inner)
  defp unwrap({:connect_failed, inner}), do: unwrap(inner)
  defp unwrap({:pool_acquire, inner}), do: unwrap(inner)
  defp unwrap({:holder_acquire_failed, inner}), do: unwrap(inner)
  defp unwrap(reason), do: reason
end
