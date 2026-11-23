defmodule AlterneraProxy.Resource.Extension do
  @moduledoc """
  The `alternera_resource` DSL section: how the proxy presents and exposes a
  resource. `use AlterneraProxy.Resource` adds the extension; its verifiers
  refuse a resource that breaks the contract, naming the resource and the
  rule (`AlterneraProxy.Resource.Verifiers`).
  """

  @expose_schema [
    api: [
      type: {:list, {:in, [:index, :get, :post, :patch, :delete]}},
      default: [],
      doc: "The JSON:API routes the proxy serves for the resource's primary actions."
    ],
    mcp: [
      type: {:list, :atom},
      default: [],
      doc: "The names of the actions the proxy's generic MCP tools may call."
    ]
  ]

  @section %Spark.Dsl.Section{
    name: :alternera_resource,
    describe: "How the proxy presents and exposes the resource.",
    examples: [
      """
      alternera_resource do
        label "Currencies"
        list_fields [:code, :name]
        lookup_key :code
        expose api: [:index, :get], mcp: [:read]
      end
      """
    ],
    schema: [
      label: [type: :string, required: true, doc: "Shown in navigation, lists and MCP."],
      description: [type: :string, doc: "One sentence for lists and MCP."],
      list_fields: [
        type: {:list, :atom},
        required: true,
        doc: "The public attributes shown as grid columns, in order."
      ],
      lookup_key: [
        type: :atom,
        doc:
          "The attribute a pipeline lookup, Lua, a CSV upsert and select labels find a record by. " <>
            "An identity on it alone must make it unique per tenant."
      ],
      expose: [
        type: :keyword_list,
        keys: @expose_schema,
        default: [],
        doc: "What the proxy exposes beyond its UI. Nothing is exposed unless listed."
      ],
      screen: [
        type: :atom,
        doc: "A LiveComponent shown in place of the generated grid."
      ],
      cache: [
        type: {:or, [:boolean, :keyword_list]},
        default: false,
        doc:
          "Caches pipeline and Lua lookups on each node: `true` (60 000 ms) or " <>
            "`[ttl_ms: n]` with n > 0. Off by default: every lookup reads the database."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@section],
    transformers: [
      AlterneraProxy.Resource.Transformers.AddJsonApi,
      AlterneraProxy.Resource.Transformers.AddCacheChange,
      AlterneraProxy.Resource.Transformers.AddTenantReferences
    ],
    # The contract's rules run as a persister, after every transformer of
    # every extension, rather than as Spark verifiers: Spark reports a
    # verifier's error as a compile warning, and a resource that breaks the
    # contract must fail the build (FR-003).
    persisters: [AlterneraProxy.Resource.Transformers.Verify]
end
