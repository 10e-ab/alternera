defmodule ReactiveProxy.Proxy.PathSelector do
  @moduledoc """
  Decides whether a connection is handled by the byte-faithful forwarding path
  or the existing parse-and-reserialize path.

  See `specs/021-implement-a-byte/contracts/internal-modules.md` § PathSelector
  and `specs/022-byte-faithful-http/contracts/internal-modules.md` for the
  HTTP/2 extension.

  Decision shape (extended in feature 022 to be tagged with the entry point):

    * `:parse_reserialize`
    * `{:byte_faithful, :h1}` — HTTP/1.1 byte-faithful path (021)
    * `{:byte_faithful, :h2_alpn}` — H2 negotiated via ALPN inside CONNECT-MITM
    * `{:byte_faithful, :h2_cleartext}` — h2c with prior knowledge
    * `{:byte_faithful, :h2_upgrade}` — HTTP/1.1 → h2c Upgrade dance

  Callers that only need the binary byte-faithful-vs-parse-reserialize signal
  can match on `{:byte_faithful, _}`; those that need to know the entry point
  pattern-match the second element.
  """

  @telemetry_event [:reactive_proxy, :path_selector, :decision]

  @type connection_protocol ::
          :http1
          | :http1_websocket_upgrade
          | :http1_h2c_upgrade
          | :http2
          | :http2_prior_knowledge
          | :tls_alpn_h2
          | :connect_tunnel

  @type entry_point :: :h1 | :h2_alpn | :h2_cleartext | :h2_upgrade

  @type path_decision ::
          :parse_reserialize
          | {:byte_faithful, entry_point()}

  @h1_eligible_protocols [:http1, :http1_websocket_upgrade]
  @h2_eligible_protocols [:tls_alpn_h2, :http2_prior_knowledge, :http1_h2c_upgrade]
  @byte_faithful_eligible_protocols @h1_eligible_protocols ++ @h2_eligible_protocols

  @spec applicable?(connection_protocol) :: boolean
  def applicable?(protocol), do: protocol in @byte_faithful_eligible_protocols

  @spec select(connection_protocol, Ecto.UUID.t() | nil, keyword) :: path_decision
  def select(protocol, tenant_id, opts \\ []) do
    decision = decide(protocol, tenant_id, opts)

    metadata = %{
      decision: decision,
      protocol: protocol,
      tenant_id: tenant_id,
      entry_point: entry_point_for(decision)
    }

    :telemetry.execute(@telemetry_event, %{count: 1}, metadata)

    decision
  end

  defp entry_point_for({:byte_faithful, ep}), do: ep
  defp entry_point_for(_), do: nil

  defp decide(protocol, tenant_id, opts) do
    cond do
      protocol in @h1_eligible_protocols ->
        decide_h1(tenant_id, opts)

      protocol in @h2_eligible_protocols ->
        decide_h2(protocol, tenant_id, opts)

      true ->
        :parse_reserialize
    end
  end

  defp decide_h1(tenant_id, opts) do
    cond do
      force_parse_reserialize?(tenant_id, opts) -> :parse_reserialize
      not h1_outbound_allowed?(tenant_id, opts) -> :parse_reserialize
      true -> {:byte_faithful, :h1}
    end
  end

  defp decide_h2(protocol, tenant_id, opts) do
    cond do
      force_parse_reserialize?(tenant_id, opts) -> :parse_reserialize
      not h2_outbound_allowed?(tenant_id, opts) -> :parse_reserialize
      not byte_faithful_h2_enabled?(tenant_id, opts) -> :parse_reserialize
      true -> {:byte_faithful, h2_entry_point(protocol)}
    end
  end

  # Byte-faithful HTTP/2 is opt-in per tenant. Until we add a tenant-settings
  # column, opt-in is via Application config:
  #
  #   config :reactive_proxy, byte_faithful_h2_enabled_tenants: ["uuid", ...]
  #   config :reactive_proxy, byte_faithful_h2_enabled_for_all: true
  #
  # Tests can also pass `enable_byte_faithful_h2: true` in opts to bypass
  # the global gate without touching application config.
  defp byte_faithful_h2_enabled?(tenant_id, opts) do
    cond do
      Keyword.get(opts, :enable_byte_faithful_h2, false) ->
        true

      Application.get_env(:reactive_proxy, :byte_faithful_h2_enabled_for_all, false) ->
        true

      tenant_id == nil ->
        false

      true ->
        allowlist = Application.get_env(:reactive_proxy, :byte_faithful_h2_enabled_tenants, [])
        tenant_id_str = to_string(tenant_id)
        tenant_id_str in Enum.map(allowlist, &to_string/1)
    end
  end

  defp h2_entry_point(:tls_alpn_h2), do: :h2_alpn
  defp h2_entry_point(:http2_prior_knowledge), do: :h2_cleartext
  defp h2_entry_point(:http1_h2c_upgrade), do: :h2_upgrade

  defp force_parse_reserialize?(tenant_id, opts) do
    case Keyword.fetch(opts, :force_parse_reserialize) do
      {:ok, value} -> value
      :error -> tenant_setting(tenant_id, :force_parse_reserialize, false)
    end
  end

  defp h1_outbound_allowed?(tenant_id, opts) do
    case Keyword.fetch(opts, :allowed_outbound_protocols) do
      {:ok, list} ->
        Enum.any?(list, &(&1 in [:http1, :https1]))

      :error ->
        list = tenant_setting(tenant_id, :allowed_outbound_protocols, [:http1, :https1])
        Enum.any?(list, &(&1 in [:http1, :https1]))
    end
  end

  defp h2_outbound_allowed?(tenant_id, opts) do
    case Keyword.fetch(opts, :allowed_outbound_protocols) do
      {:ok, list} ->
        Enum.any?(list, &(&1 in [:h2, :https2]))

      :error ->
        list = tenant_setting(tenant_id, :allowed_outbound_protocols, [:http1, :https1])
        Enum.any?(list, &(&1 in [:h2, :https2]))
    end
  end

  defp tenant_setting(nil, _key, default), do: default

  defp tenant_setting(tenant_id, :allowed_outbound_protocols, default) do
    if function_exported?(ReactiveProxy.Settings, :get_allowed_outbound_protocols, 1) do
      ReactiveProxy.Settings.get_allowed_outbound_protocols(tenant_id)
    else
      default
    end
  rescue
    _ -> default
  end

  defp tenant_setting(tenant_id, :force_parse_reserialize, default) do
    if function_exported?(ReactiveProxy.Settings, :get_force_parse_reserialize, 1) do
      ReactiveProxy.Settings.get_force_parse_reserialize(tenant_id)
    else
      default
    end
  rescue
    _ -> default
  end
end
