defmodule AlterneraProxy.Resources.Finance.VatCode do
  @moduledoc "A VAT code: a tax rate that applies in a country."
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resources.Finance,
    id: "vat_code",
    table: "vat_codes"

  alternera_resource do
    label("VAT codes")
    description "VAT codes with the rate that applies in a country."
    list_fields([:code, :rate, :country_code, :valid_from, :active])
    lookup_key(:code)
    expose(api: [:index, :get, :post, :patch, :delete], mcp: [:read, :create, :update])
    cache(true)

    # The page's own buttons for the two state changes: each runs the Ash
    # action of the same name, with the viewer's tenant and actor.
    ui do
      cell(:active, AlterneraProxy.Resources.Finance.UI.ActiveCell)

      view(:by_country, "By country", AlterneraProxy.Resources.Finance.UI.ByCountryView,
        icon: "hero-globe-europe-africa",
        description: "The VAT codes as a card per country."
      )

      view(:rates, "Rates", AlterneraProxy.Resources.Finance.UI.RatesView,
        icon: "hero-chart-bar",
        description: "The VAT codes' rates as bars, highest first."
      )

      action :deactivate, "Deactivate" do
        run :deactivate
        icon "hero-pause-circle"
        confirm("The code stays in the history but stops being offered.")
        description "Stops offering the VAT code without deleting it."
        visible({__MODULE__, :active?})
      end

      action :activate, "Activate" do
        on :selection
        run :activate
        icon "hero-play-circle"
        description "Offers the VAT code again."
      end
    end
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

    attribute :active, :boolean do
      description "Whether the code is offered; an inactive one stays for the history."
      allow_nil? false
      public? true
      default true
    end
  end

  identities do
    identity :code, [:code]
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]

    update :deactivate do
      description "Stops offering the code."
      accept []
      change set_attribute(:active, false)
    end

    update :activate do
      description "Offers the code again."
      accept []
      change set_attribute(:active, true)
    end
  end

  @doc false
  # Whether Deactivate is offered for `record`.
  def active?(record, _ctx), do: record.active
end
