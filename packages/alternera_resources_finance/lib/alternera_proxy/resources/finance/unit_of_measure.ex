defmodule AlterneraProxy.Resources.Finance.UnitOfMeasure do
  @moduledoc "A unit of measure, optionally defined as a multiple of a base unit."
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resources.Finance,
    id: "unit_of_measure",
    table: "units_of_measure"

  alternera_resource do
    label("Units of measure")
    description "Units of measure and their conversion factor to a base unit."
    list_fields([:code, :name, :base_unit_id, :factor])
    lookup_key(:code)

    expose(
      api: [:index, :get, :post, :patch, :delete, :convert],
      mcp: [:read, :create, :update, :convert]
    )

    read_only_actions([:convert])

    ui do
      panel(:conversions, "Conversions", AlterneraProxy.Resources.Finance.UI.ConversionsPanel,
        description: "What one of the unit makes in the other units of its base unit."
      )

      view(:bases, "By base unit", AlterneraProxy.Resources.Finance.UI.BaseUnitsView,
        icon: "hero-scale",
        description:
          "A column per base unit with its multiples; Convert opens the Unit converter."
      )

      action :convert, "Convert" do
        on :resource
        read_only(true)
        handler(AlterneraProxy.Resources.Finance.Convert)
        icon "hero-arrows-right-left"
        description "Converts an amount between two units of the same base unit."
        argument :amount, :decimal, allow_nil?: false
        argument :from, :string, allow_nil?: false, description: "A unit's code (KG)."
        argument :to, :string, allow_nil?: false, description: "A unit's code (G)."
      end
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :code, :string do
      description "Short unique code of the unit (KG)."
      allow_nil? false
      public? true
    end

    attribute :name, :string do
      description "The unit's name (Kilogram)."
      allow_nil? false
      public? true
    end

    attribute :factor, :decimal do
      description "How many base units one of this unit makes; empty for a base unit."
      public? true
      constraints min: 0
    end
  end

  relationships do
    belongs_to :base_unit, __MODULE__ do
      description "The unit this one is a multiple of; empty for a base unit."
      allow_nil? true
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :code, [:code]
  end

  postgres do
    references do
      reference :base_unit, on_delete: :restrict
    end
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]

    action :convert, :map do
      description "An amount in one unit, in another unit of the same base unit."

      constraints fields: [
                    amount: [type: :decimal, allow_nil?: false],
                    from: [type: :string, allow_nil?: false],
                    to: [type: :string, allow_nil?: false],
                    result: [type: :decimal, allow_nil?: false]
                  ]

      argument :amount, :decimal, allow_nil?: false, description: "The amount to convert."
      argument :from, :string, allow_nil?: false, description: "A unit's code (KG)."
      argument :to, :string, allow_nil?: false, description: "A unit's code (G)."

      run AlterneraProxy.Resources.Finance.Convert
    end
  end
end
