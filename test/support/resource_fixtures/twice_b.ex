defmodule AlterneraProxy.ResourceFixtures.TwiceB do
  @moduledoc "One of two resources named `twice.same` (registry tests)."
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.ResourceFixtures.Twice,
    id: "same",
    table: "same_b"

  alternera_resource do
    label("Same")
    list_fields([:id])
  end

  attributes do
    uuid_primary_key :id, public?: true
  end

  actions do
    defaults [:read]
  end
end
