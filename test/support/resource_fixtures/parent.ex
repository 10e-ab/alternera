defmodule AlterneraProxy.ResourceFixtures.Parent do
  @moduledoc "The referenced resource of `AlterneraProxy.ResourceFixtures.Ordering`."
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.ResourceFixtures.Ordering,
    id: "parent",
    table: "parents"

  alternera_resource do
    label("Parents")
    list_fields([:id])
  end

  attributes do
    uuid_primary_key :id, public?: true
  end

  actions do
    defaults [:read]
  end
end
