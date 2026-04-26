defmodule ReactiveProxy.Proxy.PathSelector do
  @moduledoc """
  Decides whether a connection is handled by the byte-faithful forwarding path
  or the existing parse-and-reserialize path.

  See `specs/021-implement-a-byte/contracts/internal-modules.md` § PathSelector.

  Decision rule (FR-014):
    - `:http1` and `:http1_websocket_upgrade` → `:byte_faithful` unless
      `force_parse_reserialize: true` or HTTP/1 is not in
      `allowed_outbound_protocols`
    - Everything else → `:parse_reserialize`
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

  @type path_decision :: :byte_faithful | :parse_reserialize

  @byte_faithful_eligible_protocols [:http1, :http1_websocket_upgrade]

  @spec applicable?(connection_protocol) :: boolean
  def applicable?(protocol), do: protocol in @byte_faithful_eligible_protocols

  @spec select(connection_protocol, Ecto.UUID.t() | nil, keyword) :: path_decision
  def select(protocol, tenant_id, opts \\ []) do
    decision = decide(protocol, tenant_id, opts)

    :telemetry.execute(
      @telemetry_event,
      %{count: 1},
      %{
        decision: decision,
        protocol: protocol,
        tenant_id: tenant_id
      }
    )

    decision
  end

  defp decide(protocol, tenant_id, opts) do
    cond do
      not applicable?(protocol) ->
        :parse_reserialize

      force_parse_reserialize?(tenant_id, opts) ->
        :parse_reserialize

      not http1_outbound_allowed?(tenant_id, opts) ->
        :parse_reserialize

      true ->
        :byte_faithful
    end
  end

  defp force_parse_reserialize?(tenant_id, opts) do
    case Keyword.fetch(opts, :force_parse_reserialize) do
      {:ok, value} -> value
      :error -> tenant_setting(tenant_id, :force_parse_reserialize, false)
    end
  end

  # Byte-faithful supports HTTP/1.1 over either plaintext (`:http1`) or TLS
  # (`:https1`). The wire protocol is HTTP/1.1 in both cases — the only
  # difference is the transport. PathSelector returns `:byte_faithful` when
  # the tenant allows EITHER variant outbound; the actual upstream transport
  # is decided per-connection from the inbound transport (plain TCP →
  # `:gen_tcp.connect`, TLS-terminated CONNECT-MITM inbound → `:ssl.connect`).
  # See spec FR-019b.
  defp http1_outbound_allowed?(tenant_id, opts) do
    case Keyword.fetch(opts, :allowed_outbound_protocols) do
      {:ok, list} ->
        Enum.any?(list, &(&1 in [:http1, :https1]))

      :error ->
        list = tenant_setting(tenant_id, :allowed_outbound_protocols, [:http1, :https1])
        Enum.any?(list, &(&1 in [:http1, :https1]))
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
