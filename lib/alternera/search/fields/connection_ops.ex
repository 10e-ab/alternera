defmodule Alternera.Search.Fields.ConnectionOps do
  @moduledoc """
  The conditions the inbound and outbound connection catalogues share.

  `status` is not a column: a connection is open while `disconnected_at`
  is NULL, as the monitor's Connections tab reads it. `close_reason` is
  free text on both resources (see `Alternera.Proxy.InboundConnection`),
  so each catalogue treats it as a string condition.
  """

  import Ash.Query

  alias Alternera.Search.FieldOps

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

  @doc """
  Picker entries for the key exchange every TLS connection records: the
  group by name (`key_exchange`, a string condition in each catalogue) and
  whether it was post-quantum (`post_quantum`, see `apply_post_quantum/4`).
  """
  @spec key_exchange_fields() :: map()
  def key_exchange_fields do
    %{
      "key_exchange" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Key Exchange"
      },
      "post_quantum" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: ["true", "false"],
        label: "Post-quantum"
      }
    }
  end

  @doc """
  `post_quantum eq true` is a key-exchange group with ML-KEM in it (or the
  pre-standard Kyber hybrid), as `Alternera.SSL.KeyExchange.post_quantum?/1`
  reads it; `false` is every other connection, classical TLS and plain
  alike. Names match without regard to case, as `post_quantum?/1` reads them.
  """
  def apply_post_quantum(query, operator, value, negate)
      when value in ["true", "false"] and operator in ["eq", "not_eq"],
      do: filter_post_quantum(query, value == "true" != FieldOps.negated?(operator, negate))

  def apply_post_quantum(query, _operator, _value, _negate), do: query

  defp filter_post_quantum(query, true) do
    filter(
      query,
      contains(string_downcase(key_exchange), "mlkem") or
        contains(string_downcase(key_exchange), "kyber")
    )
  end

  defp filter_post_quantum(query, false) do
    filter(
      query,
      is_nil(key_exchange) or
        not (contains(string_downcase(key_exchange), "mlkem") or
               contains(string_downcase(key_exchange), "kyber"))
    )
  end

  @doc "Whether `field` is one of `counter_fields/0`."
  def counter_field?(field), do: field in ["total_request_count", "bytes_sent", "bytes_received"]
end
