defmodule AlterneraProxy.Accounts.Validations.UsagePlanInTenant do
  @moduledoc """
  Refuses a usage plan of another tenant in the plan fields `attributes:`
  names (`ProxyUser.usage_plan_id`, `TrustedIssuer.unmapped_usage_plan_id`,
  the site's default and anonymous plans), as `TrustedIssuerInTenant` does:
  the foreign key alone would let an admin who knew the id assign another
  tenant's plan. An unknown plan is refused with the same error.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Accounts.UsagePlan

  @mismatch "must be a usage plan of the same tenant"

  @impl true
  def validate(changeset, opts, _context) do
    tenant_id =
      Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.to_tenant ||
        changeset.tenant

    opts
    |> Keyword.fetch!(:attributes)
    |> Enum.filter(&Ash.Changeset.changing_attribute?(changeset, &1))
    |> Enum.reduce_while(:ok, fn attribute, :ok ->
      case Ash.Changeset.get_attribute(changeset, attribute) do
        nil -> {:cont, :ok}
        plan_id -> {:cont, check(attribute, plan_id, tenant_id)} |> halt_on_error()
      end
    end)
  end

  defp halt_on_error({:cont, :ok} = cont), do: cont
  defp halt_on_error({:cont, error}), do: {:halt, error}

  defp check(attribute, plan_id, tenant_id) do
    case Ash.get(UsagePlan, plan_id, authorize?: false, not_found_error?: false) do
      {:ok, %UsagePlan{tenant_id: ^tenant_id}} ->
        :ok

      {:ok, _other_or_nil} ->
        {:error, field: attribute, message: @mismatch}

      {:error, error} ->
        Logger.error(
          "[UsagePlanInTenant] could not read usage plan #{inspect(plan_id)}: " <> inspect(error)
        )

        {:error, field: attribute, message: "could not be verified"}
    end
  end
end
