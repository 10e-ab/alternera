defmodule Alternera.Landscape.KeyExchangeInventory do
  @moduledoc """
  The crypto inventory behind the Quantum readiness page: for each host
  traffic reached over TLS, how its connections' key exchange stood over a
  window, read from the `key_exchange` and `tls_version` the recorder
  writes on every connection row (`Alternera.SSL.KeyExchange`).

  Two directions:

    * **Upstream**, the hosts the proxy calls: `outbound_connections`, plus
      the passthrough tunnels of `inbound_connections`, whose key exchange
      the client agreed with that host itself (the proxy relays it).
    * **Inbound**, the hosts clients call through the proxy: the other
      `inbound_connections`, keyed by the host the client asked for
      (`target_host`, else the SNI). Their key exchange is the client's
      leg to the proxy.

  A connection counts when it was alive during the window, as the Systems
  page counts traffic (`Proxy.HostTrafficSummary.window_sql/0`). Only TLS
  connections are read: one without TLS has no key exchange to weigh.

  Each connection is one of four, as `KeyExchange.kind/2` sorts it:
  post-quantum, classical (TLS 1.3 with a classical group), TLS 1.2 (any
  recorded version other than TLS 1.3: 1.2, or an older or unknown one, all
  of which agree only a classical key exchange), or unrecorded (TLS 1.3
  from before the group was recorded, which claims nothing). Host names are
  read lower-cased; an inbound connection that named no host (no target
  host and no SNI) is left out, having no host to list. The hosts then go to the systems
  `Landscape.Matcher` gives them, a system per direction on one entry; a
  host no system claims is an entry of its own.

  `clients/3` adds the clients whose hello offered no post-quantum group,
  known only where the proxy reads the hello first (reverse sites and
  passthrough, `client_offered_post_quantum`).

  Each host also counts the connections the key exchange policy marked as
  would refuse and those it does not cover, and keeps the names the policy
  looks it up by; `with_policy/2` puts the tenant's policy on the entries
  (`SSL.KeyExchangePolicy`): each host's mode as it stands now and the
  exception that sets it.
  """

  require Logger

  alias Alternera.CSVFormula
  alias Alternera.Landscape.Matcher
  alias Alternera.Proxy.HostTrafficSummary
  alias Alternera.Repo
  alias Alternera.SSL.KeyExchange
  alias Alternera.SSL.KeyExchangePolicy

  @type kind :: :post_quantum | :mixed | :classical | :tls12 | :unrecorded
  @type direction :: :upstream | :inbound

  @type host_row :: %{
          direction: direction(),
          host: String.t(),
          ports: [pos_integer()],
          post_quantum: non_neg_integer(),
          classical: non_neg_integer(),
          tls12: non_neg_integer(),
          unrecorded: non_neg_integer(),
          groups: [String.t()],
          versions: [String.t()],
          last_classical_at: DateTime.t() | nil,
          would_refuse: non_neg_integer(),
          uncovered: non_neg_integer(),
          policy_hosts: [String.t()],
          site_hosts: [String.t()]
        }

  @type entry :: %{
          id: String.t(),
          direction: direction(),
          system: %{id: String.t(), name: String.t()} | nil,
          hosts: [host_row()],
          post_quantum: non_neg_integer(),
          classical: non_neg_integer(),
          tls12: non_neg_integer(),
          unrecorded: non_neg_integer(),
          groups: [String.t()],
          versions: [String.t()],
          last_classical_at: DateTime.t() | nil,
          would_refuse: non_neg_integer(),
          uncovered: non_neg_integer(),
          kind: kind()
        }

  # A connection's flags, in SQL, as `KeyExchange.kind/2` reads them.
  @pq "COALESCE(key_exchange ILIKE '%mlkem%' OR key_exchange ILIKE '%kyber%', false)"
  @tls13 "tls_version IN ('TLS 1.3', 'TLSv1.3')"

  defp sql({host, port, table, only, uncovered, policy_host, site}) do
    """
    SELECT LOWER(#{host}), #{port}::bigint,
           COUNT(*) FILTER (WHERE #{@pq})::bigint,
           COUNT(*) FILTER (WHERE NOT #{@pq} AND #{@tls13} AND key_exchange IS NOT NULL)::bigint,
           COUNT(*) FILTER (WHERE NOT #{@pq} AND NOT #{@tls13})::bigint,
           COUNT(*) FILTER (WHERE NOT #{@pq} AND #{@tls13} AND key_exchange IS NULL)::bigint,
           ARRAY_AGG(DISTINCT key_exchange) FILTER (WHERE key_exchange IS NOT NULL),
           ARRAY_AGG(DISTINCT tls_version),
           MAX(connected_at) FILTER (WHERE NOT #{@pq} AND (key_exchange IS NOT NULL OR NOT #{@tls13})),
           COUNT(*) FILTER (WHERE key_exchange_would_refuse)::bigint,
           COUNT(*) FILTER (WHERE #{uncovered})::bigint,
           ARRAY_AGG(DISTINCT LOWER(#{policy_host})) FILTER (WHERE NOT #{uncovered} AND NOT #{site}),
           ARRAY_AGG(DISTINCT LOWER(#{policy_host})) FILTER (WHERE NOT #{uncovered} AND #{site})
    FROM #{table}
    WHERE #{HostTrafficSummary.window_sql()}
      AND tls_version IS NOT NULL AND tls_version <> ''
      AND #{host} IS NOT NULL AND #{host} <> ''
      #{only}
    GROUP BY 1, 2
    """
  end

  # {host column, port column, table, extra condition, not covered, policy
  # host} per source. A host is read lower-cased, as system host patterns
  # are stored, so `Example.com` and `example.com` are one row and both
  # match their system. An inbound TLS connection that named no host (no
  # target host and no SNI, a client dialling an address) has no host to
  # list and is left out.
  #
  # The last two follow `ConnectionRecorder`, which marks a connection as
  # would refuse: the connections the key exchange policy does not cover
  # (passthrough, whose TLS is the client's with the upstream, and the secure
  # ingress's outer handshake, `tls_to_proxy`), and the name the policy
  # looked the mode up by, which for an inbound connection is its SNI first,
  # not the host the row is listed under. The last says whether the row is
  # the reverse door's (`auth_method` `reverse_site`, which only that door
  # writes): its names are looked up with the site's own setting, the
  # forward door's with the tenant's alone (`site_hosts`).
  @reverse_door "COALESCE(auth_method = 'reverse_site', false)"
  @upstream_sources [
    {"host", "port", "outbound_connections", "", "false", "host", "false"},
    {"target_host", "target_port", "inbound_connections", "AND connection_type = 'passthrough'",
     "true", "target_host", "false"}
  ]
  @inbound_sources [
    {"COALESCE(NULLIF(target_host, ''), sni_hostname)", "target_port", "inbound_connections",
     "AND connection_type <> 'passthrough'", "COALESCE(tls_to_proxy, false)",
     "COALESCE(NULLIF(sni_hostname, ''), target_host)", @reverse_door}
  ]

  @clients_sql """
  SELECT COUNT(*) FILTER (WHERE NOT offered)::bigint, COUNT(*)::bigint
  FROM (
    SELECT COALESCE(client_id::text, client_ip) AS client,
           BOOL_OR(client_offered_post_quantum) AS offered
    FROM inbound_connections
    WHERE #{HostTrafficSummary.window_sql()}
      AND client_offered_post_quantum IS NOT NULL
    GROUP BY 1
  ) clients
  WHERE client IS NOT NULL
  """

  @kind_order [:tls12, :classical, :mixed, :post_quantum, :unrecorded]

  # The connections the key exchange policy marked as would refuse
  # (`key_exchange_would_refuse`, written by the recorder under Require in
  # report-only mode), by host. An inbound row's host is its SNI, else the
  # host it asked for: the name the policy looked up.
  defp would_refuse_sql(host, table, direction) do
    """
    SELECT LOWER(#{host}), '#{direction}', COUNT(*)::bigint,
           COUNT(*) FILTER (WHERE NOT #{@tls13})::bigint,
           MODE() WITHIN GROUP (ORDER BY key_exchange),
           MAX(connected_at)
    FROM #{table}
    WHERE #{HostTrafficSummary.window_sql()}
      AND key_exchange_would_refuse
      AND #{host} IS NOT NULL AND #{host} <> ''
    GROUP BY 1
    """
  end

  @would_refuse_sources [
    {"host", "outbound_connections", "upstream"},
    {"COALESCE(NULLIF(sni_hostname, ''), target_host)", "inbound_connections", "client"}
  ]

  # One reverse site's client connections on the reverse door, matched by
  # SNI to its exact hostnames ($5) and its `*.suffix` hostnames as LIKE
  # patterns ($6). No other site can hold a name these cover: a save refuses
  # a hostname that overlaps another site's (`ReverseSite.Changes.ManageHostnames`).
  @site_sql """
  SELECT COUNT(*)::bigint,
         COUNT(*) FILTER (WHERE #{@pq})::bigint,
         COUNT(*) FILTER (WHERE key_exchange_would_refuse)::bigint,
         COUNT(DISTINCT COALESCE(client_id::text, client_ip))
           FILTER (WHERE key_exchange_would_refuse)::bigint
  FROM inbound_connections
  WHERE #{HostTrafficSummary.window_sql()}
    AND tls_version IS NOT NULL AND tls_version <> ''
    AND #{@reverse_door}
    AND connection_type <> 'passthrough'
    AND NOT COALESCE(tls_to_proxy, false)
    AND (LOWER(sni_hostname) = ANY($5) OR LOWER(sni_hostname) LIKE ANY($6))
  """

  @doc """
  A reverse site's TLS client connections on the reverse door over
  `from..to`, by the SNI its `hostnames` match: `connections`, how many were `post_quantum`, how many
  the policy marked as `would_refuse` (Require in report-only mode) and
  from how many `refused_clients` (a client id, else an address). A
  handshake that Require refused is not recorded, so it is not counted.
  """
  @spec site_summary(binary(), [String.t()], DateTime.t(), DateTime.t()) ::
          {:ok, map()} | {:error, term()}
  def site_summary(tenant_id, hostnames, %DateTime{} = from, %DateTime{} = to) do
    hosts = Enum.map(hostnames, &String.downcase/1)
    {wildcards, exact} = Enum.split_with(hosts, &String.starts_with?(&1, "*."))
    patterns = Enum.map(wildcards, fn "*" <> suffix -> "%" <> like_escape(suffix) end)
    params = HostTrafficSummary.window_params(tenant_id, from, to) ++ [exact, patterns]

    query_site_summary(params)
  end

  defp query_site_summary(params) do
    case Repo.query(@site_sql, params) do
      {:ok, %{rows: [[connections, post_quantum, would_refuse, refused_clients]]}} ->
        {:ok,
         %{
           connections: connections,
           post_quantum: post_quantum,
           would_refuse: would_refuse,
           refused_clients: refused_clients
         }}

      {:error, error} = failure ->
        Logger.error("Key exchange site summary failed: #{inspect(error)}")
        failure
    end
  end

  defp like_escape(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  @doc """
  The tenant's TLS hosts over `from..to`, one row per direction and host,
  with their connections counted by key exchange (`host_row/0`). Returns
  `{:error, reason}` when any read fails: a partial inventory would call a
  host better than it is.
  """
  @spec read(binary(), DateTime.t(), DateTime.t()) :: {:ok, [host_row()]} | {:error, term()}
  def read(tenant_id, %DateTime{} = from, %DateTime{} = to) do
    params = HostTrafficSummary.window_params(tenant_id, from, to)

    with {:ok, upstream} <- read_sources(@upstream_sources, params, :upstream),
         {:ok, inbound} <- read_sources(@inbound_sources, params, :inbound) do
      {:ok, merge_hosts(upstream ++ inbound)}
    end
  end

  defp read_sources(sources, params, direction) do
    Enum.reduce_while(sources, {:ok, []}, fn source, {:ok, acc} ->
      table = elem(source, 2)

      case Repo.query(sql(source), params) do
        {:ok, %{rows: rows}} ->
          {:cont, {:ok, acc ++ Enum.map(rows, &host_row(direction, &1))}}

        {:error, error} ->
          Logger.error(
            "Failed to read the key exchange of #{direction} #{table}: #{inspect(error)}"
          )

          {:halt, {:error, error}}
      end
    end)
  end

  defp host_row(direction, [
         host,
         port,
         pq,
         classical,
         tls12,
         unrecorded,
         groups,
         versions,
         last,
         would_refuse,
         uncovered,
         policy_hosts,
         site_hosts
       ]) do
    %{
      direction: direction,
      host: host,
      ports: if(port, do: [port], else: []),
      post_quantum: pq,
      classical: classical,
      tls12: tls12,
      unrecorded: unrecorded,
      groups: groups || [],
      versions: versions || [],
      last_classical_at: utc(last),
      would_refuse: would_refuse,
      uncovered: uncovered,
      policy_hosts: policy_hosts || [],
      site_hosts: site_hosts || []
    }
  end

  defp utc(nil), do: nil
  defp utc(%DateTime{} = at), do: at
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  # One row per direction, host and port came back; the page reads hosts.
  defp merge_hosts(rows) do
    rows
    |> Enum.group_by(&{&1.direction, &1.host})
    |> Enum.map(fn {{direction, host}, rows} ->
      rows
      |> sum_counts()
      |> Map.merge(%{
        direction: direction,
        host: host,
        ports: rows |> Enum.flat_map(& &1.ports) |> Enum.uniq() |> Enum.sort(),
        policy_hosts: rows |> Enum.flat_map(& &1.policy_hosts) |> Enum.uniq() |> Enum.sort(),
        site_hosts: rows |> Enum.flat_map(& &1.site_hosts) |> Enum.uniq() |> Enum.sort()
      })
    end)
    |> Enum.sort_by(&{&1.direction, &1.host})
  end

  @doc """
  The hosts whose connections over `from..to` the key exchange policy
  marked as would refuse (Require in report-only mode, and the connection
  was not post-quantum), most connections first: per host its direction
  (`:upstream` or `:client`), connections, how many of them were TLS 1.2,
  the group most of them used and the last one's time.
  """
  @spec would_refuse(binary(), DateTime.t(), DateTime.t()) ::
          {:ok,
           [
             %{
               host: String.t(),
               direction: :upstream | :client,
               connections: pos_integer(),
               tls12: non_neg_integer(),
               group: String.t() | nil,
               last_at: DateTime.t() | nil
             }
           ]}
          | {:error, term()}
  def would_refuse(tenant_id, %DateTime{} = from, %DateTime{} = to) do
    params = HostTrafficSummary.window_params(tenant_id, from, to)

    @would_refuse_sources
    |> Enum.reduce_while({:ok, []}, fn {host, table, direction}, {:ok, acc} ->
      case Repo.query(would_refuse_sql(host, table, direction), params) do
        {:ok, %{rows: rows}} ->
          {:cont, {:ok, acc ++ Enum.map(rows, &would_refuse_row/1)}}

        {:error, error} ->
          Logger.error("Failed to read the would-refuse #{table}: #{inspect(error)}")
          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.sort_by(rows, &{-&1.connections, &1.host})}
      error -> error
    end
  end

  defp would_refuse_row([host, direction, connections, tls12, group, last]) do
    %{
      host: host,
      direction: String.to_existing_atom(direction),
      connections: connections,
      tls12: tls12,
      group: group,
      last_at: utc(last)
    }
  end

  @doc """
  The clients whose hello offered no post-quantum group, out of those whose
  offer is known, over `from..to`: `{:ok, %{classical_only: n, known: m}}`.
  A client is its client id, else its address.
  """
  @spec clients(binary(), DateTime.t(), DateTime.t()) ::
          {:ok, %{classical_only: non_neg_integer(), known: non_neg_integer()}}
          | {:error, term()}
  def clients(tenant_id, %DateTime{} = from, %DateTime{} = to) do
    case Repo.query(@clients_sql, HostTrafficSummary.window_params(tenant_id, from, to)) do
      {:ok, %{rows: [[classical_only, known]]}} ->
        {:ok, %{classical_only: classical_only, known: known}}

      {:error, error} ->
        Logger.error("Failed to count the clients' key exchange offers: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  The host rows as entries (`entry/0`): the hosts of one system in one
  direction together, under that system (`systems`, id to name); a host no
  system claims alone. The weakest come first, then the busiest.
  """
  @spec entries([host_row()], Matcher.t(), %{String.t() => String.t()}) :: [entry()]
  def entries(rows, matcher, systems) do
    rows
    |> Enum.group_by(fn row ->
      case system_of(row, matcher) do
        nil -> {row.direction, {:host, row.host}}
        system_id -> {row.direction, {:system, system_id}}
      end
    end)
    |> Enum.map(fn {{direction, owner}, hosts} -> entry(direction, owner, hosts, systems) end)
    |> Enum.sort_by(&{kind_rank(&1.kind), -connections(&1), name(&1)})
  end

  defp system_of(row, matcher) do
    Enum.find_value([nil | row.ports], &Matcher.system_for(matcher, row.host, &1))
  end

  defp entry(direction, owner, hosts, systems) do
    hosts = Enum.sort_by(hosts, &{-connections(&1), &1.host})

    {id, system} =
      case owner do
        {:system, system_id} ->
          {"#{direction}-system-#{system_id}",
           %{id: system_id, name: Map.get(systems, system_id, "Unnamed system")}}

        {:host, host} ->
          {"#{direction}-host-#{host}", nil}
      end

    counts = sum_counts(hosts)

    counts
    |> Map.merge(%{id: id, direction: direction, system: system, hosts: hosts})
    |> Map.put(:kind, kind(counts))
  end

  defp sum_counts(rows) do
    %{
      post_quantum: sum(rows, :post_quantum),
      classical: sum(rows, :classical),
      tls12: sum(rows, :tls12),
      unrecorded: sum(rows, :unrecorded),
      would_refuse: sum(rows, :would_refuse),
      uncovered: sum(rows, :uncovered),
      groups: rows |> Enum.flat_map(& &1.groups) |> Enum.uniq() |> Enum.sort(),
      versions: rows |> Enum.flat_map(& &1.versions) |> Enum.uniq() |> Enum.sort(:desc),
      last_classical_at:
        rows |> Enum.map(& &1.last_classical_at) |> Enum.reject(&is_nil/1) |> latest()
    }
  end

  defp latest([]), do: nil
  defp latest(times), do: Enum.max(times, DateTime)

  defp sum(rows, key), do: rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()

  @doc """
  How a host or entry stands, from its counts: `:post_quantum` when every
  connection whose group is known was, `:mixed` when some were, `:classical`
  when none were and some were TLS 1.3, `:tls12` when every known one was TLS
  1.2, and `:unrecorded` when no connection recorded its group.
  """
  @spec kind(map()) :: kind()
  def kind(%{post_quantum: pq, classical: classical, tls12: tls12}) do
    cond do
      pq + classical + tls12 == 0 -> :unrecorded
      classical + tls12 == 0 -> :post_quantum
      pq > 0 -> :mixed
      classical > 0 -> :classical
      true -> :tls12
    end
  end

  @doc "The connections of a host or entry, every kind together."
  @spec connections(map()) :: non_neg_integer()
  def connections(counts),
    do: counts.post_quantum + counts.classical + counts.tls12 + counts.unrecorded

  @doc "The connections whose group is known, the ones a share is out of."
  @spec known(map()) :: non_neg_integer()
  def known(counts), do: counts.post_quantum + counts.classical + counts.tls12

  @doc "The strongest group seen: a post-quantum one first, then the first by name."
  @spec best_group(map()) :: String.t() | nil
  def best_group(%{groups: groups}),
    do: Enum.find(groups, &KeyExchange.post_quantum?/1) || List.first(groups)

  @doc """
  The page's figures over the host rows: connections by kind, and the
  upstream hosts that are not wholly post-quantum, and of those, the ones
  that still used TLS 1.2.
  """
  @spec totals([host_row()]) :: map()
  def totals(rows) do
    upstream = Enum.filter(rows, &(&1.direction == :upstream))
    known_upstream = Enum.reject(upstream, &(kind(&1) == :unrecorded))

    rows
    |> sum_counts()
    |> Map.take([:post_quantum, :classical, :tls12, :unrecorded])
    |> Map.merge(%{
      upstream_hosts: length(upstream),
      upstream_classical: Enum.count(known_upstream, &(kind(&1) != :post_quantum)),
      upstream_tls12: Enum.count(upstream, &(&1.tls12 > 0))
    })
  end

  @doc """
  One system's key exchange, the line on its own page: the host rows the
  matcher gives to `system_id`, both directions together, as `kind/1` reads
  their counts, with its hosts, the ones whose key exchange was recorded,
  the ones of those not wholly post-quantum, and the ones that used TLS 1.2
  (a host on both directions counts once). `nil` when
  no TLS connection reached any of its hosts.
  """
  @spec for_system([host_row()], Matcher.t() | nil, String.t()) :: map() | nil
  def for_system(_rows, nil, _system_id), do: nil

  def for_system(rows, matcher, system_id) do
    case Enum.filter(rows, &(system_of(&1, matcher) == system_id)) do
      [] ->
        nil

      own ->
        known = Enum.reject(own, &(kind(&1) == :unrecorded))
        counts = sum_counts(own)

        %{
          kind: kind(counts),
          connections: connections(counts),
          hosts: own |> Enum.map(& &1.host) |> Enum.uniq() |> length(),
          known_hosts: known |> Enum.map(& &1.host) |> Enum.uniq() |> length(),
          classical_hosts:
            known
            |> Enum.reject(&(kind(&1) == :post_quantum))
            |> Enum.map(& &1.host)
            |> Enum.uniq()
            |> length(),
          tls12_hosts:
            own |> Enum.filter(&(&1.tls12 > 0)) |> Enum.map(& &1.host) |> Enum.uniq() |> length()
        }
    end
  end

  @doc """
  The entries with the tenant's key exchange policy on each host and entry
  (`settings`, the tenant's cached settings). A host gets `policies`: its
  mode as the policy stands now for each name the policy looks it up by
  (`policy_hosts`; `KeyExchangePolicy.mode_for/3`, `:upstream` for an
  upstream host, `:client` for an inbound one), with the exception pattern
  that sets it, and `%{mode: :not_covered}` when some of its connections are
  ones the policy does not cover. An entry gets its hosts' policies without
  repeats. Most hosts have one. `site_of` gives the reverse site that
  serves a client host, or nil: a site's own setting applies to the names
  its reverse-door connections were for (`site_hosts`,
  `KeyExchangePolicy.site_mode_for/3`), not to the forward door's.

  The mode is today's, the `would_refuse` counts are what the window
  recorded: a host marked under Require in report-only mode keeps its marks
  after the policy changes.
  """
  @spec with_policy([entry()], map(), (String.t() -> map() | nil)) :: [map()]
  def with_policy(entries, settings, site_of \\ fn _host -> nil end) do
    exceptions = Map.get(settings, :key_exchange_exceptions, [])

    Enum.map(entries, fn entry ->
      direction = policy_direction(entry.direction)

      hosts =
        Enum.map(entry.hosts, fn host ->
          Map.put(host, :policies, host_policies(host, settings, exceptions, direction, site_of))
        end)

      entry
      |> Map.put(:hosts, hosts)
      |> Map.put(:policies, hosts |> Enum.flat_map(& &1.policies) |> Enum.uniq())
    end)
  end

  defp host_policies(host, settings, exceptions, direction, site_of) do
    # The forward door's names follow the tenant; the reverse door's the
    # site that served them (`site_hosts`).
    named =
      Enum.map(host.policy_hosts, &{&1, fn _name -> nil end}) ++
        Enum.map(Map.get(host, :site_hosts, []), &{&1, site_of})

    covered =
      Enum.map(named, fn {name, site_of} ->
        exception = KeyExchangePolicy.exception_for(exceptions, direction, name)

        %{
          mode: host_mode(settings, direction, name, site_of),
          exception: exception && exception["pattern"]
        }
      end)

    uncovered = if host.uncovered > 0, do: [%{mode: :not_covered, exception: nil}], else: []
    Enum.uniq(covered ++ uncovered)
  end

  # A client host a reverse site serves is under the site's own setting,
  # when it has one.
  defp host_mode(settings, :client, name, site_of) do
    case site_of.(name) do
      %{} = site -> KeyExchangePolicy.site_mode_for(settings, site, name)
      nil -> KeyExchangePolicy.mode_for(settings, :client, name)
    end
  end

  defp host_mode(settings, direction, name, _site_of),
    do: KeyExchangePolicy.mode_for(settings, direction, name)

  # The inventory says inbound, the policy says client: the same leg, the
  # client's connection to the proxy.
  defp policy_direction(:upstream), do: :upstream
  defp policy_direction(:inbound), do: :client

  defp kind_rank(kind), do: Enum.find_index(@kind_order, &(&1 == kind))

  defp name(%{system: %{name: name}}), do: name
  defp name(%{hosts: [%{host: host} | _]}), do: host

  @doc """
  The entries as an export, one line per host: CSV (`:csv`) or JSON
  (`:json`), with the system it belongs to, its would-refuse connections
  and, after `with_policy/2`, the host's policy mode (`prefer`, `report`,
  `require`, `classical_only`, or `not_covered` for connections the policy
  does not cover; several joined by `;`) and the exception patterns that
  set it. A CSV text cell that would run as a spreadsheet formula is
  written as text (`CSVFormula`).
  """
  @spec export([entry()], :csv | :json) :: String.t()
  def export(entries, format) do
    lines =
      for entry <- entries, host <- entry.hosts do
        %{
          "system" => entry.system && entry.system.name,
          "host" => host.host,
          "ports" => host.ports,
          "direction" => Atom.to_string(entry.direction),
          "key_exchange" => Atom.to_string(kind(host)),
          "post_quantum_connections" => host.post_quantum,
          "classical_connections" => host.classical,
          "tls12_connections" => host.tls12,
          "unrecorded_connections" => host.unrecorded,
          "groups" => host.groups,
          "tls_versions" => host.versions,
          "last_classical_at" =>
            host.last_classical_at && DateTime.to_iso8601(host.last_classical_at),
          "policy" => policy_value(host, & &1.mode),
          "policy_exception" => policy_value(host, & &1.exception),
          "would_refuse_connections" => host.would_refuse
        }
      end

    encode(lines, format)
  end

  @columns ~w(system host ports direction key_exchange post_quantum_connections
              classical_connections tls12_connections unrecorded_connections groups
              tls_versions last_classical_at policy policy_exception
              would_refuse_connections)

  # An export of entries `with_policy/2` did not see leaves the policy out.
  defp policy_value(%{policies: policies}, field) do
    case policies |> Enum.map(field) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> nil
      values -> Enum.map_join(values, ";", &to_string/1)
    end
  end

  defp policy_value(_host, _field), do: nil

  defp encode(lines, :json), do: Jason.encode!(lines, pretty: true)

  defp encode(lines, :csv) do
    rows = Enum.map(lines, fn line -> Enum.map(@columns, &csv_cell(line[&1])) end)

    [@columns | rows]
    |> NimbleCSV.RFC4180.dump_to_iodata()
    |> IO.iodata_to_binary()
  end

  # A host name comes from what a client sent and a system's name from a
  # tenant member, so a text cell is kept from running as a formula.
  defp csv_cell(nil), do: ""
  defp csv_cell(list) when is_list(list), do: list |> Enum.join(" ") |> csv_cell()
  defp csv_cell(text) when is_binary(text), do: CSVFormula.neutralise(text)
  defp csv_cell(value), do: to_string(value)
end
