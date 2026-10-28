defmodule AlterneraProxy.Proxy.ProxyHelpers do
  @moduledoc """
  Shared low-level proxy utilities used by both `HttpProxyServer` (front door)
  and `Proxy.Connect` (CONNECT/MITM ingress): socket I/O, error responses and
  body formatting, client-IP/peername resolution, inbound/outbound timeout
  config, tenant-slot release, host-ignore policy, and the shutdown flag.

  Extracted from `HttpProxyServer` (feature 024, Stage 3) as a pure refactor —
  zero behavior change. The shutdown flag intentionally references
  `HttpProxyServer`'s namespace so the existing setters/readers stay consistent.
  Tenant-slot release defers to `ConnectionAdmission`, which owns slot ownership
  in ETS keyed by the handler pid.
  """
  require Logger
  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Proxy.ConnectionAdmission
  alias AlterneraProxy.Proxy.ConnectionRecorder
  alias AlterneraProxy.Proxy.ConnectionTracker
  alias AlterneraProxy.Proxy.HTTPError
  alias AlterneraProxy.Proxy.LingeringClose
  alias AlterneraProxy.Proxy.UpstreamFailure
  alias AlterneraProxy.Settings

  # Helper to get inbound timeout configuration (client -> proxy)
  # Precedence: :inbound (env var overrides) -> :proxy_defaults (config.exs)
  def get_inbound_timeout(key, default) do
    inbound_config = Application.get_env(:alternera_proxy, :inbound, [])
    proxy_defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])
    # Map inbound keys to proxy_defaults keys (prefixed with inbound_)
    defaults_key = :"inbound_#{key}"

    Keyword.get(inbound_config, key, Keyword.get(proxy_defaults, defaults_key, default))
  end

  def send_to_socket(socket, data) when is_port(socket) do
    :gen_tcp.send(socket, data)
  end

  def send_to_socket(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    :ssl.send(socket, data)
  end

  def close_socket(socket) when is_port(socket) do
    release_tenant_slot_if_claimed()
    :gen_tcp.close(socket)
  end

  def close_socket(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    release_tenant_slot_if_claimed()
    :ssl.close(socket)
  end

  # `close_socket/1` after a refusal at the head that may have left the
  # request body unread: half-close and drain before the close, so the client
  # still writing its body reads the refusal instead of a reset
  # (`LingeringClose`). These refusals come before any authentication, and a
  # malformed head is cheap to send on purpose, so the drain takes 1 MiB here
  # rather than the 16 MiB a codec close allows.
  @head_refusal_drain_bytes 1024 * 1024

  def lingering_close_socket(socket) do
    release_tenant_slot_if_claimed()
    _ = LingeringClose.close(socket, max_bytes: @head_refusal_drain_bytes)
    :ok
  end

  # Close socket and record inbound connection close if inbound_id is known
  def close_connection(socket, inbound_id, reason, stats \\ %{})

  def close_connection(socket, nil, _reason, _stats), do: close_socket(socket)

  def close_connection(socket, inbound_id, reason, stats) do
    ConnectionRecorder.record_inbound_close(inbound_id, reason, stats)
    close_socket(socket)
  end

  def auth_method_to_string(nil), do: nil
  def auth_method_to_string("unknown"), do: nil
  def auth_method_to_string(method) when is_atom(method), do: Atom.to_string(method)
  def auth_method_to_string(method) when is_binary(method), do: method

  def release_tenant_slot_if_claimed do
    # Slot ownership lives in ConnectionAdmission's ETS, keyed by this handler
    # pid — release whatever this process holds (no-op if it holds nothing).
    ConnectionAdmission.release_all_tenant_slots()
  end

  # Returns true if HttpProxyServer.terminate/2 has been entered. Used by
  # HTTP/1.1 and HTTPS keep-alive loops to bail out before reading the next
  # request from a persistent connection during graceful shutdown.
  def shutting_down? do
    :persistent_term.get({AlterneraProxy.Proxy.HttpProxyServer, :shutting_down}, false)
  end

  @draining_key {AlterneraProxy.Proxy.HttpProxyServer, :draining}

  @doc """
  Marks this node as draining: `GET /up` starts answering 503 so the load
  balancer takes it out of rotation, while the node **keeps accepting and
  serving normally**.

  Deliberately NOT the same flag as `shutting_down?/0`. That one makes
  keep-alive loops bail before their next request, which is right when the
  listener is already closing and wrong here — a preemptive drain wants the
  node to behave exactly as before to everything already connected, and to
  everything the LB has not stopped sending yet. The only thing that changes
  is the answer an LB health check gets.

  Operator flow: drain -> watch `ConnectionTracker.count/0` fall -> SIGTERM
  (the shutdown drain handles whatever is left). Undo with `stop_draining/0`.

  Reachable over RPC on a running node:

      :rpc.call(:"alternera_proxy@host", AlterneraProxy.Proxy.HttpProxyServer,
                :start_draining, [])
  """
  def start_draining do
    already = draining?()
    :persistent_term.put(@draining_key, true)

    unless already do
      Logger.warning(
        "[proxy-drain] node marked DRAINING — /up now answers 503; still accepting and serving " <>
          "(#{ConnectionTracker.count()} active connections)"
      )

      :telemetry.execute(
        [:alternera_proxy, :drain, :start],
        %{system_time: System.system_time()},
        %{}
      )
    end

    :ok
  end

  @doc """
  Clears the preemptive drain flag, putting the node back in the rotation.

  Has no effect on `shutting_down?/0` — a node already in `terminate/2` stays
  out of rotation regardless.
  """
  def stop_draining do
    if draining?() do
      :persistent_term.put(@draining_key, false)
      Logger.warning("[proxy-drain] drain cleared — /up answers 200 again")

      :telemetry.execute(
        [:alternera_proxy, :drain, :stop],
        %{system_time: System.system_time()},
        %{}
      )
    end

    :ok
  end

  @doc "True while a preemptive drain is in effect (see `start_draining/0`)."
  def draining? do
    :persistent_term.get(@draining_key, false)
  end

  @doc """
  Clears a drain flag left over from a previous run of the application in
  this VM.

  `Application.prep_stop/1` sets the flag on every stop and `:persistent_term`
  outlives the application, so without this an in-VM restart
  (`Application.stop/1` + `start/1` from a console, any hot-restart tooling)
  would come back permanently out of the LB rotation with a healthy listener
  and — because `start_draining/0` only logs the transition — no log line
  saying why. Same reason `HttpProxyServer.init/1` resets `:shutting_down`.
  """
  def reset_draining_on_boot do
    :persistent_term.put(@draining_key, false)
    :ok
  end

  def get_socket_peername_port(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    case :ssl.peername(socket) do
      {:ok, {_ip, port}} -> {port, :ok}
      _ -> {nil, :error}
    end
  end

  def get_socket_peername_port(socket) when is_port(socket) do
    case :inet.peername(socket) do
      {:ok, {_ip, port}} -> {port, :ok}
      _ -> {nil, :error}
    end
  end

  # Get peername from either TCP or SSL socket
  def get_socket_peername(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    :ssl.peername(socket)
  end

  def get_socket_peername(socket) do
    :inet.peername(socket)
  end

  def send_error_response(socket, status_code, status_text) do
    send_error_response(socket, status_code, status_text, %{})
  end

  # New function with headers support
  def send_error_response(socket, status_code, status_text, headers) do
    send_error_response(socket, status_code, status_text, headers, nil)
  end

  # Full function with error details
  def send_error_response(socket, status_code, status_text, headers, error_reason) do
    # Send detailed error body for client and server errors that we handle
    detailed_error_codes = [400, 413, 414, 431, 408, 502, 504, 507]

    if error_reason && status_code in detailed_error_codes do
      # Format error body based on Accept header
      {content_type, format} = determine_error_content_type(headers)
      body = format_error_body(status_code, status_text, error_reason, format)
      body_size = byte_size(body)

      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Type: #{content_type}; charset=utf-8\r\n" <>
          "Content-Length: #{body_size}\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n" <>
          body

      send_to_socket(socket, response)
    else
      # No error details or unsupported code, send empty response
      response =
        "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
          "Content-Length: 0\r\n" <>
          "Connection: keep-alive\r\n" <>
          "\r\n"

      send_to_socket(socket, response)
    end
  end

  def get_client_ip(socket) do
    case get_socket_peername(socket) do
      {:ok, {ip, _port}} ->
        ip |> :inet.ntoa() |> to_string()

      {:error, _reason} ->
        "unknown"
    end
  end

  def get_status_text(101), do: "Switching Protocols"
  def get_status_text(200), do: "OK"
  def get_status_text(201), do: "Created"
  def get_status_text(202), do: "Accepted"
  def get_status_text(204), do: "No Content"
  def get_status_text(301), do: "Moved Permanently"
  def get_status_text(302), do: "Found"
  def get_status_text(303), do: "See Other"
  def get_status_text(304), do: "Not Modified"
  def get_status_text(307), do: "Temporary Redirect"
  def get_status_text(308), do: "Permanent Redirect"
  def get_status_text(400), do: "Bad Request"
  def get_status_text(401), do: "Unauthorized"
  def get_status_text(403), do: "Forbidden"
  def get_status_text(404), do: "Not Found"
  def get_status_text(408), do: "Request Timeout"
  def get_status_text(413), do: "Payload Too Large"
  def get_status_text(414), do: "URI Too Long"
  def get_status_text(429), do: "Too Many Requests"
  def get_status_text(431), do: "Request Header Fields Too Large"
  def get_status_text(500), do: "Internal Server Error"
  def get_status_text(502), do: "Bad Gateway"
  def get_status_text(503), do: "Service Unavailable"
  def get_status_text(504), do: "Gateway Timeout"
  def get_status_text(507), do: "Insufficient Storage"
  def get_status_text(_), do: "Unknown"

  # When tenant_id is nil, don't ignore (can't check settings without tenant)
  def should_ignore_host?(_host, nil), do: false

  def should_ignore_host?(host, tenant_id) when is_binary(host) do
    # Get recording mode and host lists from cache for the specific tenant (no database query!)
    recording_mode = Settings.get_recording_mode(tenant_id)

    result =
      case recording_mode do
        :record_selected ->
          # In record_selected mode: ignore (passthrough) everything EXCEPT recorded_hosts
          recorded_hosts = Settings.get_recorded_hosts(tenant_id)

          Logger.debug(
            "Checking if #{host} should be recorded for tenant #{inspect(tenant_id)} (record_selected mode). Recorded hosts: #{inspect(recorded_hosts)}"
          )

          not host_in_list?(host, recorded_hosts)

        _ ->
          # Default :record_all mode: record everything EXCEPT ignored_hosts
          ignored_hosts = Settings.get_ignored_hosts(tenant_id)

          Logger.debug(
            "Checking if #{host} should be ignored for tenant #{inspect(tenant_id)} (record_all mode). Ignored hosts: #{inspect(ignored_hosts)}"
          )

          host_in_list?(host, ignored_hosts)
      end

    Logger.debug("Host #{host} should be ignored (passthrough): #{result}")
    result
  end

  def should_ignore_host?(_, _), do: false

  @list_tiers [:exact, :suffix]

  @doc """
  Whether `host` matches any entry of a tenant host list: the ignored and
  recorded hosts, and the large-payload file-storage domains
  (`BodyStorage`). One implementation for all three, so the lists cannot
  drift apart. Matching is `HostPattern.match?/3`.

  `host` may carry a port (`api.example.com:443`, `[::1]:8443`). Both
  sides are compared lowercased, without a trailing dot. An entry is one of
  the two tiers a host list accepts (`HostPattern.validate/2` with
  `tiers: [:exact, :suffix]`, enforced on the tenant):

    * an exact host — `example.com` matches `example.com` and nothing
      else, not even `www.example.com`;
    * a wildcard `*.example.com` — every host below `example.com` at any
      depth, never `example.com` itself, and never a host that merely ends
      in the same letters (`forms.com` is not below `ms.com`).

  Either may name a port (`example.com:8443`), and then matches only a
  host that carries that port. Covering a domain and everything below it
  takes both entries, which is what the "Passthrough *.<domain>" actions write.
  An entry of any other tier (a glob such as `api-*.ms.com`, a regex, `*`)
  or one that does not parse matches nothing and is logged.
  """
  @spec host_in_list?(String.t() | nil, [String.t()] | nil) :: boolean()
  def host_in_list?(host, entries) when is_binary(host) and is_list(entries) do
    case HostPattern.split_host(host) do
      {nil, _port} ->
        false

      {normalized, port} ->
        Enum.any?(entries, &list_entry_matches?(&1, normalized, port))
    end
  end

  def host_in_list?(_host, _entries), do: false

  @doc """
  Whether one host-list entry matches `host` with request `port` (`nil`
  when unknown; a port the host carries is used then): `host_in_list?/2`
  for a single entry, the rule each entry of the list is held to. An
  entry outside the list tiers (`[:exact, :suffix]`) matches nothing.
  """
  @spec host_list_entry_match?(term(), String.t() | nil, pos_integer() | nil) :: boolean()
  def host_list_entry_match?(entry, host, port \\ nil) do
    case HostPattern.split_host(host) do
      {nil, _host_port} -> false
      {normalized, host_port} -> list_entry_matches?(entry, normalized, port || host_port)
    end
  end

  defp list_entry_matches?(entry, host, port) when is_binary(entry) do
    with {:ok, parsed} <- HostPattern.parse(entry),
         :ok <- HostPattern.validate(parsed, tiers: @list_tiers) do
      HostPattern.match_normalized?(parsed, host, port)
    else
      {:error, reason} ->
        HostPattern.report_unusable(
          "Tenant host-list entry",
          entry,
          "is not a host or *.domain (#{reason}); it matches nothing"
        )

        false
    end
  end

  defp list_entry_matches?(entry, _host, _port) do
    HostPattern.report_unusable(
      "Tenant host-list entry",
      entry,
      "is not a string; it matches nothing"
    )

    false
  end

  def get_header_value(headers, header_name) do
    header_name_lower = String.downcase(header_name)

    case Enum.find(headers, fn {key, _value} ->
           String.downcase(key) == header_name_lower
         end) do
      {_key, values} when is_list(values) -> List.first(values)
      {_key, value} -> value
      nil -> nil
    end
  end

  def format_error_reason(%HTTPError{reason: {:invalid_request_target, uri}}) do
    """
    Malformed URI - The request URI contains invalid or unencoded characters.

    URI: #{uri}

    Common issues:
    - Special characters like ^, [, ], {, }, |, \, `, and spaces must be URL-encoded
    - Use %5E for ^, %20 for space, etc.
    - Ensure query parameters are properly encoded
    """
  end

  def format_error_reason(%HTTPError{reason: {:request_uri_too_long, details}}) do
    """
    URI Too Long - The request URI exceeds the maximum allowed length.

    Maximum URI length: 8192 characters

    Consider:
    - Moving parameters to the request body (use POST instead of GET)
    - Shortening or removing unnecessary query parameters
    - Breaking the request into multiple smaller requests

    Details: #{inspect(details)}
    """
  end

  def format_error_reason(%HTTPError{reason: {:header_too_large, details}}) do
    """
    Request Header Fields Too Large - The request headers exceed the maximum allowed size.

    Maximum header size: 8KB per header, 32KB total

    Common causes:
    - Too many cookies being sent
    - Extremely long authorization tokens
    - Custom headers with excessive data

    Consider:
    - Reducing the number of headers
    - Shortening header values
    - Moving data to the request body

    Details: #{inspect(details)}
    """
  end

  def format_error_reason(%HTTPError{reason: {:invalid_header, details}}) do
    """
    Invalid Header Format - The request contains malformed header fields.

    Common issues:
    - Header names containing invalid characters
    - Missing colon separator
    - Control characters in header values

    Details: #{inspect(details)}
    """
  end

  def format_error_reason(%HTTPError{reason: reason}),
    do: "HTTP protocol error - #{inspect(reason)}"

  def format_error_reason(%RuntimeError{message: message}) when is_binary(message) do
    cond do
      String.contains?(message, "Finch was unable to provide a connection") ->
        "Connection pool exhausted - Too many concurrent requests"

      String.contains?(message, "timeout") ->
        "Request timeout - The upstream server took too long to respond"

      true ->
        "Server error - #{String.slice(message, 0, 100)}"
    end
  end

  def format_error_reason({:error, :body_too_large}) do
    """
    Payload Too Large - The request body exceeds the maximum allowed size.

    Maximum body size: 100MB

    Consider:
    - Compressing the request data
    - Splitting into multiple smaller requests
    - Using chunked transfer encoding
    - Uploading large files separately
    """
  end

  def format_error_reason({:error, :storage_failed}) do
    """
    Insufficient Storage - The proxy server cannot store the request/response data.

    This may be due to:
    - Disk space limitations
    - File system permissions
    - Storage quota exceeded

    Please contact the proxy administrator if this persists.
    """
  end

  def format_error_reason(:econnrefused),
    do: "Connection refused - The upstream server is not accepting connections"

  def format_error_reason(:timeout),
    do: "Request timeout - The upstream server took too long to respond"

  def format_error_reason(:nxdomain),
    do: "DNS resolution failed - Could not resolve the upstream server hostname"

  def format_error_reason(:ehostunreach),
    do: "Host unreachable - Cannot reach the upstream server"

  def format_error_reason(:closed),
    do: "Connection closed - The upstream server closed the connection unexpectedly"

  def format_error_reason(:enotconn),
    do: "Not connected - The connection to the upstream server was lost"

  def format_error_reason({:timeout, _}),
    do: "Request timeout - The upstream server took too long to respond"

  # A TLS handshake failure carries the concrete certificate reason. Without
  # this clause the alert tuple fell through to the catch-all and every real
  # TLS failure rendered as "An unexpected error occurred", hiding an expired
  # cert, a hostname mismatch and an unknown CA behind one useless string.
  # `UpstreamFailure` owns the classification; it also unwraps the dial
  # wrappers, so a reason that arrives still wrapped is described too.
  def format_error_reason({:tls_alert, _} = reason), do: UpstreamFailure.describe(reason)

  def format_error_reason({:tls_connect_failed, _} = reason),
    do: UpstreamFailure.describe(reason)

  def format_error_reason({:connect_failed, _} = reason), do: UpstreamFailure.describe(reason)

  def format_error_reason(reason) when is_atom(reason), do: "Network error - #{reason}"
  def format_error_reason(reason) when is_binary(reason), do: "Error - #{reason}"

  def format_error_reason(_reason),
    do: "An unexpected error occurred while connecting to the upstream server"

  def determine_error_content_type(headers) when is_map(headers) do
    accept_header = Map.get(headers, "Accept") || Map.get(headers, "accept") || "text/plain"
    determine_error_content_type_from_string(accept_header)
  end

  def determine_error_content_type(headers) when is_list(headers) do
    accept_header = get_header_value(headers, "Accept") || "text/plain"
    determine_error_content_type_from_string(accept_header)
  end

  def determine_error_content_type(_), do: {"text/plain", :text}

  def determine_error_content_type_from_string(accept_header) do
    cond do
      String.contains?(accept_header, "application/json") -> {"application/json", :json}
      String.contains?(accept_header, "application/xml") -> {"application/xml", :xml}
      String.contains?(accept_header, "text/xml") -> {"text/xml", :xml}
      String.contains?(accept_header, "text/plain") -> {"text/plain", :text}
      true -> {"text/plain", :text}
    end
  end

  def format_error_body(status_code, status_text, error_reason, format) do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
    formatted_reason = format_error_reason(error_reason)

    # Build canonical JSON structure first
    base_error = %{
      error: status_text,
      message: "The proxy server encountered an error while processing your request",
      status: status_code,
      timestamp: timestamp
    }

    # Add structured details for specific error types
    error_data =
      case error_reason do
        %HTTPError{reason: {:invalid_request_target, uri}} ->
          Map.merge(base_error, %{
            reason: "Malformed URI - The request URI contains invalid or unencoded characters",
            details: %{
              uri: uri,
              hint: "Special characters must be URL-encoded (e.g., ^ as %5E, space as %20)"
            }
          })

        %HTTPError{reason: {:request_uri_too_long, _}} ->
          Map.merge(base_error, %{
            reason: "URI Too Long",
            details: %{
              max_length: 8192,
              hint: "Move parameters to request body or shorten the URI"
            }
          })

        %HTTPError{reason: {:header_too_large, _}} ->
          Map.merge(base_error, %{
            reason: "Request Header Fields Too Large",
            details: %{
              max_header_size: "8KB per header, 32KB total",
              hint: "Reduce header size or number of headers"
            }
          })

        {:error, :body_too_large} ->
          Map.merge(base_error, %{
            reason: "Payload Too Large",
            details: %{
              max_size: "100MB",
              hint: "Compress or split the request into smaller chunks"
            }
          })

        _ ->
          Map.put(base_error, :reason, formatted_reason)
      end

    # Transform canonical structure to requested format
    case format do
      :json ->
        Jason.encode!(error_data)

      :xml ->
        error_to_xml(error_data)

      _ ->
        error_to_text(error_data)
    end
  end

  def error_to_xml(error_data) do
    details_xml =
      case Map.get(error_data, :details) do
        nil ->
          ""

        details ->
          details_items =
            Enum.map(details, fn {k, v} ->
              "    <#{k}>#{escape_xml(to_string(v))}</#{k}>"
            end)

          if Enum.any?(details_items) do
            "\n  <details>\n#{Enum.join(details_items, "\n")}\n  </details>"
          else
            ""
          end
      end

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <error>
      <title>#{escape_xml(error_data.error)}</title>
      <message>#{escape_xml(error_data.message)}</message>
      <status>#{error_data.status}</status>
      <reason>#{escape_xml(error_data.reason)}</reason>
      <timestamp>#{error_data.timestamp}</timestamp>#{details_xml}
    </error>
    """
  end

  def error_to_text(error_data) do
    # Build text representation with optional details
    details_text =
      case Map.get(error_data, :details) do
        nil ->
          ""

        details when details == %{} ->
          ""

        details ->
          hint = Map.get(details, :hint)

          if hint do
            "\nHint: #{hint}"
          else
            ""
          end
      end

    """
    #{error_data.error}

    #{error_data.message}

    #{error_data.reason}#{details_text}
    Time: #{error_data.timestamp}
    """
  end

  def escape_xml(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
