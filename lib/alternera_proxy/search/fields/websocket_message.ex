defmodule AlterneraProxy.Search.Fields.WebSocketMessage do
  @moduledoc """
  The advanced-search field catalogue for `AlterneraProxy.Proxy.WebSocketMessage`.

  Seven fields. `payload` matches the inline text (`payload_text`) OR the
  preview, the same pair the monitor's Payload filter reads, so a binary
  message whose preview says `[Binary data: N bytes]` is still findable by
  that text. `url` reaches the session's `upstream_url` through the
  `session` relationship: `contains` on the path before the first `?`, as
  the HTTP URL condition does, `eq` on the whole stored URL.

  `payload` and the URL `eq` honour the tenant's masking: the query must
  have gone through `QueryBuilder.gate_masked_search/2` (or
  `search_stored_values/1`), or the condition raises.
  """
  @behaviour AlterneraProxy.Search.FieldCatalogue

  import Ash.Query
  import Ash.Expr

  alias AlterneraProxy.Search.{FieldOps, QueryBuilder}

  alias AlterneraProxy.MaskedSearch

  @supported_fields %{
    "id" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "Message ID"
    },
    "session_id" => %{
      type: :string,
      operators: [:eq, :not_eq, :contains, :not_contains],
      label: "Session ID"
    },
    "url" => %{
      type: :string,
      operators: [:contains, :not_contains, :eq, :not_eq],
      label: "URL"
    },
    "payload" => %{
      type: :text,
      operators: [:contains, :not_contains],
      label: "Payload"
    },
    "direction" => %{
      type: :enum,
      operators: [:eq, :not_eq, :in, :not_in],
      values: ["client_to_server", "server_to_client"],
      label: "Direction"
    },
    "message_type" => %{
      type: :enum,
      operators: [:eq, :not_eq, :in, :not_in],
      values: ["text", "binary"],
      label: "Type"
    },
    "payload_size" => %{
      type: :integer,
      operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
      label: "Payload Size"
    },
    "opcode" => %{
      type: :integer,
      operators: [:eq, :not_eq, :in, :not_in],
      label: "Opcode"
    },
    "is_truncated" => %{
      type: :enum,
      operators: [:eq],
      values: ["true", "false"],
      label: "Truncated"
    },
    "is_masked" => %{
      type: :enum,
      operators: [:eq],
      values: ["true", "false"],
      label: "Masked"
    },
    "is_compressed" => %{
      type: :enum,
      operators: [:eq],
      values: ["true", "false"],
      label: "Compressed"
    },
    "is_fragmented" => %{
      type: :enum,
      operators: [:eq],
      values: ["true", "false"],
      label: "Fragmented"
    }
  }

  @flag_fields ~w(is_truncated is_masked is_compressed is_fragmented)

  @impl true
  def default_field, do: "url"

  @impl true
  def supported_fields, do: @supported_fields

  @impl true
  def valid_field?(field), do: is_map_key(@supported_fields, field)

  @impl true
  def apply_condition(query, "id", operator, value, negate),
    do: FieldOps.apply_uuid_field(query, :id, operator, value, negate)

  def apply_condition(query, "session_id", operator, value, negate),
    do: FieldOps.apply_uuid_field(query, :session_id, operator, value, negate)

  def apply_condition(query, "url", operator, value, negate)
      when operator in ["contains", "not_contains"] do
    condition = FieldOps.url_path_condition(ref([:session], :upstream_url), value)

    if FieldOps.negated?(operator, negate),
      do: filter(query, not (^condition)),
      else: filter(query, ^condition)
  end

  # `eq`/`not_eq` compare the session's whole URL; the values of masked
  # query params are blanked in it first (MaskedSearch), as the HTTP and
  # session URL conditions do, so a guessed value never equals the stored one.
  def apply_condition(query, "url", operator, value, negate) do
    url =
      MaskedSearch.ash_url(QueryBuilder.masked_config(query), ref([:session], :upstream_url))

    if FieldOps.negated?(operator, negate),
      do: filter(query, ^url != ^value),
      else: filter(query, ^url == ^value)
  end

  # Matched against the masked form of both columns (MaskedSearch), as the
  # monitor's Payload filter is, so a payload search cannot confirm a value
  # the row shows as masked.
  def apply_condition(query, "payload", operator, value, negate) do
    pattern = "%#{QueryBuilder.escape_like_pattern(value)}%"
    cfg = QueryBuilder.masked_config(query)

    matches =
      expr(
        ^MaskedSearch.ash_body_ilike(cfg, Ash.Expr.ref(:payload_text), pattern) or
          ^MaskedSearch.ash_body_ilike(cfg, Ash.Expr.ref(:payload_preview), pattern)
      )

    if FieldOps.negated?(operator, negate),
      do: filter(query, not (^matches)),
      else: filter(query, ^matches)
  end

  def apply_condition(query, "direction", operator, value, negate),
    do: FieldOps.apply_enum_field(query, :direction, operator, value, negate)

  def apply_condition(query, "message_type", operator, value, negate),
    do: FieldOps.apply_enum_field(query, :message_type, operator, value, negate)

  def apply_condition(query, "payload_size", operator, value, negate),
    do: FieldOps.apply_numeric_field(query, :payload_size, operator, value, negate)

  def apply_condition(query, "opcode", operator, value, negate),
    do: FieldOps.apply_numeric_field(query, :opcode, operator, value, negate)

  def apply_condition(query, field, operator, value, negate) when field in @flag_fields,
    do:
      FieldOps.apply_boolean_field(query, String.to_existing_atom(field), operator, value, negate)

  def apply_condition(query, field, operator, _value, _negate) do
    require Logger
    Logger.warning("[Search] Unsupported WebSocket condition #{field} #{operator}, ignored")
    query
  end
end
