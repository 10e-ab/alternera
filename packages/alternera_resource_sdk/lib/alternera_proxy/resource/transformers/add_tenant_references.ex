defmodule AlterneraProxy.Resource.Transformers.AddTenantReferences do
  @moduledoc """
  Keeps every reference between records inside one tenant, in the database.

  Each `belongs_to` of the resource gets an AshPostgres reference with
  `match_with: [tenant_id: :tenant_id]` and `match_type: :simple`, so its
  foreign key is `(<ref>_id, tenant_id)` → `(id, tenant_id)` and the database
  refuses a record that names another tenant's; `SIMPLE` lets an empty
  reference pass. Not AshPostgres's `match_tenant?`: it adds the tenant
  column only when the migration is rendered, so the generator does not
  order the key after the target's unique index and Postgres refuses it.
  A reference the package declared keeps its other options (`on_delete`, a
  name); one it did not declare is added with `on_delete: :restrict`.

  The foreign key needs a unique key on the target's `(tenant_id, <primary
  key>)`, so every resource gets an identity `:alternera_tenant_key` on its
  primary key, which attribute multitenancy makes a unique index on
  `(tenant_id, <primary key>)`. It also serves every query by tenant.
  """

  use Spark.Dsl.Transformer

  alias Ash.Resource.Info, as: ResourceInfo
  alias Spark.Dsl.Transformer

  @impl true
  def transform(dsl) do
    references = Transformer.get_entities(dsl, [:postgres, :references])

    dsl =
      dsl
      |> ResourceInfo.relationships()
      |> Enum.filter(&(&1.type == :belongs_to))
      |> Enum.reduce(dsl, &match_tenant(&1, &2, references))

    {:ok, add_tenant_key(dsl)}
  end

  defp match_tenant(rel, dsl, references) do
    case Enum.find(references, &(&1.relationship == rel.name)) do
      nil ->
        reference =
          Transformer.build_entity!(AshPostgres.DataLayer, [:postgres, :references], :reference,
            relationship: rel.name,
            on_delete: :restrict,
            match_with: [tenant_id: :tenant_id],
            match_type: :simple
          )

        Transformer.add_entity(dsl, [:postgres, :references], reference, type: :append)

      reference ->
        Transformer.replace_entity(
          dsl,
          [:postgres, :references],
          %{
            reference
            | match_with: Keyword.put(reference.match_with || [], :tenant_id, :tenant_id),
              match_type: :simple
          },
          &(&1.relationship == rel.name)
        )
    end
  end

  # An identity rather than a custom index: the migration generator creates
  # a table's identities before the foreign keys that point at them, and a
  # custom index only after, which Postgres refuses.
  defp add_tenant_key(dsl) do
    identity =
      Transformer.build_entity!(Ash.Resource.Dsl, [:identities], :identity,
        name: :alternera_tenant_key,
        keys: ResourceInfo.primary_key(dsl)
      )

    Transformer.add_entity(dsl, [:identities], identity, type: :append)
  end
end
