defmodule AlterneraProxy.Resource.Extension do
  @moduledoc """
  The `alternera_resource` DSL section: how the proxy presents and exposes a
  resource. `use AlterneraProxy.Resource` adds the extension; its verifiers
  refuse a resource that breaks the contract, naming the resource and the
  rule (`AlterneraProxy.Resource.Verifiers`).
  """

  @expose_schema [
    api: [
      type: {:list, :atom},
      default: [],
      doc:
        "The JSON:API routes the proxy serves: `:index`, `:get`, `:post`, `:patch` and " <>
          "`:delete` for the primary actions, and the name of a generic action (one declared " <>
          "with `action :name, type`) for a route that runs it, `GET <base>/<name>` with its " <>
          "arguments in the query string when it is listed in `read_only_actions`, else " <>
          "`POST <base>/<name>`."
    ],
    mcp: [
      type: {:list, :atom},
      default: [],
      doc: "The names of the actions the proxy's generic MCP tools may call."
    ]
  ]

  @module_type :atom

  @cell %Spark.Dsl.Entity{
    name: :cell,
    describe:
      "A function component drawing one attribute's value in the table, tree and details.",
    target: __MODULE__.Cell,
    args: [:field, :module],
    schema: [
      field: [type: :atom, required: true, doc: "A public attribute."],
      module: [type: :atom, required: true, doc: "A module with `render/1`."]
    ]
  }

  @field %Spark.Dsl.Entity{
    name: :field,
    describe: "A function component drawn as one attribute's control in the record form.",
    target: __MODULE__.Field,
    args: [:attribute, :module],
    schema: [
      attribute: [type: :atom, required: true, doc: "A public attribute."],
      module: [type: :atom, required: true, doc: "A module with `render/1`."]
    ]
  }

  @panel %Spark.Dsl.Entity{
    name: :panel,
    describe: "A LiveComponent shown as a tab of an opened record.",
    target: __MODULE__.Panel,
    args: [:id, :label, :module],
    identifier: :id,
    schema: [
      id: [type: :atom, required: true],
      label: [type: :string, required: true],
      module: [type: :atom, required: true],
      description: [
        type: :string,
        required: true,
        doc: "One sentence for the tab's title and the guide."
      ]
    ]
  }

  @argument %Spark.Dsl.Entity{
    name: :argument,
    describe: "An input of a handler action, asked for in the action's dialog.",
    target: __MODULE__.Argument,
    args: [:name, :type],
    schema: [
      name: [type: :atom, required: true],
      type: [type: :any, required: true, doc: "An Ash type, as in an attribute."],
      constraints: [type: :keyword_list, default: []],
      label: [type: :string],
      description: [type: :string],
      default: [type: :any],
      allow_nil?: [type: :boolean, default: true]
    ]
  }

  @action %Spark.Dsl.Entity{
    name: :action,
    describe:
      "Something a user does to the resource, a record or a selection, drawn by the host.",
    target: __MODULE__.Action,
    args: [:id, :label],
    identifier: :id,
    entities: [arguments: [@argument]],
    schema: [
      id: [type: :atom, required: true],
      label: [type: :string, required: true],
      on: [
        type: {:in, [:resource, :record, :selection]},
        default: :record,
        doc: "What it acts on: the whole resource, one record, or the records chosen."
      ],
      run: [
        type: :atom,
        doc:
          "An Ash action of the resource: an update or destroy for a record or a selection, " <>
            "a create or generic action for the resource."
      ],
      handler: [type: :atom, doc: "A module with `handle_action/4`, instead of `run`."],
      icon: [type: :string, doc: "A `hero-*` icon."],
      confirm: [type: :string, doc: "A question asked before it runs."],
      description: [
        type: :string,
        required: true,
        doc: "One sentence for the button's title and the guide."
      ],
      read_only: [
        type: :boolean,
        default: false,
        doc:
          "Whether a reader may run it (a handler action that changes nothing); " <>
            "an action is a write otherwise, and a `run:` action always is."
      ],
      visible: [
        type: {:tuple, [:atom, :atom]},
        doc: "`{Module, :function}`, given the record and the context: whether to offer it."
      ]
    ]
  }

  @view %Spark.Dsl.Entity{
    name: :view,
    describe:
      "A LiveComponent offered beside Table and Tree, fed the records the search matches.",
    target: __MODULE__.View,
    args: [:id, :label, :module],
    identifier: :id,
    schema: [
      id: [type: :atom, required: true],
      label: [type: :string, required: true],
      module: [type: :atom, required: true],
      icon: [type: :string],
      description: [type: :string, required: true],
      limit: [type: :pos_integer, default: 500, doc: "The most records the view is given."],
      reads_own: [
        type: :boolean,
        default: false,
        doc:
          "The view reads what it shows itself and uses the records it is given only to " <>
            "pick what to show, so the host does not say they were cut at `limit`."
      ]
    ]
  }

  @ui %Spark.Dsl.Section{
    name: :ui,
    describe: """
    The resource's own UI (`AlterneraProxy.Resource.UI`, in the
    `alternera_resource_ui` package): components the host draws in its
    generated page, or in place of it.
    """,
    examples: [
      """
      ui do
        cell :rate, MyUI.RateCell
        action :deactivate, "Deactivate", run: :deactivate, description: "Stops lookups."
      end
      """
    ],
    schema: [
      screen: [type: @module_type, doc: "A LiveComponent shown in place of the generated page."],
      form: [type: @module_type, doc: "A LiveComponent laying out the record form."]
    ],
    entities: [
      @cell,
      @field,
      @panel,
      @action,
      @view,
      AlterneraProxy.Resource.Extension.Entities.workbench_item()
    ]
  }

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
    sections: [@ui],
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
      read_only_actions: [
        type: {:list, :atom},
        default: [],
        doc:
          "Generic actions that change nothing (a calculation, a lookup): any role in the " <>
            "tenant may run them, as it may read, and the API serves them as a GET. Any other " <>
            "generic action needs the role that writes."
      ],
      screen: [
        type: :atom,
        doc: "A LiveComponent shown in place of the generated page; the same as `ui`'s `screen`."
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
      AlterneraProxy.Resource.Transformers.AddReferenceKeys,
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
