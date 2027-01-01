defmodule Alternera.Proxy.SignInCopy.TakenAccess do
  @moduledoc """
  Access taken away while the database is away: a user blocked, an API key or
  a client's key revoked, a client turned off, by a super admin. It can only be
  taken; giving it back waits for the database.

  The decision is an entry of `SignInCopy.Pending`, which has it on every node
  and in a file. From then on the row counts as turned off (`turned_off/2`), the
  sign-in caches forget it and its open connections and pages are closed
  (`enforce/1`), on each node as it learns of it. When the database is back the
  ordinary action is run in the name of who decided (`write/1`), so that the
  history shows it as any other.
  """

  require Logger

  import Ecto.Query

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.ApiKeyCache
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Accounts.User
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Repo

  @type kind :: :user | :api_key | :client | :client_key

  # How a row of each kind is turned off: the resource, its action and the field.
  @off %{
    user: {User, :update_admin_status, :disabled, true},
    api_key: {ApiKey, :update, :disabled, true},
    client: {Client, :update, :active, false},
    client_key: {ClientApiKey, :update, :active, false}
  }

  # A node that comes back with an old file does not take away again what has
  # been given back since: what was written is known for this long.
  @known_days 90

  @doc "The row with the field set that turns it off."
  @spec turned_off(kind(), map()) :: map()
  def turned_off(kind, row) do
    {_resource, _action, field, value} = Map.fetch!(@off, kind)
    Map.put(row, field, value)
  end

  @doc "Has this node forget and close what the row signed in."
  @spec enforce(map()) :: :ok
  def enforce(%{of: {:user, id}}) do
    ApiKeyCache.invalidate_local(id)
    # Each node tells its own pages.
    Phoenix.PubSub.local_broadcast(Alternera.PubSub, "user_status:#{id}", :user_disabled)
  end

  def enforce(%{of: {:api_key, _id}, owner: user_id}), do: ApiKeyCache.invalidate_local(user_id)

  # A connection may have signed in with the key that is revoked; a client that
  # is still let in connects again.
  def enforce(%{of: {kind, _id}, owner: client_id}) when kind in [:client, :client_key] do
    Authenticator.forget_client(client_id)
    ConnectionTracker.close_client_connections(client_id)
    :ok
  end

  @doc "Runs the ordinary action, once for all nodes."
  @spec write(map()) :: :ok | {:error, term()}
  def write(%{of: {kind, id}} = entry) do
    {resource, action, field, value} = Map.fetch!(@off, kind)

    with false <- known?(entry),
         {:ok, %{} = record} <-
           Ash.get(resource, id, authorize?: false, not_found_error?: false),
         :ok <- turn_off(record, action, field, value, entry) do
      note(entry)
      tell(entry)
    else
      true -> :ok
      # Deleted since.
      {:ok, nil} -> note(entry)
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp turn_off(record, action, field, value, entry) do
    opts = [action: action, actor: actor(entry), authorize?: false]

    case Ash.update(record, %{field => value}, opts) do
      {:ok, _record} ->
        :ok

      {:error, error} ->
        # A row that an older version wrote may no longer pass the action's
        # checks. What was decided holds all the same.
        Logger.error(
          "[SignInCopy] #{inspect(entry.of)} could not be turned off by its action, " <>
            "so its field is set: #{inspect(error)}"
        )

        from(r in record.__struct__, where: r.id == ^record.id)
        |> Repo.update_all(set: [{field, value}])

        enforce(entry)
    end
  end

  defp actor(%{by_id: id}) do
    case Ash.get(User, id, authorize?: false, not_found_error?: false) do
      {:ok, user} ->
        user

      {:error, error} ->
        Logger.error("[SignInCopy] could not read who took access away: #{inspect(error)}")
        nil
    end
  end

  # Kept among the tokens, whose rows are removed when they have expired.
  defp known?(entry), do: Repo.exists?(from(t in "tokens", where: t.jti == ^jti(entry)))

  defp note(entry) do
    now = DateTime.utc_now()

    Repo.insert_all(
      "tokens",
      [
        %{
          jti: jti(entry),
          subject: SignInCopy.subject(entry.by_id),
          purpose: "offline_decision",
          expires_at: now |> DateTime.add(@known_days, :day) |> DateTime.truncate(:second),
          created_at: now,
          updated_at: now
        }
      ],
      on_conflict: :nothing
    )

    :ok
  end

  # The administrators who were not there. A failure is logged there.
  defp tell(%{of: {kind, id}} = entry) do
    SystemNotifications.upsert(
      "taken_access:#{entry.id}",
      :warning,
      "Access was taken away while the database was offline",
      "#{entry.by} #{did(kind)} #{entry.name} at " <>
        Calendar.strftime(entry.at, "%Y-%m-%d %H:%M UTC") <> ". It is now saved in the database.",
      metadata: %{"kind" => to_string(kind), "id" => id}
    )

    :ok
  end

  defp did(:user), do: "blocked the user"
  defp did(:api_key), do: "revoked the API key"
  defp did(:client), do: "turned off the client"
  defp did(:client_key), do: "revoked the client's key"

  defp jti(entry), do: "offline-decision-" <> entry.id
end
