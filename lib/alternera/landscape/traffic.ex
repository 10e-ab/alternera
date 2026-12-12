defmodule Alternera.Landscape.Traffic do
  @moduledoc """
  The traffic of systems, and the hosts no system claims (spec 070,
  FR-012 and FR-014), from `Proxy.HostTrafficSummary.for_tenant/4` read
  per host and port (`by: :host_port`).

  Each row of the summary goes to the system `Landscape.Matcher` gives its
  host and port, with no environment: recorded connections carry none. A
  row no system claims is unassigned unless its host was dismissed
  (`Landscape.DismissedHost`, every port of it).

  The summary is three grouped reads over the connection tables. Measured
  on 2026-12-12: about 5 ms over 30 days for the busiest dev tenant (7,300
  outbound connections, 175 hosts), and about 90 ms for the outbound read
  alone over a synthetic table of 2,000,000 connections (1,000,000 in the
  window, 800 hosts); the window's `OR` on `disconnected_at` makes it a
  scan of the tenant's rows, so a one-day window costs about half as much,
  not a thirtieth. The page loads it asynchronously, as the Metrics tab
  does. When it fails, the caller is told so and shows no figures.
  """

  alias Alternera.Landscape.Matcher
  alias Alternera.Proxy.HostTrafficSummary

  @type host_row :: %{
          host: String.t(),
          ports: [pos_integer()],
          connections: non_neg_integer(),
          bytes_sent: non_neg_integer(),
          bytes_received: non_neg_integer(),
          bytes_total: non_neg_integer(),
          protocols: [atom()]
        }

  @type totals :: %{
          hosts: non_neg_integer(),
          connections: non_neg_integer(),
          bytes_sent: non_neg_integer(),
          bytes_received: non_neg_integer(),
          bytes_total: non_neg_integer(),
          protocols: [atom()]
        }

  @protocol_order [:http1, :http2, :websocket, :passthrough, :tls]

  @doc "The tenant's traffic over `from..to`, per host and port."
  @spec read(String.t(), DateTime.t(), DateTime.t()) :: {:ok, [map()]} | {:error, term()}
  def read(tenant_id, from, to),
    do: HostTrafficSummary.for_tenant(tenant_id, from, to, by: :host_port)

  @doc """
  The rows of `rows` per system id, each merged per host (`host_row/0`),
  busiest first. Rows no system claims are under `nil`.
  """
  @spec by_system([map()], Matcher.t()) :: %{(String.t() | nil) => [host_row()]}
  def by_system(rows, matcher) do
    rows
    |> Enum.group_by(&Matcher.system_for(matcher, &1.host, &1.port))
    |> Map.new(fn {system_id, rows} -> {system_id, per_host(rows)} end)
  end

  @doc "The hosts of `system_id` with their traffic, busiest first."
  @spec for_system([map()], Matcher.t(), String.t()) :: [host_row()]
  def for_system(rows, matcher, system_id),
    do:
      rows
      |> Enum.filter(&(Matcher.system_for(matcher, &1.host, &1.port) == system_id))
      |> per_host()

  @doc """
  The hosts no system claims and that were not dismissed (`dismissed`, a
  set of hosts), busiest first.
  """
  @spec unassigned([map()], Matcher.t(), MapSet.t()) :: [host_row()]
  def unassigned(rows, matcher, dismissed) do
    rows
    |> Enum.filter(&is_nil(Matcher.system_for(matcher, &1.host, &1.port)))
    |> Enum.reject(&MapSet.member?(dismissed, &1.host))
    |> per_host()
  end

  @doc "The dismissed hosts that traffic reached in the window, with their figures."
  @spec dismissed([map()], Matcher.t(), MapSet.t()) :: [host_row()]
  def dismissed(rows, matcher, dismissed) do
    rows
    |> Enum.filter(
      &(MapSet.member?(dismissed, &1.host) and
          is_nil(Matcher.system_for(matcher, &1.host, &1.port)))
    )
    |> per_host()
  end

  @doc "Totals over host rows."
  @spec totals([host_row()]) :: totals()
  def totals(host_rows) do
    Enum.reduce(
      host_rows,
      %{
        hosts: 0,
        connections: 0,
        bytes_sent: 0,
        bytes_received: 0,
        bytes_total: 0,
        protocols: []
      },
      fn row, acc ->
        %{
          hosts: acc.hosts + 1,
          connections: acc.connections + row.connections,
          bytes_sent: acc.bytes_sent + row.bytes_sent,
          bytes_received: acc.bytes_received + row.bytes_received,
          bytes_total: acc.bytes_total + row.bytes_total,
          protocols: order_protocols(acc.protocols ++ row.protocols)
        }
      end
    )
  end

  defp per_host(rows) do
    rows
    |> Enum.group_by(& &1.host)
    |> Enum.map(fn {host, rows} ->
      %{
        host: host,
        ports:
          rows |> Enum.map(& &1.port) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort(),
        connections: sum(rows, :connections),
        bytes_sent: sum(rows, :bytes_sent),
        bytes_received: sum(rows, :bytes_received),
        bytes_total: sum(rows, :bytes_total),
        protocols: order_protocols(Enum.flat_map(rows, & &1.protocols))
      }
    end)
    |> Enum.sort_by(&{-&1.bytes_total, -&1.connections, &1.host})
  end

  defp sum(rows, key), do: rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()

  defp order_protocols(protocols), do: Enum.filter(@protocol_order, &(&1 in protocols))
end
