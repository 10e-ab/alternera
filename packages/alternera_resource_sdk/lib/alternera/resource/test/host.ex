defmodule Alternera.Resource.Test.Host do
  @moduledoc """
  The host a package's own tests run against, with no proxy around.

  An actor is a map: `%{system: true}` for the system, or
  `%{id: uuid, roles: %{tenant_id => role}}`, where any role may read and
  `:tenant_admin` may write. Resources are available unless a test turns them
  off with `put_available(false)`; the setting is per process (and the processes it
  starts, through `$callers`), so async tests do not see each other's.
  `changed/3` sends `{:resource_changed, tenant_id, name, key}` to the
  calling process, so a test can `assert_received` it.
  """

  @behaviour Alternera.Resource.Host

  @available_key {__MODULE__, :available}

  @doc "Makes resources available or not for the calling process and its callees."
  @spec put_available(boolean()) :: :ok
  def put_available(available) when is_boolean(available) do
    Process.put(@available_key, available)
    :ok
  end

  @doc "A stand-in user with `role` in each of `tenant_ids`."
  @spec actor([String.t()], atom()) :: map()
  def actor(tenant_ids, role \\ :tenant_admin) do
    %{id: Ecto.UUID.generate(), roles: Map.new(List.wrap(tenant_ids), &{&1, role})}
  end

  @impl true
  def system_actor?(%{system: true}), do: true
  def system_actor?(_actor), do: false

  @impl true
  def available? do
    [self() | Process.get(:"$callers", [])]
    |> Enum.map(&lookup/1)
    |> Enum.find(true, &is_boolean/1)
  end

  @impl true
  def role_allows?(%{roles: roles}, tenant_id, mode) when is_map(roles) do
    case {Map.get(roles, tenant_id), mode} do
      {nil, _} -> false
      {_role, :read} -> true
      {:tenant_admin, :write} -> true
      {_role, :write} -> false
    end
  end

  def role_allows?(_actor, _tenant_id, _mode), do: false

  @impl true
  def changed(tenant_id, name, key) do
    send(self(), {:resource_changed, tenant_id, name, key})
    :ok
  end

  @impl true
  def actor_id(%{id: id}) when is_binary(id), do: id
  def actor_id(_actor), do: nil

  defp lookup(pid) when pid == self(), do: Process.get(@available_key)

  defp lookup(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> with {_, value} <- List.keyfind(dict, @available_key, 0), do: value
      nil -> nil
    end
  end

  defp lookup(_name), do: nil
end
