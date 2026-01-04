defmodule ReactiveProxy.Partition.Naming do
  @moduledoc """
  Provides naming conventions for PostgreSQL partitions.

  Partition names follow the format:
  - Tenant partition: `http_exchanges_tenant_{short_id}`
  - Week partition: `http_exchanges_tenant_{short_id}_{year}w{week}`

  Where:
  - `short_id` is the first 8 characters of the tenant UUID
  - `year` is the 4-digit year
  - `week` is the ISO week number, zero-padded to 2 digits
  """

  # After cutover, partitioned table is renamed to http_exchanges
  @parent_table "http_exchanges"
  @default_partition "http_exchanges_default_partition"

  @doc """
  Returns the parent partitioned table name.
  """
  @spec parent_table() :: String.t()
  def parent_table, do: @parent_table

  @doc """
  Returns the default partition name for unmatched tenant_ids.
  """
  @spec default_partition() :: String.t()
  def default_partition, do: @default_partition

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

  @doc """
  Returns the tenant partition name (LIST partition by tenant_id).

  ## Examples

      iex> Naming.tenant_partition_name("88db662f-f514-439a-b1cc-11c0c67085bb")
      "http_exchanges_tenant_88db662f"
  """
  @spec tenant_partition_name(String.t()) :: String.t()
  def tenant_partition_name(tenant_id) when is_binary(tenant_id) do
    "http_exchanges_tenant_#{short_tenant_id(tenant_id)}"
  end

  @doc """
  Returns the week partition name (RANGE partition by requested_at week).

  ## Examples

      iex> Naming.week_partition_name("88db662f-f514-439a-b1cc-11c0c67085bb", 2025, 48)
      "http_exchanges_tenant_88db662f_2025w48"

      iex> Naming.week_partition_name("88db662f-f514-439a-b1cc-11c0c67085bb", 2025, 1)
      "http_exchanges_tenant_88db662f_2025w01"
  """
  @spec week_partition_name(String.t(), integer(), integer()) :: String.t()
  def week_partition_name(tenant_id, year, week)
      when is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    "#{tenant_partition_name(tenant_id)}_#{week_string(year, week)}"
  end

  @doc """
  Parses a partition name back into its components.

  Returns `{:ok, map}` with the parsed components, or `:error` if the format is invalid.

  ## Examples

      iex> Naming.parse_partition_name("http_exchanges_tenant_88db662f")
      {:ok, %{tenant_short_id: "88db662f", year: nil, week: nil}}

      iex> Naming.parse_partition_name("http_exchanges_tenant_88db662f_2025w48")
      {:ok, %{tenant_short_id: "88db662f", year: 2025, week: 48}}

      iex> Naming.parse_partition_name("invalid_name")
      :error
  """
  @spec parse_partition_name(String.t()) ::
          {:ok, %{tenant_short_id: String.t(), year: integer() | nil, week: integer() | nil}}
          | :error
  def parse_partition_name(name) when is_binary(name) do
    cond do
      # Week partition format: http_exchanges_tenant_{short_id}_{year}w{week}
      match = Regex.run(~r/^http_exchanges_tenant_([a-f0-9]{8})_(\d{4})w(\d{2})$/, name) ->
        [_, short_id, year_str, week_str] = match

        {:ok,
         %{
           tenant_short_id: short_id,
           year: String.to_integer(year_str),
           week: String.to_integer(week_str)
         }}

      # Tenant partition format: http_exchanges_tenant_{short_id}
      match = Regex.run(~r/^http_exchanges_tenant_([a-f0-9]{8})$/, name) ->
        [_, short_id] = match
        {:ok, %{tenant_short_id: short_id, year: nil, week: nil}}

      true ->
        :error
    end
  end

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
  Returns the week end date (Sunday) for a given ISO year and week.
  """
  @spec week_end_date(integer(), integer()) :: Date.t()
  def week_end_date(year, week) when is_integer(year) and is_integer(week) do
    Date.add(week_start_date(year, week), 6)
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

  @doc """
  Returns the file storage path for a tenant and week.

  The path includes an `/http/` subdirectory to distinguish HTTP exchange
  body files from other tenant data (websocket, etc.).

  ## Examples

      iex> Naming.week_storage_path("88db662f-f514-439a-b1cc-11c0c67085bb", 2025, 48)
      "88db662f-f514-439a-b1cc-11c0c67085bb/http/2025w48"
  """
  @spec week_storage_path(String.t(), integer(), integer()) :: String.t()
  def week_storage_path(tenant_id, year, week) do
    Path.join([tenant_id, "http", week_string(year, week)])
  end
end
