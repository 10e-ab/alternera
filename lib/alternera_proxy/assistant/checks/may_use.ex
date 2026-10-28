defmodule AlterneraProxy.Assistant.Checks.MayUse do
  @moduledoc """
  Policy check for starting a conversation: the actor passes the tenant's
  rule of who may use the assistant (`AlterneraProxy.Assistant.Access.may_use?/2`)
  in the tenant the changeset names. Whether a backend can run is
  `Validations.Available`'s, so a refusal there reads as unavailable
  rather than forbidden.
  """
  use Ash.Policy.SimpleCheck

  alias AlterneraProxy.Assistant.Access

  @impl Ash.Policy.Check
  def describe(_opts), do: "actor may use the assistant in the target tenant"

  @impl Ash.Policy.SimpleCheck
  def match?(%{id: _} = actor, %{changeset: %Ash.Changeset{} = changeset}, _opts) do
    Access.may_use?(actor, Ash.Changeset.get_attribute(changeset, :tenant_id))
  end

  def match?(_actor, _context, _opts), do: false
end
