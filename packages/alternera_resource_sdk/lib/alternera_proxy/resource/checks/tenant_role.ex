defmodule AlterneraProxy.Resource.Checks.TenantRole do
  @moduledoc """
  Whether the actor's role in the tenant allows the action: a read, and a
  generic action in the resource's `read_only_actions`, needs any role
  there, everything else needs `tenant_admin`, as the host decides
  (`c:AlterneraProxy.Resource.Host.role_allows?/3`).

  The tenant comes from the query or changeset, which attribute multitenancy
  always fills. A check that finds none refuses and logs a warning.
  """

  use Ash.Policy.SimpleCheck

  require Logger

  alias AlterneraProxy.Resource.Host
  alias AlterneraProxy.Resource.Info

  @impl Ash.Policy.Check
  def describe(_opts), do: "actor's role in the tenant allows the action"

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(actor, context, _opts) do
    mode = if reads?(context), do: :read, else: :write

    case tenant(context) do
      nil ->
        Logger.warning(
          "#{inspect(context.resource)}.#{context.action.name}: refused, no tenant in the policy context"
        )

        false

      tenant_id ->
        Host.impl().role_allows?(actor, tenant_id, mode)
    end
  end

  defp reads?(%{action: %{type: :read}}), do: true

  defp reads?(%{action: %{type: :action, name: name}, resource: resource}),
    do: name in Info.read_only_actions(resource)

  defp reads?(_context), do: false

  defp tenant(context) do
    Enum.find_value([:subject, :changeset, :query, :action_input], fn key ->
      case Map.get(context, key) do
        %{tenant: tenant} when is_binary(tenant) and tenant != "" -> tenant
        _ -> nil
      end
    end)
  end
end
