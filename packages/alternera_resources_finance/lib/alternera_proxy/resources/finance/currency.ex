defmodule AlterneraProxy.Resources.Finance.Currency do
  @moduledoc "A currency, identified by its ISO 4217 code."
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resources.Finance,
    id: "currency",
    table: "currencies"

  alternera_resource do
    label("Currencies")
    description "ISO 4217 currencies and the number of decimals their amounts use."
    list_fields([:code, :name, :decimals])
    lookup_key(:code)
    expose(api: [:index, :get, :post, :patch, :delete], mcp: [:read, :create, :update])
    cache(ttl_ms: 300_000)
  end

  attributes do
    uuid_primary_key :id

    attribute :code, :string do
      description "ISO 4217 alphabetic code, three upper-case letters (SEK)."
      allow_nil? false
      public? true
      constraints match: ~r/^[A-Z]{3}$/
    end

    attribute :name, :string do
      description "The currency's name (Swedish krona)."
      allow_nil? false
      public? true
    end

    attribute :decimals, :integer do
      description "Decimals in an amount of this currency, 0 to 4."
      default 2
      public? true
      constraints min: 0, max: 4
    end
  end

  identities do
    identity :code, [:code]
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]
  end
end
