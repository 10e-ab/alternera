defmodule ReactiveProxy.Search.Fields.OutboundConnection do
  @moduledoc """
  The advanced-search field catalogue for `ReactiveProxy.Proxy.OutboundConnection`,
  the proxy's connection to an upstream.

  `id` is the row's uuid, the one exchanges carry as their outbound
  connection id; outbound rows have no handler id. `pool` and `type` hold
  the resource's own vocabularies, and `status` is derived from
  `disconnected_at` (`ReactiveProxy.Search.Fields.ConnectionOps`).
  """
  @behaviour ReactiveProxy.Search.FieldCatalogue

  alias ReactiveProxy.Proxy.OutboundConnection
  alias ReactiveProxy.Search.FieldOps
  alias ReactiveProxy.Search.Fields.ConnectionOps

  @pools OutboundConnection
         |> Ash.Resource.Info.attribute(:pool_type)
         |> Map.fetch!(:constraints)
         |> Keyword.fetch!(:one_of)

  @types OutboundConnection
         |> Ash.Resource.Info.attribute(:connection_type)
         |> Map.fetch!(:constraints)
         |> Keyword.fetch!(:one_of)

  @string_fields %{
    "host" => :host,
    "tls_version" => :tls_version,
    "alpn_protocol" => :alpn_protocol,
    "close_reason" => :close_reason,
    "goaway_error_code" => :goaway_error_code,
    "server_cert_subject" => :server_cert_subject,
    "server_cert_issuer" => :server_cert_issuer,
    "cipher_suite" => :cipher_suite,
    "instance_id" => :instance_id
  }

  @count_fields ~w(connection_reuse_count tcp_connect_duration_us max_concurrent_streams)

  @supported_fields %{
                      "id" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Connection ID"
                      },
                      "host" => %{
                        type: :string,
                        operators: [:contains, :not_contains, :eq, :not_eq],
                        label: "Host"
                      },
                      "port" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
                        label: "Port"
                      },
                      "pool" => %{
                        type: :enum,
                        operators: [:eq, :not_eq, :in, :not_in],
                        values: Enum.map(@pools, &Atom.to_string/1),
                        label: "Pool"
                      },
                      "type" => %{
                        type: :enum,
                        operators: [:eq, :not_eq],
                        values: Enum.map(@types, &Atom.to_string/1),
                        label: "Type"
                      },
                      "status" => ConnectionOps.status_field(),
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
                      "server_cert_subject" => %{
                        type: :string,
                        operators: [:contains, :not_contains, :eq, :not_eq],
                        label: "Server Cert Subject"
                      },
                      "close_reason" => %{
                        type: :text,
                        operators: [:contains, :not_contains, :eq, :not_eq],
                        label: "Close Reason"
                      },
                      "goaway_error_code" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "GOAWAY Error"
                      },
                      "connection_reuse_count" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
                        label: "Reuse Count"
                      },
                      "tls_session_resumed" => %{
                        type: :enum,
                        operators: [:eq],
                        values: ["true", "false"],
                        label: "TLS Session Resumed"
                      },
                      "server_cert_issuer" => %{
                        type: :string,
                        operators: [:contains, :not_contains, :eq, :not_eq],
                        label: "Server Cert Issuer"
                      },
                      "cipher_suite" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Cipher Suite"
                      },
                      "tcp_connect_duration_us" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
                        label: "TCP Connect Time (µs)"
                      },
                      "max_concurrent_streams" => %{
                        type: :integer,
                        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
                        label: "Max Streams"
                      },
                      "instance_id" => %{
                        type: :string,
                        operators: [:eq, :not_eq, :contains, :not_contains],
                        label: "Instance"
                      }
                    }
                    |> Map.merge(ConnectionOps.counter_fields())

  @doc "The `pool_type` values the resource accepts."
  @spec pools() :: [atom()]
  def pools, do: @pools

  @impl true
  def default_field, do: "host"

  @impl true
  def supported_fields, do: @supported_fields

  @impl true
  def valid_field?(field), do: is_map_key(@supported_fields, field)

  @impl true
  def apply_condition(query, "id", operator, value, negate),
    do: FieldOps.apply_uuid_field(query, :id, operator, value, negate)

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

  def apply_condition(query, "port", operator, value, negate),
    do: FieldOps.apply_numeric_field(query, :port, operator, value, negate)

  def apply_condition(query, "pool", operator, value, negate),
    do: FieldOps.apply_atom_field(query, :pool_type, @pools, operator, value, negate)

  def apply_condition(query, "type", operator, value, negate),
    do: FieldOps.apply_atom_field(query, :connection_type, @types, operator, value, negate)

  def apply_condition(query, "status", operator, value, negate),
    do: ConnectionOps.apply_status(query, operator, value, negate)

  def apply_condition(query, "tls_session_resumed", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :tls_session_resumed, operator, value, negate)

  def apply_condition(query, field, operator, value, _negate) when field in @count_fields,
    do: FieldOps.apply_numeric_comparison(query, String.to_existing_atom(field), operator, value)

  def apply_condition(query, field, operator, value, _negate) do
    if ConnectionOps.counter_field?(field) do
      FieldOps.apply_numeric_comparison(query, String.to_existing_atom(field), operator, value)
    else
      require Logger

      Logger.warning(
        "[Search] Unsupported outbound connection condition #{field} #{operator}, ignored"
      )

      query
    end
  end
end
