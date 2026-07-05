defmodule ReactiveProxy.Proxy.Streaming.PathSelector do
  @moduledoc """
  Decides at protocol-detection time whether an inbound connection (and
  its requests) flows through the streaming path or the legacy
  parse-and-reserialize path.

  Pure function — no I/O. Reads tenant flags off the supplied args map;
  callers (`HttpProxyServer`, eventually) populate them from
  `ReactiveProxy.Settings.TenantFlags.lookup/1` plus tenant settings.

  Spec: feature 023, FR-030. Contract:
  `specs/023-streaming-proxy/contracts/path-selector.md`.

  ## Decision priority

  Evaluated top-to-bottom; the first match wins:

    1. `inbound_protocol == :h2c_upgrade` → `{:legacy, :h2c_upgrade_deferred}`
    2. inbound protocol not compatible with `allowed_outbound_protocols`
       → `{:legacy, :protocol_mismatch}`
    3. otherwise → `{:streaming, decision}`

  ## Streaming decision shape

      %{
        codec: :h1 | :h2 | :ws_relay,
        transport: :tcp | :tls,
        inspection_buffer: :allocate | :skip,
        inspection_cap_bytes: pos_integer | nil
      }

  ## Telemetry

  Emits exactly one `[:reactive_proxy, :path_selector, :decision]` event
  per call with metadata `tenant_id`, `decision`, `reason`, `codec`,
  `entry_point`, `inspection_buffer`. On `:legacy` decisions `codec` and
  `inspection_buffer` are `nil`.
  """

  require Logger

  @type tenant_flags :: %{
          body_inspection_required: boolean(),
          body_inspect_max_bytes: pos_integer()
        }

  @type inbound_protocol :: :http1 | :http2 | :websocket_upgrade | :h2c_upgrade
  @type transport :: :tcp | :tls
  @type protocol :: :http1 | :https1 | :http2 | :https2

  @type args :: %{
          tenant_id: term(),
          tenant_flags: tenant_flags(),
          allowed_outbound_protocols: [protocol()],
          inbound_protocol: inbound_protocol(),
          transport: transport()
        }

  @type entry_point ::
          :h1_plain
          | :h1_tls
          | :h2_alpn
          | :h2c_prior_knowledge
          | :ws_upgrade
          | :h2c_upgrade

  @type streaming_decision :: %{
          codec: :h1 | :h2 | :ws_relay,
          transport: transport(),
          inspection_buffer: :allocate | :skip,
          inspection_cap_bytes: pos_integer() | nil
        }

  @type result :: {:streaming, streaming_decision()} | {:legacy, atom()}

  @doc """
  Decide the path for a connection / request given protocol, transport,
  and tenant flags.
  """
  @spec decide(args()) :: result()
  def decide(%{} = args) do
    flags = Map.fetch!(args, :tenant_flags)
    inbound_protocol = Map.fetch!(args, :inbound_protocol)
    allowed = Map.fetch!(args, :allowed_outbound_protocols)
    transport = Map.fetch!(args, :transport)
    tenant_id = Map.get(args, :tenant_id)

    entry_point = entry_point_for(inbound_protocol, transport)

    result =
      cond do
        inbound_protocol == :h2c_upgrade ->
          {:legacy, :h2c_upgrade_deferred}

        not protocol_compatible?(inbound_protocol, allowed) ->
          {:legacy, :protocol_mismatch}

        true ->
          {:streaming, build_streaming_decision(inbound_protocol, transport, flags)}
      end

    emit_decision(result, tenant_id, entry_point)
    result
  end

  defp build_streaming_decision(inbound_protocol, transport, flags) do
    inspection? = Map.get(flags, :body_inspection_required, false)
    cap = Map.get(flags, :body_inspect_max_bytes)

    %{
      codec: codec_for(inbound_protocol),
      transport: transport,
      inspection_buffer: if(inspection?, do: :allocate, else: :skip),
      inspection_cap_bytes: if(inspection?, do: cap, else: nil)
    }
  end

  defp codec_for(:http1), do: :h1
  defp codec_for(:http2), do: :h2
  defp codec_for(:websocket_upgrade), do: :ws_relay
  # Unreachable today: `decide/1` short-circuits `:h2c_upgrade` to
  # `{:legacy, :h2c_upgrade_deferred}` before `build_streaming_decision/3`
  # runs — the upgrade is parsed on the H1 path and handed to `H2cUpgrade`,
  # which starts an `H2HolderCodec` directly. Kept (with its
  # `protocol_compatible?` sibling below) as the contract for a future
  # fully-streaming-native h2c entry point.
  defp codec_for(:h2c_upgrade), do: :h2

  defp entry_point_for(:http1, :tcp), do: :h1_plain
  defp entry_point_for(:http1, :tls), do: :h1_tls
  defp entry_point_for(:http2, :tls), do: :h2_alpn
  defp entry_point_for(:http2, :tcp), do: :h2c_prior_knowledge
  defp entry_point_for(:websocket_upgrade, _), do: :ws_upgrade
  defp entry_point_for(:h2c_upgrade, _), do: :h2c_upgrade

  # The tenant's `allowed_outbound_protocols` uses the vocabulary:
  #   :http1 / :https1  — HTTP/1.1 plaintext / TLS
  #   :h2c   / :h2      — HTTP/2 cleartext / TLS
  # (Plus :http2 / :https2 in some older fixtures.) Accept both.
  # H1 inbound is compatible whenever ANY HTTP outbound is allowed — H2-only
  # cases are served by the H1→H2 bridge (auto-engaged in `H1PoolForwarder`
  # when `h1_outbound_disallowed?` makes `bridge_required?` true). This mirrors
  # the `:http2` clause below: the forwarder makes the per-request bridge/policy
  # call, and PathSelector only blocks when no outbound at all could serve the
  # request. Without the H2 atoms here, H1-in/h2-only-out short-circuits to
  # legacy parse-reserialize before the (already-built) streaming bridge can
  # engage — the documented "auto-engage, no flag required" path
  # (`docs/CANARY_024_BRIDGING.md`) would be unreachable for that subcase.
  defp protocol_compatible?(:http1, allowed),
    do: has_any?(allowed, [:http1, :https1, :h2, :h2c, :http2, :https2])

  # WebSocket stays H1-only — there is no WS-over-H2 bridge, so a WS upgrade to
  # an H2-only-outbound tenant must NOT be treated as bridgeable (it falls
  # through to legacy / refusal rather than a non-existent bridge).
  defp protocol_compatible?(:websocket_upgrade, allowed), do: has_any?(allowed, [:http1, :https1])

  # H2 inbound is compatible whenever ANY HTTP outbound is allowed — H1 cases
  # are served by the H2→H1 bridge (auto-engaged in `H2HolderCodec.
  # dispatch_to_bridge_or_holder/9` when no H2 outbound is allowed). The
  # holder makes the per-request policy call; PathSelector only blocks
  # when no outbound at all could serve the request.
  defp protocol_compatible?(:http2, allowed),
    do: has_any?(allowed, [:h2, :h2c, :http2, :https2, :http1, :https1])

  defp protocol_compatible?(:h2c_upgrade, allowed),
    do: has_any?(allowed, [:h2, :h2c, :http2, :https2, :http1, :https1])

  defp protocol_compatible?(_other, _allowed), do: false

  defp has_any?(allowed, candidates) when is_list(allowed) do
    Enum.any?(candidates, &(&1 in allowed))
  end

  defp has_any?(_, _), do: false

  ## Legacy-compatible adapter ---------------------------------------------

  @doc """
  Dispatcher-shaped wrapper for `decide/1`.

  Used during T044's incremental wiring so existing dispatch sites in
  `HttpProxyServer` and `Http2Handler` can switch over without changing
  their match-shape. Translates between the legacy
  `{:streaming_forward, entry_point} | :parse_reserialize` shape and this
  module's `{:streaming, decision} | {:legacy, reason}` result.

  The `protocol` argument follows the legacy connection-protocol vocabulary
  used by the old `ReactiveProxy.Proxy.PathSelector`:

    * `:http1`, `:http1_websocket_upgrade` → `inbound_protocol: :http1`
    * `:tls_alpn_h2` → `inbound_protocol: :http2, transport: :tls`
    * `:http2_prior_knowledge` → `inbound_protocol: :http2, transport: :tcp`
    * `:http1_h2c_upgrade` → `inbound_protocol: :h2c_upgrade` (always
      legacy via `:h2c_upgrade_deferred`)

  Tenant flags are loaded from the tenant settings and the
  `TenantFlags` ETS cache. Pass `:opts` with explicit overrides to bypass
  the lookup (useful for tests).
  """
  @spec select(atom(), binary() | nil, keyword()) ::
          :parse_reserialize | {:streaming_forward, :h1 | :h2_alpn | :h2_cleartext | :h2_upgrade}
  def select(protocol, tenant_id, opts \\ []) do
    {inbound_protocol, transport, legacy_entry_point} = legacy_protocol_to_args(protocol)

    flags = legacy_load_flags(tenant_id, opts)
    allowed = legacy_load_allowed_outbound(tenant_id, opts)

    args = %{
      tenant_id: tenant_id,
      tenant_flags: flags,
      allowed_outbound_protocols: allowed,
      inbound_protocol: inbound_protocol,
      transport: transport
    }

    case decide(args) do
      {:streaming, _decision} -> {:streaming_forward, legacy_entry_point}
      {:legacy, _reason} -> :parse_reserialize
    end
  end

  @doc """
  Like `select/3`, but returns the rich `{:streaming, decision} | :legacy`
  shape so callers can hand the decision to
  `ReactiveProxy.Proxy.Streaming.Forwarder.handle_connection/3`.

  Same flag/setting lookup as `select/3` — this is the streaming-aware
  entry point used by `HttpProxyServer` to route through the Forwarder.
  """
  @spec select_streaming(atom(), binary() | nil, keyword()) ::
          {:streaming, streaming_decision()} | :legacy
  def select_streaming(protocol, tenant_id, opts \\ []) do
    {inbound_protocol, transport, _legacy_entry_point} = legacy_protocol_to_args(protocol)

    flags = legacy_load_flags(tenant_id, opts)
    allowed = legacy_load_allowed_outbound(tenant_id, opts)

    args = %{
      tenant_id: tenant_id,
      tenant_flags: flags,
      allowed_outbound_protocols: allowed,
      inbound_protocol: inbound_protocol,
      transport: transport
    }

    case decide(args) do
      {:streaming, decision} -> {:streaming, decision}
      {:legacy, _reason} -> :legacy
    end
  end

  defp legacy_protocol_to_args(:http1), do: {:http1, :tcp, :h1}
  defp legacy_protocol_to_args(:http1_websocket_upgrade), do: {:http1, :tcp, :h1}
  defp legacy_protocol_to_args(:http1_h2c_upgrade), do: {:h2c_upgrade, :tcp, :h2_upgrade}
  defp legacy_protocol_to_args(:http2_prior_knowledge), do: {:http2, :tcp, :h2_cleartext}
  defp legacy_protocol_to_args(:tls_alpn_h2), do: {:http2, :tls, :h2_alpn}

  defp legacy_protocol_to_args(unknown) do
    Logger.warning("[PathSelector] Unknown protocol #{inspect(unknown)}, defaulting to HTTP/1.1")

    {:http1, :tcp, :h1}
  end

  defp legacy_load_flags(nil, _opts) do
    # No tenant context — only the streaming-derived inspection flags apply.
    %{
      body_inspection_required: false,
      body_inspect_max_bytes: 1_048_576
    }
  end

  defp legacy_load_flags(tenant_id, _opts) do
    settings = safe_get_settings(tenant_id)

    %{
      body_inspection_required: Map.get(settings, :body_inspection_required, false),
      body_inspect_max_bytes: Map.get(settings, :body_inspect_max_bytes, 1_048_576)
    }
  end

  defp safe_get_settings(nil), do: %{}

  defp safe_get_settings(tenant_id) when is_binary(tenant_id) do
    if function_exported?(ReactiveProxy.SettingsCache, :get_settings, 1) do
      ReactiveProxy.SettingsCache.get_settings(tenant_id)
    else
      %{}
    end
  rescue
    e ->
      Logger.warning(
        "[PathSelector] settings lookup failed for tenant #{inspect(tenant_id)}, " <>
          "falling back to defaults (body inspection disabled): #{inspect(e)}"
      )

      %{}
  end

  defp legacy_load_allowed_outbound(tenant_id, opts) do
    case Keyword.fetch(opts, :allowed_outbound_protocols) do
      {:ok, list} -> list
      :error -> safe_setting(tenant_id, :get_allowed_outbound_protocols, [:http1, :https1])
    end
  end

  defp safe_setting(nil, _function, default), do: default

  defp safe_setting(tenant_id, function, default) when is_atom(function) do
    if function_exported?(ReactiveProxy.Settings, function, 1) do
      apply(ReactiveProxy.Settings, function, [tenant_id])
    else
      default
    end
  rescue
    _ -> default
  end

  ## Telemetry --------------------------------------------------------------

  defp emit_decision({:streaming, decision}, tenant_id, entry_point) do
    :telemetry.execute(
      [:reactive_proxy, :path_selector, :decision],
      %{system_time: System.system_time()},
      %{
        tenant_id: tenant_id,
        decision: :streaming,
        reason: nil,
        codec: decision.codec,
        entry_point: entry_point,
        inspection_buffer: decision.inspection_buffer
      }
    )
  end

  defp emit_decision({:legacy, reason}, tenant_id, entry_point) do
    :telemetry.execute(
      [:reactive_proxy, :path_selector, :decision],
      %{system_time: System.system_time()},
      %{
        tenant_id: tenant_id,
        decision: :legacy,
        reason: reason,
        codec: nil,
        entry_point: entry_point,
        inspection_buffer: nil
      }
    )
  end
end
