defmodule AlterneraProxyWeb.Plugs.AuthorizeApiTenant do
  @moduledoc """
  Puts `AlterneraProxyWeb.OperationalApiAccess` in front of a route that names
  a tenant, for both operational controllers — `SystemController` under
  `/api/system` and `TestController` under `/api/test`.

  `OperationalApiAccess` answers who may act where; this is the glue that
  reads the tenant out of the request and turns a refusal into a response. It
  lived in both controllers, identical apart from the JSON envelope, which is
  two places to remember when a refusal reason or a parameter pipeline changes.

  Options:

    * `:role` — the effective role the route requires.
    * `:param` — the parameter naming the tenant (`"id"` on a `/tenants/:id`
      route, `"tenant_id"` elsewhere). Declared per route rather than guessed,
      so a route cannot be authorized on one parameter and act on another.
    * `:without_tenant` — what a request that names no tenant gets. `:refuse`
      by default, because a route in this list has a tenant to be judged in.
      `{:installation, role}` where the absent tenant means something else the
      route defines, as on `force-refresh-ip-cache`, whose reset is
      installation-wide: the request is then judged by
      `OperationalApiAccess.authorize_installation/2` instead, never waved
      through. An installation-wide effect nobody is judged for is the hole
      this option exists to close.
    * `:envelope` — `:error` for `/api/test`'s `%{error:, message:}`,
      `:status` for `/api/system`'s `%{status: "error", error:, message:}`.
      Each controller answers everything else in its own shape, so a refusal
      follows the shape around it.

  The parameter is rewritten to the canonical id once it is authorized, since
  the action reads the parameter and not this plug's verdict.

  A request carrying a *second* tenant identifier that disagrees with the one
  the route is judged on is refused outright. Authorizing the parameter the
  action reads already makes a decoy harmless — the other one is never read —
  but the older gate checked `id || tenant_id` and could be satisfied by an
  `id` while the action worked on the `tenant_id` beside it, so a request that
  names two different tenants is treated as what it is.
  """

  @behaviour Plug

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn, only: [assign: 3, halt: 1, put_status: 2]

  require Logger

  alias AlterneraProxyWeb.OperationalApiAccess

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    param = Keyword.fetch!(opts, :param)

    case conn.params[param] do
      nil -> without_tenant(conn, opts)
      tenant_id -> authorize_one_tenant(conn, tenant_id, opts)
    end
  end

  defp without_tenant(conn, opts) do
    case Keyword.get(opts, :without_tenant, :refuse) do
      :refuse -> refuse(conn, :tenant_id_missing, opts[:envelope])
      {:installation, role} -> authorize_installation(conn, role, opts[:envelope])
    end
  end

  @doc """
  The installation-wide judgement, for a route that names no tenant at all:
  the key's own tenant must trust it with `required_role`, or its user must
  hold the licensed super-admin bypass.

  Both controllers reach this through a one-line function plug of their own,
  since a function plug takes a single option and the envelope is the second.
  It lived in `SystemController` alone until `/api/test` needed it for
  `clear-rate-limit`, and a second copy of a refusal path is how the two
  surfaces drift apart.

  On success it assigns `:visible_tenant_ids` — the tenants the caller may be
  shown, which `OperationalApiAccess` decided on its way to allowing the
  request. `pool-stats` reads it there rather than asking the actor a second
  time. Most routes behind this plug have nothing to narrow and ignore it.
  """
  @spec authorize_installation(Plug.Conn.t(), OperationalApiAccess.role(), :error | :status) ::
          Plug.Conn.t()
  def authorize_installation(conn, required_role, envelope) do
    conn
    |> Ash.PlugHelpers.get_actor()
    |> OperationalApiAccess.authorize_installation(required_role)
    |> case do
      {:ok, visible} -> assign(conn, :visible_tenant_ids, visible)
      {:error, reason} -> refuse(conn, reason, envelope)
    end
  end

  defp authorize_one_tenant(conn, tenant_id, opts) do
    if decoy?(conn, tenant_id) do
      Logger.warning(
        "[AuthorizeApiTenant] Refused #{conn.method} #{conn.request_path}: it names " <>
          "#{inspect(tenant_id)} where the route is judged and a different tenant beside it"
      )

      refuse(conn, :forbidden, opts[:envelope])
    else
      authorize(conn, tenant_id, opts)
    end
  end

  # Query params merge into `conn.params`, so both identifiers can arrive on
  # any of these routes whichever one it reads.
  #
  # Compared in canonical form. `Ecto.UUID.cast/1` downcases, and the route's
  # own parameter is only cast later, in `OperationalApiAccess`; comparing the
  # raw strings made one tenant spelled in two letter cases — a client that
  # attaches `tenant_id` beside a path `:id` — look like two, and refused it.
  defp decoy?(conn, tenant_id) do
    judged = canonical(tenant_id)

    ["id", "tenant_id"]
    |> Enum.map(&conn.params[&1])
    |> Enum.any?(&(not is_nil(&1) and canonical(&1) != judged))
  end

  # A value that is not a UUID stands for itself: it still names something
  # other than the tenant being judged, and the route's own parameter is
  # refused as invalid a step later either way.
  defp canonical(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> value
    end
  end

  @doc """
  Answers a refusal in `envelope`'s shape and halts. Public because the
  exchange reads resolve their tenant inside the action — where the tenant
  defaults to the key's own — and answer through here.
  """
  @spec refuse(Plug.Conn.t(), OperationalApiAccess.refusal(), :error | :status) :: Plug.Conn.t()
  def refuse(conn, reason, envelope) do
    {status, error, message} = OperationalApiAccess.refusal_response(reason)

    conn
    |> put_status(status)
    |> json(body(envelope, error, message))
    |> halt()
  end

  defp authorize(conn, tenant_id, opts) do
    conn
    |> Ash.PlugHelpers.get_actor()
    |> OperationalApiAccess.authorize(tenant_id, Keyword.fetch!(opts, :role))
    |> case do
      {:ok, tenant_id} -> canonical_tenant(conn, Keyword.fetch!(opts, :param), tenant_id)
      {:error, reason} -> refuse(conn, reason, opts[:envelope])
    end
  end

  # The action reads the parameter, not this plug's return, so it has to see
  # the id the plug judged. `OperationalApiAccess` casts before deciding and
  # `Ecto.UUID.cast/1` downcases, so an upper-cased `tenant_id` was authorized
  # and then handed to the work as it arrived — and a tenant id is an ETS key
  # there (`:pipelines_cache`, `Pipelines.Engine.clear_cache/1`), written
  # under the canonical form. The invalidation matched nothing and answered
  # 200, which is the worst shape a stale cache can take.
  defp canonical_tenant(conn, param, tenant_id) do
    %{
      conn
      | params: Map.put(conn.params, param, tenant_id),
        path_params: replace_existing(conn.path_params, param, tenant_id)
    }
  end

  # A path segment only: leaving `path_params` behind would have the same
  # request name two different tenants depending on which map is read.
  defp replace_existing(params, key, value) when is_map(params) do
    if Map.has_key?(params, key), do: Map.put(params, key, value), else: params
  end

  defp replace_existing(params, _key, _value), do: params

  defp body(:status, error, message),
    do: %{status: "error", error: error, message: message}

  defp body(:error, error, message), do: %{error: error, message: message}
end
