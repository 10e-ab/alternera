defmodule Alternera.Partition.Naming do
  @moduledoc """
  Provides naming conventions for PostgreSQL partitions.

  Supports multiple table types:
  - `:http_exchanges` - HTTP request/response pairs
  - `:websocket_sessions` - WebSocket connection sessions
  - `:websocket_messages` - Individual WebSocket messages
  - `:pipeline_executions` - Pipeline execution logs
  - `:test_executions` - Test execution logs
  - `:pipeline_test_runs`, `:pipeline_test_results` - Stored pipeline test runs (spec 067)
  - `:passthrough_stats` - Passthrough statistics
  - `:certificate_errors` - SSL certificate errors
  - `:performance_metrics` - Performance metric snapshots
  - `:inbound_connections` - Inbound client connections
  - `:outbound_connections` - Outbound upstream connections

  Partition names follow the format:
  - Tenant partition: `{prefix}_tenant_{short_id}`
  - Hour partition:   `{prefix}_tenant_{short_id}_h{YYYYMMDDHH}` (UTC)
  - Day partition:    `{prefix}_tenant_{short_id}_d{YYYYMMDD}`
  - Week partition:   `{prefix}_tenant_{short_id}_{YYYY}w{WW}`
  - Month partition:  `{prefix}_tenant_{short_id}_m{YYYYMM}`

  Where:
  - `prefix` is the table-specific prefix (e.g., http_exchanges, ws_sessions)
  - `short_id` is the first 8 characters of the tenant UUID
  - `year` is the 4-digit year
  - `week` is the ISO week number, zero-padded to 2 digits
  """

  alias Alternera.Partition.Period

  @type table_type ::
          :http_exchanges
          | :websocket_sessions
          | :websocket_messages
          | :pipeline_executions
          | :test_executions
          | :pipeline_test_runs
          | :pipeline_test_results
          | :passthrough_stats
          | :certificate_errors
          | :performance_metrics
          | :inbound_connections
          | :outbound_connections

  # Default table for backward compatibility
  @default_table_type :http_exchanges

  # Table type configurations
  @table_configs %{
    http_exchanges: %{
      parent_table: "http_exchanges",
      prefix: "http_exchanges",
      storage_subdir: "http"
    },
    websocket_sessions: %{
      parent_table: "websocket_sessions",
      prefix: "ws_sessions",
      storage_subdir: nil
    },
    websocket_messages: %{
      parent_table: "websocket_messages",
      prefix: "ws_messages",
      storage_subdir: "websocket"
    },
    pipeline_executions: %{
      parent_table: "pipeline_executions",
      prefix: "pipeline_exec",
      storage_subdir: nil
    },
    test_executions: %{
      parent_table: "test_executions",
      prefix: "test_exec",
      storage_subdir: nil
    },
    # Spec 067: stored runs of pipeline tests and their per-test results.
    pipeline_test_runs: %{
      parent_table: "pipeline_test_runs",
      prefix: "pt_runs",
      storage_subdir: nil
    },
    pipeline_test_results: %{
      parent_table: "pipeline_test_results",
      prefix: "pt_results",
      storage_subdir: nil
    },
    passthrough_stats: %{
      parent_table: "passthrough_stats",
      prefix: "pass_stats",
      storage_subdir: nil
    },
    certificate_errors: %{
      parent_table: "certificate_errors",
      prefix: "cert_errors",
      storage_subdir: nil
    },
    performance_metrics: %{
      parent_table: "performance_metric_snapshots",
      prefix: "perf_metrics",
      storage_subdir: nil
    },
    inbound_connections: %{
      parent_table: "inbound_connections",
      prefix: "inbound_conn",
      storage_subdir: nil
    },
    outbound_connections: %{
      parent_table: "outbound_connections",
      prefix: "outbound_conn",
      storage_subdir: nil
    }
  }

  # The tables a tenant on hour partitions has by the hour: those that get at
  # least one row per request, message or connection. See `table_interval/2`.
  @hourly_table_types [
    :http_exchanges,
    :websocket_sessions,
    :websocket_messages,
    :pipeline_executions,
    :inbound_connections,
    :outbound_connections
  ]

  # Regex patterns for parsing partition names
  @prefix_to_table_type %{
    "http_exchanges" => :http_exchanges,
    "ws_sessions" => :websocket_sessions,
    "ws_messages" => :websocket_messages,
    "pipeline_exec" => :pipeline_executions,
    "test_exec" => :test_executions,
    "pt_runs" => :pipeline_test_runs,
    "pt_results" => :pipeline_test_results,
    "pass_stats" => :passthrough_stats,
    "cert_errors" => :certificate_errors,
    "perf_metrics" => :performance_metrics,
    "inbound_conn" => :inbound_connections,
    "outbound_conn" => :outbound_connections
  }

  # ============================================================================
  # Table Type Functions
  # ============================================================================

  @doc """
  Returns all partitioned table types.

  ## Examples

      iex> :http_exchanges in Naming.table_types()
      true
  """
  @spec table_types() :: [table_type()]
  def table_types, do: Map.keys(@table_configs)

  @doc """
  The interval `table_type` is partitioned by for a tenant whose partition
  interval is `interval`.

  They are the same, except that a tenant on `:hour` keeps the tables that
  grow slowly (test runs, statistics, certificate errors, metric snapshots) by
  the day. Hours would give each of them hundreds of nearly empty partitions,
  and `test_executions` is read across all its history ("the last run of this
  test, however old"), which locks every partition it has.

  Retention is still counted in the tenant's interval: a day partition goes
  once the whole day is past it.

  ## Examples

      iex> Naming.table_interval(:http_exchanges, :hour)
      :hour

      iex> Naming.table_interval(:test_executions, :hour)
      :day

      iex> Naming.table_interval(:test_executions, :week)
      :week
  """
  @spec table_interval(table_type(), Period.interval()) :: Period.interval()
  def table_interval(table_type, :hour) when table_type in @hourly_table_types, do: :hour
  def table_interval(_table_type, :hour), do: :day
  def table_interval(_table_type, interval), do: interval

  @doc """
  Returns the parent partitioned table name for a given table type.

  ## Examples

      iex> Naming.parent_table(:http_exchanges)
      "http_exchanges"

      iex> Naming.parent_table(:websocket_sessions)
      "websocket_sessions"
  """
  @spec parent_table(table_type()) :: String.t()
  def parent_table(table_type) when is_atom(table_type) do
    get_config(table_type, :parent_table)
  end

  @doc """
  Returns the parent partitioned table name for http_exchanges (backward compatible).
  """
  @spec parent_table() :: String.t()
  def parent_table, do: parent_table(@default_table_type)

  @doc """
  Returns the partition name prefix for a given table type.

  ## Examples

      iex> Naming.table_prefix(:http_exchanges)
      "http_exchanges"

      iex> Naming.table_prefix(:websocket_sessions)
      "ws_sessions"

      iex> Naming.table_prefix(:pipeline_executions)
      "pipeline_exec"
  """
  @spec table_prefix(table_type()) :: String.t()
  def table_prefix(table_type) when is_atom(table_type) do
    get_config(table_type, :prefix)
  end

  @doc """
  Returns the default partition name for unmatched tenant_ids for a given table type.
  """
  @spec default_partition(table_type()) :: String.t()
  def default_partition(table_type) when is_atom(table_type) do
    case table_type do
      # http_exchanges default partition was renamed during cutover migration
      :http_exchanges -> "http_exchanges_default_partition"
      _ -> "#{table_prefix(table_type)}_default"
    end
  end

  @doc """
  Returns the default partition name for http_exchanges (backward compatible).
  """
  @spec default_partition() :: String.t()
  def default_partition, do: "http_exchanges_default_partition"

  # ============================================================================
  # ID and String Helpers
  # ============================================================================

  @doc """
  Returns the first 8 characters of a UUID.

  ## Examples

      iex> Naming.short_tenant_id("88db662f-f514-439a-b1cc-11c0c67085bb")
      "88db662f"

      iex> Naming.short_tenant_id("88db662ff514439ab1cc11c0c67085bb")
      "88db662f"
  """
  @spec short_tenant_id(String.t()) :: String.t()
  def short_tenant_id(tenant_id) when is_binary(tenant_id) do
    tenant_id
    |> tenant_uuid!()
    |> String.replace("-", "")
    |> String.slice(0, 8)
  end

  @doc """
  Formats a year and week number into the week string format.

  ## Examples

      iex> Naming.week_string(2025, 1)
      "2025w01"

      iex> Naming.week_string(2025, 48)
      "2025w48"

      iex> Naming.week_string(2020, 53)
      "2020w53"
  """
  @spec week_string(integer(), integer()) :: String.t()
  def week_string(year, week) when is_integer(year) and is_integer(week) do
    "#{year}w#{String.pad_leading(Integer.to_string(week), 2, "0")}"
  end

  # ============================================================================
  # Partition Naming Functions
  # ============================================================================

  @doc """
  Returns the tenant partition name (LIST partition by tenant_id) for a specific table type.

  ## Examples

      iex> Naming.tenant_partition_name(:http_exchanges, "88db662f-f514-439a-b1cc-11c0c67085bb")
      "http_exchanges_tenant_88db662f"

      iex> Naming.tenant_partition_name(:websocket_sessions, "88db662f-f514-439a-b1cc-11c0c67085bb")
      "ws_sessions_tenant_88db662f"
  """
  @spec tenant_partition_name(table_type(), String.t()) :: String.t()
  def tenant_partition_name(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    "#{table_prefix(table_type)}_tenant_#{short_tenant_id(tenant_id)}"
  end

  @doc """
  Returns the tenant partition name for http_exchanges (backward compatible).

  ## Examples

      iex> Naming.tenant_partition_name("88db662f-f514-439a-b1cc-11c0c67085bb")
      "http_exchanges_tenant_88db662f"
  """
  @spec tenant_partition_name(String.t()) :: String.t()
  def tenant_partition_name(tenant_id) when is_binary(tenant_id) do
    tenant_partition_name(@default_table_type, tenant_id)
  end

  @doc """
  Returns the default sub-partition name for a tenant's RANGE-partitioned table.

  This partition catches any rows that don't match existing week partitions,
  acting as a safety net to prevent insert failures.

  ## Examples

      iex> Naming.tenant_default_partition_name(:http_exchanges, "88db662f-f514-439a-b1cc-11c0c67085bb")
      "http_exchanges_tenant_88db662f_default"

      iex> Naming.tenant_default_partition_name(:websocket_sessions, "88db662f-f514-439a-b1cc-11c0c67085bb")
      "ws_sessions_tenant_88db662f_default"
  """
  @spec tenant_default_partition_name(table_type(), String.t()) :: String.t()
  def tenant_default_partition_name(table_type, tenant_id)
      when is_atom(table_type) and is_binary(tenant_id) do
    "#{tenant_partition_name(table_type, tenant_id)}_default"
  end

  @doc """
  Returns the week partition name (RANGE partition) for a specific table type.

  ## Examples

      iex> Naming.week_partition_name(:http_exchanges, "88db662f-...", 2025, 48)
      "http_exchanges_tenant_88db662f_2025w48"

      iex> Naming.week_partition_name(:websocket_sessions, "88db662f-...", 2025, 48)
      "ws_sessions_tenant_88db662f_2025w48"
  """
  @spec week_partition_name(table_type(), String.t(), integer(), integer()) :: String.t()
  def week_partition_name(table_type, tenant_id, year, week)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    "#{tenant_partition_name(table_type, tenant_id)}_#{week_string(year, week)}"
  end

  @doc """
  Returns the week partition name for http_exchanges (backward compatible).

  ## Examples

      iex> Naming.week_partition_name("88db662f-f514-439a-b1cc-11c0c67085bb", 2025, 48)
      "http_exchanges_tenant_88db662f_2025w48"
  """
  @spec week_partition_name(String.t(), integer(), integer()) :: String.t()
  def week_partition_name(tenant_id, year, week)
      when is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    week_partition_name(@default_table_type, tenant_id, year, week)
  end

  # ============================================================================
  # Partition Name Parsing
  # ============================================================================

  @doc """
  Parses a partition name back into its components.

  Returns `{:ok, map}` with the parsed components including table_type,
  or `:error` if the format is invalid.

  ## Examples

      iex> Naming.parse_partition_name("http_exchanges_tenant_88db662f")
      {:ok, %{table_type: :http_exchanges, tenant_short_id: "88db662f", year: nil, week: nil}}

      iex> Naming.parse_partition_name("ws_sessions_tenant_88db662f_2025w48")
      {:ok, %{table_type: :websocket_sessions, tenant_short_id: "88db662f", year: 2025, week: 48}}

      iex> Naming.parse_partition_name("invalid_name")
      :error
  """
  @spec parse_partition_name(String.t()) ::
          {:ok,
           %{
             table_type: table_type(),
             tenant_short_id: String.t(),
             year: integer() | nil,
             week: integer() | nil
           }}
          | :error
  def parse_partition_name(name) when is_binary(name) do
    # Try each prefix pattern
    prefixes = Map.keys(@prefix_to_table_type) |> Enum.join("|")

    cond do
      # Hour and day partition formats: {prefix}_tenant_{short_id}_h{YYYYMMDDHH}
      # and {prefix}_tenant_{short_id}_d{YYYYMMDD}
      match =
          Regex.run(~r/^(#{prefixes})_tenant_([a-f0-9]{8})_(h\d{10}|d\d{8})$/, name) ->
        [_, prefix, short_id, suffix] = match

        case Period.parse_suffix(suffix) do
          {:ok, period} ->
            {:ok,
             %{
               table_type: Map.fetch!(@prefix_to_table_type, prefix),
               tenant_short_id: short_id,
               year: nil,
               week: nil,
               period: period
             }}

          :error ->
            :error
        end

      # Week partition format: {prefix}_tenant_{short_id}_{year}w{week}
      match =
          Regex.run(~r/^(#{prefixes})_tenant_([a-f0-9]{8})_(\d{4})w(\d{2})$/, name) ->
        [_, prefix, short_id, year_str, week_str] = match
        year = String.to_integer(year_str)
        week = String.to_integer(week_str)

        {:ok,
         %{
           table_type: Map.fetch!(@prefix_to_table_type, prefix),
           tenant_short_id: short_id,
           year: year,
           week: week,
           period: Period.new(:week, {year, week})
         }}

      # Month partition format: {prefix}_tenant_{short_id}_m{YYYYMM}
      match =
          Regex.run(~r/^(#{prefixes})_tenant_([a-f0-9]{8})_m(\d{6})$/, name) ->
        [_, prefix, short_id, month_str] = match

        case Period.parse_suffix("m" <> month_str) do
          {:ok, period} ->
            {:ok,
             %{
               table_type: Map.fetch!(@prefix_to_table_type, prefix),
               tenant_short_id: short_id,
               year: nil,
               week: nil,
               period: period
             }}

          :error ->
            :error
        end

      # Tenant partition format: {prefix}_tenant_{short_id}
      match = Regex.run(~r/^(#{prefixes})_tenant_([a-f0-9]{8})$/, name) ->
        [_, prefix, short_id] = match

        {:ok,
         %{
           table_type: Map.fetch!(@prefix_to_table_type, prefix),
           tenant_short_id: short_id,
           year: nil,
           week: nil,
           period: nil
         }}

      true ->
        :error
    end
  end

  # ============================================================================
  # Date/Week Utilities
  # ============================================================================

  @doc """
  Returns the week start date (Monday) for a given ISO year and week.

  ## Examples

      iex> Naming.week_start_date(2025, 1)
      ~D[2024-12-30]

      iex> Naming.week_start_date(2025, 48)
      ~D[2025-11-24]
  """
  @spec week_start_date(integer(), integer()) :: Date.t()
  def week_start_date(year, week) when is_integer(year) and is_integer(week) do
    # ISO week 1 contains January 4th
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end

  @doc """
  Returns the ISO year and week for a given date.

  ## Examples

      iex> Naming.date_to_week(~D[2025-12-01])
      {2025, 49}
  """
  @spec date_to_week(Date.t()) :: {integer(), integer()}
  def date_to_week(%Date{} = date) do
    :calendar.iso_week_number(Date.to_erl(date))
  end

  @doc """
  Returns the current ISO year and week.
  """
  @spec current_week() :: {integer(), integer()}
  def current_week do
    date_to_week(Date.utc_today())
  end

  # ============================================================================
  # File Storage Paths
  # ============================================================================

  @doc """
  Returns the file storage path for a tenant and week for a specific table type.

  Returns nil for table types that don't use file storage (websocket_sessions, pipeline_executions).

  ## Examples

      iex> Naming.week_storage_path(:http_exchanges, "88db662f-...", 2025, 48)
      "88db662f-.../http/2025w48"

      iex> Naming.week_storage_path(:websocket_messages, "88db662f-...", 2025, 48)
      "88db662f-.../websocket/2025w48"

      iex> Naming.week_storage_path(:websocket_sessions, "88db662f-...", 2025, 48)
      nil
  """
  @spec week_storage_path(table_type(), String.t(), integer(), integer()) :: String.t() | nil
  def week_storage_path(table_type, tenant_id, year, week)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(year) and
             is_integer(week) do
    case get_config(table_type, :storage_subdir) do
      nil -> nil
      subdir -> Path.join([tenant_id, subdir, week_string(year, week)])
    end
  end

  @doc """
  Returns the file storage path for http_exchanges (backward compatible).

  ## Examples

      iex> Naming.week_storage_path("88db662f-f514-439a-b1cc-11c0c67085bb", 2025, 48)
      "88db662f-f514-439a-b1cc-11c0c67085bb/http/2025w48"
  """
  @spec week_storage_path(String.t(), integer(), integer()) :: String.t()
  def week_storage_path(tenant_id, year, week) do
    week_storage_path(@default_table_type, tenant_id, year, week)
  end

  # ============================================================================
  # Generic Period-based Functions
  # ============================================================================

  @doc """
  Returns the partition name for a given table type, tenant, and Period.

  ## Examples

      iex> Naming.partition_name(:http_exchanges, "88db662f-...", Period.new(:hour, ~U[2026-03-16 05:00:00Z]))
      "http_exchanges_tenant_88db662f_h2026031605"

      iex> Naming.partition_name(:http_exchanges, "88db662f-...", Period.new(:day, ~D[2026-03-16]))
      "http_exchanges_tenant_88db662f_d20260316"

      iex> Naming.partition_name(:http_exchanges, "88db662f-...", Period.new(:week, {2026, 11}))
      "http_exchanges_tenant_88db662f_2026w11"

      iex> Naming.partition_name(:http_exchanges, "88db662f-...", Period.new(:month, {2026, 3}))
      "http_exchanges_tenant_88db662f_m202603"
  """
  @spec partition_name(table_type(), String.t(), Period.t()) :: String.t()
  def partition_name(table_type, tenant_id, %Period{} = period)
      when is_atom(table_type) and is_binary(tenant_id) do
    "#{tenant_partition_name(table_type, tenant_id)}_#{Period.name_suffix(period)}"
  end

  @doc """
  Returns the file storage path for a given table type, tenant, and Period.

  Returns nil for table types that don't use file storage.

  ## Examples

      iex> Naming.storage_path(:http_exchanges, "tenant-id", Period.new(:day, ~D[2026-03-16]))
      "tenant-id/http/d20260316"

      iex> Naming.storage_path(:http_exchanges, "tenant-id", Period.new(:week, {2026, 11}))
      "tenant-id/http/2026w11"

      iex> Naming.storage_path(:http_exchanges, "tenant-id", Period.new(:month, {2026, 3}))
      "tenant-id/http/m202603"
  """
  @spec storage_path(table_type(), String.t(), Period.t()) :: String.t() | nil
  def storage_path(table_type, tenant_id, %Period{} = period)
      when is_atom(table_type) and is_binary(tenant_id) do
    case get_config(table_type, :storage_subdir) do
      nil -> nil
      subdir -> Path.join([tenant_uuid!(tenant_id), subdir, Period.name_suffix(period)])
    end
  end

  @doc """
  Returns `tenant_id` unchanged when it is a UUID (hyphenated or 32 hex
  digits, any case); raises `ArgumentError` otherwise.

  A tenant id becomes a partition table name (`short_tenant_id/1`), a SQL
  literal (`Manager.create_tenant_partition/2`) and an `rm_rf` path segment
  (`storage_path/3`). Every caller passes a database uuid today; checking
  here keeps that from being the only thing standing between a stray value
  and those three sinks.
  """
  @spec tenant_uuid!(String.t()) :: String.t()
  def tenant_uuid!(tenant_id) when is_binary(tenant_id) do
    if Regex.match?(~r/\A[0-9a-f]{8}(-?[0-9a-f]{4}){3}-?[0-9a-f]{12}\z/i, tenant_id) do
      tenant_id
    else
      raise ArgumentError, "not a tenant uuid: #{inspect(tenant_id)}"
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp get_config(table_type, key) do
    case Map.fetch(@table_configs, table_type) do
      {:ok, config} -> Map.fetch!(config, key)
      :error -> raise ArgumentError, "Unknown table type: #{inspect(table_type)}"
    end
  end
end
