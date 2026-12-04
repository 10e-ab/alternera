defmodule Alternera.Resources.Orphans do
  @moduledoc """
  Resource packages that left the build but whose data is still in the
  database (spec 069, FR-016): a Postgres schema `resources_<package id>` on
  the resource repo whose package id no registered package has.

  Nothing drops one on its own, the migrator included: adding the package
  back finds its data intact. `drop/3` drops one when a super admin asks
  for it and types the package id to confirm; it is logged with the actor.
  Schema names come only from `information_schema`, must match
  `#{~S"^resources_[a-z][a-z0-9_]{0,30}$"}` and are always quoted.
  """

  require Logger

  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Resource.Repo, as: ResourceRepo
  alias Alternera.Resources.Registry
  alias Alternera.Resources.TenantCleanup

  @schema ~r/^resources_([a-z][a-z0-9_]{0,30})$/

  @typedoc "An orphaned package: its schema and each table with its row count."
  @type orphan :: %{
          package_id: String.t(),
          schema: String.t(),
          tables: [%{name: String.t(), rows: non_neg_integer()}]
        }

  @doc "The orphaned packages, by package id; `{:error, :repo_not_running}` without a resource repo."
  @spec list() :: {:ok, [orphan()]} | {:error, term()}
  def list do
    if TenantCleanup.repo_running?() do
      registered = MapSet.new(Registry.all(), & &1.package_id)

      %{rows: rows} =
        ResourceRepo.query!(
          "SELECT schema_name FROM information_schema.schemata WHERE schema_name LIKE 'resources\\_%' ORDER BY 1"
        )

      orphans =
        for [schema] <- rows,
            [_, id] <- [Regex.run(@schema, schema)],
            id not in registered,
            do: %{package_id: id, schema: schema, tables: tables(schema)}

      {:ok, orphans}
    else
      {:error, :repo_not_running}
    end
  rescue
    error ->
      Logger.error("Could not list orphaned resource packages: #{Exception.message(error)}")
      {:error, error}
  end

  @doc """
  Drops the schema of the orphaned package `package_id`, its tables and
  their records, when `actor` is a super admin and `confirmation` is the
  package id. Refuses a registered package. Logged with the actor.
  """
  @spec drop(String.t(), String.t(), term()) :: :ok | {:error, term()}
  def drop(package_id, confirmation, actor) do
    with :ok <- authorize(actor),
         :ok <- confirmed(package_id, confirmation),
         {:ok, orphans} <- list(),
         %{schema: schema} <-
           Enum.find(orphans, &(&1.package_id == package_id)) || {:error, :not_orphaned} do
      ResourceRepo.query!("DROP SCHEMA #{quote_ident(schema)} CASCADE")

      Logger.warning(
        "Dropped the orphaned resource package #{package_id} (schema #{schema}) for " <>
          "#{actor_label(actor)}"
      )

      :ok
    else
      {:error, reason} = error ->
        Logger.warning(
          "Refused to drop resource package #{inspect(package_id)}: #{inspect(reason)}"
        )

        error
    end
  rescue
    error ->
      Logger.error(
        "Could not drop resource package #{inspect(package_id)}: #{Exception.message(error)}"
      )

      {:error, error}
  end

  defp authorize(actor) do
    if actor && SuperAdminCheck.user?(actor), do: :ok, else: {:error, :forbidden}
  end

  defp confirmed(package_id, confirmation) do
    if is_binary(package_id) and confirmation == package_id,
      do: :ok,
      else: {:error, :not_confirmed}
  end

  defp tables(schema) do
    %{rows: rows} =
      ResourceRepo.query!(
        "SELECT table_name FROM information_schema.tables WHERE table_schema = $1 AND table_name <> 'schema_migrations' ORDER BY 1",
        [schema]
      )

    for [table] <- rows do
      %{rows: [[count]]} =
        ResourceRepo.query!("SELECT count(*) FROM #{quote_ident(schema)}.#{quote_ident(table)}")

      %{name: table, rows: count}
    end
  end

  # A name read from `information_schema`, quoted whatever it holds (a `"`
  # doubled), so a table a migration named in any case is still counted.
  defp quote_ident(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  defp actor_label(%{email: email, id: id}), do: "#{email} (#{id})"
  defp actor_label(%{id: id}), do: to_string(id)
  defp actor_label(actor), do: inspect(actor)
end
