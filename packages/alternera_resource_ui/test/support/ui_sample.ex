defmodule AlterneraProxy.Resource.UISample do
  @moduledoc false
  # The package the UI kit's own tests run on: one resource with a screen,
  # a cell, a panel, a view, actions of each kind, and a package page.
  use AlterneraProxy.Resource.Domain, id: "ui_sample"

  resources do
    resource AlterneraProxy.Resource.UISample.Gadget
  end

  alternera_ui do
    page :overview, "Overview", AlterneraProxy.Resource.UISample.Overview,
      description: "Every gadget at a glance."
  end
end

defmodule AlterneraProxy.Resource.UISample.Gadget do
  @moduledoc false
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resource.UISample,
    id: "gadget",
    table: "gadgets"

  alternera_resource do
    label "Gadgets"
    list_fields [:code, :name, :active]
    lookup_key :code

    ui do
      screen AlterneraProxy.Resource.UISample.Screen
      cell :weight, AlterneraProxy.Resource.UISample.WeightCell
      panel :summary, "Summary", AlterneraProxy.Resource.UISample.SummaryPanel,
        description: "The gadget in a sentence."
      view :cards, "Cards", AlterneraProxy.Resource.UISample.CardsView,
        description: "The gadgets as cards."

      action :deactivate, "Deactivate" do
        run :deactivate
        description "Stops offering the gadget."
        confirm "The gadget stops being offered."
        visible {AlterneraProxy.Resource.UISample.Gadget, :active?}
      end

      action :reweigh, "Reweigh" do
        on :selection
        run :reweigh
        description "Sets the weight of each gadget."
      end

      action :set_weight, "Set weight" do
        run :reweigh
        description "Sets the gadget's weight."
      end

      action :recount, "Recount" do
        on :resource
        handler AlterneraProxy.Resource.UISample.Stocktake
        description "Recounts the gadgets, and loses its way."
      end

      action :stocktake, "Stocktake" do
        on :resource
        handler AlterneraProxy.Resource.UISample.Stocktake
        read_only true
        description "Counts the gadgets."
        argument :note, :string, allow_nil?: false
        argument :count, :integer, default: 1
      end
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :code, :string, allow_nil?: false, public?: true
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :weight, :decimal, public?: true, constraints: [min: 0]
    attribute :active, :boolean, allow_nil?: false, public?: true, default: true
  end

  identities do
    identity :code, [:code]
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]

    update :deactivate do
      accept []
      change set_attribute(:active, false)
    end

    update :reweigh do
      accept [:weight]
    end
  end

  def active?(record, _ctx), do: record.active
end
