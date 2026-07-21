defmodule ReactiveProxy.Proxy do
  @moduledoc """
  The Proxy domain for handling HTTP/HTTPS proxy requests and responses.
  """

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain]

  admin do
    show? true
  end

  resources do
    resource ReactiveProxy.Proxy.HttpExchange
    resource ReactiveProxy.Proxy.InboundConnection
    resource ReactiveProxy.Proxy.OutboundConnection
    resource ReactiveProxy.Proxy.Settings
    resource ReactiveProxy.Proxy.CertificateError
    resource ReactiveProxy.Proxy.ReverseSite
    resource ReactiveProxy.Proxy.ReverseSiteHostname
    resource ReactiveProxy.RateLimiting.RateLimitEvent
    resource ReactiveProxy.Testing.Test

    resource ReactiveProxy.Proxy.PassthroughStats do
      define :by_hosts, action: :by_hosts
    end

    resource ReactiveProxy.Proxy.WebSocketSession do
      define :get_by_session_id, action: :read, get_by: [:session_id]
      define :active_sessions
      define :by_tenant, args: [:tenant_id]
      define :by_upstream_host, args: [:upstream_host]
      define :recent_sessions, args: [{:optional, :hours_ago}]
    end

    resource ReactiveProxy.Proxy.WebSocketMessage do
      define :by_session, args: [:session_id]
      define :by_direction, args: [:direction]
      define :by_message_type, args: [:message_type]
      define :recent_messages, args: [{:optional, :minutes_ago}]
      define :control_frames
      define :data_frames
    end
  end

  authorization do
    authorize :by_default
  end
end
