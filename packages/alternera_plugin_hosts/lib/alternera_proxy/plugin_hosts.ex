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
  `idle_minutes` is drained and stopped (`Pool.Manager`); `pool_status/2`
  shows how many run and how long each has been idle. With `min: 0` the
  host runs nothing until it is needed: a call, a check, a vocabulary or
  a describe starts a member and waits for it within its deadline
  ("Starting on demand" in `PluginHosts.Pool`), and the last member stops
  after `idle_minutes` without a call. A catalogue starts one only before
  any member was ever ready; after that it answers the last one.
  `status/2`, `pool_status/2` and a reload start none. A start on demand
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
  `configured/1` leaves it out (`problem/1`). `tenant` is the slug of the
  tenant whose steps call the host (`Accounts.Tenant`'s `slug`, which only
  a super admin changes); a call from any other tenant is refused before
  it leaves the proxy. An entry without one, or with the `tenants` list
  of before, is likewise no host at all. The slug is looked up when the
  host starts (`PluginHosts.Starter`), not at every call: the pool starts
  once it names a tenant, and an entry whose slug names none is logged and
  looked up again, so creating the tenant, or giving it that slug, brings
  the host up. `host_opts` passes `Host` tunables.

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

  ## A cluster

  Each node starts the hosts its own environment lists (`configured/1`).
  A host another node configures is a host here too (`hosts/1`,
  `host/3`), as that node describes it (`shared_entry/2`), whether a
  member runs there or not (`min: 0`). A call, a check, a catalogue or a
  reload of it goes to a node whose pool belongs to the tenant
  (`PluginHosts.Cluster`), one with a ready member first, else one that
  runs none and starts one within the call's deadline. Every lookup takes
  the tenant (`here?/3`, `host/3`): a node that runs the tenant's host
  calls only its own pool, so the tenant's host another node runs under
  the same name is never taken for it, and a node whose pool of the name
  is another tenant's forwards like one without it. The node that runs a
  forwarded call or check refuses it, `:not_allowed`, when its own pool
  does not belong to the tenant. `status/2` is this node's members only.
  """

  require Logger

  alias AlterneraProxy.PluginHosts.{Cluster, Endpoint, Host, Pool}

  @name ~r/\A[a-z0-9][a-z0-9._-]{0,62}\z/
  # `Accounts.TenantSlug.valid?/1`'s rule; the package names no module of
  # the proxy.
  @slug ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/
  @http_protocols [:http1, :http2, :https1, :https2]
  @protocols [:frames, :msgpack | @http_protocols]
  @pool_defaults %{min: 1, max: 4, idle_minutes: 10, grow_at: 8}
  @pool_max 64
  @labels %{
    frames: "JSON frames over Ports",
    msgpack: "MessagePack over Ports",
    http1: "HTTP/1.1",
    http2: "HTTP/2",
    https1: "HTTPS (HTTP/1.1)",
    https2: "HTTPS (HTTP/2)"
  }

  @doc """
  The registry of `kind`'s pools, by `{:pool_sup, name}`, each with the id
  of the tenant it belongs to as its value.
  """
  @spec registry(module()) :: module()
  def registry(kind), do: Module.concat(kind, HostRegistry)

  @doc "The registry `kind`'s ready pool members join, by `{:pool, name}`."
  @spec pool_registry(module()) :: module()
  def pool_registry(kind), do: Module.concat(kind, HostPoolRegistry)

  @doc "`kind`'s hosts this node's application environment configures, that can start."
  @spec configured(module()) :: [map()]
  def configured(kind), do: Enum.filter(entries(kind), &(problem(&1) == nil))

  @doc """
  `kind`'s hosts in the installation as this node sees them, whichever
  tenant they belong to: those it configures, and those only another node
  configures, as that node describes them (`shared_entry/2`). What a
  tenant may call is `names_for/2`.
  """
  @spec hosts(module()) :: [map()]
  def hosts(kind) do
    here = configured(kind)
    names = MapSet.new(here, & &1.name)

    there =
      for name <- Cluster.names(kind),
          not MapSet.member?(names, name),
          entry = Cluster.entry(kind, name),
          entry != nil,
          do: entry

    here ++ there
  end

  @doc "`kind`'s configured entries `configured/1` leaves out."
  @spec invalid_hosts(module()) :: [map()]
  def invalid_hosts(kind), do: Enum.reject(entries(kind), &(problem(&1) == nil))

  defp entries(kind), do: Application.get_env(kind.hosts_app(), :hosts, [])

  @doc """
  The tenant's host `name` of `kind`: this node's entry when this node runs
  that host for the tenant (`here?/3`), else the first other node's
  description, by node name, of a host of that name that belongs to the
  tenant (`shared_entry/2`), or nil. Two tenants may each have a host of
  one name, on different nodes; each sees only its own.
  """
  @spec host(module(), String.t(), String.t() | nil) :: map() | nil
  def host(_kind, _name, nil), do: nil

  def host(kind, name, tenant_id) do
    if here?(kind, name, tenant_id),
      do: Enum.find(configured(kind), &(&1.name == name)),
      else: Cluster.entry(kind, name, tenant_id)
  end

  @doc """
  What this node tells another of `kind`'s host `name` when it runs it:
  the `name`, `protocol`, `written_routes` and `reload` of its entry,
  defaults filled in, and the `tenant_id` its pool belongs to; never its
  command, paths or credentials. Nil when this node has no such pool.
  """
  @spec shared_entry(module(), String.t()) :: map() | nil
  def shared_entry(kind, name) do
    with tenant_id when is_binary(tenant_id) <- tenant_id(kind, name),
         %{} = entry <- Enum.find(configured(kind), &(&1.name == name)) do
      # Every key, defaults filled in, so the other node reads them as here.
      %{
        name: name,
        protocol: Map.get(entry, :protocol, :frames),
        tenant_id: tenant_id,
        written_routes: Map.get(entry, :written_routes),
        reload: Map.get(entry, :reload, false),
        remote?: true
      }
    else
      _none -> nil
    end
  end

  @doc "Whether this node runs a pool of `kind`'s host `name`."
  @spec local?(module(), String.t()) :: boolean()
  def local?(kind, name), do: Registry.lookup(registry(kind), {:pool_sup, name}) != []

  @doc """
  The id of the tenant this node's pool of `kind`'s host `name` belongs to,
  or nil when this node runs no pool of it (its tenant's slug not looked
  up yet, or naming no tenant).
  """
  @spec tenant_id(module(), String.t()) :: String.t() | nil
  def tenant_id(kind, name) do
    case Registry.lookup(registry(kind), {:pool_sup, name}) do
      [{_pool, tenant_id}] -> tenant_id
      [] -> nil
    end
  end

  @doc """
  Whether this node answers for the tenant's host `name` of `kind` itself:
  it runs a pool of that name that belongs to the tenant (`tenant_id/2`).
  Such a node never forwards the tenant's requests of it to another node,
  so another tenant's host of the same name is never taken for it; any
  other node forwards to one whose host belongs to the tenant.
  """
  @spec here?(module(), String.t(), String.t() | nil) :: boolean()
  def here?(_kind, _name, nil), do: false
  def here?(kind, name, tenant_id), do: tenant_id(kind, name) == tenant_id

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
      not valid_protocol?(entry) ->
        "protocol #{inspect(entry.protocol)} is none of #{inspect(@protocols)}"

      Map.has_key?(entry, :size) ->
        "`size` is gone: say `pool: %{min: n, max: n}`"

      Map.has_key?(entry, :tenants) ->
        "`tenants` is gone: every host belongs to one tenant, say `tenant: \"<its slug>\"`"

      not slug?(Map.get(entry, :tenant)) ->
        "`tenant` #{inspect(Map.get(entry, :tenant))} is not a tenant's slug: " <>
          "every host belongs to one tenant, say `tenant: \"<its slug>\"`"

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
  runs it for the tenant, or another node does. A host whose slug is not
  looked up yet belongs to no tenant.
  """
  @spec allowed?(module(), String.t(), String.t() | nil) :: boolean()
  def allowed?(kind, name, tenant_id), do: host(kind, name, tenant_id) != nil

  @doc "The names of the tenant's hosts of `kind`, on this node or another."
  @spec names_for(module(), String.t() | nil) :: [String.t()]
  def names_for(_kind, nil), do: []

  def names_for(kind, tenant_id) do
    here = for %{name: name} <- configured(kind), here?(kind, name, tenant_id), do: name

    there =
      for name <- Cluster.names(kind),
          name not in here,
          Cluster.entry(kind, name, tenant_id) != nil,
          do: name

    here ++ there
  end

  @doc """
  The operations the tenant's host `name` of `kind` serves, from a ready
  member's hello: `{:ok, [%{"name", "description", …}]}`, or `{:error,
  :not_found}` (no such host is running), `:not_allowed` (a host of that
  name runs, but not the tenant's) or `{:error, :not_ready}`. With no member ready it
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
    with {:allowed, true} <- {:allowed, here?(kind, name, tenant_id)},
         [{pool, _}] <- Registry.lookup(registry(kind), {:pool_sup, name}),
         [] <- Registry.lookup(pool_registry(kind), {:pool, name}),
         nil <- Pool.catalogue(pool),
         {:ok, member, _left} <- member_within(kind, name, 5_000) do
      {:ok, Host.status(member).catalogue}
    else
      {:allowed, false} -> {:error, :not_allowed}
      [] -> {:error, :not_found}
      [{member, _value} | _others] -> {:ok, Host.status(member).catalogue}
      ops when is_list(ops) -> {:ok, ops}
      {:error, _reason} = error -> error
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
        |> Cluster.nodes(name, tenant_id)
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
         {:here, true} <- {:here, here?(kind, name, tenant_id)},
         [{pool, _}] <- Registry.lookup(registry(kind), {:pool_sup, name}),
         {:ok, _ops} = ok <- reload_pool(kind, name, tenant_id, pool) do
      ok
    else
      {:reloadable, false} ->
        Logger.warning(
          "#{kind.host_label()} plugin host #{name}: reload refused, its reload is off"
        )

        {:error, :not_reloadable}

      none when none in [[], {:here, false}] ->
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
  def check_here(kind, name, tenant_id, text, entry, opts) do
    if Keyword.get(opts, :forwarded) == true and not allowed_here?(kind, name, tenant_id),
      do: {:error, :not_allowed},
      else: check_pool(kind, name, tenant_id, text, entry, opts)
  end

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
         {:ok, member, left} <- member_within(kind, name, Keyword.get(opts, :deadline_ms, 5_000)) do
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
  gives it, and `:not_allowed` for a tenant the host does not belong to (it
  names the host's beans and routes). The tenant picks the nodes a forward
  may go to, as a check's does. Options: `:deadline_ms` (default 5000).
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

  # `fun.(member, codec, left_ms)` on a ready member of `kind`'s host
  # `name`, when the host takes written documents and belongs to the tenant:
  # here, or, for a forwarded request, on this node's own entry. For what
  # names the host's beans, routes or databases. The wait for a member
  # (`member_within/3`) comes out of `:deadline_ms` (default
  # `default_ms`). `{:error, :not_allowed | :not_accepted | :not_found |
  # :not_ready | :host_unavailable}` otherwise.
  defp written_member(kind, name, tenant_id, opts, default_ms, fun) do
    codec = if protocol(kind, name, tenant_id) == :msgpack, do: :msgpack, else: :json

    allowed? =
      if Keyword.get(opts, :forwarded) == true,
        do: allowed_here?(kind, name, tenant_id),
        else: allowed?(kind, name, tenant_id)

    with {:allowed, true} <- {:allowed, allowed?},
         {:written, true} <- {:written, written_routes?(kind, name, tenant_id)},
         {:ok, member, left} <-
           member_within(kind, name, Keyword.get(opts, :deadline_ms, default_ms)) do
      fun.(member, codec, left)
    else
      {:allowed, false} -> {:error, :not_allowed}
      {:written, false} -> {:error, :not_accepted}
      {:error, _reason} = error -> error
    end
  end

  # A ready member of `kind`'s host `name` on this node, waiting for one to
  # start when none is ready (`Pool.ready_member/2`), and what is left of
  # `deadline_ms` after the wait: `{:ok, member, left_ms}`, or `{:error,
  # :not_found | :not_ready | :host_unavailable}`.
  defp member_within(kind, name, deadline_ms) do
    case Registry.lookup(registry(kind), {:pool_sup, name}) do
      [_pool] -> Pool.ready_member(name, registry: pool_registry(kind), deadline_ms: deadline_ms)
      [] -> {:error, :not_found}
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
  Every member's status of `kind`'s host `name` on this node (none for a
  pool that runs none: `min: 0`; it starts none), or `{:error,
  :not_found}`.
  """
  def status(kind, name), do: with_pool(kind, name, &Pool.status/1)

  @doc """
  `kind`'s host `name` on this node as a pool (`Pool.summary/1`): `{:ok,
  %{running, min, max, idle_ms, waiting, catalogue, members}}`, each
  member its status with its `slot` and `idle_ms`, `catalogue` the last a
  member had (so a pool running none still says what it serves); or
  `{:error, :not_found}`. It starts no member.
  """
  def pool_status(kind, name), do: with_pool(kind, name, &Pool.summary/1)

  defp with_pool(kind, name, fun) do
    case Registry.lookup(registry(kind), {:pool_sup, name}) do
      [{pool, _}] -> {:ok, fun.(pool)}
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Calls `op` on the host `name` of `kind` that belongs to `:tenant_id` (an
  option), with `Pool.call/4`: on this node's pool when it is the
  tenant's, else on another node's that is. `{:error, :not_allowed}` when
  hosts of that name run but none is the tenant's; `{:error, :remote_failed}` when the nodes tried failed the call.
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
    cond do
      not local?(kind, name) -> {:error, :no_ready_host}
      not allowed_here?(kind, name, Keyword.get(opts, :tenant_id)) -> {:error, :not_allowed}
      true -> pool_call(kind, name, op, input, opts)
    end
  end

  @doc """
  Whether this node's own pool of `kind`'s host `name` belongs to the
  tenant: what a node checks of a call another node forwarded.
  """
  @spec allowed_here?(module(), String.t(), String.t() | nil) :: boolean()
  def allowed_here?(kind, name, tenant_id) do
    case tenant_id(kind, name) do
      nil ->
        false

      ^tenant_id ->
        true

      _other ->
        Logger.warning(
          "#{kind.host_label()} plugin host #{name}: refused a call forwarded for a " <>
            "tenant the host here does not belong to"
        )

        false
    end
  end

  # Forwards to a node that configures the host and lets `tenant_id` (nil:
  # any) call it, one with a ready member first (`Cluster.nodes/4`). `none`
  # when no node configures it, `:not_allowed` when none that does lets the
  # tenant.
  defp forwarded(kind, name, tenant_id, fun, args, timeout_ms, none) do
    nodes = Cluster.nodes(kind, name, tenant_id)

    cond do
      nodes != [] ->
        case Cluster.forward(nodes, name, fun, args, timeout_ms) do
          {:ok, result} -> result
          {:error, reason} -> {:error, reason}
        end

      Cluster.nodes(kind, name) != [] ->
        Logger.warning(
          "#{kind.host_label()} plugin host #{name}: no node that has it belongs to the tenant"
        )

        {:error, :not_allowed}

      true ->
        {:error, none}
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

    Pool.call(name, op, input, opts)
  end

  @doc """
  The `Pool` child spec of one of `kind`'s configured host entries, for the
  tenant whose id is `tenant_id` (what its `tenant` slug names:
  `PluginHosts.Starter` looks it up).
  """
  def pool_child(kind, %{name: name} = entry, tenant_id) when is_binary(tenant_id) do
    pool = pool(entry)

    {Pool,
     [
       name: name,
       scope: Cluster.scope(kind),
       min: pool.min,
       max: pool.max,
       idle_ms: :timer.minutes(pool.idle_minutes),
       grow_at: pool.grow_at,
       spec: entry |> kind.host_spec() |> Map.merge(channel(kind, entry)),
       registry: pool_registry(kind),
       supervisor_name: {:via, Registry, {registry(kind), {:pool_sup, name}, tenant_id}}
     ] ++ Map.get(entry, :host_opts, [])}
  end

  # What the Host hands the process (`ALTERNERA_HOST_PROTOCOL`), and the
  # name a TLS member's certificate is for.
  defp channel(kind, %{name: name} = entry) do
    case Map.get(entry, :protocol, :frames) do
      protocol when protocol in [:https1, :https2] ->
        %{protocol: protocol, tls_host: Endpoint.host_name(kind, name)}

      protocol ->
        %{protocol: protocol}
    end
  end

  @doc "The default log file of a host entry: `logs/plugin-host-<kind>-<name>.log`."
  def default_log_path(kind, %{name: name}),
    do: Path.join("logs", "plugin-host-#{String.downcase(kind.host_label())}-#{name}.log")
end
