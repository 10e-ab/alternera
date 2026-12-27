defmodule Alternera.Mcp.ApiDefinitionTools do
  @moduledoc """
  MCP tools for the tenant's API definitions (`Pipelines.ApiDefinition`):
  OpenAPI 3.1 documents whose `components.schemas` live in the schema
  registry under the definition's namespace. List, read, save, import an
  OpenAPI file, generate a document from the pipelines, infer one from the
  recorded traffic (`infer_api_definition`, as the APIs tab's From
  traffic), read the drift report and check the recorded traffic against a
  definition (`check_api_definition_traffic`, the Drift tab's Check
  traffic), list, preview and apply its fixes (`Mcp.DriftFixes`, as the
  Workbench's Fix drifts wizard does) and delete.

  The two that read recorded traffic read it as the caller
  (`ApiDefinitions.Traffic.samples/4`), within their masking access, and
  are the assistant's only where the tenant lets it read traffic
  (`Assistant.ToolScope.traffic_tools/0`).

  The tools run with `authorize?: false`, as the other admin tools do; the
  policies below hold the role. A save goes through the resource's checks
  (`ApiDefinitions.Validate`); an import through `ApiDefinitions.Import`,
  which writes the file's schemas too.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Assistant.IntakeLinks
  alias Alternera.Assistant.RequestWork
  alias Alternera.ErrorMessage
  alias Alternera.Mcp.DraftGuard
  alias Alternera.Mcp.DriftFixes
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.AddPipeline
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.BasePath
  alias Alternera.Pipelines.ApiDefinitions.Drift
  alias Alternera.Pipelines.ApiDefinitions.Generate
  alias Alternera.Pipelines.ApiDefinitions.Import
  alias Alternera.Pipelines.ApiDefinitions.Infer
  alias Alternera.Pipelines.ApiDefinitions.Operations
  alias Alternera.Pipelines.ApiDefinitions.Traffic
  alias Alternera.Pipelines.ApiDefinitions.TrafficDrift
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.ApiExample
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Semver
  alias Alternera.Pipelines.YamlSource

  @hosts_description "Exact hosts or *.suffix patterns serving the API; these or reverse_site_id, not both"
  @site_description "The id of a reverse site whose hostnames the API follows; this or hosts, not both"
  @base_path_description "The path the document's paths come after, as OpenAPI's servers url " <>
                           "(/v1: the document's /orders is a request to /v1/orders); only " <>
                           "pipelines under it belong to the API. An empty text clears it"

  json_api do
    type "api-definition-operation"

    routes do
      base "/tenants/:tenant_id"
      route :post, "/api-definitions/save", :save_api_definition
      route :post, "/api-definitions/import", :import_api_definition
      route :post, "/api-definitions/generate", :generate_api_definition
      route :post, "/api-definitions/infer", :infer_api_definition
      route :get, "/api-definitions/:name/document", :get_api_definition
      route :get, "/api-definitions/:name/traffic-check", :check_api_definition_traffic
      route :get, "/api-definitions/:name/drift", :get_api_definition_drift
      route :post, "/api-definitions/:name/pipelines", :add_pipeline_to_api_definition
      route :get, "/api-definitions/:name/drift-fixes", :get_api_definition_drift_fixes
      route :post, "/api-definitions/:name/drift-fixes/check", :check_api_definition_drift_fixes
      route :post, "/api-definitions/:name/drift-fixes/apply", :apply_api_definition_drift_fixes
      route :get, "/api-definitions/:name/releases", :list_api_definition_releases
      route :post, "/api-definitions/:name/releases", :release_api_definition

      route :post,
            "/api-definitions/:name/releases/:version/activate",
            :make_api_definition_version_active
    end
  end

  actions do
    action :list_api_definitions, :map do
      description """
      List the tenant's API definitions: name, description, labels,
      namespace, hosts or reverse site, base path, revision, releases (the
      released versions, the most recently released first, which is not
      always the highest; empty when none is), active_version
      (the release chosen as Active; nil when none is chosen, even if there
      are releases) and live_version (what live traffic reads now). Documents
      are left out; get_api_definition reads one, with its title and
      operation count.
      """

      run fn _input, context ->
        with_context(context, "list_api_definitions", fn tenant_id, opts ->
          case list(tenant_id, opts) do
            {:ok, definitions} ->
              live = live_versions(tenant_id)
              releases = release_versions(tenant_id)

              {:ok,
               %{
                 api_definitions:
                   Enum.map(
                     definitions,
                     &(&1 |> row() |> with_live(live) |> with_releases(releases))
                   ),
                 count: length(definitions)
               }}

            {:error, error} ->
              {:error, "Failed to list API definitions: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :get_api_definition, :map do
      description """
      Read one API definition by name with its document as YAML text (source),
      comments and key order as written, and its examples' keys by operation
      (get_api_example reads one). The stored document refers to its
      schemas as $ref: registry:<namespace>/<Name>; whole: true writes their
      texts back into components.schemas, the form an OpenAPI tool reads.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :whole, :boolean,
        default: false,
        description: "Write the registry schemas into components.schemas (default false)"

      run fn input, context ->
        with_context(context, "get_api_definition", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            case source(definition, input.arguments.whole) do
              {:ok, {source, missing}} ->
                {:ok,
                 definition
                 |> summary()
                 |> with_live(live_versions(tenant_id))
                 |> Map.merge(%{
                   source: source,
                   missing_schemas: missing,
                   examples: example_keys(definition, opts)
                 })}

              :error ->
                {:error, "The registry schemas could not be read"}
            end
          end)
        end)
      end
    end

    action :save_api_definition, :map do
      description """
      Create an API definition, or change the one with that name. The
      document is OpenAPI 3.1 as YAML text, kept as written (JSON is kept as
      YAML); import_api_definition converts a 3.0 file and moves its
      components.schemas into the registry. Its schemas are registry
      references ($ref: registry:<name>) to stored schemas. Pass a document
      you wrote through format_yaml first.
      A change makes a new revision, live after a release under release control.
      access_check: requests must be documented operations whose scopes the
      client holds.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :namespace, :string,
        description:
          "The registry namespace its schemas live under (shop, shop/orders); required for a new definition"

      argument :source, :string,
        constraints: [trim?: false],
        description: "The OpenAPI 3.1 document as YAML (or JSON); required for a new definition"

      argument :hosts, {:array, :string}, description: @hosts_description
      argument :reverse_site_id, :uuid, description: @site_description

      argument :base_path, :string,
        constraints: [allow_empty?: true, trim?: false],
        description: @base_path_description

      argument :description, :string, description: "A note for the tenant"

      argument :labels, :map,
        description: "Key-value labels (text keys and values); left out keeps them as they are"

      argument :access_check, :boolean, description: "Check access"

      argument :scope_holders, :map, description: "scope => {groups, clients}"

      run fn input, context ->
        with_context(context, "save_api_definition", fn tenant_id, opts ->
          args = input.arguments

          case get(tenant_id, args.name, opts) do
            {:ok, nil} ->
              create(tenant_id, args, opts)

            {:ok, definition} ->
              with :ok <- no_open_draft(tenant_id, definition, opts),
                   do: update(definition, args, opts)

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
      the namespace: created, or updated when they differ, each saved as its
      part of the file's text. written_without_comments names the parts that
      could not be cut as they were (shared anchors, flow style, converted
      3.0 schemas) and were written fresh. A schema under the namespace that
      the file no longer has is kept and listed in schemas_no_longer_in_file,
      to delete by hand. All of it is rolled back if anything is refused.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :text, :string,
        allow_nil?: false,
        constraints: [trim?: false],
        description: "The OpenAPI file's text"

      argument :namespace, :string,
        description: "The registry namespace for its schemas; required for a new definition"

      argument :hosts, {:array, :string}, description: @hosts_description <> " (new definition)"
      argument :reverse_site_id, :uuid, description: @site_description <> " (new definition)"

      argument :base_path, :string,
        description:
          @base_path_description <>
            " (new definition; left out, the path the file's servers agree on)"

      run fn input, context ->
        with_context(context, "import_api_definition", fn tenant_id, opts ->
          args = input.arguments

          target =
            case get(tenant_id, args.name, opts) do
              {:ok, nil} ->
                {:ok,
                 {:new,
                  args
                  |> Map.take([:name, :namespace, :hosts, :reverse_site_id, :base_path])
                  |> Map.reject(fn {_key, value} -> is_nil(value) end)
                  |> Map.put(:tenant_id, tenant_id)}}

              {:ok, definition} ->
                with :ok <- no_open_draft(tenant_id, definition, opts),
                     do: {:ok, {:existing, definition}}

              {:error, error} ->
                {:error, error}
            end

          with {:ok, target} <- target,
               {:ok, result} <- Import.run(tenant_id, opts[:actor], args.text, target) do
            with {:new, _attrs} <- target,
                 do:
                   IntakeLinks.link_created(
                     opts[:actor],
                     :api_definition,
                     result.definition.id
                   )

            {:ok,
             %{
               api_definition: summary(result.definition),
               openapi_version: if(result.version == :v30, do: "3.0", else: "3.1"),
               schemas_created: result.created,
               schemas_updated: result.updated,
               schemas_unchanged: result.unchanged,
               schemas_no_longer_in_file: result.dropped,
               examples_created: result.examples.created,
               examples_updated: result.examples.updated,
               examples_unchanged: result.examples.unchanged,
               examples_no_longer_in_file: result.examples.dropped,
               examples_left_out: result.example_notes,
               written_without_comments: result.rewritten
             }}
          else
            {:error, messages} when is_list(messages) ->
              Logger.warning("MCP import_api_definition refused: #{inspect(messages)}")
              {:error, "Import refused: " <> Enum.join(messages, " ")}

            # `DraftGuard` worded (and logged) it.
            {:error, "editing_session_open" <> _ = message} ->
              {:error, message}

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
      method condition and a path template or exact path, its schemas from its
      Validate JSON steps, as YAML text (source). Nothing is saved;
      save_api_definition saves the result. skipped lists the pipelines left
      out and why.
      """

      argument :title, :string, allow_nil?: false, description: "The document's info.title"
      argument :hosts, {:array, :string}, description: @hosts_description
      argument :reverse_site_id, :uuid, description: @site_description

      argument :base_path, :string,
        description:
          "Only pipelines under this path, their paths written after it (/v1: the pipeline " <>
            "/v1/orders is the document's /orders); save it as the definition's base_path"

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
            base_path = BasePath.normalize(args[:base_path])

            {document, skipped} =
              Generate.document(args.title, hosts, pipelines, tenant_id, base_path)

            {:ok,
             %{
               source: YamlSource.write(document),
               skipped: skipped,
               hosts: hosts,
               base_path: base_path
             }}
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

    action :infer_api_definition, :map do
      description """
      Infer an OpenAPI 3.1 document (YAML source) from the last 7 days of
      requests recorded to some hosts: operations, path parameters, query
      names, statuses, JSON body schemas (no values). Nothing is saved;
      import_api_definition saves it with its schemas.
      """

      argument :title, :string, allow_nil?: false, description: "The document's info.title"
      argument :hosts, {:array, :string}, description: @hosts_description
      argument :reverse_site_id, :uuid, description: @site_description

      argument :base_path, :string,
        description: "Only requests under this path, written after it (save as base_path)"

      run fn input, context ->
        with_context(context, "infer_api_definition", fn tenant_id, opts ->
          args = input.arguments

          stub = %{
            tenant_id: tenant_id,
            hosts: args[:hosts] || [],
            reverse_site_id: args[:reverse_site_id]
          }

          base_path = BasePath.normalize(args[:base_path])

          with {:ok, [_ | _] = hosts} <- ApiDefinitions.hosts(stub),
               {:ok, samples} <- Traffic.samples(tenant_id, hosts, opts[:actor]) do
            {document, summary} = Infer.document(args.title, samples, base_path)

            {:ok,
             %{
               source: YamlSource.write(document),
               summary: summary,
               hosts: hosts,
               base_path: base_path,
               window_days: Traffic.window_days()
             }}
          else
            {:ok, []} ->
              {:error, "Give hosts or a reverse_site_id with hostnames"}

            :error ->
              Logger.warning("MCP infer_api_definition: the site's hosts unreadable")
              {:error, "The hosts of the site could not be read"}

            # `Traffic.samples/4` logged it.
            {:error, message} ->
              {:error, message}
          end
        end)
      end
    end

    action :check_api_definition_traffic, :map do
      description """
      Check the last 7 days of requests recorded to an API definition's
      hosts against its document: per operation, unlisted statuses and
      refused bodies with their exchange ids and errors; requests no
      operation matches; operations no request reached. Read-only.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :side, :string,
        default: "saved",
        description: "'saved' checks the stored document; 'live' the released one"

      run fn input, context ->
        with_context(context, "check_api_definition_traffic", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            side = if input.arguments.side == "live", do: :live, else: :saved

            case TrafficDrift.report(definition, opts[:actor], side: side) do
              {:ok, report} ->
                {:ok, traffic_json(report)}

              # `TrafficDrift.report/3` logged it.
              {:error, message} ->
                {:error, message}
            end
          end)
        end)
      end
    end

    action :get_api_definition_drift, :map do
      description """
      The drift report of an API definition: per operation, the pipelines that
      handle it (the matcher on a made-up request), whether the link is
      one_to_one, covered or not_implemented, and its facts (path parameters,
      request body, responses, name, summary, scopes, answers: the statuses,
      content types and literal bodies the chain's Respond and Fail steps can
      answer with, parameters: the query parameters and request headers its
      steps read; for those two only what the chain does and the definition
      does not state is drift, and the note says which step, one line per
      finding): same names those both
      sides state alike, facts holds the others (differs, definition_only,
      pipeline_only, or same with a note) with both values. undocumented lists
      the pipelines under its hosts that no operation reaches, each with
      addable: true, or the reason add_pipeline_to_api_definition would refuse
      it (saved side only). Read-only.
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

    action :add_pipeline_to_api_definition, :map do
      description """
      Add a pipeline's operations to an API definition's document and save
      it: an operation per OpenAPI method of its method condition that the
      document lacks, at its template path without the base path, with its
      name, description, path parameters and the bodies its Validate JSON
      steps check, as generate_api_definition writes them. The rest of the
      document stays as written. Refused, with the reason, for a pipeline
      that is private, not under the definition's hosts or base path, has
      no template or method condition, or whose operations are all there.
      get_api_definition_drift lists the candidates as undocumented, with
      addable saying which can be added.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :pipeline_id, :uuid,
        allow_nil?: false,
        description: "The saved pipeline whose operations to add"

      run fn input, context ->
        with_context(context, "add_pipeline_to_api_definition", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            with :ok <- no_open_draft(tenant_id, definition, opts),
                 do: add_pipeline(definition, input.arguments.pipeline_id, opts)
          end)
        end)
      end
    end

    action :get_api_definition_drift_fixes, :map do
      description """
      The fixes for an API definition's drift (saved side): per drifting
      fact, options that change the definition or the pipeline, each with
      an id; suggested is the side to prefer, reason why a fact has none.
      Read-only.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      run fn input, context ->
        with_context(context, "get_api_definition_drift_fixes", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            case DriftFixes.suggest(definition) do
              {:ok, _report, items} ->
                {:ok, %{fixes: Enum.map(items, &fix_json/1)}}

              {:error, message} ->
                Logger.warning("MCP drift fixes of #{definition.name}: #{message}")
                {:error, message}
            end
          end)
        end)
      end
    end

    action :check_api_definition_drift_fixes, :map do
      description """
      Preview drift fixes by id, saving nothing: applied and skipped ids,
      the document's changed lines, and the pipelines as
      check_pipeline_changes shows them.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :fix_ids, {:array, :string},
        allow_nil?: false,
        description: "Option ids, one per fact"

      run fn input, context ->
        with_context(context, "check_api_definition_drift_fixes", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            case DriftFixes.check(definition, input.arguments.fix_ids, fix_context(opts)) do
              {:ok, checked} ->
                {:ok,
                 %{
                   applied: checked.plan.applied,
                   skipped: checked.plan.skipped,
                   definition: checked.definition && %{diff: checked.definition.diff},
                   pipelines: checked.pipelines
                 }}

              # `DriftFixes.check/3` logged it.
              {:error, message} ->
                {:error, message}
            end
          end)
        end)
      end
    end

    action :apply_api_definition_drift_fixes, :map do
      description """
      Save drift fixes by id: the document and the pipelines in one
      transaction; a fix no longer offered is skipped. Refused when a
      test fails or a pipeline has unsaved edits open, unless allowed.
      """

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :fix_ids, {:array, :string},
        allow_nil?: false,
        description: "Option ids, one per fact"

      argument :allow_failing_tests, :boolean,
        default: false,
        description: "Save although a test fails"

      argument :force, :boolean,
        default: false,
        description: "Save although a pipeline has unsaved edits open"

      argument :pipeline_itself, :boolean, description: RequestWork.itself_argument()

      run fn input, context ->
        with_context(context, "apply_api_definition_drift_fixes", fn tenant_id, opts ->
          with :ok <-
                 RequestWork.check(:apply_api_definition_drift_fixes, input.arguments, context) do
            with_definition(tenant_id, input.arguments.name, opts, fn definition ->
              apply_fixes(definition, input.arguments, opts)
            end)
          end
        end)
      end
    end

    action :list_api_definition_releases, :map do
      description "An API definition's releases, highest first: version, revision, dependencies taken, schema count, notes. changed_since_newest says whether a release made now would differ from the highest one (its schemas and dependencies included, which the revision does not cover), changes how; null when there is none or a release now would be refused (release_refused)."

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      run fn input, context ->
        with_context(context, "list_api_definition_releases", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            case Versions.list_for_definition(tenant_id, definition.id, opts[:actor]) do
              {:ok, releases} ->
                {:ok,
                 Map.merge(
                   %{
                     name: definition.name,
                     revision: definition.revision,
                     active_version: definition.active_version,
                     releases: Enum.map(releases, &release_row/1)
                   },
                   changes_since_newest(tenant_id, definition, releases)
                 )}

              {:error, error} ->
                {:error, "Failed to list the releases: #{ErrorMessage.detailed(error)}"}
            end
          end)
        end)
      end
    end

    action :release_api_definition, :map do
      description "Release an API definition as stored under a new MAJOR.MINOR.PATCH (default the next minor). Other namespaces' schemas come from the releases its document lists under x-alternera-dependencies."

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :version, :string, description: "MAJOR.MINOR.PATCH"
      argument :notes, :string, description: "What changed"

      run fn input, context ->
        with_context(context, "release_api_definition", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            release(tenant_id, definition, input.arguments, opts)
          end)
        end)
      end
    end

    action :make_api_definition_version_active, :map do
      description "Make one of an API definition's releases its Active version, which steps naming the API read: live at once without release control, else from the next pipeline release."

      argument :name, :string, allow_nil?: false, description: "The definition's name"

      argument :version, :string,
        allow_nil?: false,
        description: "An exact release, MAJOR.MINOR.PATCH"

      run fn input, context ->
        with_context(context, "make_api_definition_version_active", fn tenant_id, opts ->
          with_definition(tenant_id, input.arguments.name, opts, fn definition ->
            make_active(tenant_id, definition, input.arguments.version, opts)
          end)
        end)
      end
    end

    action :delete_api_definition, :map do
      description "Delete an API definition and the registry schemas under its namespace with it; refused while a step names the definition, or while a pipeline, another definition or a schema elsewhere uses one of its schemas."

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
             :infer_api_definition,
             :get_api_definition_drift,
             :check_api_definition_traffic,
             :get_api_definition_drift_fixes,
             :check_api_definition_drift_fixes,
             :list_api_definition_releases
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :save_api_definition,
             :import_api_definition,
             :add_pipeline_to_api_definition,
             :apply_api_definition_drift_fixes,
             :release_api_definition,
             :make_api_definition_version_active,
             :delete_api_definition
           ]) do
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

  defp add_pipeline(definition, pipeline_id, opts) do
    with {:ok, pipeline} <- Ash.get(Pipeline, pipeline_id, opts),
         {:ok, text, added} <- AddPipeline.source(definition, pipeline, definition.source),
         {:ok, saved} <- ApiDefinition.update(definition, %{source: text}, opts) do
      {:ok, saved |> summary() |> Map.put(:added, added)}
    else
      {:error, message} when is_binary(message) ->
        Logger.warning(
          "MCP add_pipeline_to_api_definition: #{pipeline_id} not added to " <>
            "#{definition.name}: #{message}"
        )

        {:error, "The pipeline was not added: #{message}"}

      {:error, error} ->
        ErrorLog.log("add a pipeline to an API definition", error)
        {:error, "The pipeline was not added: #{ErrorMessage.detailed(error)}"}
    end
  end

  defp fix_context(opts), do: %{tenant: opts[:tenant], actor: opts[:actor]}

  defp apply_fixes(definition, args, opts) do
    save_opts = [allow_failing_tests: args.allow_failing_tests, force: args.force]

    # `DriftFixes.save/4` logged a refusal.
    with {:ok, saved} <- DriftFixes.save(definition, args.fix_ids, fix_context(opts), save_opts) do
      {:ok,
       %{
         applied: saved.applied,
         skipped: saved.skipped,
         api_definition: saved.definition && summary(saved.definition),
         pipelines: saved.pipelines
       }}
    end
  end

  defp fix_json(item) do
    %{
      operation: item.operation,
      fact: item.fact,
      label: item.label,
      suggested: item.suggested,
      reason: item.reason,
      options:
        Enum.map(item.options, fn option ->
          %{
            id: option.id,
            side: option.side,
            title: option.title,
            detail: option.detail,
            # What applying it leaves to be done by hand.
            manual: if(option.manual == [], do: nil, else: option.manual),
            pipeline: option.pipeline && pipeline_ref(option.pipeline)
          }
          |> Map.reject(fn {_key, value} -> is_nil(value) end)
        end)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp release(tenant_id, definition, args, opts) do
    version =
      case args[:version] do
        version when is_binary(version) and version != "" ->
          {:ok, version}

        _none ->
          case Versions.list_for_definition(tenant_id, definition.id, opts[:actor]) do
            {:ok, releases} -> {:ok, Semver.next(Enum.map(releases, & &1.version), :minor)}
            {:error, error} -> {:error, "Failed to read the releases: #{inspect(error)}"}
          end
      end

    with {:ok, version} <- version,
         {:ok, release} <-
           Versions.release(tenant_id, definition.id, version,
             notes: args[:notes],
             actor: opts[:actor]
           ) do
      {:ok, release_row(release)}
    else
      {:error, message} when is_binary(message) ->
        Logger.warning("MCP release_api_definition: #{definition.name} not released: #{message}")

        {:error, "Not released: #{message}"}
    end
  end

  defp make_active(tenant_id, definition, version, opts) do
    case ApiDefinition.make_active(definition, String.trim(version), opts) do
      {:ok, saved} ->
        {:ok,
         %{
           name: saved.name,
           active_version: saved.active_version,
           live_version: Map.get(live_versions(tenant_id) || %{}, saved.id)
         }}

      {:error, error} ->
        Logger.warning(
          "MCP make_api_definition_version_active: #{definition.name} not changed: " <>
            inspect(error)
        )

        {:error, "The Active version was not changed: #{ErrorMessage.detailed(error)}"}
    end
  end

  # What live traffic reads now, definition id => version
  # (`ApiVersions.live/1`); nil when it cannot be read (logged there) or
  # reads none.
  defp live_versions(tenant_id) do
    case ApiVersions.live(tenant_id) do
      {:ok, versions} -> versions || %{}
      :error -> nil
    end
  end

  # The released versions of each definition, the most recently released
  # first (`Versions.index/1`'s order); nil when the
  # releases cannot be read (logged in `Versions.index/1`), and the rows
  # then go without the key rather than claim that none exists.
  defp release_versions(tenant_id) do
    case Versions.index(tenant_id) do
      {:ok, entries} -> Enum.group_by(entries, & &1.api_definition_id, & &1.version)
      :error -> nil
    end
  end

  defp with_releases(row, nil), do: row
  defp with_releases(row, releases), do: Map.put(row, :releases, Map.get(releases, row.id, []))

  defp with_live(row, nil), do: row
  defp with_live(row, live), do: Map.put(row, :live_version, Map.get(live, row.id))

  # Whether a release made now would differ from the highest one: the
  # definition's revision alone misses a schema of its namespace changed in
  # the registry and a dependency's new release (`Versions.changes_since/2`).
  defp changes_since_newest(_tenant_id, _definition, []),
    do: %{changed_since_newest: nil, changes: []}

  defp changes_since_newest(tenant_id, definition, [newest | _older]) do
    case Versions.contents(tenant_id, definition) do
      {:ok, attrs} ->
        changes = Enum.map(Versions.changes_since(newest, attrs), &Versions.describe_change/1)
        %{changed_since_newest: changes != [], changes: changes}

      {:error, message} ->
        Logger.warning(
          "MCP list_api_definition_releases: #{definition.name} could not be released as it " <>
            "stands: #{message}"
        )

        %{changed_since_newest: nil, changes: [], release_refused: message}
    end
  end

  defp release_row(release) do
    %{
      version: release.version,
      revision: release.revision,
      dependencies: release.dependencies,
      schemas: map_size(release.schemas),
      notes: release.notes,
      imported: release.imported,
      released_at: release.inserted_at
    }
  end

  # The traffic check as JSON: a status's count and examples as maps.
  defp traffic_json(report) do
    %{
      report
      | operations:
          Enum.map(report.operations, fn operation ->
            examples = Map.get(operation, :status_examples, %{})

            operation
            |> Map.delete(:status_examples)
            |> Map.put(
              :statuses,
              Enum.map(operation.statuses, fn {status, count} ->
                %{
                  status: status,
                  count: count,
                  exchanges: Enum.map(Map.get(examples, status, []), & &1.id)
                }
              end)
            )
          end)
    }
  end

  # A write while someone has the definition's draft open would leave it on
  # a stale base (`Mcp.DraftGuard`): refused, the draft named, unless the
  # only one in it is the caller's own user with nothing unsaved.
  defp no_open_draft(tenant_id, definition, opts),
    do:
      DraftGuard.check(tenant_id, :api_definition, to_string(definition.id), false, opts[:actor])

  # The definition's examples (`ApiExample`) as operation => keys; they
  # live beside the document, not in it.
  defp example_keys(definition, opts) do
    case ApiExample.for_definition(definition.id, opts) do
      {:ok, examples} ->
        Enum.group_by(examples, & &1.operation, & &1.key)

      {:error, error} ->
        ErrorLog.log("read the API examples of #{definition.name}", error)
        nil
    end
  end

  @doc false
  # `fun` of the definition named `name`, or the refusal in words; shared
  # with `Mcp.ApiExampleTools`.
  def with_definition(tenant_id, name, opts, fun) do
    case get(tenant_id, name, opts) do
      {:ok, nil} ->
        {:error, "No API definition named #{name}"}

      {:ok, definition} ->
        fun.(definition)

      {:error, error} ->
        {:error, "Failed to read API definition: #{ErrorMessage.detailed(error)}"}
    end
  end

  # The list leaves the document, its YAML text and the pinned schema
  # revisions unread: get_api_definition reads them.
  @listed ~w(id tenant_id name description labels namespace hosts reverse_site_id base_path
             access_check scope_holders revision active_version updated_at)a

  defp list(tenant_id, opts) do
    query = Ash.Query.select(ApiDefinition, @listed)

    case ApiDefinition.list_for_tenant(tenant_id, Keyword.put(opts, :query, query)) do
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

  defp source(definition, false), do: {:ok, {definition.source, []}}
  defp source(definition, true), do: ApiDefinitions.whole_source(definition)

  defp create(tenant_id, args, opts) do
    attrs =
      args
      |> Map.take([
        :name,
        :namespace,
        :source,
        :hosts,
        :reverse_site_id,
        :base_path,
        :description,
        :labels,
        :access_check,
        :scope_holders
      ])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put(:tenant_id, tenant_id)

    case ApiDefinition.create(attrs, opts) do
      {:ok, definition} ->
        IntakeLinks.link_created(opts[:actor], :api_definition, definition.id)
        {:ok, definition |> summary() |> Map.put(:created, true)}

      {:error, error} ->
        ErrorLog.log("create API definition", error)
        {:error, "Failed to create API definition: #{ErrorMessage.detailed(error)}"}
    end
  end

  defp update(definition, args, opts) do
    attrs =
      args
      |> Map.take([
        :namespace,
        :source,
        :hosts,
        :reverse_site_id,
        :base_path,
        :description,
        :labels,
        :access_check,
        :scope_holders
      ])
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

  # A listed definition, read without its document (`@listed`).
  defp row(definition) do
    %{
      # list_api_definition_versions takes it.
      id: definition.id,
      name: definition.name,
      description: definition.description,
      labels: definition.labels,
      namespace: definition.namespace,
      hosts: definition.hosts,
      reverse_site_id: definition.reverse_site_id,
      base_path: definition.base_path,
      access_check: definition.access_check,
      scope_holders: definition.scope_holders,
      revision: definition.revision,
      active_version: definition.active_version,
      updated_at: definition.updated_at
    }
  end

  defp summary(definition) do
    definition
    |> row()
    |> Map.merge(%{
      title: get_in(definition.document, ["info", "title"]),
      operations: length(Operations.list(definition.document))
    })
  end

  defp drift_json(report) do
    %{
      side: report.side,
      revision: report.revision,
      released: report.released?,
      hosts: report.hosts,
      base_path: report.base_path,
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
            same: for(fact <- row.facts, plain_same?(fact), do: fact.fact),
            facts: for(fact <- row.facts, not plain_same?(fact), do: fact_json(fact))
          }
        end),
      undocumented:
        Enum.map(report.undocumented, fn pipeline ->
          pipeline
          |> pipeline_ref()
          |> Map.put(:addable, addable_json(Map.get(report.addable, pipeline.id)))
        end)
    }
  end

  # A fact both sides state alike is named in `same` alone: its values
  # would repeat what get_api_definition already shows.
  defp plain_same?(fact), do: fact.status == :same and fact.note in [nil, ""]

  defp fact_json(fact) do
    %{
      fact: fact.fact,
      status: fact.status,
      definition: fact.definition,
      pipeline: fact.pipeline,
      note: fact.note,
      applies_to_definition_only: fact.to_definition_only
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp addable_json(:ok), do: true
  defp addable_json({:skip, reason}), do: reason
  defp addable_json(nil), do: nil

  defp pipeline_ref(pipeline), do: %{id: pipeline.id, name: pipeline.name}
end
