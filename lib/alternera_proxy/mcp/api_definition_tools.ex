defmodule AlterneraProxy.Mcp.ApiDefinitionTools do
  @moduledoc """
  MCP tools for the tenant's API definitions (`Pipelines.ApiDefinition`):
  OpenAPI 3.1 documents whose `components.schemas` live in the schema
  registry under the definition's namespace. List, read, save, import an
  OpenAPI file, generate a document from the pipelines, read the drift
  report and delete.

  The tools run with `authorize?: false`, as the other admin tools do; the
  policies below hold the role. A save goes through the resource's checks
  (`ApiDefinitions.Validate`); an import through `ApiDefinitions.Import`,
  which writes the file's schemas too.
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Generate
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.SchemaRegistry

  @hosts_description "Exact hosts or *.suffix patterns the API is served on; give these or reverse_site_id, not both"
  @site_description "The id of a reverse site whose hostnames the API follows; give this or hosts, not both"

  actions do
    action :list_api_definitions, :map do
      description """
      List the tenant's API definitions: name, namespace, hosts or reverse
      site, revision and operation count. Documents are left out;
      get_api_definition reads one.
      """

      run fn _input, context ->
        with_context(context, "list_api_definitions", fn tenant_id, opts ->
          case list(tenant_id, opts) do
            {:ok, definitions} ->
              {:ok,
               %{api_definitions: Enum.map(definitions, &summary/1), count: length(definitions)}}

            {:error, error} ->
              {:error, "Failed to list API definitions: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :get_api_definition, :map do
      description """
      Read one API definition by name with its document. The stored document
      refers to its schemas as {"$ref": "registry:<namespace>/<Name>"};
      whole: true writes them back into components.schemas, the form an
      OpenAPI tool reads.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :whole, :boolean,
        default: false,
        description: "Write the registry schemas into components.schemas (default false)"

      run fn input, context ->
        with_context(context, "get_api_definition", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            {document, missing} = document(definition, input.arguments.whole)

            {:ok,
             definition
             |> summary()
             |> Map.merge(%{document: document, missing_schemas: missing})}
          end)
        end)
      end
    end

    action :save_api_definition, :map do
      description """
      Create an API definition, or change the one with that name. The
      document is OpenAPI 3.1 (import_api_definition converts a 3.0 file and
      moves its components.schemas into the registry); its schemas are
      registry references {"$ref": "registry:<name>"} to stored schemas.
      A change to the document, hosts, site or namespace makes a new
      revision; with release control on, the live drift report reads it only
      after a release.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :namespace, :string,
        description:
          "The registry namespace its schemas live under (shop, shop/orders); required for a new definition"

      argument :document, :map,
        description: "The OpenAPI 3.1 document; required for a new definition"

      argument :hosts, {:array, :string}, description: @hosts_description
      argument :reverse_site_id, :uuid, description: @site_description
      argument :description, :string, description: "A note for the tenant"

      argument :labels, :map,
        description: "Key-value labels (text keys and values); left out keeps them as they are"

      run fn input, context ->
        with_context(context, "save_api_definition", fn tenant_id, opts ->
          args = input.arguments

          case get(tenant_id, args.name, opts) do
            {:ok, nil} ->
              create(tenant_id, args, opts)

            {:ok, definition} ->
              update(definition, args, opts)

            {:error, error} ->
              {:error, "Failed to read API definition: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :import_api_definition, :map do
      description """
      Import an OpenAPI 3.0 or 3.1 file (JSON or YAML text) as a new API
      definition, or over the one with that name (a re-import). A 3.0 file is
      converted to 3.1. Its components.schemas become registry schemas under
      the namespace: created, or updated when they differ. A schema under the
      namespace that the file no longer has is kept and listed in dropped,
      to delete by hand. All of it is rolled back if anything is refused.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"
      argument :text, :string, allow_nil?: false, description: "The OpenAPI file's text"

      argument :namespace, :string,
        description: "The registry namespace for its schemas; required for a new definition"

      argument :hosts, {:array, :string}, description: @hosts_description <> " (new definition)"
      argument :reverse_site_id, :uuid, description: @site_description <> " (new definition)"

      run fn input, context ->
        with_context(context, "import_api_definition", fn tenant_id, opts ->
          args = input.arguments

          target =
            case get(tenant_id, args.name, opts) do
              {:ok, nil} ->
                {:ok,
                 {:new,
                  args
                  |> Map.take([:name, :namespace, :hosts, :reverse_site_id])
                  |> Map.reject(fn {_key, value} -> is_nil(value) end)
                  |> Map.put(:tenant_id, tenant_id)}}

              {:ok, definition} ->
                {:ok, {:existing, definition}}

              {:error, error} ->
                {:error, error}
            end

          with {:ok, target} <- target,
               {:ok, result} <- Import.run(tenant_id, opts[:actor], args.text, target) do
            {:ok,
             %{
               api_definition: summary(result.definition),
               openapi_version: if(result.version == :v30, do: "3.0", else: "3.1"),
               schemas_created: result.created,
               schemas_updated: result.updated,
               schemas_unchanged: result.unchanged,
               schemas_no_longer_in_file: result.dropped
             }}
          else
            {:error, messages} when is_list(messages) ->
              Logger.warning("MCP import_api_definition refused: #{inspect(messages)}")
              {:error, "Import refused: " <> Enum.join(messages, " ")}

            {:error, error} ->
              {:error, "Failed to read API definition: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :generate_api_definition, :map do
      description """
      Write an OpenAPI 3.1 document from the stored pipelines under some hosts
      (or a reverse site's): an operation per method of every pipeline with a
      method condition and a path template, its schemas from its Validate
      JSON steps. Nothing is saved; save_api_definition saves the result.
      skipped lists the pipelines left out and why.
      """

      argument :title, :string, allow_nil?: false, description: "The document's info.title"
      argument :hosts, {:array, :string}, description: @hosts_description
      argument :reverse_site_id, :uuid, description: @site_description

      run fn input, context ->
        with_context(context, "generate_api_definition", fn tenant_id, _opts ->
          args = input.arguments

          stub = %{
            tenant_id: tenant_id,
            hosts: args[:hosts] || [],
            reverse_site_id: args[:reverse_site_id]
          }

          with {:ok, [_ | _] = hosts} <- ApiDefinitions.hosts(stub),
               {:ok, pipelines, _unreadable} <- Releases.served(tenant_id, :saved) do
            {document, skipped} = Generate.document(args.title, hosts, pipelines, tenant_id)
            {:ok, %{document: document, skipped: skipped, hosts: hosts}}
          else
            {:ok, []} ->
              {:error, "Give hosts or a reverse_site_id with hostnames"}

            :error ->
              Logger.warning("MCP generate_api_definition: hosts or pipelines unreadable")
              {:error, "The hosts of the site or the pipelines could not be read"}
          end
        end)
      end
    end

    action :get_api_definition_drift, :map do
      description """
      The drift report of an API definition: per operation, the pipelines
      that handle it (the matcher on a made-up request), whether the link is
      one_to_one, covered or not_implemented, and each fact (path
      parameters, request body, responses, name, summary, scopes) as same,
      differs, definition_only or pipeline_only. undocumented lists the
      pipelines under its hosts that no operation reaches. Read-only.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :side, :string,
        default: "saved",
        description:
          "'saved' compares the stored definition with the stored (candidate) pipelines; 'live' the released ones"

      run fn input, context ->
        with_context(context, "get_api_definition_drift", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            side = if input.arguments.side == "live", do: :live, else: :saved

            case Drift.report(definition, side: side) do
              {:ok, report} ->
                {:ok, drift_json(report)}

              {:error, message} ->
                Logger.warning("MCP drift report of #{definition.name}: #{message}")
                {:error, message}
            end
          end)
        end)
      end
    end

    action :delete_api_definition, :map do
      description "Delete an API definition. Its registry schemas are kept."

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      run fn input, context ->
        with_context(context, "delete_api_definition", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            case ApiDefinition.destroy(definition, opts) do
              :ok ->
                {:ok, %{deleted: true, name: definition.name}}

              {:error, error} ->
                ErrorLog.log("delete API definition", error)
                {:error, "Failed to delete API definition: #{ErrorMessage.detailed(error)}"}
            end
          end)
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :list_api_definitions,
             :get_api_definition,
             :generate_api_definition,
             :get_api_definition_drift
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([:save_api_definition, :import_api_definition, :delete_api_definition]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, actor: Map.get(context, :actor), tenant: tenant_id, authorize?: false)
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      {:error, "Error processing request: #{Exception.message(error)}"}
  end

  defp with_definition(tenant_id, name, opts, fun) do
    case get(tenant_id, name, opts) do
      {:ok, nil} ->
        {:error, "No API definition named #{name}"}

      {:ok, definition} ->
        fun.(definition)

      {:error, error} ->
        {:error, "Failed to read API definition: #{ErrorMessage.detailed(error)}"}
    end
  end

  defp list(tenant_id, opts) do
    case ApiDefinition.list_for_tenant(tenant_id, opts) do
      {:ok, definitions} ->
        {:ok, definitions}

      {:error, error} ->
        ErrorLog.log("list API definitions", error)
        {:error, error}
    end
  end

  defp get(tenant_id, name, opts) do
    case ApiDefinition.get_by_name(tenant_id, name, opts) do
      {:ok, definition} ->
        {:ok, definition}

      {:error, error} ->
        ErrorLog.log("get API definition", error)
        {:error, error}
    end
  end

  defp document(definition, false), do: {definition.document, []}

  defp document(definition, true) do
    lookup = SchemaRegistry.lookup(definition.tenant_id, :newest)
    OpenApi.merge(definition.document, definition.namespace, lookup)
  end

  defp create(tenant_id, args, opts) do
    attrs =
      args
      |> Map.take([:name, :namespace, :document, :hosts, :reverse_site_id, :description, :labels])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put(:tenant_id, tenant_id)

    case ApiDefinition.create(attrs, opts) do
      {:ok, definition} ->
        {:ok, definition |> summary() |> Map.put(:created, true)}

      {:error, error} ->
        ErrorLog.log("create API definition", error)
        {:error, "Failed to create API definition: #{ErrorMessage.detailed(error)}"}
    end
  end

  defp update(definition, args, opts) do
    attrs =
      args
      |> Map.take([:namespace, :document, :hosts, :reverse_site_id, :description, :labels])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> switch_hosts()

    case ApiDefinition.update(definition, attrs, opts) do
      {:ok, definition} ->
        {:ok, definition |> summary() |> Map.put(:created, false)}

      {:error, error} ->
        ErrorLog.log("update API definition", error)
        {:error, "Failed to update API definition: #{ErrorMessage.detailed(error)}"}
    end
  end

  # Giving one of hosts and a site clears the other: a definition holds one.
  defp switch_hosts(%{reverse_site_id: _site} = attrs) when not is_map_key(attrs, :hosts),
    do: Map.put(attrs, :hosts, [])

  defp switch_hosts(%{hosts: _hosts} = attrs) when not is_map_key(attrs, :reverse_site_id),
    do: Map.put(attrs, :reverse_site_id, nil)

  defp switch_hosts(attrs), do: attrs

  defp summary(definition) do
    %{
      # list_api_definition_versions takes it.
      id: definition.id,
      name: definition.name,
      description: definition.description,
      labels: definition.labels,
      namespace: definition.namespace,
      hosts: definition.hosts,
      reverse_site_id: definition.reverse_site_id,
      revision: definition.revision,
      title: get_in(definition.document, ["info", "title"]),
      operations: length(Operations.list(definition.document)),
      updated_at: definition.updated_at
    }
  end

  defp drift_json(report) do
    %{
      side: report.side,
      revision: report.revision,
      released: report.released?,
      hosts: report.hosts,
      request_host: report.request_host,
      operations:
        Enum.map(report.operations, fn row ->
          %{
            operation: row.operation.key,
            operation_id: row.operation.operation_id,
            link: row.link.kind,
            reasons: row.link.reasons,
            chain: Enum.map(row.link.chain, &pipeline_ref/1),
            endpoint: row.link.endpoint && pipeline_ref(row.link.endpoint),
            drift: row.drift?,
            facts:
              Enum.map(row.facts, fn fact ->
                %{
                  fact: fact.fact,
                  status: fact.status,
                  definition: fact.definition,
                  pipeline: fact.pipeline,
                  note: fact.note,
                  applies_to_definition_only: fact.to_definition_only
                }
              end)
          }
        end),
      undocumented: Enum.map(report.undocumented, &pipeline_ref/1)
    }
  end

  defp pipeline_ref(pipeline), do: %{id: pipeline.id, name: pipeline.name}
end
