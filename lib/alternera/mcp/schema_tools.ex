defmodule Alternera.Mcp.SchemaTools do
  @moduledoc """
  MCP tools for the tenant's schema registry (`Pipelines.Schema`): list,
  read, save and delete the JSON Schemas a Validate JSON step refers to as
  `{"$ref": "registry:<name>"}`.

  The tools run with `authorize?: false`, as the other admin tools do; the
  policies below hold the role. A save goes through the resource's checks
  (`SchemaRegistry.Validate`), and a delete is refused while anything
  refers to the schema.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry.UsedBy
  alias Alternera.YamlFormat

  json_api do
    type "schema-operation"

    routes do
      base "/tenants/:tenant_id"
      route :post, "/schemas", :save_schema
      route :post, "/schemas/format", :format_yaml
      route :get, "/schemas/:name/document", :get_schema
      route :delete, "/schemas/:name", :delete_schema
    end
  end

  actions do
    action :list_schemas, :map do
      description """
      List the tenant's stored JSON Schemas: name, description, labels, revision and
      what refers to each (steps, parameters, other schemas, API definitions, tests and pipeline tests). A step or schema refers
      to one as {"$ref": "registry:<name>"}. Bodies are left out; get_schema
      reads one.
      """

      run fn _input, context ->
        with_context(context, "list_schemas", fn tenant_id, opts ->
          with {:ok, schemas} <- list(tenant_id, opts),
               {:ok, uses} <- UsedBy.all(tenant_id) do
            {:ok,
             %{
               schemas: Enum.map(schemas, &summary(&1, Map.get(uses, &1.name, []))),
               count: length(schemas)
             }}
          else
            {:error, error} -> {:error, "Failed to list schemas: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :get_schema, :map do
      description "Read one stored JSON Schema by name: its YAML text (source), as written, and what refers to it."

      argument :name, :string,
        allow_nil?: false,
        description: "The schema's name, e.g. orders/Order"

      run fn input, context ->
        with_context(context, "get_schema", fn tenant_id, opts ->
          case get(tenant_id, input.arguments.name, opts) do
            {:ok, nil} ->
              {:error, "No schema named #{input.arguments.name}"}

            {:ok, schema} ->
              case UsedBy.of(tenant_id, schema.name) do
                {:ok, uses} ->
                  {:ok, schema |> summary(uses) |> Map.put(:source, schema.source)}

                {:error, error} ->
                  {:error, "Failed to read its uses: #{ErrorMessage.detailed(error)}"}
              end

            {:error, error} ->
              {:error, "Failed to get schema: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :save_schema, :map do
      description """
      Create a stored JSON Schema, or change the text or description of the
      one with that name. The source is the schema as YAML, kept as written,
      comments included (JSON is kept as YAML): a JSON Schema in 2020-12
      (give $schema) or draft 7 (no $schema). It may refer to other stored
      schemas with $ref: registry:<name>, itself included. A step refers to
      it the same way, in a Validate JSON step's schema. A change of the
      text makes a new revision; with release control on, live traffic
      reads it only after a release. The API definition with the schema's
      namespace owns it; a new schema in a namespace without one creates a
      definition that only holds schemas (no hosts, no operations). Pass a
      source you wrote through format_yaml first.
      """

      argument :name, :string do
        allow_nil? false

        description "<namespace>/<Name>: letters, digits, _, . and -, with / between levels (orders/Order); a new schema needs a namespace, and a name cannot be changed"
      end

      argument :source, :string,
        constraints: [trim?: false],
        description: "The JSON Schema as YAML (or JSON); required for a new schema"

      argument :description, :string, description: "A note for the tenant (up to 1000)"

      argument :labels, :map,
        description:
          "Key-value labels shown beside the schema on its API definition's Schemas tab (text keys and values); left out keeps them as they are"

      run fn input, context ->
        with_context(context, "save_schema", fn tenant_id, opts ->
          args = input.arguments

          case get(tenant_id, args.name, opts) do
            {:ok, nil} -> create(tenant_id, args, opts)
            {:ok, schema} -> update(schema, args, opts)
            {:error, error} -> {:error, "Failed to read schema: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :format_yaml, :map do
      description """
      Lay out a YAML text as the schema and API definition editors' Format
      button does, comments kept; saves nothing. On a refusal, save the
      text unformatted.
      """

      argument :text, :string,
        allow_nil?: false,
        constraints: [trim?: false, allow_empty?: true],
        description: "The YAML text"

      run fn input, _context ->
        case YamlFormat.format(input.arguments.text) do
          {:ok, formatted} ->
            {:ok, %{text: formatted, changed: formatted != input.arguments.text}}

          {:error, reason} ->
            Logger.warning("format_yaml: text not formatted: #{reason}")
            {:error, YamlFormat.message(reason)}
        end
      end
    end

    action :delete_schema, :map do
      description "Delete a stored JSON Schema that no step and no other schema refers to."

      argument :name, :string, allow_nil?: false, description: "The schema's name"

      run fn input, context ->
        with_context(context, "delete_schema", fn tenant_id, opts ->
          case get(tenant_id, input.arguments.name, opts) do
            {:ok, nil} ->
              {:error, "No schema named #{input.arguments.name}"}

            {:ok, schema} ->
              case Schema.destroy(schema, opts) do
                :ok ->
                  {:ok, %{deleted: true, name: schema.name}}

                {:error, error} ->
                  ErrorLog.log("delete schema", error)
                  {:error, "Failed to delete schema: #{ErrorMessage.detailed(error)}"}
              end

            {:error, error} ->
              {:error, "Failed to read schema: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Formats the text it is given and reads nothing of the tenant's.
    policy action(:format_yaml) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:list_schemas, :get_schema]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:save_schema, :delete_schema]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, actor: Map.get(context, :actor), tenant: tenant_id, authorize?: false)
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  # The list leaves the text and the body unread: get_schema reads them.
  @listed ~w(id tenant_id name description labels revision updated_at)a

  defp list(tenant_id, opts) do
    case Schema.list_for_tenant(
           tenant_id,
           Keyword.put(opts, :query, Ash.Query.select(Schema, @listed))
         ) do
      {:ok, schemas} ->
        {:ok, schemas}

      {:error, error} ->
        ErrorLog.log("list schemas", error)
        {:error, error}
    end
  end

  defp get(tenant_id, name, opts) do
    case Schema.get_by_name(tenant_id, name, opts) do
      {:ok, schema} ->
        {:ok, schema}

      {:error, error} ->
        ErrorLog.log("get schema", error)
        {:error, error}
    end
  end

  defp create(_tenant_id, %{source: nil}, _opts), do: {:error, "A new schema needs a source"}

  defp create(_tenant_id, args, _opts) when not is_map_key(args, :source),
    do: {:error, "A new schema needs a source"}

  defp create(tenant_id, args, opts) do
    attrs =
      args
      |> Map.take([:name, :source, :description, :labels])
      |> Map.reject(fn {key, value} -> key == :labels and is_nil(value) end)
      |> Map.put(:tenant_id, tenant_id)

    case Schema.create(attrs, opts) do
      {:ok, schema} ->
        {:ok, schema |> summary([]) |> Map.put(:created, true) |> with_reference()}

      {:error, error} ->
        ErrorLog.log("create schema", error)
        {:error, "Failed to create schema: #{ErrorMessage.detailed(error)}"}
    end
  end

  defp update(schema, args, opts) do
    attrs =
      args
      |> Map.take([:source, :description, :labels])
      |> Map.reject(fn {key, value} -> key in [:source, :labels] and is_nil(value) end)

    case Schema.update(schema, attrs, opts) do
      {:ok, schema} ->
        {:ok, schema |> summary(nil) |> Map.put(:created, false) |> with_reference()}

      {:error, error} ->
        ErrorLog.log("update schema", error)
        {:error, "Failed to update schema: #{ErrorMessage.detailed(error)}"}
    end
  end

  # What a step or another schema writes to refer to a saved one.
  defp with_reference(summary),
    do: Map.put(summary, :reference, %{"$ref" => "registry:" <> summary.name})

  defp summary(schema, uses) do
    base = %{
      # list_schema_versions takes it.
      id: schema.id,
      name: schema.name,
      description: schema.description,
      labels: schema.labels,
      revision: schema.revision,
      updated_at: schema.updated_at
    }

    if is_list(uses), do: Map.put(base, :used_by, Enum.map(uses, &use_text/1)), else: base
  end

  defp use_text(%{kind: :step, pipeline_name: pipeline, step: step}),
    do: "pipeline #{pipeline}, step #{step}"

  defp use_text(%{kind: :parameter, pipeline_name: pipeline, parameter: name}),
    do: "pipeline #{pipeline}, parameter #{name}"

  defp use_text(%{kind: :schema, name: name}), do: "schema #{name}"

  defp use_text(%{kind: :definition, definition_name: name}), do: "API definition #{name}"
  defp use_text(%{kind: :test, test_name: name}), do: "test #{name}"

  defp use_text(%{kind: :pipeline_test, test_name: name, pipeline_name: pipeline}),
    do: "pipeline test #{name}" <> if(pipeline, do: " of pipeline #{pipeline}", else: "")
end
