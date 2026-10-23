defmodule ReactiveProxy.Search.Fields.InboundConnection do
  @moduledoc """
  The advanced-search field catalogue for `ReactiveProxy.Proxy.InboundConnection`,
  a client's connection to the proxy.

  `host` is the connection's `target_host`, the host the client asked the
  proxy for. `id` is the row's uuid, the one exchanges, WebSocket sessions
  and SSL errors carry as their inbound connection id; `connection_number`
  is the per-connection handler id the details panel shows as **Connection
  ID**. `type` holds the resource's own vocabulary and `status` is derived
  from `disconnected_at` (`ReactiveProxy.Search.Fields.ConnectionOps`).
  """
  @behaviour ReactiveProxy.Search.FieldCatalogue

  alias ReactiveProxy.Proxy.InboundConnection
  alias ReactiveProxy.Search.FieldOps
  alias ReactiveProxy.Search.Fields.ConnectionOps

  @types InboundConnection
         |> Ash.Resource.Info.attribute(:connection_type)
         |> Map.fetch!(:constraints)
         |> Keyword.fetch!(:one_of)

  @string_fields %{
    "host" => :target_host,
    "client_ip" => :client_ip,
    "sni_hostname" => :sni_hostname,
    "tls_version" => :tls_version,
    "alpn_protocol" => :alpn_protocol,
    "close_reason" => :close_reason,
    "close_initiator" => :close_initiator,
    "auth_method" => :auth_method,
    "connection_number" => :connection_id,
    "cipher_suite" => :cipher_suite,
    "client_cert_fingerprint" => :client_cert_fingerprint,
    "goaway_error_code" => :goaway_error_code,
    "instance_id" => :instance_id
  }

  @port_fields ~w(target_port client_port local_port)

  # Whole numbers with no NULL worth keeping on a negation: a connection
  # that never served a request has no time to it, and matches no
  # comparison.
  @count_fields ~w(time_to_first_request_ms idle_ms_at_close streams_refused_count)

  @supported_fields %{
                      "id" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Connection UUID"
                      },
                      "connection_number" => %{
                        type: :string,
                        operators: [:eq, :not_eq],
                        label: "Connection ID"
                      },
                      "host" => %{
                        type: :string,
                        operators: [:contains, :not_contains, :eq, :not_eq],
                        label: "Target Host"
                      },
                      "target_port" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
                        label: "Target Port"
                      },
                      "type" => %{
                        type: :enum,
                        operators: [:eq, :not_eq, :in, :not_in],
                        values: Enum.map(@types, &Atom.to_string/1),
                        label: "Type"
                      },
                      "status" => ConnectionOps.status_field(),
                      "client_ip" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Client IP"
                      },
                      "sni_hostname" => %{
                        type: :string,
                        operators: [:contains, :not_contains, :eq, :not_eq],
                        label: "SNI Hostname"
                      },
                      "tls_version" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "TLS Version"
                      },
                      "alpn_protocol" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "ALPN Protocol"
                      },
                      "close_reason" => %{
                        type: :text,
                        operators: [:contains, :not_contains, :eq, :not_eq],
                        label: "Close Reason"
                      },
                      "close_initiator" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Close Initiator"
                      },
                      "auth_method" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Auth Method"
                      },
                      "proxy_user_id" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Proxy User ID"
                      },
                      "tls_to_proxy" => %{
                        type: :enum,
                        operators: [:eq],
                        values: ["true", "false"],
                        label: "TLS To Proxy"
                      },
                      "client_port" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
                        label: "Client Port"
                      },
                      "local_port" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
                        label: "Local Port"
                      },
                      "cipher_suite" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Cipher Suite"
                      },
                      "tls_session_resumed" => %{
                        type: :enum,
                        operators: [:eq],
                        values: ["true", "false"],
                        label: "TLS Session Resumed"
                      },
                      "client_cert_fingerprint" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Client Cert Fingerprint"
                      },
                      "time_to_first_request_ms" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
                        label: "First Request After (ms)"
                      },
                      "idle_ms_at_close" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
                        label: "Idle At Close (ms)"
                      },
                      "goaway_error_code" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "GOAWAY Error"
                      },
                      "streams_refused_count" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
                        label: "Streams Refused"
                      },
                      "instance_id" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Instance"
                      }
                    }
                    |> Map.merge(ConnectionOps.counter_fields())

  @doc "The `connection_type` values the resource accepts."
  @spec types() :: [atom()]
  def types, do: @types

  @impl true
  def default_field, do: "host"

  @impl true
  def supported_fields, do: @supported_fields

  @impl true
  def valid_field?(field), do: is_map_key(@supported_fields, field)

  @impl true
  def apply_condition(query, field, operator, value, negate)
      when field in ["id", "proxy_user_id"],
      do:
        FieldOps.apply_uuid_field(query, String.to_existing_atom(field), operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when is_map_key(@string_fields, field),
      do:
        FieldOps.apply_string_field(
          query,
          Map.fetch!(@string_fields, field),
          operator,
          value,
          negate
        )

  def apply_condition(query, field, operator, value, negate) when field in @port_fields,
    do:
      FieldOps.apply_numeric_field(query, String.to_existing_atom(field), operator, value, negate)

  def apply_condition(query, field, operator, value, _negate) when field in @count_fields,
    do: FieldOps.apply_numeric_comparison(query, String.to_existing_atom(field), operator, value)

  def apply_condition(query, "tls_session_resumed", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :tls_session_resumed, operator, value, negate)

  def apply_condition(query, "type", operator, value, negate),
    do: FieldOps.apply_atom_field(query, :connection_type, @types, operator, value, negate)

  def apply_condition(query, "status", operator, value, negate),
    do: ConnectionOps.apply_status(query, operator, value, negate)

  def apply_condition(query, "tls_to_proxy", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :tls_to_proxy, operator, value, negate)

  def apply_condition(query, field, operator, value, _negate) do
    if ConnectionOps.counter_field?(field) do
      FieldOps.apply_numeric_comparison(query, String.to_existing_atom(field), operator, value)
    else
      require Logger

      Logger.warning(
        "[Search] Unsupported inbound connection condition #{field} #{operator}, ignored"
      )

      query
    end
  end
end
