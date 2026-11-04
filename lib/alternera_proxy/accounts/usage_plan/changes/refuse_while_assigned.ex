defmodule AlterneraProxy.Accounts.UsagePlan.Changes.RefuseWhileAssigned do
  @moduledoc """
  Refuses to delete a plan that a proxy user, a trusted issuer or a reverse
  site still names, saying how many, so the admin knows what to change
  first. The foreign keys refuse it as well; this gives the reason.

  The tables are read by name: `Accounts` sits below the proxy, which owns
  `reverse_sites`.
  """
  use Ash.Resource.Change

  import Ecto.Query

  require Logger

  alias AlterneraProxy.Repo

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case assignments(changeset.data.id) do
        {:ok, []} ->
          changeset

        {:ok, counts} ->
          Ash.Changeset.add_error(changeset,
            field: :id,
            message: "the plan is still assigned to #{Enum.join(counts, ", ")}"
          )

        {:error, error} ->
          Logger.error(
            "[UsagePlan] could not count where plan #{changeset.data.id} is assigned: " <>
              inspect(error)
          )

          Ash.Changeset.add_error(changeset,
            field: :id,
            message: "could not check where the plan is assigned"
          )
      end
    end)
  end

  @doc false
  def assignments(plan_id) do
    {:ok, plan_uuid} = Ecto.UUID.dump(plan_id)

    counts = [
      {"proxy user", count("proxy_users", [:usage_plan_id], plan_uuid)},
      {"trusted issuer", count("trusted_issuers", [:unmapped_usage_plan_id], plan_uuid)},
      {"reverse site",
       count("reverse_sites", [:default_usage_plan_id, :anonymous_usage_plan_id], plan_uuid)}
    ]

    {:ok,
     for {label, n} <- counts, n > 0 do
       "#{n} #{label}#{if n == 1, do: "", else: "s"}"
     end}
  rescue
    error -> {:error, error}
  end

  defp count(table, columns, plan_uuid) do
    condition =
      Enum.reduce(columns, false, fn column, acc ->
        dynamic([row], ^acc or field(row, ^column) == ^plan_uuid)
      end)

    Repo.one(from(row in table, where: ^condition, select: count()))
  end
end
