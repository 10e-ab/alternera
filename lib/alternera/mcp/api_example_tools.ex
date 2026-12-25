defmodule Alternera.Mcp.ApiExampleTools do
  @moduledoc """
  MCP tools for an API definition's examples (`Pipelines.ApiExample`): the
  scenarios its operations show, each a request and the responses it
  expects, named by operation and key (`ApiDefinitions.Examples` has the
  scenario format). List, read, save and delete, as the definition's
  Examples sub-tab and an example's Workbench tab do, and make one's text
  from the operation's schemas (`ApiDefinitions.ExampleGenerate`), unsaved,
  as a new example's tab starts.

  What the screens show beside a row is worked out here too
  (`ApiExamples.Listing`): `detached` (what the document no longer has of
  it), `misfits` (values that do not fit their schemas; a warning, never a
  refusal) and `gaps` (what Try could not fill in). A save goes through the
  resource's checks (`ApiExamples.Validate`).

  The tools run with `authorize?: false`, as the other admin tools do; the
  policies below hold the role.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Mcp.ApiDefinitionTools
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Pipelines.ApiDefinitions.ExampleFit
  alias Alternera.Pipelines.ApiDefinitions.ExampleGenerate
  alias Alternera.Pipelines.ApiExample
  alias Alternera.Pipelines.ApiExamples.Listing
  alias Alternera.Pipelines.YamlSource

  @definition "Definition name"
  @operation "METHOD /path"
  @key "The example's key"

  json_api do
    type "api-example"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/api-definitions/:definition/examples", :list_api_examples
      route :post, "/api-definitions/:definition/examples", :save_api_example
      route :post, "/api-definitions/:definition/examples/generate", :generate_api_example
      route :get, "/api-definitions/:definition/examples/:key", :get_api_example

      route :delete, "/api-definitions/:definition/examples/:key", :delete_api_example,
        query_params: [:operation]
    end
  end

  actions do
    action :list_api_examples, :map do
      description "List a definition's examples with misfits and gaps."

      argument :definition, :string, allow_nil?: false, description: @definition
      argument :operation, :string, description: @operation

      run fn input, context ->
        with_definition(context, "list_api_examples", input, fn definition, opts ->
          with {:ok, examples} <- examples(definition, opts) do
            examples =
              case input.arguments[:operation] do
                nil -> examples
                operation -> Enum.filter(examples, &(&1.operation == operation))
              end

            rows = Listing.describe(definition, examples)
            {:ok, %{api_examples: Enum.map(rows, &row_json/1), count: length(rows)}}
          end
        end)
      end
    end

    action :get_api_example, :map do
      description "Read one example: its YAML (source), misfits and gaps."

      argument :definition, :string, allow_nil?: false, description: @definition
      argument :operation, :string, allow_nil?: false, description: @operation
      argument :key, :string, allow_nil?: false, description: @key

      run fn input, context ->
        with_definition(context, "get_api_example", input, fn definition, opts ->
          with {:ok, example} <- example(definition, input.arguments, opts) do
            {:ok,
             definition |> Listing.row(example) |> row_json() |> Map.put(:source, example.source)}
          end
        end)
      end
    end

    action :generate_api_example, :map do
      description "An example's YAML made from the operation's schemas; not saved."

      argument :definition, :string, allow_nil?: false, description: @definition
      argument :operation, :string, allow_nil?: false, description: @operation

      run fn input, context ->
        with_definition(context, "generate_api_example", input, fn definition, _opts ->
          generate(definition, input.arguments.operation)
        end)
      end
    end

    action :save_api_example, :map do
      description """
      Create or change an example. source: YAML with summary, request (path,
      query, headers, body), responses (status, mediaType, value).
      """

      argument :definition, :string, allow_nil?: false, description: @definition
      argument :operation, :string, allow_nil?: false, description: @operation
      argument :key, :string, allow_nil?: false, description: @key

      argument :source, :string,
        allow_nil?: false,
        constraints: [trim?: false],
        description: "The scenario YAML"

      argument :expected_updated_at, :utc_datetime_usec, description: "Refused if saved since"

      run fn input, context ->
        with_definition(context, "save_api_example", input, fn definition, opts ->
          with {:ok, saved} <- save(context.tenant, definition, input.arguments, opts) do
            {:ok, definition |> Listing.row(saved) |> row_json()}
          end
        end)
      end
    end

    action :delete_api_example, :map do
      description "Delete one example of a definition's operation."

      argument :definition, :string, allow_nil?: false, description: @definition
      argument :operation, :string, allow_nil?: false, description: @operation
      argument :key, :string, allow_nil?: false, description: @key

      run fn input, context ->
        with_definition(context, "delete_api_example", input, fn definition, opts ->
          with {:ok, example} <- example(definition, input.arguments, opts) do
            case ApiExample.destroy(example, opts) do
              :ok ->
                {:ok, %{deleted: %{operation: example.operation, key: example.key}}}

              {:error, error} ->
                ErrorLog.log("delete an API example", error)
                {:error, "The example was not deleted: #{ErrorMessage.detailed(error)}"}
            end
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_api_examples, :get_api_example, :generate_api_example]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:save_api_example, :delete_api_example]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # `fun` of the definition the input names, with the options the tools
  # run under (`ApiDefinitionTools.with_definition/4` words a refusal).
  defp with_definition(context, name, input, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    opts = [actor: Map.get(context, :actor), tenant: tenant_id, authorize?: false]

    ApiDefinitionTools.with_definition(
      tenant_id,
      input.arguments.definition,
      opts,
      &fun.(&1, opts)
    )
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  defp examples(definition, opts) do
    case ApiExample.for_definition(definition.id, opts) do
      {:ok, examples} ->
        {:ok, examples}

      {:error, error} ->
        ErrorLog.log("list API examples", error)
        {:error, "Failed to list examples: #{ErrorMessage.detailed(error)}"}
    end
  end

  defp example(definition, %{operation: operation, key: key} = args, opts) do
    case find_example(definition, args, opts) do
      {:ok, nil} -> {:error, "No example #{key} of #{operation} in #{definition.name}"}
      found -> found
    end
  end

  # The example with that operation and key, nil for none.
  defp find_example(definition, %{operation: operation, key: key}, opts) do
    case ApiExample.by_key(definition.id, operation, key, opts) do
      {:ok, example} ->
        {:ok, example}

      {:error, error} ->
        ErrorLog.log("read an API example", error)
        {:error, "Failed to read the example: #{ErrorMessage.detailed(error)}"}
    end
  end

  # The scenario from the schemas, with what of it does not fit (a
  # `pattern` the made value does not follow), for the agent to change
  # and save.
  defp generate(definition, operation) do
    with %{} = compiled <- Listing.compile(definition),
         {:ok, body} <- ExampleGenerate.scenario(compiled, definition.document, operation) do
      misfits = ExampleFit.check(compiled, %{operation: operation, body: body})

      {:ok,
       %{source: YamlSource.write(body)}
       |> then(&if(misfits == [], do: &1, else: Map.put(&1, :misfits, misfits)))}
    else
      nil ->
        {:error, "#{definition.name} does not compile, so no schema can be read"}

      :error ->
        Logger.warning("MCP generate_api_example: no #{operation} in #{definition.name}")
        {:error, "No operation #{operation} in #{definition.name}"}
    end
  end

  defp save(tenant_id, definition, args, opts) do
    with {:ok, existing} <- find_example(definition, args, opts),
         :ok <- new_key(existing, args.key) do
      args |> write(tenant_id, definition, existing, opts) |> saved(definition, args)
    end
  end

  # A new example's key is one the example tab would take; a stored one
  # keeps the name it has (an imported document's may be any).
  defp new_key(nil, key) do
    if ApiExample.valid_new_key?(key) do
      :ok
    else
      Logger.warning("MCP save_api_example: key #{inspect(key)} refused")
      {:error, "The example was not saved: #{ApiExample.new_key_rule()}"}
    end
  end

  defp new_key(%ApiExample{}, _key), do: :ok

  defp write(args, _tenant_id, _definition, %ApiExample{} = example, opts) do
    ApiExample.update(
      example,
      %{source: args.source, expected_updated_at: args[:expected_updated_at]},
      opts
    )
  end

  defp write(args, tenant_id, definition, nil, opts) do
    ApiExample.create(
      %{
        tenant_id: tenant_id,
        api_definition_id: definition.id,
        operation: args.operation,
        key: args.key,
        source: args.source
      },
      opts
    )
  end

  defp saved(result, definition, args) do
    case result do
      {:ok, example} ->
        {:ok, example}

      {:error, error} ->
        Logger.warning(
          "MCP save_api_example: #{args.operation} #{args.key} of #{definition.name} " <>
            "refused: #{ErrorMessage.detailed(error)}"
        )

        {:error, "The example was not saved: #{ErrorMessage.detailed(error)}"}
    end
  end

  defp row_json(row) do
    %{
      operation: row.example.operation,
      key: row.example.key,
      summary: row.summary,
      statuses: row.statuses,
      detached: if(row.missing == [], do: nil, else: row.missing),
      misfits: if(row.misfits == [], do: nil, else: row.misfits),
      gaps: if(row.gaps == [], do: nil, else: row.gaps),
      updated_at: row.example.updated_at
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end
end
