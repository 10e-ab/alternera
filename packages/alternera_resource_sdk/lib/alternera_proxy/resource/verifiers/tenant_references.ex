defmodule AlterneraProxy.Resource.Verifiers.TenantReferences do
  @moduledoc """
  Rule 9: every reference stays inside the tenant. Each `belongs_to` has an
  AshPostgres reference matched on `tenant_id`, and the resource has the
  identity `:alternera_tenant_key` on its primary key that such a key points
  at (`AlterneraProxy.Resource.Transformers.AddTenantReferences` writes both).
  """

  alias AlterneraProxy.Resource.Verifiers
  alias Ash.Resource.Info, as: ResourceInfo
  alias Spark.Dsl.Extension

  @doc false
  def check(dsl, _identity) do
    references = Extension.get_entities(dsl, [:postgres, :references])

    unmatched =
      for rel <- ResourceInfo.relationships(dsl),
          rel.type == :belongs_to,
          reference = Enum.find(references, &(&1.relationship == rel.name)),
          is_nil(reference) or Keyword.get(reference.match_with || [], :tenant_id) != :tenant_id,
          do: rel.name

    key? = Enum.any?(ResourceInfo.identities(dsl), &(&1.name == :alternera_tenant_key))

    case {unmatched, key?} do
      {[], true} ->
        :ok

      _ ->
        {:error,
         Verifiers.message(
           "9 (tenant references)",
           "every belongs_to must be matched on tenant_id and the resource must keep its " <>
             ":alternera_tenant_key identity" <>
             if(unmatched == [], do: "", else: " (unmatched: #{inspect(unmatched)})")
         )}
    end
  end
end
