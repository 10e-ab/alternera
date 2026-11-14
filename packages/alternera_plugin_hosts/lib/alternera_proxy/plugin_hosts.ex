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
          %{name: "erp", size: 2,
            routes: ["file:/etc/alternera/routes/erp/*.yaml"],
            properties: "file:/etc/alternera/routes/erp/erp.properties",
            tenants: :all}
        ]

  Each host is a pool of `size` members (default 2). The kind builds the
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
  `hosts/1` leaves it out. `tenants` is `:all` or a list of tenant ids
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
  """

  require Logger

  alias AlterneraProxy.PluginHosts.{Endpoint, Host, Pool}

  @name ~r/\A[a-z0-9][a-z0-9._-]{0,62}\z/
  @http_protocols [:http1, :http2, :https1, :https2]
  @protocols [:frames, :msgpack | @http_protocols]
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

  @doc "`kind`'s configured hosts, as given in the application environment, that can start."
  @spec hosts(module()) :: [map()]
  def hosts(kind), do: Enum.filter(entries(kind), &valid_protocol?/1)

  @doc "`kind`'s configured entries `hosts/1` leaves out."
  @spec invalid_hosts(module()) :: [map()]
  def invalid_hosts(kind), do: Enum.reject(entries(kind), &valid_protocol?/1)

  defp entries(kind), do: Application.get_env(kind.hosts_app(), :hosts, [])

  @doc "`kind`'s configured host `name`, or nil."
  def host(kind, name), do: Enum.find(hosts(kind), &(&1.name == name))

  @doc "Whether `name` can be a host's name (what a step's `host` setting holds)."
  def name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc "The protocols a host entry can name."
  def protocols, do: @protocols

  @doc "Whether a host entry's `protocol` can be started."
  def valid_protocol?(entry), do: Map.get(entry, :protocol, :frames) in @protocols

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
  such host is running) or `{:error, :not_ready}`.
  """
  def catalogue(kind, name) do
    case Registry.lookup(registry(kind), {:pool_sup, name}) do
      [{pool, _}] ->
        case Enum.find(Pool.status(pool), &(&1.status == :ready)) do
          %{catalogue: ops} -> {:ok, ops}
          nil -> {:error, :not_ready}
        end

      [] ->
        {:error, :not_found}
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
  Reloads `kind`'s host `name` (see the moduledoc): in place on every
  member, or by a rolling restart. `{:ok, catalogue}`, or `{:error,
  reason}`: `:not_found`, `:not_reloadable` (its `reload` is off),
  `{:reload_failed, message}` (the host kept its old operations) or a
  member's error.
  """
  @spec reload(module(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def reload(kind, name) do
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

      {:error, reason} = error ->
        Logger.error(
          "#{kind.host_label()} plugin host #{name}: reload failed: #{inspect(reason)}"
        )

        error
    end
  end

  defp reload_pool(kind, name, pool) do
    if function_exported?(kind, :reloads_in_place?, 0) and kind.reloads_in_place?() do
      Pool.reload(pool)
    else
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
  host takes no written documents), `:not_found`, `:not_ready` or the
  member's error. `entry` is the route the step names, or nil. Options:
  `:deadline_ms` (default 5000); `:values`, the tenant variables the text
  reads (`PluginHosts.Definition`), none by default, so each `{{…}}` is
  refused.
  """
  @spec check(module(), String.t(), term(), String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def check(kind, name, tenant_id, text, entry, opts \\ []) do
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
         [{pool, _}] <- Registry.lookup(registry(kind), {:pool_sup, name}),
         {:ok, member} <- ready_member(pool) do
      case Host.check(member, document,
             deadline_ms: Keyword.get(opts, :deadline_ms, 5_000),
             codec: codec
           ) do
        {:ok, %{"body" => %{"diagnostics" => _} = checked}} -> {:ok, checked}
        {:ok, other} -> {:error, {:bad_check_reply, other}}
        {:error, _reason} = error -> error
      end
    else
      {:written, false} -> {:error, :not_accepted}
      [] -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp ready_member(pool) do
    case Enum.find(Pool.members(pool), &match?(%{status: :ready}, Host.status(&1))) do
      nil -> {:error, :not_ready}
      member -> {:ok, member}
    end
  catch
    :exit, reason ->
      Logger.warning("Plugin host pool: no member answered its status: #{inspect(reason)}")
      {:error, :not_ready}
  end

  @doc "`kind`'s hosts the tenant may call that take written documents, by name."
  def written_names_for(kind, tenant_id),
    do: for(name <- names_for(kind, tenant_id), written_routes?(kind, name), do: name)

  @doc "Every member's status of `kind`'s host `name`, or `{:error, :not_found}`."
  def status(kind, name) do
    case Registry.lookup(registry(kind), {:pool_sup, name}) do
      [{pool, _}] -> {:ok, Pool.status(pool)}
      [] -> {:error, :not_found}
    end
  end

  @doc "Calls `op` on `kind`'s host `name` (`Pool.call/4`)."
  def call(kind, name, op, input, opts \\ []) do
    codec = if protocol(kind, name) == :msgpack, do: :msgpack, else: :json

    opts =
      opts |> Keyword.put_new(:registry, pool_registry(kind)) |> Keyword.put_new(:codec, codec)

    Pool.call(name, op, input, opts)
  end

  @doc "The `Pool` child spec of one of `kind`'s configured host entries."
  def pool_child(kind, %{name: name} = entry) do
    {Pool,
     [
       name: name,
       size: Map.get(entry, :size, 2),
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
