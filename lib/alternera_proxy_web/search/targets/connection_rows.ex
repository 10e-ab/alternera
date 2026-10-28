defmodule AlterneraProxyWeb.Search.Targets.ConnectionRows do
  @moduledoc """
  What the inbound and outbound connection targets share.

  **Rows are plain maps.** `AlterneraProxyWeb.Components.ConnectionComponents`
  was written for the monitor, which reads connections with schemaless Ecto:
  it reads optional fields with `conn[:field]`, which an Ash struct does not
  support, and compares `connection_type` with strings. `to_row/2` turns a
  record into that shape: its attributes as a map, the atom vocabularies as
  strings.

  **A connection belongs to a range when it opened in it.** The monitor's
  tab also keeps one that was still open during its window; the Search page
  bounds on the id alone, as it does for WebSocket sessions, so the chunked
  scan, the timeline and the table count the same rows.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Search.QueryBuilder
  alias Ash.Resource.Info

  @atom_fields [:connection_type, :pool_type]

  @doc "A record as the connection components render it: plain map, string enums."
  @spec to_row(struct(), [atom()] | nil) :: map()
  def to_row(%resource{} = record, fields \\ nil) do
    fields = fields || Info.attribute_names(resource) |> MapSet.to_list()

    record
    |> Map.take(fields)
    |> Map.new(fn
      {key, value} when key in @atom_fields and is_atom(value) and not is_nil(value) ->
        {key, Atom.to_string(value)}

      pair ->
        pair
    end)
  end

  @doc """
  One row by primary key, `select`ed (`nil` reads every attribute). The
  UUIDv7 key is the partition bound the resource's RequireTimeRange
  preparation accepts. Logs its own failures.
  """
  @spec read_one(module(), String.t(), [atom()] | nil, term(), term(), String.t()) ::
          {:ok, struct()} | {:error, term()}
  def read_one(resource, id, select, actor, tenant_id, label) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        query =
          resource
          |> Ash.Query.filter(id == ^id)
          |> Ash.Query.limit(1)

        query = if select, do: Ash.Query.select(query, select), else: query

        case Ash.read_one(query, actor: actor, tenant: tenant_id) do
          {:ok, %{} = record} ->
            {:ok, record}

          {:ok, nil} ->
            Logger.warning("[Search] #{label} #{id} not found")
            {:error, :not_found}

          {:error, reason} ->
            Logger.error("[Search] Failed to load #{label} #{id}: #{inspect(reason)}")
            {:error, reason}
        end

      :error ->
        Logger.warning("[Search] Ignoring non-UUID #{label} id #{inspect(id)}")
        {:error, :invalid_id}
    end
  end

  @doc "Open is `disconnected_at IS NULL`, as on the monitor tab."
  def apply_status_filter(query, "open"), do: Ash.Query.filter(query, is_nil(disconnected_at))

  def apply_status_filter(query, "closed"),
    do: Ash.Query.filter(query, not is_nil(disconnected_at))

  def apply_status_filter(query, _status), do: query

  @doc "An ILIKE on `field` with `|` alternatives, for the simple form's text boxes."
  def apply_text_filter(query, field, value) when is_binary(value) and value != "",
    do: QueryBuilder.apply_or_ilike_filter(query, QueryBuilder.parse_or_terms(value), field)

  def apply_text_filter(query, _field, _value), do: query

  @doc """
  An atom vocabulary filter from a select. A value the select does not
  offer is logged and ignored rather than turned into an atom.
  """
  def apply_atom_filter(query, field, value, known) when is_binary(value) and value != "" do
    case Enum.find(known, &(Atom.to_string(&1) == value)) do
      nil ->
        Logger.warning("[Search] Ignoring unknown connection #{field} #{inspect(value)}")
        query

      atom ->
        Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^atom)
    end
  end

  def apply_atom_filter(query, _field, _value, _known), do: query

  @doc "The tree's status level."
  def status_label(%{disconnected_at: nil}), do: "open"
  def status_label(_row), do: "closed"

  @doc "The tree's close-reason level; an open connection has none yet."
  def close_reason_label(%{close_reason: reason}) when is_binary(reason) and reason != "",
    do: reason

  def close_reason_label(_row), do: "(none)"

  @doc "Sent plus received, for the tree's Bytes sort."
  def total_bytes(row),
    do: (Map.get(row, :bytes_sent) || 0) + (Map.get(row, :bytes_received) || 0)

  @doc "Buckets for the count and the sent/received graphs."
  def format_timeline_buckets("transfer_bytes", buckets) do
    Enum.map(buckets, fn b ->
      %{t: DateTime.to_iso8601(b.bucket_start), sent: b.bytes_sent, received: b.bytes_received}
    end)
  end

  def format_timeline_buckets(_count, buckets),
    do: Enum.map(buckets, &%{t: DateTime.to_iso8601(&1.bucket_start), count: &1.count})

  @doc "A tree leaf's timestamp in the viewer's zone."
  def format_timestamp(nil, _timezone), do: "-"

  def format_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")
      {:error, _} -> Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end
end
