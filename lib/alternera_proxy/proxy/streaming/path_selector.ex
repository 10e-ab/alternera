defmodule AlterneraProxy.Proxy.Streaming.PathSelector do
  @moduledoc """
  Decides at protocol-detection time which streaming codec serves an inbound
  connection. A connection no codec can serve comes back as
  `{:refuse, reason}`; the caller refuses it, since there is no other
  forwarding path.

  `decide/1` is a pure function — no I/O. Whether a request body is read
  before matching is not decided here: the codecs ask
  `AlterneraProxy.Testing.BodyMatch` per request.

  Spec: feature 023, FR-030. Contract:
  `specs/023-streaming-proxy/contracts/path-selector.md`.

  ## Decision priority

  Evaluated top-to-bottom; the first match wins:

    1. `inbound_protocol == :h2c_upgrade` → `{:refuse, :h2c_upgrade_deferred}`
       (the H1 codec handles the upgrade itself, through `H2cUpgrade`)
    2. inbound protocol not compatible with `allowed_outbound_protocols`
       → `{:refuse, :protocol_mismatch}`
    3. otherwise → `{:streaming, decision}`

  ## Streaming decision shape

      %{
        codec: :h1 | :h2 | :ws_relay,
        transport: :tcp | :tls
      }

  ## Telemetry

  Emits exactly one `[:alternera_proxy, :path_selector, :decision]` event
  per call with metadata `tenant_id`, `decision`, `reason`, `codec`,
  `entry_point`. On `:refuse` decisions `codec` is `nil`.
  """

  require Logger

  @type inbound_protocol :: :http1 | :http2 | :websocket_upgrade | :h2c_upgrade
  @type transport :: :tcp | :tls
  @type protocol :: :http1 | :https1 | :http2 | :https2

  @type args :: %{
          tenant_id: term(),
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
          transport: transport()
        }

  @type result :: {:streaming, streaming_decision()} | {:refuse, atom()}

  @doc """
  Decide the path for a connection / request given protocol and transport.
  """
  @spec decide(args()) :: result()
  def decide(%{} = args) do
    inbound_protocol = Map.fetch!(args, :inbound_protocol)
    allowed = Map.fetch!(args, :allowed_outbound_protocols)
    transport = Map.fetch!(args, :transport)
    tenant_id = Map.get(args, :tenant_id)

    entry_point = entry_point_for(inbound_protocol, transport)

    result =
      cond do
        inbound_protocol == :h2c_upgrade ->
          {:refuse, :h2c_upgrade_deferred}

        not protocol_compatible?(inbound_protocol, allowed) ->
          {:refuse, :protocol_mismatch}

        true ->
          {:streaming, %{codec: codec_for(inbound_protocol), transport: transport}}
      end

    emit_decision(result, tenant_id, entry_point)
    result
  end

  defp codec_for(:http1), do: :h1
  defp codec_for(:http2), do: :h2
  defp codec_for(:websocket_upgrade), do: :ws_relay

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
  # request. Without the H2 atoms here, H1-in/h2-only-out would come back
  # `:refuse` and be refused before the streaming bridge could engage.
  defp protocol_compatible?(:http1, allowed),
    do: has_any?(allowed, [:http1, :https1, :h2, :h2c, :http2, :https2])

  # WebSocket stays H1-only — there is no WS-over-H2 bridge, so a WS upgrade to
  # an H2-only-outbound tenant must NOT be treated as bridgeable (it is
  # refused rather than handed to a bridge that does not exist).
  defp protocol_compatible?(:websocket_upgrade, allowed), do: has_any?(allowed, [:http1, :https1])

  # H2 inbound is compatible whenever ANY HTTP outbound is allowed — H1 cases
  # are served by the H2→H1 bridge (auto-engaged in `H2HolderCodec.
  # dispatch_to_bridge_or_holder/9` when no H2 outbound is allowed). The
  # holder makes the per-request policy call; PathSelector only blocks
  # when no outbound at all could serve the request.
  defp protocol_compatible?(:http2, allowed),
    do: has_any?(allowed, [:h2, :h2c, :http2, :https2, :http1, :https1])

  defp has_any?(allowed, candidates) when is_list(allowed) do
    Enum.any?(candidates, &(&1 in allowed))
  end

  defp has_any?(_, _), do: false

  ## Dispatcher adapters ----------------------------------------------------

  @doc """
  Dispatcher-shaped wrapper for `decide/1`.

  Answers `{:streaming_forward, entry_point} | :refuse`, the shape the
  dispatch site in `Http2Handler` matches on.

  The `protocol` argument follows the connection-protocol vocabulary of
  protocol detection:

    * `:http1`, `:http1_websocket_upgrade` → `inbound_protocol: :http1`
    * `:tls_alpn_h2` → `inbound_protocol: :http2, transport: :tls`
    * `:http2_prior_knowledge` → `inbound_protocol: :http2, transport: :tcp`
    * `:http1_h2c_upgrade` → `inbound_protocol: :h2c_upgrade` (always
      `:refuse`, via `:h2c_upgrade_deferred`)

  The tenant's allowed outbound protocols are read from its settings. Pass
  `:allowed_outbound_protocols` in `opts` to bypass the lookup (useful for
  tests).
  """
  @spec select(atom(), binary() | nil, keyword()) ::
          :refuse | {:streaming_forward, :h1 | :h2_alpn | :h2_cleartext | :h2_upgrade}
  def select(protocol, tenant_id, opts \\ []) do
    {inbound_protocol, transport, entry_point} = protocol_to_args(protocol)

    allowed = load_allowed_outbound(tenant_id, opts)

    args = %{
      tenant_id: tenant_id,
      allowed_outbound_protocols: allowed,
      inbound_protocol: inbound_protocol,
      transport: transport
    }

    case decide(args) do
      {:streaming, _decision} -> {:streaming_forward, entry_point}
      {:refuse, _reason} -> :refuse
    end
  end

  @doc """
  Like `select/3`, but returns the rich `{:streaming, decision} | :refuse`
  shape so callers can hand the decision to
  `AlterneraProxy.Proxy.Streaming.Forwarder.handle_connection/3`.

  Same setting lookup as `select/3` — this is the streaming-aware
  entry point used by `HttpProxyServer` to route through the Forwarder.
  """
  @spec select_streaming(atom(), binary() | nil, keyword()) ::
          {:streaming, streaming_decision()} | :refuse
  def select_streaming(protocol, tenant_id, opts \\ []) do
    {inbound_protocol, transport, _entry_point} = protocol_to_args(protocol)

    allowed = load_allowed_outbound(tenant_id, opts)

    args = %{
      tenant_id: tenant_id,
      allowed_outbound_protocols: allowed,
      inbound_protocol: inbound_protocol,
      transport: transport
    }

    case decide(args) do
      {:streaming, decision} -> {:streaming, decision}
      {:refuse, _reason} -> :refuse
    end
  end

  defp protocol_to_args(:http1), do: {:http1, :tcp, :h1}
  defp protocol_to_args(:http1_websocket_upgrade), do: {:http1, :tcp, :h1}
  defp protocol_to_args(:http1_h2c_upgrade), do: {:h2c_upgrade, :tcp, :h2_upgrade}
  defp protocol_to_args(:http2_prior_knowledge), do: {:http2, :tcp, :h2_cleartext}
  defp protocol_to_args(:tls_alpn_h2), do: {:http2, :tls, :h2_alpn}

  defp protocol_to_args(unknown) do
    Logger.warning("[PathSelector] Unknown protocol #{inspect(unknown)}, defaulting to HTTP/1.1")

    {:http1, :tcp, :h1}
  end

  defp load_allowed_outbound(tenant_id, opts) do
    case Keyword.fetch(opts, :allowed_outbound_protocols) do
      {:ok, list} -> list
      :error -> safe_setting(tenant_id, :get_allowed_outbound_protocols, [:http1, :https1])
    end
  end

  defp safe_setting(nil, _function, default), do: default

  defp safe_setting(tenant_id, function, default) when is_atom(function) do
    if function_exported?(AlterneraProxy.Settings, function, 1) do
      apply(AlterneraProxy.Settings, function, [tenant_id])
    else
      default
    end
  rescue
    _ -> default
  end

  ## Telemetry --------------------------------------------------------------

  defp emit_decision({:streaming, decision}, tenant_id, entry_point) do
    :telemetry.execute(
      [:alternera_proxy, :path_selector, :decision],
      %{system_time: System.system_time()},
      %{
        tenant_id: tenant_id,
        decision: :streaming,
        reason: nil,
        codec: decision.codec,
        entry_point: entry_point
      }
    )
  end

  defp emit_decision({:refuse, reason}, tenant_id, entry_point) do
    :telemetry.execute(
      [:alternera_proxy, :path_selector, :decision],
      %{system_time: System.system_time()},
      %{
        tenant_id: tenant_id,
        decision: :refuse,
        reason: reason,
        codec: nil,
        entry_point: entry_point
      }
    )
  end
end
