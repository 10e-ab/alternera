defmodule AlterneraProxy.Resources.Finance.VatCode do
  @moduledoc "A VAT code: a tax rate that applies in a country."
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resources.Finance,
    id: "vat_code",
    table: "vat_codes"

  alternera_resource do
    label("VAT codes")
    description "VAT codes with the rate that applies in a country."
    list_fields([:code, :rate, :country_code, :valid_from])
    lookup_key(:code)
    expose(api: [:index, :get, :post, :patch, :delete], mcp: [:read, :create, :update])
    cache(true)
  end

  attributes do
    uuid_primary_key :id

    attribute :code, :string do
      description "Unique code of the VAT code (SE25)."
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      description "What the code is for."
      public? true
    end

    attribute :rate, :decimal do
      description "The rate in percent, 0 to 100."
      allow_nil? false
      public? true
      constraints min: 0, max: 100
    end

    attribute :country_code, :string do
      description "ISO 3166-1 alpha-2 country code, two upper-case letters (SE)."
      allow_nil? false
      public? true
      constraints match: ~r/^[A-Z]{2}$/
    end

    attribute :valid_from, :date do
      description "The first day the code applies; empty when it always has."
      public? true
    end
  end

  identities do
    identity :code, [:code]
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]
  end
end
