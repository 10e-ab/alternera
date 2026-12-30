defmodule Alternera.Landscape.Systems do
  @moduledoc """
  The system registry's operations, shared by the Systems screen, the MCP
  tools and the import: systems and their endpoints, the matcher over a
  tenant's endpoints, and dismissed hosts.

  Every call runs as `actor` under the resources' policies (tenant admins
  write, every member reads), so the screen and the MCP tools cannot
  differ in what they allow. A failed write is returned, not logged: it is
  usually a refusal the caller shows (a tie, a key in use), and the caller
  logs it as its own error.
  """

  require Ash.Query

  alias Alternera.Accounts.MemberName
  alias Alternera.HostPattern
  alias Alternera.Landscape.DismissedHost
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Matcher
  alias Alternera.Landscape.SystemEndpoint
  alias Alternera.Repo

  @loads [endpoints: [:environment], roles: [person: [:user]]]

  @doc "The tenant's systems, by name, with their endpoints and those endpoints' environments."
  @spec list(String.t(), term()) :: {:ok, [ExternalSystem.t()]} | {:error, term()}
  def list(tenant_id, actor) do
    ExternalSystem
    |> Ash.Query.sort(name: :asc, key: :asc)
    |> Ash.Query.load(@loads)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  @doc "One system by id or by key, with its endpoints; `{:ok, nil}` when there is none."
  @spec get(String.t(), term(), String.t()) :: {:ok, ExternalSystem.t() | nil} | {:error, term()}
  def get(tenant_id, actor, id_or_key) when is_binary(id_or_key) do
    # Only a 36-character text is an id: `Ecto.UUID.cast/1` also takes any
    # 16-byte binary as a raw id, which a 16-character key is.
    query =
      case byte_size(id_or_key) == 36 && Ecto.UUID.cast(id_or_key) do
        {:ok, id} -> Ash.Query.filter(ExternalSystem, id == ^id)
        _key -> Ash.Query.filter(ExternalSystem, key == ^id_or_key)
      end

    query
    |> Ash.Query.load(@loads)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc """
  Creates a system with `endpoints`, each `%{host_pattern: text}` with an
  optional `:environment_id`, in one transaction: a refused endpoint
  refuses the system.
  """
  @spec create(String.t(), term(), map(), [map()]) :: {:ok, ExternalSystem.t()} | {:error, term()}
  def create(tenant_id, actor, attrs, endpoints \\ []) do
    attrs = Map.put(attrs, :endpoints, Enum.map(endpoints, &endpoint_input/1))

    with {:ok, system} <- Ash.create(ExternalSystem, attrs, actor: actor, tenant: tenant_id) do
      Ash.load(system, @loads, actor: actor, tenant: tenant_id)
    end
  end

  @doc "Changes a system's name, key, kind, description, lifecycle or criticality."
  @spec update(ExternalSystem.t(), term(), map()) :: {:ok, ExternalSystem.t()} | {:error, term()}
  def update(%ExternalSystem{} = system, actor, attrs) do
    with {:ok, system} <-
           Ash.update(system, Map.take(attrs, ExternalSystem.fields()),
             actor: actor,
             tenant: system.tenant_id
           ) do
      Ash.load(system, @loads, actor: actor, tenant: system.tenant_id)
    end
  end

  @doc """
  Sets the clients and reverse sites that are `system` calling Alternera
  (`client:<id>` or `site:<id>`, `ExternalSystem`'s `callers`). A caller
  another system already has is refused with `{:error, {:taken, caller,
  name}}`, naming that system: one client is one system.
  """
  @spec set_callers(ExternalSystem.t(), term(), [String.t()]) ::
          {:ok, ExternalSystem.t()} | {:error, term()}
  def set_callers(%ExternalSystem{} = system, actor, callers) when is_list(callers) do
    with {:ok, systems} <- list(system.tenant_id, actor) do
      taken =
        for other <- systems,
            other.id != system.id,
            caller <- other.callers || [],
            caller in callers,
            do: {caller, other.name}

      case taken do
        [{caller, name} | _] -> {:error, {:taken, caller, name}}
        [] -> update(system, actor, %{callers: callers})
      end
    end
  end

  @doc "The system that has `caller` (`client:<id>` or `site:<id>`) among `systems`, else nil."
  @spec of_caller([ExternalSystem.t()], String.t() | nil) :: ExternalSystem.t() | nil
  def of_caller(_systems, nil), do: nil
  def of_caller(systems, caller), do: Enum.find(systems, &(caller in (&1.callers || [])))

  @doc "Deletes a system and its endpoints; nothing else changes."
  @spec delete(ExternalSystem.t(), term()) :: :ok | {:error, term()}
  def delete(%ExternalSystem{} = system, actor),
    do: Ash.destroy(system, actor: actor, tenant: system.tenant_id)

  @doc "Adds an endpoint (`%{host_pattern:, environment_id:}`) to a system."
  @spec add_endpoint(ExternalSystem.t(), term(), map()) ::
          {:ok, SystemEndpoint.t()} | {:error, term()}
  def add_endpoint(%ExternalSystem{} = system, actor, attrs) do
    attrs = attrs |> endpoint_input() |> Map.put(:external_system_id, system.id)
    Ash.create(SystemEndpoint, attrs, actor: actor, tenant: system.tenant_id)
  end

  @doc "Changes an endpoint's pattern or environment."
  @spec update_endpoint(SystemEndpoint.t(), term(), map()) ::
          {:ok, SystemEndpoint.t()} | {:error, term()}
  def update_endpoint(%SystemEndpoint{} = endpoint, actor, attrs) do
    attrs = Map.take(endpoint_input(attrs), [:host_pattern, :environment_id])
    Ash.update(endpoint, attrs, actor: actor, tenant: endpoint.tenant_id)
  end

  @doc "Removes an endpoint."
  @spec delete_endpoint(SystemEndpoint.t(), term()) :: :ok | {:error, term()}
  def delete_endpoint(%SystemEndpoint{} = endpoint, actor),
    do: Ash.destroy(endpoint, actor: actor, tenant: endpoint.tenant_id)

  @doc "One endpoint by id, `{:ok, nil}` when there is none."
  @spec get_endpoint(String.t(), term(), String.t()) ::
          {:ok, SystemEndpoint.t() | nil} | {:error, term()}
  def get_endpoint(tenant_id, actor, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        SystemEndpoint
        |> Ash.Query.filter(id == ^id)
        |> Ash.read_one(actor: actor, tenant: tenant_id)

      :error ->
        {:ok, nil}
    end
  end

  @doc """
  Adds an exact endpoint, for every environment, for each of `hosts` to a
  system, all or none.
  """
  @spec add_hosts(ExternalSystem.t(), term(), [String.t()]) ::
          {:ok, [SystemEndpoint.t()]} | {:error, term()}
  def add_hosts(%ExternalSystem{} = system, actor, hosts) do
    Repo.transaction(fn ->
      Enum.map(hosts, fn host ->
        case add_endpoint(system, actor, %{host_pattern: host}) do
          {:ok, endpoint} -> endpoint
          {:error, error} -> Repo.rollback(error)
        end
      end)
    end)
  end

  @doc """
  The matcher over every endpoint of the tenant, as `actor` reads them.
  """
  @spec matcher(String.t(), term()) :: {:ok, Matcher.t()} | {:error, term()}
  def matcher(tenant_id, actor) do
    SystemEndpoint
    |> Ash.Query.select([:id, :external_system_id, :host_pattern, :environment_id, :inserted_at])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, endpoints} -> {:ok, Matcher.build(endpoints)}
      {:error, error} -> {:error, error}
    end
  end

  @doc "The matcher over the endpoints of already loaded systems."
  @spec matcher_of([ExternalSystem.t()]) :: Matcher.t()
  def matcher_of(systems),
    do: systems |> Enum.flat_map(& &1.endpoints) |> Matcher.build()

  @doc "The tenant's dismissed hosts, by host."
  @spec dismissed_hosts(String.t(), term()) :: {:ok, [DismissedHost.t()]} | {:error, term()}
  def dismissed_hosts(tenant_id, actor) do
    DismissedHost
    |> Ash.Query.sort(host: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  @doc "Dismisses hosts from the unassigned list; one already dismissed stays as it is."
  @spec dismiss(String.t(), term(), [String.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def dismiss(tenant_id, actor, hosts) do
    Repo.transaction(fn ->
      hosts
      |> Enum.map(&HostPattern.normalize/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(fn host ->
        case Ash.create(DismissedHost, %{host: host}, actor: actor, tenant: tenant_id) do
          {:ok, _row} -> :ok
          {:error, error} -> Repo.rollback(error)
        end
      end)
      |> length()
    end)
  end

  @doc "Brings dismissed hosts back to the unassigned list."
  @spec restore(String.t(), term(), [String.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def restore(tenant_id, actor, hosts) do
    hosts = hosts |> Enum.map(&HostPattern.normalize/1) |> Enum.reject(&is_nil/1)

    DismissedHost
    |> Ash.Query.filter(host in ^hosts)
    |> Ash.bulk_destroy(:restore, %{},
      actor: actor,
      tenant: tenant_id,
      strategy: [:atomic, :stream],
      return_errors?: true,
      return_records?: true
    )
    |> case do
      %Ash.BulkResult{status: :success, records: records} -> {:ok, length(records || [])}
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  @doc """
  A key for a system called `name`: lower case, words joined by `-`, at most
  64 characters. `"system"` when nothing of the name is left.
  """
  @spec suggest_key(String.t() | nil) :: String.t()
  def suggest_key(name) do
    key =
      (name || "")
      |> String.downcase()
      |> String.normalize(:nfd)
      |> String.replace(~r/\p{Mn}/u, "")
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, 64)
      |> String.trim("-")

    if key == "", do: "system", else: key
  end

  defp endpoint_input(attrs) do
    attrs
    |> Map.new(fn {key, value} -> {to_atom_key(key), value} end)
    |> Map.take([:host_pattern, :environment_id])
    |> Map.update(:environment_id, nil, fn
      "" -> nil
      id -> id
    end)
  end

  defp to_atom_key(key) when is_atom(key), do: key
  defp to_atom_key("host_pattern"), do: :host_pattern
  defp to_atom_key("environment_id"), do: :environment_id
  defp to_atom_key(other), do: other

  @doc """
  Who last changed `system` and when, from its versions: `{name, at}`, or
  `nil` when nobody changed it (an import, a change by the system) or the
  read failed (logged). Call it only after the caller's read of the system
  succeeded: the versions are read without a policy.
  """
  @spec last_change(ExternalSystem.t()) :: {String.t(), DateTime.t()} | nil
  def last_change(%ExternalSystem{} = system) do
    ExternalSystem.Version
    |> Ash.Query.filter(version_source_id == ^system.id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false, tenant: system.tenant_id)
    |> case do
      {:ok, [%{user: %{} = user} = version]} ->
        {MemberName.shown(user), version.version_inserted_at}

      {:ok, _none} ->
        nil

      {:error, error} ->
        require Logger

        Logger.error(
          "Landscape: failed to read the versions of system #{system.id}: #{inspect(error)}"
        )

        nil
    end
  end
end
