defmodule Alternera.Accounts.Validations.EnvironmentInTenant do
  @moduledoc """
  Refuses an environment of another tenant, or none at all, in
  `environment_id` (`ProxyUser`, `Proxy.ReverseSite`): the foreign key
  alone would let an admin who knew the id point at another tenant's
  environment. Clearing the field is always allowed. A remote environment
  (one that runs on another installation) is refused too: this
  installation serves none of its requests.

  Read with SQL rather than through `Testing.Environment`: the resources
  that carry the field sit in boundaries below Testing's.
  """
  use Ash.Resource.Validation

  require Logger

  @impl true
  def validate(changeset, _opts, _context) do
    tenant_id =
      Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.to_tenant ||
        changeset.tenant

    with true <- Ash.Changeset.changing_attribute?(changeset, :environment_id),
         env_id when is_binary(env_id) <- Ash.Changeset.get_attribute(changeset, :environment_id) do
      check(env_id, tenant_id)
    else
      _ -> :ok
    end
  end

  defp check(env_id, tenant_id) do
    with {:ok, env} <- Ecto.UUID.dump(env_id),
         {:ok, tenant} <- Ecto.UUID.dump(to_string(tenant_id)) do
      case Alternera.Repo.query(
             "SELECT location FROM environments WHERE id = $1 AND tenant_id = $2",
             [env, tenant]
           ) do
        {:ok, %{rows: [["remote"]]}} ->
          {:error,
           field: :environment_id,
           message: "runs on another installation: its requests are served there, not here"}

        {:ok, %{num_rows: 1}} ->
          :ok

        {:ok, _} ->
          {:error, field: :environment_id, message: "must be an environment of the same tenant"}

        {:error, error} ->
          Logger.error(
            "[EnvironmentInTenant] could not read environment #{env_id}: #{inspect(error)}"
          )

          {:error, field: :environment_id, message: "could not be verified"}
      end
    else
      :error ->
        {:error, field: :environment_id, message: "must be an environment of the same tenant"}
    end
  end
end
