defmodule AlterneraProxy.ResourceFixtures.Child do
  @moduledoc "The referencing resource of `AlterneraProxy.ResourceFixtures.Ordering`."
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.ResourceFixtures.Ordering,
    id: "child",
    table: "children"

  alternera_resource do
    label("Children")
    list_fields([:id])
  end

  attributes do
    uuid_primary_key :id, public?: true
  end

  relationships do
    belongs_to :parent, AlterneraProxy.ResourceFixtures.Parent, public?: true
  end

  actions do
    defaults [:read]
  end
end
