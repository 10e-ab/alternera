defmodule AlterneraProxy.Resources.TenantCleanup do
  @moduledoc """
  Deletes a tenant's records from every resource package (spec 069, FR-009).

  Resource tables have no foreign key to the proxy's `tenants`: the resource
  repo may be on another database (research R3, R4). So a tenant's destroy
  calls `delete_tenant/1` after its transaction commits, and
  `AlterneraProxy.Resources.TenantSweeper` removes, daily and at boot, the
  rows of any tenant that no longer exists, which catches a cleanup that
  failed or ran while the resource database was down.

  Tables are emptied children first (`tables/1`): a resource that references
  another is cleared before the one it references, so `ON DELETE RESTRICT`
  between resources holds. A reference of a resource to itself needs no
  order, because one statement removes all of a tenant's rows. Each
  resource's versions go with it.
  """

  require Logger

  alias AlterneraProxy.Resource.Repo, as: ResourceRepo
  alias AlterneraProxy.Resources.Registry

  @identifier ~r/^[a-z][a-z0-9_]{0,62}$/

  @doc """
  Deletes every row of `tenant_id` from the registered resources' tables and
  their versions, in one transaction on the resource repo. Returns
  `{:ok, %{"<schema>.<table>" => rows}}`, or `{:error, reason}`, logged, when
  the delete failed: the sweeper removes the rows later.

  Without a running resource repo (a licence without `:resources` at boot)
  it deletes nothing and answers `{:error, :repo_not_running}`, logged at
  info: the records stay, as they do for every gated feature, until a boot
  with the licence runs the sweep.
  """
  @spec delete_tenant(String.t()) :: {:ok, %{String.t() => non_neg_integer()}} | {:error, term()}
  def delete_tenant(tenant_id) when is_binary(tenant_id) do
    case {tables(Registry.all()), repo_running?()} do
      {[], _} ->
        {:ok, %{}}

      {_tables, false} ->
        Logger.info(
          "Resource repo not running; the resource records of deleted tenant #{tenant_id} " <>
            "stay for the sweep"
        )

        {:error, :repo_not_running}

      {tables, true} ->
        delete(tables, tenant_id)
    end
  end

  @doc """
  Whether the resource repo can take queries: the repo it is routed to (its
  own pool, or the main repo in the tests) is running. It is not when the
  licence lacked `:resources` at boot (`AlterneraProxy.Application`).
  """
  @spec repo_running?() :: boolean()
  def repo_running? do
    case ResourceRepo.get_dynamic_repo() do
      pid when is_pid(pid) -> Process.alive?(pid)
      name when is_atom(name) -> Process.whereis(name) != nil
    end
  end

  @doc """
  The tables of `entries` as `{schema, table}`, children before the resources
  they reference, each resource's versions table right before it.
  """
  @spec tables([Registry.entry()]) :: [{String.t(), String.t()}]
  def tables(entries) do
    entries
    |> children_first()
    |> Enum.flat_map(fn %{module: resource} ->
      %{schema: schema, table: table} = AlterneraProxy.Resource.Info.identity(resource)
      [{schema, "#{table}_versions"}, {schema, table}]
    end)
  end

  @doc false
  # A quoted `"schema"."table"`. Both come from the compiled registry, and
  # `use AlterneraProxy.Resource` validated them; checked again before they
  # go into SQL.
  def quoted({schema, table}) do
    unless Regex.match?(@identifier, schema) and Regex.match?(@identifier, table) do
      raise ArgumentError, "not a resource table: #{inspect({schema, table})}"
    end

    ~s|"#{schema}"."#{table}"|
  end

  defp delete(tables, tenant_id) do
    uuid = Ecto.UUID.dump!(tenant_id)

    ResourceRepo.transaction(fn ->
      Map.new(tables, fn {schema, table} = t ->
        %{num_rows: rows} =
          ResourceRepo.query!("DELETE FROM #{quoted(t)} WHERE tenant_id = $1", [uuid])

        {"#{schema}.#{table}", rows}
      end)
    end)
    |> case do
      {:ok, counts} ->
        removed = Enum.reject(counts, fn {_table, rows} -> rows == 0 end)

        if removed != [] do
          Logger.info(
            "Deleted resource records of tenant #{tenant_id}: #{inspect(Map.new(removed))}"
          )
        end

        {:ok, counts}

      {:error, reason} ->
        Logger.error(
          "Could not delete the resource records of tenant #{tenant_id}, left to the sweeper: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  rescue
    error ->
      Logger.error(
        "Could not delete the resource records of tenant #{tenant_id}, left to the sweeper: " <>
          Exception.message(error)
      )

      {:error, error}
  end

  # Kahn's order over the references between different resources: an entry
  # comes out once every entry that references it has.
  defp children_first(entries) do
    modules = MapSet.new(entries, & &1.module)

    referrers =
      Map.new(entries, fn %{module: module} ->
        {module,
         for(
           %{module: other} <- entries,
           other != module,
           module in references(other, modules),
           do: other
         )}
      end)

    order(entries, referrers, [])
  end

  defp order([], _referrers, done), do: Enum.reverse(done)

  defp order(pending, referrers, done) do
    emitted = MapSet.new(done, & &1.module)

    case Enum.split_with(pending, fn entry ->
           Enum.all?(Map.fetch!(referrers, entry.module), &(&1 in emitted))
         end) do
      {[], cycle} ->
        Logger.warning(
          "Resources reference each other in a cycle, cleared in registry order: " <>
            inspect(Enum.map(cycle, & &1.name))
        )

        Enum.reverse(done) ++ cycle

      {ready, rest} ->
        order(rest, referrers, Enum.reverse(ready) ++ done)
    end
  end

  defp references(resource, modules) do
    for rel <- Ash.Resource.Info.relationships(resource),
        rel.type == :belongs_to,
        rel.destination in modules,
        do: rel.destination
  end
end
