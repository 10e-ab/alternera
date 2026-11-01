defmodule AlterneraProxy.Search.Fields.WebSocketSession do
  @moduledoc """
  The advanced-search field catalogue for `AlterneraProxy.Proxy.WebSocketSession`.

  `url` is the session's `upstream_url`: `contains` on the path before the
  first `?`, as the HTTP URL condition does, `eq` on the whole URL with the
  values of masked query params blanked, so the query must have gone through
  `QueryBuilder.gate_masked_search/2` (or `search_stored_values/1`).
  `id` is the row's uuid, the id every message of the session carries in
  its `session_id`; the recorder's own string handle (the `session_id`
  attribute) is not offered. `status` holds the recorder's words
  (`connecting`, `connected`, `closed`). The counters and the close code are
  whole numbers.
  """
  @behaviour AlterneraProxy.Search.FieldCatalogue

  import Ash.Query
  import Ash.Expr

  alias AlterneraProxy.Search.{FieldOps, QueryBuilder}

  alias AlterneraProxy.MaskedSearch

  @count_operators [:eq, :not_eq, :gt, :gte, :lt, :lte]

  @supported_fields %{
    "id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Session ID"
    },
    "url" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "URL"
    },
    "upstream_host" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "Upstream Host"
    },
    "upstream_port" => %{
      type: :integer,
      operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
      label: "Upstream Port"
    },
    "client_ip" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Client IP"
    },
    "protocol" => %{
      type: :enum,
      operators: [:eq, :not_eq],
      values: ["ws", "wss"],
      label: "Protocol"
    },
    "status" => %{
      type: :enum,
      operators: [:eq, :not_eq, :in, :not_in],
      values: ["connecting", "connected", "closed"],
      label: "Status"
    },
    "close_code" => %{
      type: :integer,
      operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
      label: "Close Code"
    },
    "close_reason" => %{
      type: :text,
      operators: [:contains, :not_contains],
      label: "Close Reason"
    },
    "inbound_connection_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Inbound Conn ID"
    },
    "messages_sent" => %{type: :integer, operators: @count_operators, label: "Messages Sent"},
    "messages_received" => %{
      type: :integer,
      operators: @count_operators,
      label: "Messages Received"
    },
    "bytes_sent" => %{type: :integer, operators: @count_operators, label: "Bytes Sent"},
    "bytes_received" => %{type: :integer, operators: @count_operators, label: "Bytes Received"},
    "messages_recording_skipped" => %{
      type: :integer,
      operators: @count_operators,
      label: "Recording Skipped"
    },
    "client_port" => %{
      type: :integer,
      operators: [:eq, :not_eq, :in, :not_in, :gt, :gte, :lt, :lte],
      label: "Client Port"
    },
    "recording_stopped_reason" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "Recording Stopped Reason"
    },
    "instance_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Instance"
    }
  }

  @count_fields ~w(messages_sent messages_received bytes_sent bytes_received
                   messages_recording_skipped)

  @impl true
  def default_field, do: "url"

  @impl true
  def supported_fields, do: @supported_fields

  @impl true
  def valid_field?(field), do: is_map_key(@supported_fields, field)

  @impl true
  def apply_condition(query, field, operator, value, negate)
      when field in ["id", "inbound_connection_id"],
      do:
        FieldOps.apply_uuid_field(query, String.to_existing_atom(field), operator, value, negate)

  def apply_condition(query, "url", operator, value, negate)
      when operator in ["contains", "not_contains"] do
    condition = FieldOps.url_path_condition(ref(:upstream_url), value)

    if FieldOps.negated?(operator, negate),
      do: filter(query, not (^condition)),
      else: filter(query, ^condition)
  end

  # `eq`/`not_eq` compare the whole URL; the values of masked query params
  # are blanked in it first (MaskedSearch), as the HTTP URL condition does,
  # so a guessed value never equals the stored one.
  def apply_condition(query, "url", operator, value, negate)
      when operator in ["eq", "not_eq"] do
    url = MaskedSearch.ash_url(QueryBuilder.masked_config(query), ref(:upstream_url))

    if FieldOps.negated?(operator, negate),
      do: filter(query, is_nil(^url) or ^url != ^value),
      else: filter(query, ^url == ^value)
  end

  def apply_condition(query, "url", operator, value, negate),
    do: FieldOps.apply_string_field(query, :upstream_url, operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when field in ["upstream_host", "client_ip", "recording_stopped_reason", "instance_id"],
      do:
        FieldOps.apply_string_field(
          query,
          String.to_existing_atom(field),
          operator,
          value,
          negate
        )

  # A session that never closed has no reason; "reason does not contain X"
  # keeps it, as every negated string condition keeps its NULL rows.
  def apply_condition(query, "close_reason", operator, value, negate),
    do: FieldOps.apply_string_field(query, :close_reason, operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when field in ["protocol", "status"],
      do:
        FieldOps.apply_enum_field(query, String.to_existing_atom(field), operator, value, negate)

  # An open session has no close code, and SQL drops NULL from a plain
  # negation; the negative forms keep it, as the string fields do.
  def apply_condition(query, "close_code", operator, value, negate),
    do: apply_nullable_integer(query, :close_code, operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when field in ["upstream_port", "client_port"],
      do:
        FieldOps.apply_numeric_field(
          query,
          String.to_existing_atom(field),
          operator,
          value,
          negate
        )

  def apply_condition(query, field, operator, value, _negate) when field in @count_fields,
    do: FieldOps.apply_numeric_comparison(query, String.to_existing_atom(field), operator, value)

  def apply_condition(query, field, operator, _value, _negate) do
    require Logger

    Logger.warning(
      "[Search] Unsupported WebSocket session condition #{field} #{operator}, ignored"
    )

    query
  end

  defp apply_nullable_integer(query, field, operator, value, negate)
       when operator in ["eq", "not_eq", "in", "not_in"] do
    values =
      if operator in ["in", "not_in"],
        do: value |> FieldOps.parse_list_value() |> Enum.map(&FieldOps.parse_integer/1),
        else: [FieldOps.parse_integer(value)]

    if operator in ["not_eq", "not_in"] != negate,
      do: filter(query, is_nil(^ref(field)) or ^ref(field) not in ^values),
      else: filter(query, ^ref(field) in ^values)
  end

  defp apply_nullable_integer(query, field, operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, field, operator, value)
end
