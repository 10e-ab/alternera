defmodule Alternera.Intakes.Validations.MayBuild do
  @moduledoc """
  The builder of a request is someone who may build in its tenant: an
  enabled tenant admin or developer there, or a super admin
  (`Accounts.EffectiveRole`, the rule the request's page goes by). Nobody,
  and the builder it already has, are always taken.
  """

  use Ash.Resource.Validation

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.User

  @impl true
  def validate(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :assignee_id),
      do: check(changeset.data.tenant_id, Ash.Changeset.get_attribute(changeset, :assignee_id)),
      else: :ok
  end

  defp check(_tenant_id, nil), do: :ok

  defp check(tenant_id, user_id) do
    with {:ok, %User{} = user} <-
           Ash.get(User, user_id, authorize?: false, not_found_error?: false),
         {:ok, role} when role in [:super_admin, :tenant_admin, :developer] <-
           EffectiveRole.fetch(user, tenant_id) do
      :ok
    else
      {:error, error} ->
        Logger.error("Intakes: failed to read whether #{user_id} may build: #{inspect(error)}")
        refusal()

      _nobody_or_reader ->
        refusal()
    end
  end

  defp refusal do
    {:error,
     field: :assignee_id,
     message: "the builder must be a tenant admin or a developer of the tenant"}
  end

  @impl true
  def describe(_opts), do: [message: "the builder may not build in the tenant", vars: []]
end
