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

  Hosts are the installation's, not a tenant's: whoever runs the proxy
  defines them, with their credentials, in the application environment of
  their kind's plugin (`c:PluginHosts.Kind.hosts_app/0`):

      config :alternera_plugin_camel,
        hosts: [
          %{name: "erp", pool: %{min: 0, max: 8, idle_minutes: 30},
            routes: ["file:/etc/alternera/routes/erp/*.yaml"],
            properties: "file:/etc/alternera/routes/erp/erp.properties",
            tenants: :all}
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
  `configured/1` leaves it out (`problem/1`). `tenants` is `:all` or a list of tenant ids
  allowed to call it; a call from any other tenant is refused before it
  leaves the proxy, and an entry that does not say is logged at boot and
  open to no tenant. `host_opts` passes `Host` tunables.

  `reload` lets the step editor reload the host (`reload/2`), for writing
  its operations: `false` (the default), `true` (a Reload button beside the
  host), or, for a Camel host, `:watch` (the button, and the host reloads
  its routes whenever their files change). A kind whose hosts reload in
  place (`c:PluginHosts.Kind.reloads_in_place?/0`, Camel) reads them again
  without a new process; any other restarts its members one at a time.
  With no hosts configured nothing starts but the registries.

  `written_routes` lets steps write the operations they call
  (`PluginHosts.Definition`) on a host of a kind that takes them
  (`c:PluginHosts.Kind.definitions?/0`, Camel): its value is the kind's
  rules for what a document may hold (`written_routes?/2`).

  ## A cluster

  Each node starts the hosts its own environment lists (`configured/1`).
  A host another node configures is a host here too (`hosts/1`,
  `host/2`), as that node describes it (`shared_entry/2`), whether a
  member runs there or not (`min: 0`). A call, a check, a catalogue or a
  reload of it goes to a node that lets the tenant call it
  (`PluginHosts.Cluster`), one with a ready member first, else one that
  runs none and starts one within the call's deadline. A node that
  configures a host calls only its own pool, so a host another node runs
  under the same name is never taken for it; and the node that runs a
  forwarded call or check refuses it, `:not_allowed`, when its own entry
  does not let the tenant call the host. `status/2` is this node's members
  only.
  """

  require Logger

  alias AlterneraProxy.PluginHosts.{Cluster, Endpoint, Host, Pool}

  @name ~r/\A[a-z0-9][a-z0-9._-]{0,62}\z/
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

  @doc "The registry of `kind`'s pools, by `{:pool_sup, name}`."
  @spec registry(module()) :: module()
  def registry(kind), do: Module.concat(kind, HostRegistry)

  @doc "The registry `kind`'s ready pool members join, by `{:pool, name}`."
  @spec pool_registry(module()) :: module()
  def pool_registry(kind), do: Module.concat(kind, HostPoolRegistry)

  @doc "`kind`'s hosts this node's application environment configures, that can start."
  @spec configured(module()) :: [map()]
  def configured(kind), do: Enum.filter(entries(kind), &(problem(&1) == nil))

  @doc """
  `kind`'s hosts a step on this node can call: those it configures, and
  those only another node configures, as that node describes them
  (`shared_entry/2`).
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

  @doc "`kind`'s host `name`: this node's entry, else another node's (`shared_entry/2`), or nil."
  def host(kind, name) do
    case Enum.find(configured(kind), &(&1.name == name)) do
      nil -> Cluster.entry(kind, name)
      entry -> entry
    end
  end

  @doc """
  What this node tells another of `kind`'s host `name` when it runs it:
  the `name`, `protocol`, `tenants`, `written_routes` and `reload` of its
  entry, defaults filled in, never its command, paths or credentials. Nil
  when this node has no such pool.
  """
  @spec shared_entry(module(), String.t()) :: map() | nil
  def shared_entry(kind, name) do
    with true <- local?(kind, name),
         %{} = entry <- Enum.find(configured(kind), &(&1.name == name)) do
      # Every key, defaults filled in, so the other node reads them as here.
      %{
        name: name,
        protocol: Map.get(entry, :protocol, :frames),
        tenants: Map.get(entry, :tenants),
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
  Whether this node answers for `kind`'s host `name` itself: its own
  environment configures it, or it runs a pool of it. Such a node never
  forwards a call of it to another node.
  """
  @spec here?(module(), String.t()) :: boolean()
  def here?(kind, name),
    do: local?(kind, name) or Enum.any?(configured(kind), &(&1.name == name))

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

  defp count?(value, least), do: is_integer(value) and value >= least

  @doc "A host entry's `pool`, its defaults filled in (`problem/1` said nil)."
  @spec pool(map()) :: %{
          min: non_neg_integer(),
          max: pos_integer(),
          idle_minutes: pos_integer(),
          grow_at: pos_integer()
        }
  def pool(entry), do: Map.merge(@pool_defaults, Map.get(entry, :pool, %{}))

  @doc "The protocol of `kind`'s host `name` (see the moduledoc), or nil for no such host."
  def protocol(kind, name) do
    case host(kind, name) do
      nil -> nil
      entry -> Map.get(entry, :protocol, :frames)
    end
  end

  @doc """
  What a person reads about `kind`'s host `name`'s calls: `%{label,
  recorded?}`, or nil for no such host. Calls over HTTP go through the
  forward side and are exchanges of their own; calls over the port are not.
  """
  def describe(kind, name) do
    case protocol(kind, name) do
      nil -> nil
      protocol -> %{label: Map.get(@labels, protocol), recorded?: protocol in @http_protocols}
    end
  end

  @doc "Whether `kind`'s host `name` serves calls over HTTP or HTTPS (`PluginHosts.HttpCall`)."
  def http?(kind, name), do: protocol(kind, name) in @http_protocols

  @doc "Whether the tenant may call `kind`'s host `name` (an unknown host: no)."
  @spec allowed?(module(), String.t(), String.t() | nil) :: boolean()
  def allowed?(kind, name, tenant_id) do
    case host(kind, name) do
      nil -> false
      %{tenants: :all} -> true
      %{tenants: ids} when is_list(ids) -> tenant_id in ids
      %{} -> false
    end
  end

  @doc "`kind`'s hosts the tenant may call, by name."
  def names_for(kind, tenant_id),
    do: for(%{name: name} <- hosts(kind), allowed?(kind, name, tenant_id), do: name)

  @doc """
  The operations `kind`'s host `name` serves, from a ready member's hello:
  `{:ok, [%{"name", "description", …}]}`, or `{:error, :not_found}` (no
  such host is running) or `{:error, :not_ready}`. With no member ready it
  answers the last catalogue a member had (`Pool.catalogue/1`), so the
  step editor, which reads it as it renders, never waits on a restart; only
  before any member was ever ready (`min: 0`, or a pool still booting) does
  it wait up to 5 s for one, starting one when none runs.
  """
  def catalogue(kind, name) do
    if here?(kind, name),
      do: catalogue_here(kind, name),
      else: forwarded(kind, name, nil, :catalogue_here, [kind, name], 5_000, :not_found)
  end

  @doc false
  def catalogue_here(kind, name) do
    with [{pool, _}] <- Registry.lookup(registry(kind), {:pool_sup, name}),
         [] <- Registry.lookup(pool_registry(kind), {:pool, name}),
         nil <- Pool.catalogue(pool),
         {:ok, member, _left} <- member_within(kind, name, 5_000) do
      {:ok, Host.status(member).catalogue}
    else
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

  @doc "Whether `kind`'s host `name` may be reloaded from the step editor (its `reload`)."
  @spec reloadable?(module(), String.t()) :: boolean()
  def reloadable?(kind, name) do
    case host(kind, name) do
      %{reload: reload} when reload in [true, :watch] -> true
      _other -> false
    end
  end

  @doc """
  Whether `kind`'s host `name` reloads on its own when its files change:
  its `reload` is `:watch` and its kind reloads in place (Camel).
  """
  @spec auto_reload?(module(), String.t()) :: boolean()
  def auto_reload?(kind, name) do
    match?(%{reload: :watch}, host(kind, name)) and
      function_exported?(kind, :reloads_in_place?, 0) and kind.reloads_in_place?()
  end

  @doc """
  Reloads `kind`'s host `name` (see the moduledoc) on every node that
  configures it: in place on every member, or by a rolling restart.
  `{:ok, catalogue}`, or `{:error, reason}`: `:not_found`, `:not_reloadable` (its `reload` is off),
  `:not_running` (no node runs a member of it, `min: 0`: none is started,
  and the next one reads the files as it starts),
  `{:reload_failed, message}` (the host kept its old operations) or a
  member's error.
  """
  @reload_timeout_ms 120_000

  @spec reload(module(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def reload(kind, name) do
    here = if local?(kind, name), do: [reload_here(kind, name)], else: []

    there =
      kind
      |> Cluster.nodes(name)
      |> :erpc.multicall(__MODULE__, :reload_here, [kind, name], @reload_timeout_ms)
      |> Enum.map(fn
        {:ok, result} ->
          result

        {_class, reason} ->
          Logger.error(
            "#{kind.host_label()} plugin host #{name}: a reload on another node failed: " <>
              inspect(reason)
          )

          {:error, {:reload_failed, "another node did not reload: #{inspect(reason)}"}}
      end)

    # A node that runs no member reloaded nothing: the answer is the other
    # nodes', or `:not_running` when none ran one.
    case here ++ there do
      [] ->
        reload_here(kind, name)

      results ->
        case Enum.reject(results, &(&1 == {:error, :not_running})) do
          [] -> {:error, :not_running}
          ran -> Enum.find(ran, &match?({:error, _}, &1)) || hd(ran)
        end
    end
  end

  @doc false
  def reload_here(kind, name) do
    with {:reloadable, true} <- {:reloadable, reloadable?(kind, name)},
         [{pool, _}] <- Registry.lookup(registry(kind), {:pool_sup, name}),
         {:ok, _ops} = ok <- reload_pool(kind, name, pool) do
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
  defp reload_pool(kind, name, pool) do
    cond do
      Pool.members(pool) == [] ->
        {:error, :not_running}

      function_exported?(kind, :reloads_in_place?, 0) and kind.reloads_in_place?() ->
        Pool.reload(pool)

      true ->
        with :ok <- Pool.rolling_restart(pool), do: catalogue(kind, name)
    end
  end

  @doc """
  Whether `kind`'s host `name` takes documents a step writes: its kind
  takes them (`c:PluginHosts.Kind.definitions?/0`) and its entry has
  `written_routes`.
  """
  @spec written_routes?(module(), String.t()) :: boolean()
  def written_routes?(kind, name) do
    function_exported?(kind, :definitions?, 0) and kind.definitions?() and
      match?(%{written_routes: %{}}, host(kind, name))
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
    if here?(kind, name) do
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
    codec = if protocol(kind, name) == :msgpack, do: :msgpack, else: :json
    # No entry is left out, not sent as nil: `:json` writes the atom as
    # the string "nil".
    document =
      %{
        "tenant" => to_string(tenant_id),
        "text" => text,
        "values" => Keyword.get(opts, :values, %{})
      }
      |> then(&if(is_binary(entry), do: Map.put(&1, "entry", entry), else: &1))

    with {:written, true} <- {:written, written_routes?(kind, name)},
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
  gives it, and `:not_allowed` for a tenant the host does not list (it
  names the host's beans and routes). The tenant picks the nodes a forward
  may go to, as a check's does. Options: `:deadline_ms` (default 5000).
  """
  @spec vocabulary(module(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def vocabulary(kind, name, tenant_id, opts \\ []) do
    if here?(kind, name) do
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
  # `name`, when the host takes written documents and lists the tenant:
  # here, or, for a forwarded request, on this node's own entry. For what
  # names the host's beans, routes or databases. The wait for a member
  # (`member_within/3`) comes out of `:deadline_ms` (default
  # `default_ms`). `{:error, :not_allowed | :not_accepted | :not_found |
  # :not_ready | :host_unavailable}` otherwise.
  defp written_member(kind, name, tenant_id, opts, default_ms, fun) do
    codec = if protocol(kind, name) == :msgpack, do: :msgpack, else: :json

    allowed? =
      if Keyword.get(opts, :forwarded) == true,
        do: allowed_here?(kind, name, tenant_id),
        else: allowed?(kind, name, tenant_id)

    with {:allowed, true} <- {:allowed, allowed?},
         {:written, true} <- {:written, written_routes?(kind, name)},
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
    if here?(kind, name) do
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
    do: for(name <- names_for(kind, tenant_id), written_routes?(kind, name), do: name)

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
  Calls `op` on `kind`'s host `name` (`Pool.call/4`): on this node's pool
  when it has one, else on another node's that lets `:tenant_id` (an
  option) call it. `{:error, :not_allowed}` when no node with the host
  lets it; `{:error, :remote_failed}` when the nodes tried failed the call.
  """
  def call(kind, name, op, input, opts \\ []) do
    if here?(kind, name) do
      pool_call(kind, name, op, input, opts)
    else
      forwarded(
        kind,
        name,
        Keyword.get(opts, :tenant_id),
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
  Whether this node's own entry of `kind`'s host `name` lets the tenant
  call it: what a node checks of a call another node forwarded.
  """
  @spec allowed_here?(module(), String.t(), String.t() | nil) :: boolean()
  def allowed_here?(kind, name, tenant_id) do
    case Enum.find(configured(kind), &(&1.name == name)) do
      nil ->
        false

      entry ->
        allowed = Cluster.allows?(entry, tenant_id)

        if not allowed,
          do:
            Logger.warning(
              "#{kind.host_label()} plugin host #{name}: refused a call forwarded for a " <>
                "tenant this node's entry does not list"
            )

        allowed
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
          "#{kind.host_label()} plugin host #{name}: no node that has it lets the tenant call it"
        )

        {:error, :not_allowed}

      true ->
        {:error, none}
    end
  end

  defp pool_call(kind, name, op, input, opts) do
    codec = if protocol(kind, name) == :msgpack, do: :msgpack, else: :json

    opts =
      opts
      |> Keyword.drop([:tenant_id, :forwarded])
      |> Keyword.put_new(:registry, pool_registry(kind))
      |> Keyword.put_new(:codec, codec)

    Pool.call(name, op, input, opts)
  end

  @doc "The `Pool` child spec of one of `kind`'s configured host entries."
  def pool_child(kind, %{name: name} = entry) do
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
       supervisor_name: {:via, Registry, {registry(kind), {:pool_sup, name}}}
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
