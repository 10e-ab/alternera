defmodule AlterneraProxy.PluginHosts do
  @moduledoc """
  Plugin hosts: operations in other languages, run in OS processes the proxy
  supervises (`PluginHosts.Host`, `PluginHosts.Pool`), called by the steps of
  the plugin of their kind (`PluginHosts.Kind`): `Plugins.Camel` for Apache
  Camel routes, `Plugins.Command` for a program in any language that speaks
  the protocol. The steps' own logic is `PluginHosts.Step`. Design and
  measurements: `docs/EXTERNAL_PLUGINS_RESEARCH.md`.

  This package holds no plugin: it is the runtime the two plugins share.
  It calls nothing of the proxy, so it can move into the SDK.

  ## Configuration

  Whoever runs the proxy defines the hosts, with their credentials, in the
  application environment of their kind's plugin
  (`c:PluginHosts.Kind.hosts_app/0`), and every host belongs to one tenant,
  named by its slug:

      config :alternera_plugin_camel,
        hosts: [
          %{name: "erp", pool: %{min: 0, max: 8, idle_minutes: 30},
            routes: ["file:/etc/alternera/routes/erp/*.yaml"],
            properties: "file:/etc/alternera/routes/erp/erp.properties",
            variables: ["ERP_SCHEMA", "secret.ERP_PASSWORD"],
            tenant: "acme"}
        ]

  Each host is a pool of members (`PluginHosts.Pool`): `pool` says how
  many, `min` (default 1, at least 0), `max` (default 4, from `min` and 1
  to 64), `idle_minutes` (default 10) and `grow_at` (default 8). The pool
  runs `min` members, and starts one more, up to `max`, when every ready
  member has at least `grow_at` calls in flight (a call over HTTP counts as
  one), one start at a time, the calls never waiting for it ("Growing" in
  `PluginHosts.Pool.Manager`). It also goes past `min` for a rolling
  restart of a lone member (`Pool.rolling_restart/2`) and, at `min: 0`,
  for the one member a caller waits for. A member beyond `min` with no call for
  `idle_minutes` is drained and stopped (`Pool.Manager`); `pool_status/3`
  shows how many run and how long each has been idle. With `min: 0` the
  host runs nothing until it is needed: a call, a check, a vocabulary or
  a describe starts a member and waits for it within its deadline
  ("Starting on demand" in `PluginHosts.Pool`), and the last member stops
  after `idle_minutes` without a call. A catalogue starts one only before
  any member was ever ready; after that it answers the last one.
  `status/3`, `pool_status/3` and a reload start none. A start on demand
  comes out of the caller's deadline: a step's call has what is left of
  the step's time (5 s when the runner gives none), Try 15 s, a check, a
  vocabulary or a catalogue 5 s, a describe 11 s. How long a JVM with a
  heavy route set takes to start has not been measured, so a host on a hot
  path keeps `min` at 1 or more. Each member is an OS process of its own,
  with its own state and its own connections: a pool at `max` holds `max`
  times what one member holds.
  An entry that says `size`, or a `pool` outside those bounds, is
  logged at boot and is no host at all, like an unknown `protocol`. The kind builds the
  command from the rest of the entry (`c:PluginHosts.Kind.host_spec/1`).
  `protocol` says how calls reach the host, and so whether they are
  recorded:

  | `protocol` | Calls | Recorded as exchanges |
  |---|---|---|
  | `:frames` (default) | JSON frames over the port | no |
  | `:msgpack` | MessagePack frames over the port | no |
  | `:http1` | HTTP/1.1 on a loopback port | yes |
  | `:http2` | HTTP/2 (h2c) on a loopback port | yes |
  | `:https1` | HTTP/1.1 over TLS on a loopback port | yes |
  | `:https2` | HTTP/2 over TLS on a loopback port | yes |

  An entry with another value is logged at boot and is no host at all:
  `configured/1` leaves it out (`invalid_hosts/1`). `tenant` is the slug
  of the tenant whose steps call the host (`Accounts.Tenant`'s `slug`,
  which only a super admin changes). Host names are per tenant: a step's
  `host: "erp"` is its own tenant's `erp`, two tenants may each have one,
  and no tenant reaches another's. An entry without a `tenant`, with the
  `tenants` list of before, or with the name and tenant of an earlier
  entry is likewise no host at all. The slug is looked up when the
  host starts (`PluginHosts.Starter`), not at every call: the pool starts
  once it names a tenant, and an entry whose slug names none is logged and
  looked up again, so creating the tenant, or giving it that slug, brings
  the host up. `host_opts` passes `Host` tunables.

  `variables` lists the tenant variables the host's own routes read, as a
  route writes them (`["ERP_SCHEMA", "secret.ERP_PASSWORD"]`): the tenant's
  global variables of those names go to each member in a `variables`
  frame before its hello (`PluginHosts.Host`), never in its environment
  or arguments. A name that does not resolve keeps the member from
  starting, and the backoff tries again; saving one restarts the host's
  members one at a time, and deleting one stops them until it is defined
  again (`PluginHosts.Refresher`). Anything but a list of
  such names, each once, is logged at boot and is no host at all.

  `reload` lets the step editor reload the host (`reload/3`), for writing
  its operations: `false` (the default), `true` (a Reload button beside the
  host), or, for a Camel host, `:watch` (the button, and the host reloads
  its routes whenever their files change). A kind whose hosts reload in
  place (`c:PluginHosts.Kind.reloads_in_place?/0`, Camel) reads them again
  without a new process; any other restarts its members one at a time.
  With no hosts configured nothing starts but the registries.

  `written_routes` lets steps write the operations they call
  (`PluginHosts.Definition`) on a host of a kind that takes them
  (`c:PluginHosts.Kind.definitions?/0`, Camel): its value is the kind's
  rules for what a document may hold (`written_routes?/3`).

  Every running host is known by its key, `{tenant_id, name}` (`key/2`):
  its pool's registrations, its `:pg` groups, its HTTP channel's name
  (`PluginHosts.Endpoint`) and every lookup go by it.

  ## A cluster

  Each node starts the hosts its own environment lists (`configured/1`).
  A host another node configures is a host here too (`hosts/1`,
  `host/3`), as that node describes it (`shared_entry/2`), whether a
  member runs there or not (`min: 0`). A call, a check, a catalogue or a
  reload of it goes to a node that runs the tenant's host of that name
  (`PluginHosts.Cluster`), one with a ready member first, else one that
  runs none and starts one within the call's deadline. A node that runs
  the tenant's host calls only its own pool (`here?/3`); the node a call
  is forwarded to answers it from its own pool of that key, or not at
  all. `status/3` is this node's members only.
  """

  require Logger

  alias AlterneraProxy.Plugin.Host, as: SdkHost
  alias AlterneraProxy.PluginHosts.{Cluster, Endpoint, Host, Pool, Refresher}

  @name ~r/\A[a-z0-9][a-z0-9._-]{0,62}\z/
  # `Accounts.TenantSlug.valid?/1`'s rule; the package names no module of
  # the proxy.
  @slug ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/
  # A tenant variable as a route writes it: `NAME` or `secret.NAME`
  # (`Plugin.Secret`'s references).
  @variable ~r/\A(secret\.)?[A-Z0-9_]+\z/
  @http_protocols [:http1, :http2, :https1, :https2]
  @protocols [:frames, :msgpack | @http_protocols]
  @pool_defaults %{min: 1, max: 4, idle_minutes: 10, grow_at: 8}
  @pool_max 64
  @secrets_ttl_ms 60_000
  @labels %{
    frames: "JSON frames over Ports",
    msgpack: "MessagePack over Ports",
    http1: "HTTP/1.1",
    http2: "HTTP/2",
    https1: "HTTPS (HTTP/1.1)",
    https2: "HTTPS (HTTP/2)"
  }

  @doc """
  The registry of `kind`'s pools, by `{:pool_sup, key}` (`key/2`), each
  with its host entry as its value.
  """
  @spec registry(module()) :: module()
  def registry(kind), do: Module.concat(kind, HostRegistry)

  @doc "The registry `kind`'s ready pool members join, by `{:pool, key}`."
  @spec pool_registry(module()) :: module()
  def pool_registry(kind), do: Module.concat(kind, HostPoolRegistry)

  @doc """
  The key of the tenant's host `name`: what its pool registers, its
  `:pg` groups and its HTTP channel go by.
  """
  @spec key(String.t() | nil, String.t()) :: {String.t() | nil, String.t()}
  def key(tenant_id, name), do: {tenant_id, name}

  @doc "`kind`'s hosts this node's application environment configures, that can start."
  @spec configured(module()) :: [map()]
  def configured(kind), do: for({entry, nil} <- checked(kind), do: entry)

  @doc """
  `kind`'s hosts in the installation as this node sees them, whichever
  tenant they belong to: those it configures, and those only another node
  configures, as that node describes them (`shared_entry/2`), each host
  once: a host this node configures is its own entry, whether its slug is
  looked up here yet or not. What a tenant may call is `names_for/2`.
  """
  @spec hosts(module()) :: [map()]
  def hosts(kind) do
    here = configured(kind)
    configured = MapSet.new(here, &{&1.tenant, &1.name})

    there =
      for {tenant_id, name} = key <- Cluster.keys(kind),
          not here?(kind, name, tenant_id),
          entry = Cluster.entry(kind, key),
          entry != nil,
          not MapSet.member?(configured, {entry.tenant, entry.name}),
          do: entry

    here ++ there
  end

  @doc """
  `kind`'s configured entries `configured/1` leaves out, each with why:
  `{entry, problem}` (`problem/1`, or a second entry for one tenant and
  name).
  """
  @spec invalid_hosts(module()) :: [{map(), String.t()}]
  def invalid_hosts(kind),
    do: for({entry, problem} when is_binary(problem) <- checked(kind), do: {entry, problem})

  # Each entry with its problem, or nil: the first entry of a tenant and
  # name is the host, a later one a mistake.
  defp checked(kind) do
    kind.hosts_app()
    |> Application.get_env(:hosts, [])
    |> Enum.map_reduce(MapSet.new(), fn entry, seen ->
      pair = {Map.get(entry, :tenant), Map.get(entry, :name)}

      case problem(entry) do
        nil ->
          if MapSet.member?(seen, pair),
            do: {{entry, duplicate(entry)}, seen},
            else: {{entry, nil}, MapSet.put(seen, pair)}

        problem ->
          {{entry, problem}, seen}
      end
    end)
    |> elem(0)
  end

  defp duplicate(entry) do
    "an earlier entry is host #{inspect(Map.get(entry, :name))} of tenant " <>
      "#{inspect(entry.tenant)} already"
  end

  @doc """
  The tenant's host `name` of `kind`: this node's entry when this node runs
  it (`here?/3`), else the first other node's description of it, by node
  name (`shared_entry/2`), or nil. Two tenants may each have a host of one
  name; each sees only its own.
  """
  @spec host(module(), String.t(), String.t() | nil) :: map() | nil
  def host(_kind, _name, nil), do: nil

  def host(kind, name, tenant_id) do
    key = key(tenant_id, name)

    case Registry.lookup(registry(kind), {:pool_sup, key}) do
      [{_pool, entry}] -> entry
      [] -> Cluster.entry(kind, key)
    end
  end

  @doc """
  What this node tells another of `kind`'s host `key` (`key/2`) when it
  runs it: the `name`, `tenant` (the slug), `protocol`, `written_routes`,
  `reload` and `variables` (the names) of its entry, defaults filled in,
  and the `tenant_id`; never its command, paths, credentials or values. Nil when this node has no such pool.
  """
  @spec shared_entry(module(), {String.t(), String.t()}) :: map() | nil
  def shared_entry(kind, {tenant_id, name} = key) do
    case Registry.lookup(registry(kind), {:pool_sup, key}) do
      [{_pool, entry}] ->
        # Every key, defaults filled in, so the other node reads them as here.
        %{
          name: name,
          tenant: entry.tenant,
          protocol: Map.get(entry, :protocol, :frames),
          tenant_id: tenant_id,
          written_routes: Map.get(entry, :written_routes),
          reload: Map.get(entry, :reload, false),
          variables: variables(entry),
          remote?: true
        }

      [] ->
        nil
    end
  end

  @doc """
  Whether this node runs the tenant's host `name` of `kind`: a pool of its
  key (`key/2`). Such a node never forwards the tenant's requests of it to
  another node; any other forwards to one that runs it.
  """
  @spec here?(module(), String.t(), String.t() | nil) :: boolean()
  def here?(_kind, _name, nil), do: false

  def here?(kind, name, tenant_id),
    do: Registry.lookup(registry(kind), {:pool_sup, key(tenant_id, name)}) != []

  @doc "Whether `name` can be a host's name (what a step's `host` setting holds)."
  def name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc "The protocols a host entry can name."
  def protocols, do: @protocols

  @doc "Whether a host entry's `protocol` can be started."
  def valid_protocol?(entry), do: Map.get(entry, :protocol, :frames) in @protocols

  @doc "Why a host entry cannot start, or nil when it can."
  @spec problem(map()) :: String.t() | nil
  def problem(entry) do
    cond do
      # What a step names (`name?/1`), and a label of the host's channel name
      # (`PluginHosts.Endpoint`), which the proxy compares in lower case.
      not name?(Map.get(entry, :name)) ->
        "`name` #{inspect(Map.get(entry, :name))} is not a host's name: lower-case " <>
          "letters, digits, `.`, `_` and `-`, starting with a letter or digit, at most 63"

      not valid_protocol?(entry) ->
        "protocol #{inspect(entry.protocol)} is none of #{inspect(@protocols)}"

      Map.has_key?(entry, :size) ->
        "`size` is gone: say `pool: %{min: n, max: n}`"

      Map.has_key?(entry, :tenants) ->
        "`tenants` is gone: every host belongs to one tenant, say `tenant: \"<its slug>\"`"

      not slug?(Map.get(entry, :tenant)) ->
        "`tenant` #{inspect(Map.get(entry, :tenant))} is not a tenant's slug: " <>
          "every host belongs to one tenant, say `tenant: \"<its slug>\"`"

      not variables?(Map.get(entry, :variables, [])) ->
        "`variables` #{inspect(entry.variables)} is not a list of tenant variables as a " <>
          ~s(route writes them, each once: `"NAME"` or `"secret.NAME"`, NAME in upper-case ) <>
          "letters, digits and `_`"

      true ->
        pool_problem(Map.get(entry, :pool, %{}))
    end
  end

  defp pool_problem(%{} = pool) do
    %{min: min, max: max, idle_minutes: idle, grow_at: grow_at} = Map.merge(@pool_defaults, pool)

    case Map.keys(pool) -- Map.keys(@pool_defaults) do
      [] ->
        Enum.find_value(
          [
            {count?(min, 0), "`pool` min #{inspect(min)} is not an integer of at least 0"},
            {count?(max, max(min, 1)) and max <= @pool_max,
             "`pool` max #{inspect(max)} is not an integer from min (#{inspect(min)}) " <>
               "and 1 to #{@pool_max}"},
            {count?(idle, 1),
             "`pool` idle_minutes #{inspect(idle)} is not an integer of at least 1"},
            {count?(grow_at, 1),
             "`pool` grow_at #{inspect(grow_at)} is not an integer of at least 1"}
          ],
          fn {ok?, problem} -> if not ok?, do: problem end
        )

      unknown ->
        "`pool` takes only #{inspect(Map.keys(@pool_defaults))}, not #{inspect(unknown)}"
    end
  end

  defp pool_problem(other), do: "`pool` #{inspect(other)} is not a map"

  defp slug?(slug), do: is_binary(slug) and Regex.match?(@slug, slug)

  defp variables?(names) when is_list(names),
    do:
      Enum.all?(names, &(is_binary(&1) and Regex.match?(@variable, &1))) and
        Enum.uniq(names) == names

  defp variables?(_other), do: false

  @doc """
  The tenant variables a host entry reads (its `variables`, as a route
  writes them: `NAME`, `secret.NAME`), none when it lists none.
  """
  @spec variables(map()) :: [String.t()]
  def variables(entry), do: Map.get(entry, :variables, [])

  @doc """
  The values of the tenant's variables `names` (`variables/1`), for a
  member's `variables` frame (`PluginHosts.Host`): `{:ok, %{name => value}}`,
  each `secret.NAME` decrypted, `{:error, reasons}` when one is not
  defined, is of the other kind or does not decrypt (each reason names
  the variable, never a value), or `{:error, :unreadable}` when the
  tenant's variables could not be read at all, which says nothing of
  whether they are defined. The tenant's global variables, as a step reads
  them (`Plugin.Host.read_tenant_vars/2`).
  """
  @spec variable_values(String.t(), [String.t()]) ::
          {:ok, %{String.t() => String.t()}} | {:error, [String.t()] | :unreadable}
  def variable_values(tenant_id, names) do
    refs =
      Enum.reduce(names, %{plain: [], secret: []}, fn
        "secret." <> name, refs -> Map.update!(refs, :secret, &(&1 ++ [name]))
        name, refs -> Map.update!(refs, :plain, &(&1 ++ [name]))
      end)

    case SdkHost.impl().read_tenant_vars(tenant_id, refs) do
      :unreadable -> {:error, :unreadable}
      other -> other
    end
  end

  @doc """
  The secrets the tenant's host `name` of `kind` reads (its entry's
  `secret.` variables, `variables/1`) with their values, `%{}` for none:
  what a step takes out of a call's answer to a route of the host's own
  files (`PluginHosts.Step`). Kept per host for #{div(@secrets_ttl_ms, 1000)} s in the
  kind's `Refresher.secrets_table/1`, which a change of the tenant's
  variables clears (`variables_changed/2`), so a busy step does not read
  them on every call. A read that fails is logged and gives none: the host
  scrubs what it says itself, this is the proxy's second guard.
  """
  @spec host_secrets(module(), String.t(), String.t() | nil) :: %{String.t() => String.t()}
  def host_secrets(_kind, _name, nil), do: %{}

  def host_secrets(kind, name, tenant_id) do
    table = Refresher.secrets_table(kind)
    key = key(tenant_id, name)
    now = System.monotonic_time(:millisecond)

    case :ets.whereis(table) != :undefined && :ets.lookup(table, key) do
      [{^key, values, at}] when now - at < @secrets_ttl_ms ->
        values

      false ->
        read_host_secrets(kind, name, tenant_id)

      _stale_or_none ->
        values = read_host_secrets(kind, name, tenant_id)
        :ets.insert(table, {key, values, now})
        values
    end
  rescue
    # The table went with a Refresher that restarted between the lookup
    # and the insert.
    ArgumentError -> read_host_secrets(kind, name, tenant_id)
  end

  defp read_host_secrets(kind, name, tenant_id) do
    with %{} = entry <- host(kind, name, tenant_id),
         [_ | _] = names <- Enum.filter(variables(entry), &String.starts_with?(&1, "secret.")),
         {:ok, values} <- variable_values(tenant_id, names) do
      values
    else
      {:error, reasons} ->
        Logger.warning(
          "#{kind.host_label()} plugin host #{name}: its secrets could not be read to scrub " <>
            "an answer (#{inspect(reasons)}); the host's own scrub stands alone"
        )

        %{}

      _no_host_or_no_secret ->
        %{}
    end
  end

  @doc """
  The tenant's hosts of `kind` that read tenant variables (`variables/1`),
  on this node or another, each `%{name, variables}`, sorted by name: what
  the Variables page marks.
  """
  @spec variable_readers(module(), String.t() | nil) :: [
          %{name: String.t(), variables: [String.t()]}
        ]
  def variable_readers(kind, tenant_id) do
    for name <- names_for(kind, tenant_id),
        entry = host(kind, name, tenant_id),
        entry != nil,
        (names = variables(entry)) != [],
        do: %{name: name, variables: names}
  end

  @doc """
  The tenant's variables changed (one was saved or deleted): each of the
  tenant's hosts of `kind` on this node that reads variables restarts its
  members one at a time when what they started with is no longer what
  the variables say (`PluginHosts.Refresher`). Returns at once; every
  node does this for its own pools.
  """
  @spec variables_changed(module(), String.t()) :: :ok
  def variables_changed(kind, tenant_id), do: Refresher.variables_changed(kind, tenant_id)

  @doc """
  The keys (`key/2`) of the tenant's pools of `kind` on this node whose
  entry reads variables.
  """
  @spec variable_pools(module(), String.t()) :: [{String.t(), String.t()}]
  def variable_pools(kind, tenant_id) do
    for {name, entry} <-
          Registry.select(registry(kind), [
            {{{:pool_sup, {tenant_id, :"$1"}}, :_, :"$2"}, [], [{{:"$1", :"$2"}}]}
          ]),
        variables(entry) != [],
        do: key(tenant_id, name)
  end

  defp count?(value, least), do: is_integer(value) and value >= least

  @doc "A host entry's `pool`, its defaults filled in (`problem/1` said nil)."
  @spec pool(map()) :: %{
          min: non_neg_integer(),
          max: pos_integer(),
          idle_minutes: pos_integer(),
          grow_at: pos_integer()
        }
  def pool(entry), do: Map.merge(@pool_defaults, Map.get(entry, :pool, %{}))

  @doc """
  The protocol of the tenant's host `name` of `kind` (see the moduledoc),
  or nil for no such host.
  """
  def protocol(kind, name, tenant_id) do
    case host(kind, name, tenant_id) do
      nil -> nil
      entry -> Map.get(entry, :protocol, :frames)
    end
  end

  @doc """
  What a person reads about the calls of the tenant's host `name` of
  `kind`: `%{label, recorded?}`, or nil for no such host. Calls over HTTP
  go through the forward side and are exchanges of their own; calls over
  the port are not.
  """
  def describe(kind, name, tenant_id) do
    case protocol(kind, name, tenant_id) do
      nil -> nil
      protocol -> %{label: Map.get(@labels, protocol), recorded?: protocol in @http_protocols}
    end
  end

  @doc """
  Whether the tenant's host `name` of `kind` serves calls over HTTP or
  HTTPS (`PluginHosts.HttpCall`).
  """
  def http?(kind, name, tenant_id), do: protocol(kind, name, tenant_id) in @http_protocols

  @doc """
  Whether the tenant has a host `name` of `kind` (`host/3`): this node
  runs it, or another node does. A host whose slug is not looked up yet
  belongs to no tenant.
  """
  @spec allowed?(module(), String.t(), String.t() | nil) :: boolean()
  def allowed?(kind, name, tenant_id), do: host(kind, name, tenant_id) != nil

  @doc "The names of the tenant's hosts of `kind`, on this node or another."
  @spec names_for(module(), String.t() | nil) :: [String.t()]
  def names_for(_kind, nil), do: []

  def names_for(kind, tenant_id) do
    here =
      Registry.select(registry(kind), [
        {{{:pool_sup, {tenant_id, :"$1"}}, :_, :_}, [], [:"$1"]}
      ])

    there = for {^tenant_id, name} <- Cluster.keys(kind), do: name
    (here ++ there) |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  The operations the tenant's host `name` of `kind` serves, from a ready
  member's hello: `{:ok, [%{"name", "description", …}]}`, or `{:error,
  :not_found}` (the tenant runs no such host) or `{:error, :not_ready}`. With no member ready it
  answers the last catalogue a member had (`Pool.catalogue/1`), so the
  step editor, which reads it as it renders, never waits on a restart; only
  before any member was ever ready (`min: 0`, or a pool still booting) does
  it wait up to 5 s for one, starting one when none runs.
  """
  def catalogue(kind, name, tenant_id) do
    if here?(kind, name, tenant_id),
      do: catalogue_here(kind, name, tenant_id),
      else:
        forwarded(
          kind,
          name,
          tenant_id,
          :catalogue_here,
          [kind, name, tenant_id],
          5_000,
          :not_found
        )
  end

  @doc false
  def catalogue_here(kind, name, tenant_id) do
    key = key(tenant_id, name)

    with [{pool, _entry}] <- Registry.lookup(registry(kind), {:pool_sup, key}),
         [] <- Registry.lookup(pool_registry(kind), {:pool, key}),
         nil <- Pool.catalogue(pool),
         {:ok, member, _left} <- member_within(kind, key, 5_000) do
      {:ok, Host.status(member).catalogue}
    else
      [] ->
        no_pool(kind, name, "a catalogue")
        {:error, :not_found}

      [{member, _value} | _others] ->
        {:ok, Host.status(member).catalogue}

      ops when is_list(ops) ->
        {:ok, ops}

      {:error, _reason} = error ->
        error
    end
  catch
    :exit, reason ->
      Logger.warning(
        "#{kind.host_label()} plugin host #{name}: catalogue unavailable: #{inspect(reason)}"
      )

      {:error, :not_ready}
  end

  @doc """
  Whether the tenant's host `name` of `kind` may be reloaded from the step
  editor (its `reload`).
  """
  @spec reloadable?(module(), String.t(), String.t() | nil) :: boolean()
  def reloadable?(kind, name, tenant_id) do
    case host(kind, name, tenant_id) do
      %{reload: reload} when reload in [true, :watch] -> true
      _other -> false
    end
  end

  @doc """
  Whether the tenant's host `name` of `kind` reloads on its own when its
  files change: its `reload` is `:watch` and its kind reloads in place
  (Camel).
  """
  @spec auto_reload?(module(), String.t(), String.t() | nil) :: boolean()
  def auto_reload?(kind, name, tenant_id) do
    match?(%{reload: :watch}, host(kind, name, tenant_id)) and
      function_exported?(kind, :reloads_in_place?, 0) and kind.reloads_in_place?()
  end

  @doc """
  Reloads the tenant's host `name` of `kind` (see the moduledoc) on every
  node that runs it for the tenant, never another tenant's host of that
  name: in place on every member, or by a rolling restart.
  `{:ok, catalogue}`, or `{:error, reason}`: `:not_found`, `:not_reloadable` (its `reload` is off),
  `:not_running` (no node runs a member of it, `min: 0`: none is started,
  and the next one reads the files as it starts),
  `{:reload_failed, message}` (the host kept its old operations) or a
  member's error.
  """
  @reload_timeout_ms 120_000

  @spec reload(module(), String.t(), String.t() | nil) :: {:ok, [map()]} | {:error, term()}
  def reload(kind, name, tenant_id) do
    here = if here?(kind, name, tenant_id), do: [reload_here(kind, name, tenant_id)], else: []

    there =
      if tenant_id == nil do
        []
      else
        kind
        |> Cluster.nodes(key(tenant_id, name))
        |> :erpc.multicall(__MODULE__, :reload_here, [kind, name, tenant_id], @reload_timeout_ms)
        |> Enum.map(&reloaded_there(kind, name, &1))
      end

    # A node that runs no member reloaded nothing: the answer is the other
    # nodes', or `:not_running` when none ran one.
    case here ++ there do
      [] ->
        reload_here(kind, name, tenant_id)

      results ->
        case Enum.reject(results, &(&1 == {:error, :not_running})) do
          [] -> {:error, :not_running}
          ran -> Enum.find(ran, &match?({:error, _}, &1)) || hd(ran)
        end
    end
  end

  defp reloaded_there(_kind, _name, {:ok, result}), do: result

  defp reloaded_there(kind, name, {_class, reason}) do
    Logger.error(
      "#{kind.host_label()} plugin host #{name}: a reload on another node failed: " <>
        inspect(reason)
    )

    {:error, {:reload_failed, "another node did not reload: #{inspect(reason)}"}}
  end

  @doc false
  def reload_here(kind, name, tenant_id) do
    # Only this node's own pool of the tenant's host: another tenant's host
    # of the name is never reloaded for it.
    with {:reloadable, true} <- {:reloadable, reloadable?(kind, name, tenant_id)},
         [{pool, _entry}] <-
           Registry.lookup(registry(kind), {:pool_sup, key(tenant_id, name)}),
         {:ok, _ops} = ok <- reload_pool(kind, name, tenant_id, pool) do
      ok
    else
      {:reloadable, false} ->
        Logger.warning(
          "#{kind.host_label()} plugin host #{name}: reload refused, its reload is off"
        )

        {:error, :not_reloadable}

      [] ->
        Logger.warning("#{kind.host_label()} plugin host #{name}: reload found no such host")
        {:error, :not_found}

      {:error, :not_running} = error ->
        Logger.info("#{kind.host_label()} plugin host #{name}: reload skipped, no member runs")

        error

      {:error, reason} = error ->
        Logger.error(
          "#{kind.host_label()} plugin host #{name}: reload failed: #{inspect(reason)}"
        )

        error
    end
  end

  # With no member running there is nothing to reload, and none is
  # started: the next one reads the files as it starts.
  defp reload_pool(kind, name, tenant_id, pool) do
    cond do
      Pool.members(pool) == [] ->
        {:error, :not_running}

      function_exported?(kind, :reloads_in_place?, 0) and kind.reloads_in_place?() ->
        Pool.reload(pool)

      true ->
        with :ok <- Pool.rolling_restart(pool), do: catalogue_here(kind, name, tenant_id)
    end
  end

  @doc """
  Whether the tenant's host `name` of `kind` takes documents a step
  writes: its kind takes them (`c:PluginHosts.Kind.definitions?/0`) and
  its entry has `written_routes`.
  """
  @spec written_routes?(module(), String.t(), String.t() | nil) :: boolean()
  def written_routes?(kind, name, tenant_id) do
    function_exported?(kind, :definitions?, 0) and kind.definitions?() and
      match?(%{written_routes: %{}}, host(kind, name, tenant_id))
  end

  @doc """
  Has a ready member of `kind`'s host `name` check a document a step
  writes without defining it (`Host.check/3`): `{:ok, %{"routes",
  "inputs", "diagnostics"}}`, or `{:error, reason}`: `:not_accepted` (the
  host takes no written documents), `:not_found`, `:not_ready`,
  `:host_unavailable` or the member's error. `entry` is the route the step
  names, or nil. With no member ready it waits for one, starting one when
  none runs (`min: 0`), within the deadline. Options: `:deadline_ms`
  (default 5000, the wait included); `:values`, the tenant variables the text
  reads (`PluginHosts.Definition`), none by default, so each `{{…}}` is
  refused.
  """
  @spec check(module(), String.t(), term(), String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def check(kind, name, tenant_id, text, entry, opts \\ []) do
    if here?(kind, name, tenant_id) do
      check_here(kind, name, tenant_id, text, entry, opts)
    else
      forwarded(
        kind,
        name,
        tenant_id,
        :check_here,
        [kind, name, tenant_id, text, entry, Keyword.put(opts, :forwarded, true)],
        Keyword.get(opts, :deadline_ms, 5_000),
        :not_found
      )
    end
  end

  @doc false
  def check_here(kind, name, tenant_id, text, entry, opts),
    do: check_pool(kind, name, tenant_id, text, entry, opts)

  defp check_pool(kind, name, tenant_id, text, entry, opts) do
    codec = if protocol(kind, name, tenant_id) == :msgpack, do: :msgpack, else: :json
    # No entry is left out, not sent as nil: `:json` writes the atom as
    # the string "nil".
    document =
      %{
        "tenant" => to_string(tenant_id),
        "text" => text,
        "values" => Keyword.get(opts, :values, %{})
      }
      |> then(&if(is_binary(entry), do: Map.put(&1, "entry", entry), else: &1))

    with {:written, true} <- {:written, written_routes?(kind, name, tenant_id)},
         {:ok, member, left} <-
           member_within(kind, key(tenant_id, name), Keyword.get(opts, :deadline_ms, 5_000)) do
      case Host.check(member, document, deadline_ms: left, codec: codec) do
        {:ok, %{"body" => %{"diagnostics" => _} = checked}} -> {:ok, checked}
        {:ok, other} -> {:error, {:bad_check_reply, other}}
        {:error, _reason} = error -> error
      end
    else
      {:written, false} -> {:error, :not_accepted}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  What the editor completes in a document written for `kind`'s host `name`
  (`Host.vocabulary/2`): `{:ok, map}`, or `{:error, reason}` as `check/6`
  gives it. Options: `:deadline_ms` (default 5000).
  """
  @spec vocabulary(module(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def vocabulary(kind, name, tenant_id, opts \\ []) do
    if here?(kind, name, tenant_id) do
      vocabulary_here(kind, name, tenant_id, opts)
    else
      forwarded(
        kind,
        name,
        tenant_id,
        :vocabulary_here,
        [kind, name, tenant_id, Keyword.put(opts, :forwarded, true)],
        Keyword.get(opts, :deadline_ms, 5_000),
        :not_found
      )
    end
  end

  @doc false
  def vocabulary_here(kind, name, tenant_id, opts) do
    # The vocabulary names the host's disk beans and callable routes.
    written_member(kind, name, tenant_id, opts, 5_000, fn member, codec, left ->
      case Host.vocabulary(member, deadline_ms: left, codec: codec) do
        {:ok, %{"body" => %{"types" => _} = vocabulary}} -> {:ok, vocabulary}
        {:ok, other} -> {:error, {:bad_vocabulary_reply, other}}
        {:error, _reason} = error -> error
      end
    end)
  end

  # `fun.(member, codec, left_ms)` on a ready member of this node's pool of
  # the tenant's host `name`, when the host takes written documents. For
  # what names the host's beans, routes or databases. The wait for a member
  # (`member_within/3`) comes out of `:deadline_ms` (default
  # `default_ms`). `{:error, :not_accepted | :not_found | :not_ready |
  # :host_unavailable}` otherwise.
  defp written_member(kind, name, tenant_id, opts, default_ms, fun) do
    codec = if protocol(kind, name, tenant_id) == :msgpack, do: :msgpack, else: :json

    with {:written, true} <- {:written, written_routes?(kind, name, tenant_id)},
         {:ok, member, left} <-
           member_within(
             kind,
             key(tenant_id, name),
             Keyword.get(opts, :deadline_ms, default_ms)
           ) do
      fun.(member, codec, left)
    else
      {:written, false} -> {:error, :not_accepted}
      {:error, _reason} = error -> error
    end
  end

  # A ready member of this node's pool `key`, waiting for one to start when
  # none is ready (`Pool.ready_member/2`), and what is left of
  # `deadline_ms` after the wait: `{:ok, member, left_ms}`, or `{:error,
  # :not_found | :not_ready | :host_unavailable}`.
  defp member_within(kind, key, deadline_ms) do
    case Registry.lookup(registry(kind), {:pool_sup, key}) do
      [_pool] ->
        Pool.ready_member(key, registry: pool_registry(kind), deadline_ms: deadline_ms)

      [] ->
        {_tenant_id, name} = key
        no_pool(kind, name, "a request for a member")
        {:error, :not_found}
    end
  end

  @doc """
  The tables, views and procedures of a database `kind`'s host `name` lets
  a written route use (`bean`, one of its `written_routes.beans`), or with
  `object` (`%{"table" => %{"schema", "name"}}` or `%{"procedure" =>
  …}`) one table's columns or one procedure's parameters
  (`Host.describe/3`): `{:ok, map}`, or `{:error, reason}` as
  `vocabulary/4` gives it, and the host's own (`{:op_failed, type,
  message, %{"retry" => boolean}}`, `type` one of `unknown_bean`,
  `describe_failed`, `describe_timeout`, `describe_busy` and
  `describe_unavailable`; `retry` says whether asking again later may
  answer).
  Options: `:deadline_ms` (default 11000: the host gives up after 10 s).
  """
  @spec describe(module(), String.t(), term(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def describe(kind, name, tenant_id, bean, object \\ %{}, opts \\ []) do
    if here?(kind, name, tenant_id) do
      describe_here(kind, name, tenant_id, bean, object, opts)
    else
      forwarded(
        kind,
        name,
        tenant_id,
        :describe_here,
        [kind, name, tenant_id, bean, object, Keyword.put(opts, :forwarded, true)],
        Keyword.get(opts, :deadline_ms, 11_000),
        :not_found
      )
    end
  end

  @doc false
  def describe_here(kind, name, tenant_id, bean, object, opts) do
    request =
      object
      |> Map.take(["table", "procedure"])
      |> Map.new(fn {key, value} -> {key, names_only(value)} end)
      |> Map.put("bean", bean)

    # A database's tables are the host's, as its beans are.
    written_member(kind, name, tenant_id, opts, 11_000, fn member, codec, left ->
      case Host.describe(member, request, deadline_ms: left, codec: codec) do
        {:ok, %{"body" => %{} = described}} -> {:ok, described}
        {:ok, other} -> {:error, {:bad_describe_reply, other}}
        {:error, _reason} = error -> error
      end
    end)
  end

  # A table or procedure to describe: its schema and name when they are
  # text, never a nil (`:json` writes it as "nil").
  defp names_only(%{} = object) do
    for {key, value} when key in ["schema", "name"] and is_binary(value) <- object,
        into: %{},
        do: {key, value}
  end

  defp names_only(_other), do: %{}

  @doc "`kind`'s hosts the tenant may call that take written documents, by name."
  def written_names_for(kind, tenant_id),
    do: for(name <- names_for(kind, tenant_id), written_routes?(kind, name, tenant_id), do: name)

  @doc """
  Every member's status of the tenant's host `name` of `kind` on this
  node (none for a pool that runs none: `min: 0`; it starts none), or
  `{:error, :not_found}`.
  """
  def status(kind, name, tenant_id), do: with_pool(kind, key(tenant_id, name), &Pool.status/1)

  @doc """
  The tenant's host `name` of `kind` on this node as a pool
  (`Pool.summary/1`): `{:ok, %{running, min, max, idle_ms, waiting,
  catalogue, members}}`, each member its status with its `slot` and
  `idle_ms`, `catalogue` the last a member had (so a pool running none
  still says what it serves); or `{:error, :not_found}`. It starts no
  member.
  """
  def pool_status(kind, name, tenant_id),
    do: with_pool(kind, key(tenant_id, name), &Pool.summary/1)

  defp with_pool(kind, key, fun) do
    case Registry.lookup(registry(kind), {:pool_sup, key}) do
      [{pool, _entry}] -> {:ok, fun.(pool)}
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Calls `op` on the host `name` of `kind` that belongs to `:tenant_id` (an
  option), with `Pool.call/4`: on this node's pool when it runs it, else
  on another node's that does. `{:error, :no_ready_host}` when no node
  runs it; `{:error, :remote_failed}` when the nodes tried failed the call.
  """
  def call(kind, name, op, input, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id)

    if here?(kind, name, tenant_id) do
      pool_call(kind, name, op, input, opts)
    else
      forwarded(
        kind,
        name,
        tenant_id,
        :call_here,
        [kind, name, op, input, Keyword.put(opts, :forwarded, true)],
        Keyword.get(opts, :deadline_ms, 5_000),
        :no_ready_host
      )
    end
  end

  @doc false
  def call_here(kind, name, op, input, opts) do
    if here?(kind, name, Keyword.get(opts, :tenant_id)) do
      pool_call(kind, name, op, input, opts)
    else
      # Its pool stopped after the forwarding node picked this one.
      no_pool(kind, name, op)
      {:error, :no_ready_host}
    end
  end

  defp no_pool(kind, name, what) do
    Logger.warning(
      "#{kind.host_label()} plugin host #{name}: #{what} found no pool of the tenant's host " <>
        "on this node (it stopped, or the request was forwarded here before it did)"
    )
  end

  # Forwards to a node that runs the tenant's host `name`, one with a ready
  # member first (`Cluster.nodes/3`); `none` when no node runs it.
  defp forwarded(kind, name, tenant_id, fun, args, timeout_ms, none) do
    case Cluster.nodes(kind, key(tenant_id, name)) do
      [] ->
        {:error, none}

      nodes ->
        case Cluster.forward(nodes, name, fun, args, timeout_ms) do
          {:ok, result} -> result
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp pool_call(kind, name, op, input, opts) do
    tenant_id = Keyword.get(opts, :tenant_id)
    codec = if protocol(kind, name, tenant_id) == :msgpack, do: :msgpack, else: :json

    opts =
      opts
      |> Keyword.drop([:tenant_id, :forwarded])
      |> Keyword.put_new(:registry, pool_registry(kind))
      |> Keyword.put_new(:codec, codec)

    Pool.call(key(tenant_id, name), op, input, opts)
  end

  @doc """
  The `Pool` child spec of one of `kind`'s configured host entries, for the
  tenant whose id is `tenant_id` (what its `tenant` slug names:
  `PluginHosts.Starter` looks it up). The pool registers under the host's
  key (`key/2`) with the entry as its value.
  """
  def pool_child(kind, %{name: name, tenant: slug} = entry, tenant_id)
      when is_binary(tenant_id) do
    pool = pool(entry)
    key = key(tenant_id, name)

    {Pool,
     [
       name: key,
       label: "#{name} (#{slug})",
       scope: Cluster.scope(kind),
       min: pool.min,
       max: pool.max,
       idle_ms: :timer.minutes(pool.idle_minutes),
       grow_at: pool.grow_at,
       spec:
         entry
         |> kind.host_spec()
         |> Map.merge(channel(kind, entry, tenant_id))
         |> Map.merge(variables_spec(entry, tenant_id)),
       registry: pool_registry(kind),
       supervisor_name: {:via, Registry, {registry(kind), {:pool_sup, key}, entry}}
     ] ++ Map.get(entry, :host_opts, [])}
  end

  # How the Host reads the values it sends before each start's hello.
  defp variables_spec(entry, tenant_id) do
    case variables(entry) do
      [] -> %{}
      names -> %{variables: {__MODULE__, :variable_values, [tenant_id, names]}}
    end
  end

  # What the Host hands the process (`ALTERNERA_HOST_PROTOCOL`), and the
  # name a TLS member's certificate is for.
  defp channel(kind, %{name: name} = entry, tenant_id) do
    case Map.get(entry, :protocol, :frames) do
      protocol when protocol in [:https1, :https2] ->
        %{protocol: protocol, tls_host: Endpoint.host_name(kind, tenant_id, name)}

      protocol ->
        %{protocol: protocol}
    end
  end

  @doc """
  The default log file of a host entry:
  `logs/plugin-host-<kind>-<tenant slug>-<name>.log`.
  """
  def default_log_path(kind, %{name: name, tenant: slug}) do
    Path.join("logs", "plugin-host-#{String.downcase(kind.host_label())}-#{slug}-#{name}.log")
  end
end
