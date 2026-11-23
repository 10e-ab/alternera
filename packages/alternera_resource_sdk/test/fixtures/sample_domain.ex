defmodule AlterneraProxy.Resource.Sample do
  @moduledoc false
  # A valid two-resource package the SDK's own tests run the contract kit on.
  use AlterneraProxy.Resource.Domain, id: "sample"

  resources do
    resource AlterneraProxy.Resource.Sample.Thing
    resource AlterneraProxy.Resource.Sample.Part
  end
end

defmodule AlterneraProxy.Resource.Sample.Thing do
  @moduledoc false
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resource.Sample,
    id: "thing",
    table: "things"

  alternera_resource do
    label "Things"
    list_fields [:code, :name]
    lookup_key :code
    expose api: [:index, :get, :post, :patch, :delete], mcp: [:read, :create]
    cache ttl_ms: 300_000
  end

  attributes do
    uuid_primary_key :id
    attribute :code, :string, allow_nil?: false, public?: true, constraints: [match: ~r/^[A-Z]{2,8}$/]
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :weight, :decimal, public?: true, constraints: [min: 0]
  end

  identities do
    identity :code, [:code]
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]
  end
end

defmodule AlterneraProxy.Resource.Sample.Part do
  @moduledoc false
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resource.Sample,
    id: "part",
    table: "parts"

  alternera_resource do
    label "Parts"
    list_fields [:name, :thing_id]
  end

  attributes do
    uuid_primary_key :id
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :count, :integer, allow_nil?: false, public?: true, constraints: [min: 1, max: 9]
  end

  relationships do
    belongs_to :thing, AlterneraProxy.Resource.Sample.Thing do
      allow_nil? false
      public? true
      attribute_writable? true
    end
  end

  postgres do
    references do
      reference :thing, on_delete: :restrict
    end
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]
  end
end
