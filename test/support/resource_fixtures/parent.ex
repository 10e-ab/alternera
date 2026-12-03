defmodule Alternera.ResourceFixtures.Parent do
  @moduledoc "The referenced resource of `Alternera.ResourceFixtures.Ordering`."
  use Alternera.Resource,
    domain: Alternera.ResourceFixtures.Ordering,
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
