defmodule AlterneraProxy.Resource.VersionMixin do
  @moduledoc """
  Mixed into each resource's version resource (`paper_trail do mixin …`).

  AshPaperTrail copies only the table and the repo to the version resource,
  so the mixin puts the versions table in the package's schema, with an index
  on `tenant_id` for the proxy's tenant cleanup. It also adds `actor_id`,
  which `AlterneraProxy.Resource.Changes.SetActorId` fills.
  """

  @doc false
  def mixin(schema) do
    quote do
      postgres do
        schema unquote(schema)

        custom_indexes do
          index [:tenant_id]
        end
      end

      attributes do
        attribute :actor_id, :uuid do
          public? true
          allow_nil? true
          description "The user or API key owner that made the change; nil for the system."
        end
      end

      changes do
        change AlterneraProxy.Resource.Changes.SetActorId, on: [:create]
      end
    end
  end
end
