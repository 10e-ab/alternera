defmodule AlterneraProxy.ResourceFixtures.Gadget do
  @moduledoc """
  A resource with an attribute of each type the record form maps, one it
  cannot edit (a map, an array) and a `screen` (Resources UI tests).
  Registered nowhere: the tests build its entry with `Registry.entries/1`.
  """
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.ResourceFixtures.Gadgets,
    id: "gadget",
    table: "gadgets"

  alternera_resource do
    label("Gadgets")
    list_fields([:code, :size])
    lookup_key(:code)
    screen(AlterneraProxy.ResourceFixtures.GadgetScreen)
  end

  attributes do
    uuid_primary_key :id

    attribute :code, :string, allow_nil?: false, public?: true
    attribute :count, :integer, public?: true, default: 3
    attribute :weight, :float, public?: true
    attribute :price, :decimal, public?: true
    attribute :active, :boolean, public?: true, default: true
    attribute :since, :date, public?: true
    attribute :size, :atom, public?: true, constraints: [one_of: [:small, :large]]
    attribute :settings, :map, public?: true
    attribute :tags, {:array, :string}, public?: true
  end

  identities do
    identity :code, [:code]
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]
  end
end
