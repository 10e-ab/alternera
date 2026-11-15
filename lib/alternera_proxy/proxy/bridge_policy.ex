defmodule AlterneraProxy.Proxy.BridgePolicy do
  @moduledoc """
  Pure-function policy gate for cross-protocol exchanges.

  Decides whether a given `(inbound_protocol, outbound_protocol, tenant_settings)`
  combination represents a permitted exchange. No I/O, no side effects beyond
  returning a result (and a `Logger` line on refusal). This is the single policy
  gate for all streaming codecs (`H1PoolForwarder`, `H2HolderCodec`), evaluated
  at upstream-connect time.

  (The 024 cleanup (Phase E) deleted the legacy `MintPoolHttpClient` from which
  this logic was originally lifted; this module is now the sole source of truth.)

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

  @doc """
  Check outbound protocol against the tenant's allowed set, then evaluate
  the bridge policy.
  """
  @spec check_outbound_policy(outbound_protocol(), keyword(), String.t()) ::
          :ok | {:error, :protocol_not_allowed | :bridge_not_allowed}
  def check_outbound_policy(outbound_protocol, opts, tenant_id) do
    allowed_set = Keyword.get(opts, :allowed_outbound_protocols_set)

    # Defense-in-depth, fail-CLOSED: a nil allowed-set means a caller forgot to
    # inject the tenant's outbound-protocol restrictions. All production callers
    # (H1PoolForwarder, H2HolderCodec) resolve a non-nil set from tenant
    # settings (`Settings.get_allowed_outbound_protocols_set/1` always returns a
    # MapSet), so this should never fire — but the safe default for a security
    # control is to DENY rather than silently grant full protocol access. Log at
    # ERROR so an accidental bypass from a new/refactored call site surfaces in
    # the default log stream.
    if allowed_set == nil do
      Logger.error(
        "Protocol policy bypass prevented: no allowed_outbound_protocols_set in opts " <>
          "(tenant=#{tenant_id}) — denying request"
      )

      {:error, :protocol_not_allowed}
    else
      case check_outbound_allowed(outbound_protocol, allowed_set, tenant_id) do
        :ok -> check_bridge_policy(outbound_protocol, opts, tenant_id)
        error -> error
      end
    end
  end

  @doc """
  The status every door answers a refusal from `check_outbound_policy/3`
  with, a disabled bridge included: 502. The refusal is the tenant's
  configuration of the proxy's upstream side, and nothing the client can
  change in its request gets past it (it does not choose the outbound
  protocol, and a client that could switch HTTP version is told so by
  `bridge_refusal_action: :retry_on_h1` instead), so it is not a 4xx. The
  body (`refusal_body/1`) says which refusal it was.
  """
  @spec refusal_status() :: 502
  def refusal_status, do: 502

  @doc """
  How a refusal is recorded: the proxy refused by policy. A 502 alone would
  be recorded as an unreachable upstream, so every door passes this with it.
  """
  @spec refusal_termination() :: {:proxy_refused, :refused_policy}
  def refusal_termination, do: {:proxy_refused, :refused_policy}

  @doc """
  The body a door answers a refusal from `check_outbound_policy/3` with.
  Every door (the H1 forward server, the H1 pool and the H2 codec) answers
  with these words, so a client and the monitor read one refusal the same
  way whichever door it came through. The reason atom ends the body, so it
  is told apart from an unreachable upstream's 502.
  """
  @spec refusal_body(:protocol_not_allowed | :bridge_not_allowed | :inbound_protocol_not_allowed) ::
          String.t()
  def refusal_body(:protocol_not_allowed),
    do: "Outbound protocol not allowed for this tenant (protocol_not_allowed)"

  def refusal_body(:bridge_not_allowed),
    do: "Protocol bridge not allowed for this tenant (bridge_not_allowed)"

  # Not a `check_outbound_policy/3` refusal: the client spoke a protocol the
  # tenant's `allowed_inbound_protocols` turns off. It is answered 403, not
  # `refusal_status/0`, since the client can connect another way
  # (`ProxyHelpers.refuse_inbound_protocol/1`); the words are kept here with
  # the others so every protocol refusal reads alike.
  def refusal_body(:inbound_protocol_not_allowed),
    do: "Inbound protocol not allowed for this tenant (inbound_protocol_not_allowed)"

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
  `:explicit` resolve `:inbound_protocol` from `opts` and apply the
  corresponding rule. When `:inbound_protocol` is absent it defaults
  **fail-closed** to `"HTTP/2"` (version 2, the most restrictive direction) with
  a warning — never `"HTTP/1.1"` — so a missing key cannot silently permit an
  H2→H1 downgrade under `:upgrade_only`/`:same_only`.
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
        # Fail closed: if a caller forgets to inject :inbound_protocol, assume
        # H2 inbound. Under :upgrade_only/:same_only this can only over-deny
        # (e.g. block a same-version H2→H2 bridge), never over-permit an
        # H2→H1 downgrade — which defaulting to "HTTP/1.1" would silently allow.
        Logger.error(
          "Missing :inbound_protocol in opts for bridge policy check (tenant=#{tenant_id}), assuming HTTP/2 (fail closed)"
        )

        "HTTP/2"
    end
  end

  defp enforce_bridge_policy(policy, inbound, outbound_protocol, opts, tenant_id) do
    bridges = Keyword.get(opts, :allowed_protocol_bridges, [])

    if bridge_permitted?(policy, inbound, outbound_protocol, bridges) do
      :ok
    else
      Logger.warning(
        "Protocol bridge not allowed: tenant=#{tenant_id} policy=#{policy} " <>
          "inbound=#{inbound} outbound=#{outbound_protocol} bridge=#{bridge_key(inbound, outbound_protocol)} " <>
          "allowed=#{inspect(bridges)}"
      )

      {:error, :bridge_not_allowed}
    end
  end

  @doc """
  Whether a `protocol_bridging` policy lets `inbound` (a version string,
  `"HTTP/1.1"` or `"HTTP/2"`) reach `outbound_protocol`: the decision
  `check_bridge_policy/3` makes, without logging, for a caller that only
  asks (the MITM ALPN offer, `Connect.compute_alpn_protocols/3`).
  """
  @spec bridge_permitted?(policy_mode(), inbound_protocol_str(), outbound_protocol(), [atom()]) ::
          boolean()
  def bridge_permitted?(:any, _inbound, _outbound_protocol, _bridges), do: true

  def bridge_permitted?(:same_only, inbound, outbound_protocol, _bridges),
    do: inbound_protocol_version(inbound) == outbound_protocol_version(outbound_protocol)

  def bridge_permitted?(:upgrade_only, inbound, outbound_protocol, _bridges),
    do: inbound_protocol_version(inbound) <= outbound_protocol_version(outbound_protocol)

  def bridge_permitted?(:explicit, inbound, outbound_protocol, bridges),
    do: bridge_key(inbound, outbound_protocol) in bridges

  @doc "Map inbound protocol string to version number (1 = HTTP/1.x, 2 = HTTP/2)."
  @spec inbound_protocol_version(inbound_protocol_str()) :: 1 | 2
  def inbound_protocol_version("HTTP/1.1"), do: 1
  def inbound_protocol_version("HTTP/1.0"), do: 1
  def inbound_protocol_version("HTTP/2"), do: 2
  # Some H2 (esp. h2c) clients/intermediaries emit "HTTP/2.0" as the version
  # string. Treat it as H2 rather than falling through to the unknown clause,
  # which would misclassify it as version 1 for bridge-direction decisions.
  def inbound_protocol_version("HTTP/2.0"), do: 2

  def inbound_protocol_version(unknown) do
    # Fail closed: an unrecognized string defaults to version 2 (the restrictive
    # direction), mirroring resolve_inbound_protocol/2's missing-key default.
    # Returning 1 here would let `:upgrade_only` (inbound <= outbound) pass for
    # any H2 outbound, silently bypassing downgrade protection.
    Logger.warning("Unknown inbound protocol version: #{inspect(unknown)}, defaulting to 2")
    2
  end

  @doc "Map outbound protocol atom to version number."
  @spec outbound_protocol_version(outbound_protocol()) :: 1 | 2
  def outbound_protocol_version(:http1), do: 1
  def outbound_protocol_version(:https1), do: 1
  def outbound_protocol_version(:h2c), do: 2
  def outbound_protocol_version(:h2), do: 2

  @doc """
  Build bridge key atom from inbound protocol string + outbound protocol atom.

  The key encodes only the HTTP *version* on each side plus the outbound
  TLS-ness (which the outbound atom already carries: `:https1`/`:h2` are TLS,
  `:http1`/`:h2c` cleartext). The inbound `:inbound_protocol` string carries
  only the HTTP version (`"HTTP/1.1"` / `"HTTP/2"`), NOT whether the inbound
  connection itself was TLS — so the key cannot distinguish e.g. a
  cleartext-H1-in→TLS-H1-out tunnel from a TLS-H1-in→TLS-H1-out forward; both
  map to `:https1_https1`. This is intentional: bridge policy keys on protocol
  translation, not inbound transport. If per-inbound-transport policy is ever
  needed, the inbound transport must be threaded in separately.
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
  # "HTTP/2.0" is an accepted spelling of the H2 version string (see
  # `inbound_protocol_version/1`); map it the same as "HTTP/2".
  def bridge_key("HTTP/2.0", outbound), do: bridge_key("HTTP/2", outbound)
  # "HTTP/1.0" shares HTTP/1.1's forwarding semantics here (cf.
  # `inbound_protocol_version/1`, which maps it to version 1). Without this
  # clause an HTTP/1.0 inbound request falls to `:unknown_bridge` and is
  # silently denied under `:explicit` policy even for tenants that allow the
  # equivalent HTTP/1.1 bridge — a mode-dependent divergence and migration trap.
  def bridge_key("HTTP/1.0", outbound), do: bridge_key("HTTP/1.1", outbound)

  def bridge_key(inbound, outbound) do
    # Log the raw pair — the `:unknown_bridge` atom alone surfaces in the
    # `:explicit` denial warning with no hint of what combination failed,
    # which makes a misconfigured allowlist hard to diagnose.
    Logger.warning(
      "Unrecognized bridge combination: inbound=#{inspect(inbound)} outbound=#{inspect(outbound)}"
    )

    :unknown_bridge
  end
end
