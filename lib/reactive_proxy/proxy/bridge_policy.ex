defmodule ReactiveProxy.Proxy.BridgePolicy do
  @moduledoc """
  Pure-function policy gate for cross-protocol exchanges.

  Decides whether a given `(inbound_protocol, outbound_protocol, tenant_settings)`
  combination represents a permitted exchange. No I/O, no side effects beyond
  returning a result (and a `Logger.warning` on refusal). Used by all streaming
  codecs at upstream-connect time; also called from legacy `MintPoolHttpClient`
  during the 024 migration window.

  Logic was lifted verbatim from `mint_pool_http_client.ex` lines 711–841 in
  the pre-024 codebase. The 024 cleanup (Phase E) deletes the legacy caller;
  this module persists as the single source of truth.

  See `specs/024-streaming-bridging/contracts/bridge-policy.md` for the contract.
  """

  require Logger

  @type bridge_key ::
          :http1_http1
          | :https1_https1
          | :http1_h2c
          | :https1_h2
          | :h2c_http1
          | :h2_https1
          | :h2c_h2c
          | :h2_h2
          | :unknown_bridge

  @type outbound_protocol :: :http1 | :https1 | :h2c | :h2

  @type inbound_protocol_str :: String.t()

  @type policy_mode :: :any | :same_only | :upgrade_only | :explicit

  @doc "Map scheme + protocol version to outbound protocol atom."
  @spec outbound_protocol_atom(:http | :https, :http1 | :http2) :: outbound_protocol()
  def outbound_protocol_atom(:http, :http1), do: :http1
  def outbound_protocol_atom(:https, :http1), do: :https1
  def outbound_protocol_atom(:http, :http2), do: :h2c
  def outbound_protocol_atom(:https, :http2), do: :h2

  @doc """
  Check outbound protocol against the tenant's allowed set, then evaluate
  the bridge policy.
  """
  @spec check_outbound_policy(outbound_protocol(), keyword(), String.t()) ::
          :ok | {:error, :protocol_not_allowed | :bridge_not_allowed}
  def check_outbound_policy(outbound_protocol, opts, tenant_id) do
    allowed_set = Keyword.get(opts, :allowed_outbound_protocols_set)

    # Defense-in-depth: a nil allowed-set means a caller forgot to inject the
    # tenant's outbound-protocol restrictions, which would silently bypass this
    # security control. All production callers (H1PoolForwarder, H2HolderCodec)
    # inject the set from tenant settings, so this should never fire — log at
    # WARNING (not debug) so an accidental bypass from a new call site is
    # visible in the default log stream rather than hidden.
    if allowed_set == nil do
      Logger.warning(
        "Protocol policy bypass: no allowed_outbound_protocols_set in opts (tenant=#{tenant_id})"
      )

      :ok
    else
      case check_outbound_allowed(outbound_protocol, allowed_set, tenant_id) do
        :ok -> check_bridge_policy(outbound_protocol, opts, tenant_id)
        error -> error
      end
    end
  end

  defp check_outbound_allowed(outbound_protocol, allowed_set, tenant_id) do
    if MapSet.member?(allowed_set, outbound_protocol) do
      :ok
    else
      Logger.warning(
        "Outbound protocol not allowed: tenant=#{tenant_id} protocol=#{outbound_protocol} allowed=#{inspect(MapSet.to_list(allowed_set))}"
      )

      {:error, :protocol_not_allowed}
    end
  end

  @doc """
  Evaluate the per-tenant bridge policy against the (inbound, outbound) pair.

  Mode `:any` always returns `:ok`. Modes `:same_only`, `:upgrade_only`, and
  `:explicit` resolve `:inbound_protocol` from `opts` (defaulting to `"HTTP/1.1"`
  with a warning if absent) and apply the corresponding rule.
  """
  @spec check_bridge_policy(outbound_protocol(), keyword(), String.t()) ::
          :ok | {:error, :bridge_not_allowed}
  def check_bridge_policy(outbound_protocol, opts, tenant_id) do
    bridging = Keyword.get(opts, :protocol_bridging, :any)

    case bridging do
      :any ->
        :ok

      policy ->
        inbound = resolve_inbound_protocol(opts, tenant_id)
        enforce_bridge_policy(policy, inbound, outbound_protocol, opts, tenant_id)
    end
  end

  defp resolve_inbound_protocol(opts, tenant_id) do
    case Keyword.fetch(opts, :inbound_protocol) do
      {:ok, value} ->
        value

      :error ->
        Logger.warning(
          "Missing :inbound_protocol in opts for bridge policy check (tenant=#{tenant_id}), defaulting to HTTP/1.1"
        )

        "HTTP/1.1"
    end
  end

  defp enforce_bridge_policy(:same_only, inbound, outbound_protocol, _opts, tenant_id) do
    if inbound_protocol_version(inbound) == outbound_protocol_version(outbound_protocol) do
      :ok
    else
      Logger.warning(
        "Protocol bridge not allowed: tenant=#{tenant_id} policy=same_only inbound=#{inbound} outbound=#{outbound_protocol}"
      )

      {:error, :bridge_not_allowed}
    end
  end

  defp enforce_bridge_policy(:upgrade_only, inbound, outbound_protocol, _opts, tenant_id) do
    if inbound_protocol_version(inbound) <= outbound_protocol_version(outbound_protocol) do
      :ok
    else
      Logger.warning(
        "Protocol bridge not allowed: tenant=#{tenant_id} policy=upgrade_only inbound=#{inbound} outbound=#{outbound_protocol} (downgrade rejected)"
      )

      {:error, :bridge_not_allowed}
    end
  end

  defp enforce_bridge_policy(:explicit, inbound, outbound_protocol, opts, tenant_id) do
    bridges = Keyword.get(opts, :allowed_protocol_bridges, [])
    bridge_key = bridge_key(inbound, outbound_protocol)

    if bridge_key in bridges do
      :ok
    else
      Logger.warning(
        "Protocol bridge not allowed: tenant=#{tenant_id} policy=explicit bridge=#{bridge_key} allowed=#{inspect(bridges)}"
      )

      {:error, :bridge_not_allowed}
    end
  end

  @doc "Map inbound protocol string to version number (1 = HTTP/1.x, 2 = HTTP/2)."
  @spec inbound_protocol_version(inbound_protocol_str()) :: 1 | 2
  def inbound_protocol_version("HTTP/1.1"), do: 1
  def inbound_protocol_version("HTTP/2"), do: 2

  def inbound_protocol_version(unknown) do
    Logger.warning("Unknown inbound protocol version: #{inspect(unknown)}, defaulting to 1")
    1
  end

  @doc "Map outbound protocol atom to version number."
  @spec outbound_protocol_version(outbound_protocol()) :: 1 | 2
  def outbound_protocol_version(:http1), do: 1
  def outbound_protocol_version(:https1), do: 1
  def outbound_protocol_version(:h2c), do: 2
  def outbound_protocol_version(:h2), do: 2

  @doc """
  Build bridge key atom from inbound protocol string + outbound protocol atom.

  For TLS context: if outbound is TLS (`:https1` / `:h2`), inbound is TLS too.
  For cleartext context: if outbound is cleartext (`:http1` / `:h2c`), inbound is cleartext.
  """
  @spec bridge_key(inbound_protocol_str(), outbound_protocol()) :: bridge_key()
  def bridge_key("HTTP/1.1", :http1), do: :http1_http1
  def bridge_key("HTTP/1.1", :https1), do: :https1_https1
  def bridge_key("HTTP/1.1", :h2c), do: :http1_h2c
  def bridge_key("HTTP/1.1", :h2), do: :https1_h2
  def bridge_key("HTTP/2", :http1), do: :h2c_http1
  def bridge_key("HTTP/2", :https1), do: :h2_https1
  def bridge_key("HTTP/2", :h2c), do: :h2c_h2c
  def bridge_key("HTTP/2", :h2), do: :h2_h2
  def bridge_key(_, _), do: :unknown_bridge
end
