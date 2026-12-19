defmodule Alternera.Landscape.Links do
  @moduledoc """
  The configuration that belongs to a system, derived by host matching
  (spec 070, FR-010 and FR-011). Nothing of it is stored: each call reads
  the tenant's objects and compares their hosts with the endpoints.

  The objects and the host each is compared by:

    * reverse sites: the **upstream** host and port (`upstream_host`,
      `upstream_port`), never the hostnames clients call the site by;
    * pipelines: `host_pattern`;
    * API definitions: each of `hosts`;
    * auth profiles: `host_pattern`;
    * upstream client certificates: each of `host_patterns`;
    * upstream CA certificates: `pinned_host`, when set.

  ## Full and partial

  An object's pattern is a **full** match of a system when every host it
  names belongs to the system:

    * an exact host is full when `Landscape.Matcher` gives the host (on the
      pattern's port) to the system, and is not the system's at all when it
      gives it to another one: a more specific endpoint of another system
      wins here as it does for traffic;
    * a `*.suffix` is full when an endpoint of the system covers it (the
      same or a shorter suffix, a compatible port) and no endpoint of
      another system lies inside it.

  It is a **partial** match when it is wider than the system or spans
  another one: it overlaps an endpoint of the system without being full (a
  pipeline on `*.example.com` and a system on `erp.example.com`). A glob or
  regular expression (the pattern tier) is compared with the system's exact
  endpoints only, and is never full: whether it overlaps a suffix cannot be
  decided in general. A pattern that matches every host (`*`) matches no
  system.

  An object with several hosts takes its best match: full when one of its
  hosts is full.

  ## Access

  Every member of a tenant may read all six kinds (each read policy asks
  for an enabled membership). The reverse site's also asks that the tenant
  be the actor's current one, which the user of an API key need not have,
  so an MCP client would see no sites. The objects are therefore read as
  the system, filtered to the tenant: call `read_objects/1` only once the
  caller's read of the system itself was authorized (`Landscape.Systems.get/3`
  as the caller). Only names, ids and hosts are read, and what a system's
  page shows beside them: a pipeline's `description`, an auth profile's
  `enabled`, a certificate's `active` and `valid_until`. A kind whose read
  failed comes back as `{:error, :failed}` (logged), never as an empty list.
  """

  require Ash.Query
  require Logger

  alias Alternera.HostPattern
  alias Alternera.Landscape.Matcher
  alias Alternera.SystemActor

  @type match :: :full | :partial
  @type link :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:hosts) => [String.t()],
          required(:match) => match(),
          optional(:description) => String.t() | nil,
          optional(:enabled) => boolean(),
          optional(:valid_until) => DateTime.t() | nil
        }
  @type kind ::
          :reverse_sites
          | :pipelines
          | :api_definitions
          | :auth_profiles
          | :client_certificates
          | :ca_certificates

  @kinds [
    :reverse_sites,
    :pipelines,
    :api_definitions,
    :auth_profiles,
    :client_certificates,
    :ca_certificates
  ]

  @doc "The kinds of object, in the order a page lists them."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  Reads the tenant's objects of every kind (see Access in the moduledoc),
  each as `{:ok, [%{id:, name:, hosts: [pattern text]}]}` or
  `{:error, :failed}`. Read once, they can be matched against every system
  of the tenant.
  """
  @spec read_objects(String.t()) :: %{kind() => {:ok, [map()]} | {:error, :failed}}
  def read_objects(tenant_id) do
    Map.new(@kinds, fn kind -> {kind, read_kind(kind, tenant_id)} end)
  end

  @doc """
  The objects of `objects` (from `read_objects/2`) that match `system_id`,
  per kind, sorted by name: `{:ok, [link()]}` or the kind's read error.
  """
  @spec for_system(%{kind() => term()}, Matcher.t(), String.t()) ::
          %{kind() => {:ok, [link()]} | {:error, :failed}}
  def for_system(objects, matcher, system_id) do
    Map.new(objects, fn
      {kind, {:ok, rows}} ->
        links =
          rows
          |> Enum.flat_map(&link(&1, matcher, system_id))
          |> Enum.sort_by(&String.downcase(&1.name || ""))

        {kind, {:ok, links}}

      {kind, error} ->
        {kind, error}
    end)
  end

  defp link(row, matcher, system_id) do
    matched =
      for text <- row.hosts,
          {:ok, parsed} <- [HostPattern.parse(text)],
          relation = relation(matcher, system_id, parsed),
          relation != nil,
          do: {text, relation}

    case matched do
      [] ->
        []

      _some ->
        match =
          if Enum.any?(matched, &match?({_, :full}, &1)), do: :full, else: :partial

        # The kind's own fields (a description, a state) ride along.
        [
          Map.merge(Map.drop(row, [:id, :name, :hosts]), %{
            id: row.id,
            name: row.name,
            hosts: Enum.map(matched, &elem(&1, 0)),
            match: match
          })
        ]
    end
  end

  @doc """
  How a parsed host pattern relates to `system_id`: `:full`, `:partial` or
  `nil` (see the moduledoc).
  """
  @spec relation(Matcher.t(), String.t(), HostPattern.parsed()) :: match() | nil
  def relation(_matcher, _system_id, :any), do: nil

  def relation(matcher, system_id, {:exact, host, port} = parsed) do
    case Matcher.system_for(matcher, host, port) do
      ^system_id -> :full
      nil -> if overlaps_system?(matcher, system_id, parsed), do: :partial
      _another -> nil
    end
  end

  def relation(matcher, system_id, {:suffix, suffix, port} = parsed) do
    own = Matcher.entries_of(matcher, system_id)

    cond do
      covered?(own, suffix, port) and not other_inside?(matcher, system_id, suffix, port) ->
        :full

      overlaps_system?(matcher, system_id, parsed) ->
        :partial

      true ->
        nil
    end
  end

  def relation(matcher, system_id, {:pattern, _regex, _port} = parsed),
    do: if(overlaps_system?(matcher, system_id, parsed), do: :partial)

  defp covered?(own, suffix, port) do
    Enum.any?(own, fn
      %{parsed: {:suffix, endpoint_suffix, endpoint_port}} ->
        (endpoint_port == nil or endpoint_port == port) and
          within?(suffix, endpoint_suffix)

      _exact ->
        false
    end)
  end

  defp other_inside?(matcher, system_id, suffix, port) do
    matcher
    |> Matcher.entries()
    |> Enum.any?(fn %{system_id: other, parsed: {tier, value, endpoint_port}} ->
      other != system_id and ports_compatible?(endpoint_port, port) and
        case tier do
          :exact -> below?(value, suffix)
          :suffix -> within?(value, suffix)
        end
    end)
  end

  defp overlaps_system?(matcher, system_id, parsed) do
    matcher
    |> Matcher.entries_of(system_id)
    |> Enum.any?(&overlaps?(&1.parsed, parsed))
  end

  # Whether an endpoint and an object's pattern can name the same host.
  defp overlaps?({_tier, _value, endpoint_port}, {_ptier, _pvalue, port})
       when endpoint_port != nil and port != nil and endpoint_port != port,
       do: false

  defp overlaps?({:exact, host, _}, {tier, value, _port}),
    do: HostPattern.match_normalized?({tier, value, nil}, host, nil)

  defp overlaps?({:suffix, suffix, _}, {:exact, host, _}), do: below?(host, suffix)

  defp overlaps?({:suffix, suffix, _}, {:suffix, other, _}),
    do: within?(other, suffix) or within?(suffix, other)

  defp overlaps?({:suffix, _suffix, _}, {:pattern, _regex, _}), do: false

  defp ports_compatible?(nil, _port), do: true
  defp ports_compatible?(_endpoint_port, nil), do: true
  defp ports_compatible?(endpoint_port, port), do: endpoint_port == port

  # `*.inner` lies within `*.outer`: the same suffix or a longer one below it.
  defp within?(inner, outer), do: inner == outer or below?(inner, outer)

  # `host` is a name below `suffix` (never the suffix itself).
  defp below?(host, suffix), do: String.ends_with?(host, "." <> suffix)

  # ── reads ─────────────────────────────────────────────────────────────

  defp read_kind(:reverse_sites, tenant_id) do
    read(
      Alternera.Proxy.ReverseSite,
      [:name, :upstream_host, :upstream_port],
      tenant_id,
      "reverse sites",
      fn site ->
        host =
          case {site.upstream_host, site.upstream_port} do
            {nil, _port} -> []
            {"", _port} -> []
            {host, nil} -> [host]
            {host, port} -> [HostPattern.to_string({:exact, HostPattern.normalize(host), port})]
          end

        %{id: site.id, name: site.name, hosts: host}
      end
    )
  end

  defp read_kind(:pipelines, tenant_id) do
    read(
      Alternera.Pipelines.Pipeline,
      [:name, :host_pattern, :description],
      tenant_id,
      "pipelines",
      fn pipeline ->
        %{
          id: pipeline.id,
          name: pipeline.name,
          hosts: List.wrap(pipeline.host_pattern),
          description: pipeline.description
        }
      end
    )
  end

  defp read_kind(:api_definitions, tenant_id) do
    read(
      Alternera.Pipelines.ApiDefinition,
      [:name, :hosts],
      tenant_id,
      "API definitions",
      fn definition ->
        %{id: definition.id, name: definition.name, hosts: definition.hosts || []}
      end
    )
  end

  defp read_kind(:auth_profiles, tenant_id) do
    read(
      Alternera.Testing.AuthProfile,
      [:name, :host_pattern, :enabled],
      tenant_id,
      "auth profiles",
      fn profile ->
        %{
          id: profile.id,
          name: profile.name,
          hosts: List.wrap(profile.host_pattern),
          enabled: profile.enabled
        }
      end
    )
  end

  defp read_kind(:client_certificates, tenant_id) do
    read(
      Alternera.SSL.UpstreamClientCertificate,
      [:name, :host_patterns, :active, :valid_until],
      tenant_id,
      "upstream client certificates",
      fn certificate ->
        %{
          id: certificate.id,
          name: certificate.name,
          hosts: certificate.host_patterns || [],
          enabled: certificate.active,
          valid_until: certificate.valid_until
        }
      end
    )
  end

  defp read_kind(:ca_certificates, tenant_id) do
    read(
      Alternera.SSL.UpstreamCaCertificate,
      [:name, :pinned_host, :valid_until],
      tenant_id,
      "upstream CA certificates",
      fn certificate ->
        hosts = if certificate.pinned_host in [nil, ""], do: [], else: [certificate.pinned_host]

        %{
          id: certificate.id,
          name: certificate.name,
          hosts: hosts,
          valid_until: certificate.valid_until
        }
      end
    )
  end

  defp read(resource, fields, tenant_id, what, shape) do
    resource
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :tenant_id | fields])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, rows |> Enum.map(shape) |> Enum.reject(&(&1.hosts == []))}

      {:error, error} ->
        Logger.error("Could not read the #{what} of tenant #{tenant_id}: #{inspect(error)}")
        {:error, :failed}
    end
  end
end
