defmodule Alternera.Pipelines.StoreConfig.ChangesSecret do
  @moduledoc """
  Ash policy check on `Alternera.Pipelines.StoreConfig` that is true when
  a write changes whether a store is marked secret, or removes the config
  of a store that is: a create or upsert whose `secret` differs from the
  stored row's (no row counts as not secret), an update that changes it,
  and a destroy of a row marked secret.

  The mark decides who reads a store's values: a value of a secret store
  is shown and recorded as a placeholder (`Store.Limits.secret?/2`). A
  developer writes store configs but reads masked, so the mark is not
  theirs to move: taking it off, by an update, by an upsert over the row
  or by deleting the row, would show them the values. The policy that
  uses this check asks for a tenant admin.

  `Alternera.Policies.ChangingAnyAttribute` cannot say this: it leaves out
  a change back to the attribute's default, which here is the one that
  matters, and it does not see the row an upsert replaces.

  A stored row that could not be read counts as a change, after logging:
  the gate then applies.
  """
  use Ash.Policy.SimpleCheck

  require Logger

  @impl Ash.Policy.Check
  def describe(_opts), do: "changing whether a store is marked secret"

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, %{changeset: %Ash.Changeset{action_type: :destroy, data: data}}, _opts),
    do: data.secret == true

  def match?(_actor, %{changeset: %Ash.Changeset{action_type: :update} = changeset}, _opts),
    do: secret(changeset) != (changeset.data.secret == true)

  def match?(_actor, %{changeset: %Ash.Changeset{action_type: :create} = changeset}, _opts),
    do: secret(changeset) != stored_secret(changeset)

  def match?(_actor, _context, _opts), do: false

  defp secret(changeset), do: Ash.Changeset.get_attribute(changeset, :secret) == true

  # Whether the row a create would replace (the upsert action) is marked
  # secret. A plain create of a name that exists fails on the identity.
  defp stored_secret(changeset) do
    tenant_id =
      Ash.Changeset.get_argument_or_attribute(changeset, :tenant_id) || changeset.tenant

    name = Ash.Changeset.get_attribute(changeset, :name)

    if is_binary(tenant_id) and is_binary(name) do
      # Read through the changeset's resource, not by naming StoreConfig:
      # its policies name this module at compile time.
      case changeset.resource
           |> Ash.Query.for_read(:by_name, %{tenant_id: tenant_id, name: name})
           |> Ash.read_one(authorize?: false, tenant: tenant_id) do
        {:ok, nil} ->
          false

        {:ok, config} ->
          config.secret == true

        {:error, error} ->
          Logger.error(
            "StoreConfig.ChangesSecret could not read the config of store #{name} in tenant " <>
              "#{tenant_id}: #{inspect(error)}"
          )

          # Unknown: differ from whatever is written, so the gate applies.
          not secret(changeset)
      end
    else
      false
    end
  end
end
