defmodule AlterneraProxy.Search.Fields.ConnectionOps do
  @moduledoc """
  The conditions the inbound and outbound connection catalogues share.

  `status` is not a column: a connection is open while `disconnected_at`
  is NULL, as the monitor's Connections tab reads it. `close_reason` is
  free text on both resources (see `AlterneraProxy.Proxy.InboundConnection`),
  so each catalogue treats it as a string condition.
  """

  import Ash.Query

  alias AlterneraProxy.Search.FieldOps

  @doc "The `status` field's picker entry."
  @spec status_field() :: map()
  def status_field,
    do: %{type: :enum, operators: [:eq, :not_eq], values: ["open", "closed"], label: "Status"}

  @doc """
  `status eq open` is `disconnected_at IS NULL`; `closed` its complement.
  An unknown value leaves the query as it is, as every catalogue does.
  """
  def apply_status(query, operator, value, negate) do
    want_open? =
      case value do
        "open" -> true
        "closed" -> false
        _ -> nil
      end

    cond do
      is_nil(want_open?) or operator not in ["eq", "not_eq"] -> query
      want_open? != FieldOps.negated?(operator, negate) -> filter(query, is_nil(disconnected_at))
      true -> filter(query, not is_nil(disconnected_at))
    end
  end

  @count_operators [:eq, :not_eq, :gt, :gte, :lt, :lte]

  @doc "Picker entries for the byte and request counters every connection keeps."
  @spec counter_fields() :: map()
  def counter_fields do
    %{
      "total_request_count" => %{
        type: :integer,
        operators: @count_operators,
        label: "Requests"
      },
      "bytes_sent" => %{type: :integer, operators: @count_operators, label: "Bytes Sent"},
      "bytes_received" => %{type: :integer, operators: @count_operators, label: "Bytes Received"}
    }
  end

  @doc "Whether `field` is one of `counter_fields/0`."
  def counter_field?(field), do: field in ["total_request_count", "bytes_sent", "bytes_received"]
end
