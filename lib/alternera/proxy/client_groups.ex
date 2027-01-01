defmodule Alternera.Proxy.ClientGroups do
  @moduledoc """
  The groups of the client a request authenticated as, for the
  `client_group` condition (`Matching.Conditions`).

  `stamp/1` puts them into the request's `auth_info` under `:groups`, once,
  before pipelines are matched (`Pipelines.Engine.apply_pipelines/3`). The
  doors that build `auth_info` do not carry them: there are several of them
  (`Authenticator`, `SecureIngress`'s certificate and relay paths, the
  HTTP/2 handler), and a request's groups are needed only where pipelines
  run.

  The groups are read from `Client` and cached per client (`TtlCache`)
  for `auth_cache_ttl_ms`, as the authentication decisions are.
  `Authenticator.invalidate_client_cache/1` drops a client's entry when the
  user changes, so a group taken away applies on the next request on this
  node. Other nodes keep their entry until the TTL runs out, as they keep
  their authentication decisions.

  A failed read is logged and gives no groups for that request; nothing is
  cached, so the next request reads again. With the Database offline mode on,
  `Proxy.SignInCopy` answers while the database is away.
  """

  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_client_groups_cache

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc """
  Whether `auth_info` is of a client that signed in, by any method: it names
  a client, or a JWT whose subject maps to none.
  """
  @spec signed_in?(map() | nil) :: boolean()
  def signed_in?(%{client_id: id}) when is_binary(id), do: true
  def signed_in?(%{method: :jwt, subject: subject}) when is_binary(subject), do: true
  def signed_in?(_auth_info), do: false

  @doc """
  `request` with `auth_info.groups` set: the groups of its client, `[]`
  when it authenticated as none. A request whose
  `auth_info` already carries `:groups` is returned as it is.
  """
  @spec stamp(map()) :: map()
  def stamp(%{auth_info: %{groups: groups}} = request) when is_list(groups), do: request

  def stamp(%{auth_info: %{} = auth_info} = request) do
    groups =
      case auth_info do
        %{client_id: id} when is_binary(id) -> groups_for(id)
        _ -> []
      end

    %{request | auth_info: Map.put(auth_info, :groups, groups)}
  end

  def stamp(request), do: request

  @doc "The groups of client `client_id`."
  @spec groups_for(String.t()) :: [String.t()]
  def groups_for(client_id) when is_binary(client_id), do: cached(client_id)

  @doc "Drops the cached groups of one client."
  @spec forget(String.t()) :: :ok
  def forget(client_id), do: TtlCache.delete(@table, client_id)

  @doc "Drops every cached entry."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)

  defp cached(client_id) do
    case TtlCache.fetch(@table, client_id, Defaults.auth_cache_ttl_ms(), fn ->
           load(client_id)
         end) do
      {:ok, groups} -> groups
      :unread -> []
    end
  end

  defp load(client_id) do
    from_database = fn ->
      Ash.get(Client, client_id,
        actor: Alternera.SystemActor.new(),
        authorize?: false,
        not_found_error?: false
      )
    end

    case SignInCopy.read(from_database, fn -> {:ok, SignInCopy.client(client_id)} end) do
      {:ok, %Client{groups: groups}} ->
        {:ok, groups}

      {:ok, nil} ->
        {:ok, []}

      {:error, error} ->
        Logger.error(
          "Could not read the groups of client #{client_id}; " <>
            "the request has none: #{inspect(error)}"
        )

        :unread
    end
  rescue
    error ->
      Logger.error(
        "Could not read the groups of client #{inspect(client_id)}; " <>
          "the request has none: #{Exception.message(error)}"
      )

      :unread
  end
end
