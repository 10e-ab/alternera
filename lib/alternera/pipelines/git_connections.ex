defmodule Alternera.Pipelines.GitConnections do
  @moduledoc """
  A tenant's git connection (`Pipelines.GitConnection`): reading it,
  saving it (a create the first time, an update after), testing it and
  removing it. Every call runs as the actor given in `opts`, so the
  resource's policies decide who may.
  """

  require Logger

  alias Alternera.Pipelines.Git
  alias Alternera.Pipelines.GitConnection
  alias Alternera.SystemActor

  @doc "The tenant's connection, or nil."
  @spec get(Ecto.UUID.t(), keyword()) :: {:ok, GitConnection.t() | nil} | {:error, term()}
  def get(tenant_id, opts) do
    case GitConnection.for_tenant(Keyword.merge(opts, tenant: tenant_id, load: [:has_credential])) do
      {:ok, connection} ->
        {:ok, connection}

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error(
          "Could not read the git connection of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Saves the tenant's connection from `params` (string or atom keys:
  `repository`, `auth`, `username`, `known_hosts`, `poll_interval_seconds`,
  `credential`, `clear_credential`).
  """
  @spec put(Ecto.UUID.t(), map(), keyword()) :: {:ok, GitConnection.t()} | {:error, term()}
  def put(tenant_id, params, opts) do
    opts = Keyword.put(opts, :tenant, tenant_id)

    result =
      with {:ok, existing} <- get(tenant_id, opts) do
        case existing do
          nil ->
            GitConnection
            |> Ash.Changeset.for_create(:create, Map.put(params, "tenant_id", tenant_id), opts)
            |> Ash.create(load: [:has_credential])

          connection ->
            connection
            |> Ash.Changeset.for_update(:update, params, opts)
            |> Ash.update(load: [:has_credential])
        end
      end

    case result do
      {:ok, connection} ->
        {:ok, connection}

      {:error, error} ->
        Logger.error(
          "Could not save the git connection of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Lists the repository's branches with the stored connection, and stores
  the host key the run took when none was stored. Answers the branches or
  a message to show.

  Any member who may read the connection may test it. The host key is
  stored as the system, not as the caller: it changes nothing a member
  chose, only pins the key of the host a tenant admin named, so a test by
  a member who may not write the connection pins it as well.
  """
  @spec test(Ecto.UUID.t(), keyword()) :: {:ok, [String.t()]} | {:error, String.t()}
  def test(tenant_id, opts) do
    case get(tenant_id, opts) do
      {:ok, nil} ->
        {:error, "No git connection is set up."}

      {:ok, connection} ->
        with {:ok, %{branches: branches, known_hosts: taken}} <- Git.branches(connection),
             :ok <- record_known_hosts(connection, taken) do
          {:ok, branches}
        end

      {:error, _error} ->
        {:error, "The git connection could not be read."}
    end
  end

  @doc """
  Stores `known_hosts`, the host key a run took, as the system: `:ok`, at
  once for nil, or a message to show (logged).
  """
  @spec record_known_hosts(GitConnection.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def record_known_hosts(_connection, nil), do: :ok

  def record_known_hosts(connection, known_hosts) do
    case connection
         |> Ash.Changeset.for_update(:record_known_hosts, %{known_hosts: known_hosts},
           actor: SystemActor.new(),
           tenant: connection.tenant_id
         )
         |> Ash.update() do
      {:ok, _connection} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Could not store the host key of tenant #{connection.tenant_id}'s repository: " <>
            inspect(error)
        )

        {:error, "The connection works, but its host key could not be stored."}
    end
  end

  @doc "Removes the tenant's connection, if it has one."
  @spec remove(Ecto.UUID.t(), keyword()) :: :ok | {:error, term()}
  def remove(tenant_id, opts) do
    opts = Keyword.put(opts, :tenant, tenant_id)

    with {:ok, connection} when not is_nil(connection) <- get(tenant_id, opts),
         :ok <- Ash.destroy(connection, opts) do
      :ok
    else
      {:ok, nil} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Could not remove the git connection of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
