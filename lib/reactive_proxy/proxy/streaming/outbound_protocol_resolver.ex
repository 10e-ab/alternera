defmodule ReactiveProxy.Proxy.Streaming.OutboundProtocolResolver do
  @moduledoc """
  Resolve the upstream protocol for a `(tenant_id, host, port, scheme)` target.

  Strategy: consult the tenant-keyed `ProtocolCache`; on cold miss, attempt
  the preferred protocol; on protocol-mismatch failure, retry the alternative
  (if allowed); populate the cache after success. Used by every streaming
  codec at upstream-connect time.

  Contract: `specs/024-streaming-bridging/contracts/outbound-protocol-resolver.md`.
  Implements FR-007, FR-008, FR-009, FR-010 from `specs/024-streaming-bridging/spec.md`.
  """

  require Logger

  alias ReactiveProxy.Proxy.ProtocolCache
  alias ReactiveProxy.Proxy.Streaming.H2Connector

  @type protocol :: :http1 | :https1 | :h2c | :h2

  @type source :: :cache_hit | :cache_miss_attempt | :cache_miss_retry

  @type resolve_result ::
          {:ok, protocol(), source()}
          | {:error, :no_allowed_protocol | :all_attempts_failed}

  @telemetry_event [:reactive_proxy, :streaming, :outbound_protocol, :resolved]

  @spec resolve(String.t(), :http | :https, String.t(), non_neg_integer(), keyword()) ::
          resolve_result()
  def resolve(tenant_id, scheme, host, port, opts)
      when is_binary(tenant_id) and scheme in [:http, :https] and is_binary(host) and
             is_integer(port) and port > 0 do
    case validate_and_intersect(scheme, opts) do
      {:error, :no_allowed_protocol} = err ->
        err

      {:ok, allowed_for_scheme} ->
        case lookup_cache(tenant_id, scheme, host, port, allowed_for_scheme) do
          {:ok, protocol} ->
            emit(tenant_id, host, port, scheme, protocol, :cache_hit)
            {:ok, protocol, :cache_hit}

          :miss ->
            attempt_and_retry(tenant_id, scheme, host, port, allowed_for_scheme, opts)
        end
    end
  end

  ## ── validation ──────────────────────────────────────────────────────────

  defp validate_and_intersect(scheme, opts) do
    allowed = Keyword.get(opts, :allowed_outbound_protocols_set, MapSet.new())

    scheme_valid =
      case scheme do
        :http -> MapSet.new([:http1, :h2c])
        :https -> MapSet.new([:https1, :h2])
      end

    intersected = MapSet.intersection(allowed, scheme_valid)

    if MapSet.size(intersected) == 0 do
      {:error, :no_allowed_protocol}
    else
      {:ok, intersected}
    end
  end

  ## ── cache lookup ────────────────────────────────────────────────────────

  defp lookup_cache(tenant_id, scheme, host, port, allowed_for_scheme) do
    key = {tenant_id, host, port, scheme}

    case :ets.lookup(:http_protocol_cache, key) do
      [{^key, {short_proto, _detected_at, expires_at, _source}}] ->
        now = System.monotonic_time(:millisecond)

        if is_integer(expires_at) and now >= expires_at do
          :miss
        else
          full = full_protocol(scheme, short_proto)

          if MapSet.member?(allowed_for_scheme, full) do
            {:ok, full}
          else
            # Cached observation no longer permitted by tenant policy — re-probe.
            :miss
          end
        end

      [] ->
        :miss
    end
  end

  ## ── attempt + retry ─────────────────────────────────────────────────────

  defp attempt_and_retry(tenant_id, scheme, host, port, allowed_for_scheme, opts) do
    {preferred, other} = attempt_order(scheme, allowed_for_scheme, opts)

    case try_attempt(preferred, host, port, scheme, opts) do
      :ok ->
        finalize_success(tenant_id, scheme, host, port, preferred, :cache_miss_attempt)

      {:error, reason} ->
        Logger.debug(
          "[OutboundProtocolResolver] first attempt failed: tenant=#{tenant_id} target=#{host}:#{port} preferred=#{preferred} reason=#{inspect(reason)}"
        )

        retry_or_fail(tenant_id, scheme, host, port, other, opts)
    end
  end

  defp retry_or_fail(_tenant_id, _scheme, _host, _port, nil, _opts) do
    {:error, :all_attempts_failed}
  end

  defp retry_or_fail(tenant_id, scheme, host, port, alt, opts) do
    case try_attempt(alt, host, port, scheme, opts) do
      :ok ->
        finalize_success(tenant_id, scheme, host, port, alt, :cache_miss_retry)

      {:error, reason} ->
        Logger.debug(
          "[OutboundProtocolResolver] retry failed: tenant=#{tenant_id} target=#{host}:#{port} alt=#{alt} reason=#{inspect(reason)}"
        )

        {:error, :all_attempts_failed}
    end
  end

  defp finalize_success(tenant_id, scheme, host, port, protocol, source) do
    ProtocolCache.store_protocol(
      tenant_id,
      scheme,
      host,
      port,
      short_protocol(protocol),
      :detected
    )

    emit(tenant_id, host, port, scheme, protocol, source)
    {:ok, protocol, source}
  end

  ## ── attempt-order derivation ────────────────────────────────────────────

  defp attempt_order(scheme, allowed_for_scheme, opts) do
    preference = Keyword.get(opts, :outbound_protocol_preference, :auto)
    preferred_full = preferred_full_protocol(scheme, preference)

    # If the literal preference is not in the allowed set for this scheme,
    # pick whatever IS allowed as the preferred. The other slot then mirrors.
    {first, second} =
      if MapSet.member?(allowed_for_scheme, preferred_full) do
        {preferred_full, sibling_for_scheme(scheme, preferred_full)}
      else
        # preferred not allowed — swap
        sibling = sibling_for_scheme(scheme, preferred_full)
        {sibling, preferred_full}
      end

    other =
      cond do
        second == first -> nil
        not MapSet.member?(allowed_for_scheme, second) -> nil
        true -> second
      end

    {first, other}
  end

  defp preferred_full_protocol(scheme, :http1), do: full_protocol(scheme, :http1)
  defp preferred_full_protocol(scheme, :http2), do: full_protocol(scheme, :http2)

  defp preferred_full_protocol(:https, :auto), do: :h2
  defp preferred_full_protocol(:http, :auto), do: :http1

  defp sibling_for_scheme(:http, :http1), do: :h2c
  defp sibling_for_scheme(:http, :h2c), do: :http1
  defp sibling_for_scheme(:https, :https1), do: :h2
  defp sibling_for_scheme(:https, :h2), do: :https1

  ## ── attempt execution ───────────────────────────────────────────────────

  # Returns :ok if the upstream confirmed the requested protocol, {:error, reason} otherwise.
  # Sockets opened here are closed immediately — this is a probe, not a reusable handle.
  defp try_attempt(:h2, host, port, :https, opts), do: probe_h2(host, port, :https, opts)
  defp try_attempt(:h2c, host, port, :http, opts), do: probe_h2(host, port, :http, opts)
  defp try_attempt(:https1, host, port, :https, opts), do: probe_h1(host, port, :https, opts)
  defp try_attempt(:http1, host, port, :http, opts), do: probe_h1(host, port, :http, opts)

  defp probe_h2(host, port, scheme, opts) do
    connector_opts = [
      connect_timeout_ms: Keyword.get(opts, :connect_timeout_ms, 5_000)
    ]

    case H2Connector.open(host, port, scheme, connector_opts) do
      {:ok, socket, _peer_settings} ->
        close_socket(scheme, socket)
        :ok

      {:error, _} = err ->
        err
    end
  end

  defp probe_h1(host, port, scheme, opts) do
    timeout = Keyword.get(opts, :connect_timeout_ms, 5_000)
    host_cl = String.to_charlist(host)

    case scheme do
      :http ->
        case :gen_tcp.connect(host_cl, port, [:binary, active: false, packet: :raw], timeout) do
          {:ok, socket} ->
            :gen_tcp.close(socket)
            :ok

          {:error, _} = err ->
            err
        end

      :https ->
        tls_opts = [
          verify: :verify_none,
          alpn_advertised_protocols: ["http/1.1"],
          server_name_indication: host_cl
        ]

        case :ssl.connect(host_cl, port, tls_opts, timeout) do
          {:ok, socket} ->
            case :ssl.negotiated_protocol(socket) do
              {:ok, "http/1.1"} ->
                :ssl.close(socket)
                :ok

              {:error, :protocol_not_negotiated} ->
                # Server didn't engage ALPN; treat as h1-capable.
                :ssl.close(socket)
                :ok

              {:ok, other} ->
                :ssl.close(socket)
                {:error, {:alpn_negotiated_other, other}}

              {:error, reason} ->
                :ssl.close(socket)
                {:error, reason}
            end

          {:error, _} = err ->
            err
        end
    end
  end

  defp close_socket(:https, socket), do: _ = :ssl.close(socket)
  defp close_socket(:http, socket), do: _ = :gen_tcp.close(socket)

  ## ── protocol atom plumbing ──────────────────────────────────────────────

  defp full_protocol(:http, :http1), do: :http1
  defp full_protocol(:http, :http2), do: :h2c
  defp full_protocol(:https, :http1), do: :https1
  defp full_protocol(:https, :http2), do: :h2

  defp short_protocol(:http1), do: :http1
  defp short_protocol(:https1), do: :http1
  defp short_protocol(:h2c), do: :http2
  defp short_protocol(:h2), do: :http2

  ## ── telemetry ───────────────────────────────────────────────────────────

  defp emit(tenant_id, host, port, scheme, protocol, source) do
    :telemetry.execute(
      @telemetry_event,
      %{system_time: System.system_time()},
      %{
        tenant_id: tenant_id,
        host: host,
        port: port,
        scheme: scheme,
        protocol: protocol,
        source: source
      }
    )
  end
end
