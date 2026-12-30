defmodule AlterneraWeb.PipelinesLive.ApiDefinitionsTab do
  @moduledoc """
  The APIs tab of the Pipelines page (`/pipelines?pipelines_tab=apis`): the
  tenant's API definitions (`Alternera.Pipelines.ApiDefinition`),
  OpenAPI 3.1 documents for the APIs it runs through the proxy, each with
  the hosts it covers (a reverse site's, or a typed list) and the namespace
  its schemas live under in the registry.

  A table lists the definitions as the Tests table lists tests
  (`<.alternera_expandable_table>`), in five columns:

    * **Name**, which takes the free width: the name (a Library badge
      beside it for a definition with no operation and no hosts,
      `ApiDefinitionForm.schemas_only?/1`), its namespace and description,
      a line of counts ("4 operations · 3 examples · 2 schemas": the
      document's operations, `ApiDefinition.example_count`, and the
      registry schemas directly under its namespace,
      `ApiDefinitions.namespace_of/1`, from one read of the tenant's schema
      names, plus the document's own `components.schemas`
      (`ApiDefinitionForm.component_schema_names/1`); a library says only
      its schemas), and its labels;
    * **Hosts**, from the `lg` width up: the site's name, or the list, and
      the base path ("schemas only" for a library); below it they are a
      line of the Name cell;
    * **Drift**: a pill in words, "Drift in 2 of 4" (orange) or "In step"
      (sky), the colours of the editor's Drift sub-tab
      (`PipelinesLive.ApiDefinitionComponents`); "-" for a library, "…"
      until it is read and "?" when it could not be;
    * **Version**, from the `md` width up: the highest released version
      and the revision, or the revision alone before a release, and under
      them its Draft, Active and Live versions, one per line
      (`ApiVersions.overview/1`): Draft changed since the Active version,
      the same as it, or `—` without one; Active (`none` without one);
      Live (`—` when live traffic reads no release); and under release
      control, while the Active version is not the Live one, that it goes
      live with the next pipeline release;
    * **Updated**, on a wide window only.

  The list never waits for the last two: once it is read, one task
  (`:api_versions`) reads the versions, another (`:releases`) the
  tenant's releases in one query
  (`newest_releases/3`: the fields the list shows, not the pinned
  documents) and another (`:drifts`) makes the drift report
  (`ApiDefinitions.Drift.report/2`, the saved side, kept as
  `drift_summary/1`: the counts and each operation's row) of each
  definition whose held one is not fresh
  (`PipelinesLive.ApiDefinitionDrifts`, which has the rule): the list
  read again after an example was saved or moved makes no report. The
  old values show until the new ones arrive.

  A pipeline written in the tenant reaches the tab from the page
  (`pipelines_changed: true`, only while the tab is shown): every drift
  is read again, once, half a second after the first of a burst
  (`drift_refresh`), the definitions list as it is. A schema written
  makes them all stale too (`reload: true, drift: :stale`). The opened
  rows' drift facts are the list's, and follow.

  Name and Updated sort (`sort`, by name on ties); a row's Edit pencil opens
  the editor. **A click on the row opens the definition to read**
  (`toggle_expand`, `expanded_ids`); the editor is only for changing it.
  The opened row (`PipelinesLive.ApiDefinitionDetails`) is the same for
  everyone who may read the definition and writes nothing:

    * the namespace, what it depends on (`Versions.dependencies/1`) and its
      newest release, with Edit, History and Delete beside them;
    * its **operations**, one line each: method, path, summary and
      whether it drifts ("Not implemented" when no
      pipeline answers it). A line unfolds in place (`toggle_api_operation`,
      `open_operations`): its summary and description, its examples (one is named
      in plain text; two to four are a segmented control and more a
      select, `select_example`, `selected_examples`, the first when none
      is picked) with the picked example's request
      (`ExampleRequest.build/3`: method, path, headers, body) beside the
      responses it expects, its fit in words (`example_fit/1`) and
      Open (its editor) and Try (the Replay tab, as the
      editor's Try), and the drift facts that differ (`fact_table/1`);
    * the examples of operations the document no longer has;
    * the **schemas** it owns, each opening its tab in the Workbench.

  A row's examples are read when it is opened (`{:details, id}`, a task
  per row: `ApiExamples.Listing.list/3`, which compiles the document), and
  its drift report with them when the one held is not fresh (not read
  yet, or failed: opening the row tries again). A result for a row closed
  meanwhile is dropped. A read that fails is logged and that part says it
  could not be read.

  The
  schemas that no definition owns (a name stored before names took a
  namespace, or a namespace without a definition) are listed below the
  table, each opening its tab in the Workbench (`Workbench.SchemaItem`). A
  schema written anywhere reaches the page (`SchemaRegistry.saved/1`),
  which hands it here as `reload: true` too. Writers get four ways to add one, all
  in one dialog that shares the settings fields
  (`PipelinesLive.ApiDefinitionForm.fields/1`: name, namespace,
  description, a site or a host list):

    * **New**, a menu of **API** and **Schema library**, both the same
      dialog with an API | Schema library control at its top: an empty
      OpenAPI 3.1 document titled with the name. A schema library
      (`library?`) has no hosts, no site and no base path: their fields
      are hidden, and what they held before a switch is not saved. Its
      Workbench tab opens on the Schemas sub-tab, as for any definition
      without operations;
    * **Import**: an uploaded OpenAPI 3.0 or 3.1 file, JSON or YAML
      (`ApiDefinitions.Import.run/4`), whose `components.schemas` become
      registry schemas under the namespace; what the import did (schemas
      created, updated, unchanged, and those under the namespace no longer
      in the file, kept) shows above the table;
    * **Generate**: a document written from the stored pipelines under the
      hosts (`ApiDefinitions.Generate.document/6` over
      `Releases.served(tenant_id, :saved)`), titled with the dialog's
      Title (the name when blank); the pipelines it skipped are listed
      above the table with the reason. Opened from a pipeline's API
      section (`generate_host` and `generate_pipeline`), it writes only
      that pipeline unless switched to every pipeline under the hosts, and
      its base path starts as `BasePath.suggest/1` of the pipeline's path;
    * **From traffic**: a document inferred from the requests recorded to
      the hosts (`ApiDefinitions.Infer.document/3` over
      `ApiDefinitions.Traffic.samples/4`, read as the user, within their
      masking access). The definition is created with an empty document
      and its editor opens with the inferred text as an unsaved change
      (`{:inferred, text, summary}` to the tab): the user reviews it, and
      Save writes it as a re-import does, its schemas into the registry.
      The read and the inference run in a task (`:infer_traffic`), the
      dialog's button saying Inferring…, and the definition is created when
      it is done. With no request recorded,
      nothing is created and the dialog says why.

  In every create dialog the namespace follows the name
  (`ApiDefinitionForm.suggest_namespace/2`: "Orders API" is `orders`)
  until the user types a namespace of their own (`namespace_edited?`).

  A new definition opens in its editor
  (`Workbench.ApiDefinitionItem`), and every row has Edit, which opens it
  there too, and, with version history licensed, History
  (`Workbench.ApiDefinitionHistoryItem`, for readers too). The editor is
  the Workbench's only.

  Delete asks first. A write anywhere (the Workbench, the MCP tools, an
  import) broadcasts on `ApiDefinitions.topic/1`; the page hands it here
  as `reload: true`.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access` (`PipelineWriteAccess.check/2`): writing a definition
  needs a tenant admin, as writing a pipeline does. Every write is checked
  again here, carries the user as the actor for the resource's policies,
  and logs its failure.
  """
  use AlterneraWeb, :live_component

  require Logger
  require Ash.Query

  import AlterneraWeb.AlterneraEmptyState
  import AlterneraWeb.Components.QuickFilters, only: [quick_filter_empty: 1]
  import AlterneraWeb.PipelinesLive.ApiDefinitionComponents

  alias Alternera.Accounts.MemberName
  alias Alternera.Accounts.User
  alias Alternera.Pipelines.ApiDefinitionRelease
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.BasePath
  alias Alternera.Pipelines.ApiDefinitions.Contract
  alias Alternera.Pipelines.ApiDefinitions.Drift
  alias Alternera.Pipelines.ApiDefinitions.Generate
  alias Alternera.Pipelines.ApiDefinitions.Import
  alias Alternera.Pipelines.ApiDefinitions.Infer
  alias Alternera.Pipelines.ApiDefinitions.Traffic
  alias Alternera.Pipelines.ApiExamples.Listing
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.Semver
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Pipelines.YamlSource
  alias AlterneraWeb.NotificationHelpers
  alias AlterneraWeb.PipelinesLive.ApiDefinitionDetails
  alias AlterneraWeb.PipelinesLive.ApiDefinitionDrifts
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.SchemaItem

  @log "[PipelinesLive.ApiDefinitionsTab]"

  # How long after a pipeline write the drift is read again: a burst (an
  # import writes hundreds) is read once, as the definition's editor does.
  @drift_refresh_ms 500

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, :unset)
     |> assign(:definitions, [])
     # The table's sort and its opened rows (as the Tests table's).
     |> assign(:sort_field, :name)
     |> assign(:sort_direction, :asc)
     |> assign(:expanded_ids, MapSet.new())
     |> assign(:schemas_by_namespace, %{})
     |> assign(:example_counts, %{})
     # What the `:drifts` and `:releases` tasks bring after the list: each
     # definition's drift (`drift/1`, held with what it was read on) and
     # newest release (`newest_releases/3`), by its id; a definition with
     # no entry is still being read.
     |> assign(:drifts, ApiDefinitionDrifts.new())
     |> assign(:releases, %{})
     # `:scheduled` while a drift read waits for a burst of pipeline
     # writes to end (`schedule_drift_refresh/1`).
     |> assign(:drift_refresh, nil)
     # An opened row's examples, by definition id (`{:details, id}`).
     |> assign(:details, %{})
     # The operations unfolded in each opened row (definition id => a
     # MapSet of operation keys) and the example picked in each
     # (`{definition id, operation key}` => example id).
     |> assign(:open_operations, %{})
     |> assign(:selected_examples, %{})
     # Each definition's Draft, Active and Live (`ApiVersions.overview/1`)
     # by its id: `:pending` until the `:api_versions` task brings them,
     # `:unknown` when they could not be read.
     |> assign(:api_versions, :pending)
     # The page's quick filter (`:drifting`, `:changed` or nil) and what
     # `publish_views/1` last told the page.
     |> assign(:show_only, nil)
     |> assign(:published_views, nil)
     |> assign(:release_control?, false)
     |> assign(:loose_schemas, [])
     |> assign(:sites, [])
     |> assign(:error, nil)
     |> assign(:dialog, nil)
     |> assign(:library?, false)
     |> assign(:namespace_edited?, false)
     |> assign(:form_error, nil)
     |> assign(:import_result, nil)
     |> assign(:generate_result, nil)
     # The pipeline Generate was opened from (its API section's Generate
     # one…), `%{id, name, only?}`: with `only?`, the only one it writes.
     |> assign(:generate_from, nil)
     # From traffic reading in a task (`create(socket, :traffic, params)`).
     |> assign(:inferring, false)
     |> assign_form(dialog_params(), [])
     |> allow_upload(:openapi,
       # Any file: the import reads JSON or YAML and says when it is
       # neither (`.yaml` has no MIME type the accept filter knows).
       accept: :any,
       max_entries: 1,
       max_file_size: Import.max_text_bytes()
     )}
  end

  @impl true
  # A definition or an example saved or deleted anywhere, handed on by the
  # page; with `drift: :stale` a schema, which every drift report may read.
  def update(%{reload: true} = assigns, socket) do
    socket =
      if Map.get(assigns, :drift) == :stale,
        do: assign(socket, :drifts, ApiDefinitionDrifts.expire(socket.assigns.drifts)),
        else: socket

    {:ok, load(socket)}
  end

  # A pipeline saved or deleted in the tenant, handed on by the page.
  def update(%{pipelines_changed: true}, socket), do: {:ok, schedule_drift_refresh(socket)}

  # The read scheduled above: every drift, the list as it is.
  def update(%{drift_refresh: true}, socket) do
    {:ok,
     socket
     |> assign(:drift_refresh, nil)
     |> assign(:drifts, ApiDefinitionDrifts.expire(socket.assigns.drifts))
     |> load_drifts()}
  end

  def update(assigns, socket) do
    tenant_changed? = assigns.tenant_id != socket.assigns.tenant_id
    access = assigns.write_access

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, Map.get(assigns, :timezone) || "Etc/UTC")
      |> assign(:write_access, access)
      |> assign(:can_write, PipelineWriteAccess.granted?(access))
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:show_only, Map.get(assigns, :show_only))
      |> assign(:history?, Alternera.Licensing.feature_enabled?(:version_history))

    socket =
      if tenant_changed?,
        do:
          socket
          |> assign(:error, nil)
          |> assign(:dialog, nil)
          |> assign(:import_result, nil)
          |> assign(:generate_result, nil)
          |> load(),
        else: socket

    {:ok,
     socket
     |> open_generate_for(Map.get(assigns, :generate_host), Map.get(assigns, :generate_pipeline))
     |> open_definition_for(Map.get(assigns, :open_definition))}
  end

  # `api_definition` in the page's URL (the send chooser's "more in the API
  # view"): that definition's row opened, once per id the tab is given.
  defp open_definition_for(socket, id) when is_binary(id) and id != "" do
    cond do
      socket.assigns[:definition_opened] == id ->
        socket

      Enum.any?(socket.assigns.definitions, &(to_string(&1.id) == id)) ->
        # The page drops it from its address (`PipelinesLive.Index`).
        send(self(), :api_definition_opened)

        if MapSet.member?(socket.assigns.expanded_ids, id) do
          assign(socket, :definition_opened, id)
        else
          socket
          |> assign(:definition_opened, id)
          |> assign(:expanded_ids, MapSet.put(socket.assigns.expanded_ids, id))
          |> load_details(id)
        end

      true ->
        Logger.warning(
          "#{@log} no API definition #{inspect(id)} to open in tenant #{socket.assigns.tenant_id}"
        )

        assign(socket, :definition_opened, id)
    end
  end

  defp open_definition_for(socket, _id), do: socket

  # `generate_host` in the page's URL (a pipeline's API section): the
  # Generate dialog, its hosts that host, once per host and pipeline the
  # tab is given. With `generate_pipeline`, the dialog is scoped to that
  # pipeline and its base path guessed from the pipeline's path
  # (`BasePath.suggest/1`). The page drops both from its address once the
  # dialog is open, and the tab then forgets them, so the next Generate
  # one…, for the same host or another, opens it again.
  defp open_generate_for(socket, host, pipeline_id) when is_binary(host) and host != "" do
    opened = {host, pipeline_id}

    cond do
      socket.assigns[:generate_host_opened] == opened ->
        socket

      not socket.assigns.can_write ->
        Logger.warning(
          "#{@log} not opening Generate for #{inspect(host)}: no write access in tenant " <>
            socket.assigns.tenant_id
        )

        assign(socket, :generate_host_opened, opened)

      true ->
        %{tenant_id: tenant_id, current_user: user} = socket.assigns
        from = generate_from(tenant_id, user, pipeline_id)

        params =
          Map.merge(dialog_params(), %{
            "hosts_mode" => "hosts",
            "hosts" => host,
            "title" => "",
            "base_path" => (from && from.base_path) || ""
          })

        # The page drops it from its address (`PipelinesLive.Index`).
        send(self(), :generate_host_used)

        socket
        |> assign(:generate_host_opened, opened)
        |> assign(:generate_from, from && Map.delete(from, :base_path))
        |> assign(:dialog, :generate)
        |> assign(:library?, false)
        |> assign(:namespace_edited?, false)
        |> assign(:form_error, nil)
        |> assign(
          :sites,
          ApiDefinitionForm.sites(socket.assigns.tenant_id, socket.assigns.current_user)
        )
        |> assign_form(params, [])
    end
  end

  defp open_generate_for(socket, _host, _pipeline_id),
    do: assign(socket, :generate_host_opened, nil)

  # The pipeline a Generate opened from its API section is scoped to, read
  # as the user, and the base path its path suggests; nil without one, or
  # when it cannot be read.
  defp generate_from(tenant_id, user, id) when is_binary(id) and id != "" do
    case Ash.get(Pipeline, id, tenant: tenant_id, actor: user) do
      {:ok, pipeline} ->
        %{
          id: pipeline.id,
          name: pipeline.name,
          only?: true,
          base_path: BasePath.suggest(Contract.of(pipeline).template)
        }

      {:error, error} ->
        Logger.warning(
          "#{@log} pipeline #{inspect(id)} not read to scope Generate to in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        nil
    end
  end

  defp generate_from(_tenant_id, _user, _id), do: nil

  ## Events

  @impl true
  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :openapi, ref)}

  def handle_event("dismiss_error", _params, socket), do: {:noreply, assign(socket, :error, nil)}

  def handle_event("dismiss_result", _params, socket),
    do: {:noreply, socket |> assign(:import_result, nil) |> assign(:generate_result, nil)}

  # The New menu's API and Schema library both open the New dialog, with
  # its kind preset; Import and Generate always make an API.
  def handle_event("open_dialog", %{"kind" => kind}, socket)
      when kind in ["new", "library", "import", "generate", "traffic"] do
    {dialog, library?} =
      case kind do
        "library" -> {:new, true}
        kind -> {String.to_existing_atom(kind), false}
      end

    with_write(socket, "create an API definition", fn socket ->
      socket
      |> assign(:dialog, dialog)
      |> assign(:generate_from, nil)
      |> assign(:library?, library?)
      |> assign(:namespace_edited?, false)
      |> assign(:form_error, nil)
      |> assign(
        :sites,
        ApiDefinitionForm.sites(socket.assigns.tenant_id, socket.assigns.current_user)
      )
      |> cancel_uploads()
      |> assign_form(dialog_params(), [])
    end)
  end

  def handle_event("cancel", _params, socket) do
    {:noreply,
     socket
     |> assign(:dialog, nil)
     |> assign(:generate_from, nil)
     |> assign(:form_error, nil)
     |> cancel_uploads()}
  end

  # Generate opened from a pipeline: that pipeline only, or every pipeline
  # under the hosts.
  def handle_event("set_generate_scope", %{"scope" => scope}, socket)
      when scope in ["pipeline", "all"] do
    case socket.assigns.generate_from do
      %{} = from ->
        {:noreply, assign(socket, :generate_from, %{from | only?: scope == "pipeline"})}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("set_hosts_mode", %{"mode" => mode}, socket) when mode in ["site", "hosts"] do
    params = Map.put(socket.assigns.form.params, "hosts_mode", mode)
    {:noreply, assign_form(socket, params, [])}
  end

  # The New dialog's API | Schema library control. The typed hosts and
  # base path stay in the form, for a switch back; a library's save leaves
  # them out.
  def handle_event("set_definition_kind", %{"kind" => kind}, socket)
      when kind in ["api", "library"] do
    socket = assign(socket, :library?, kind == "library")
    params = suggest_namespace(socket, socket.assigns.form.params)
    {:noreply, assign_form(socket, params, socket.assigns.form.errors)}
  end

  def handle_event("validate", %{"api_definition" => params} = event, socket) do
    params = Map.merge(socket.assigns.form.params, params)

    {socket, params} =
      case event["_target"] do
        # The user's own namespace is never overwritten; one emptied again
        # goes back to the suggestion.
        ["api_definition", "namespace"] ->
          {assign(socket, :namespace_edited?, String.trim(params["namespace"] || "") != ""),
           params}

        ["api_definition", "name"] ->
          {socket, suggest_namespace(socket, params)}

        _other ->
          {socket, params}
      end

    {:noreply, assign_form(socket, params, [])}
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  def handle_event("save", %{"api_definition" => params}, socket) do
    params = Map.merge(socket.assigns.form.params, params)

    with_write(socket, "create an API definition", fn socket ->
      create(socket, socket.assigns.dialog, params)
    end)
  end

  @sort_fields %{"name" => :name, "updated_at" => :updated_at}

  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    case {Map.fetch(@sort_fields, field), direction} do
      {{:ok, field}, direction} when direction in ["asc", "desc"] ->
        {:noreply,
         socket
         |> assign(:sort_field, field)
         |> assign(:sort_direction, String.to_existing_atom(direction))}

      _other ->
        Logger.warning("#{@log} refused sorting by #{inspect(field)} #{inspect(direction)}")
        {:noreply, socket}
    end
  end

  def handle_event("toggle_expand", %{"id" => id}, socket) do
    expanded = socket.assigns.expanded_ids

    if MapSet.member?(expanded, id) do
      # Closed: its examples are read again when it is opened again.
      {:noreply,
       socket
       |> assign(:expanded_ids, MapSet.delete(expanded, id))
       |> assign(:details, Map.delete(socket.assigns.details, id))}
    else
      {:noreply, socket |> assign(:expanded_ids, MapSet.put(expanded, id)) |> load_details(id)}
    end
  end

  # An operation's line in an opened row: unfolds it, or folds it again.
  def handle_event("toggle_api_operation", %{"id" => id, "operation" => key}, socket) do
    open = Map.get(socket.assigns.open_operations, id, MapSet.new())

    open =
      if MapSet.member?(open, key), do: MapSet.delete(open, key), else: MapSet.put(open, key)

    {:noreply,
     assign(socket, :open_operations, Map.put(socket.assigns.open_operations, id, open))}
  end

  # An unfolded operation's example picker: its buttons, or its select.
  def handle_event(
        "select_example",
        %{"id" => id, "operation" => key, "example" => example_id},
        socket
      ) do
    selected = Map.put(socket.assigns.selected_examples, {id, key}, example_id)
    {:noreply, assign(socket, :selected_examples, selected)}
  end

  # The select's form names the definition `definition_id`: an input named
  # `id` would shadow the form's own id. It matches everything the clause
  # above reads, so it is handed on once.
  def handle_event(
        "select_example",
        %{"definition_id" => id, "operation" => _key, "example" => _example_id} = params,
        socket
      ),
      do: handle_event("select_example", Map.put(params, "id", id), socket)

  def handle_event("edit", %{"id" => id}, socket) do
    with_write(socket, "edit an API definition", fn socket ->
      with_definition(socket, id, "edit", &open_editor(socket, &1.id))
    end)
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with_write(socket, "delete an API definition", fn socket ->
      with_definition(socket, id, "delete", &delete(socket, &1))
    end)
  end

  # An event this tab does not know, or one without what its clause reads.
  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} ignored event #{inspect(event)} with #{inspect(params, limit: 20)} in tenant " <>
        inspect(socket.assigns.tenant_id)
    )

    {:noreply, socket}
  end

  ## Loading

  defp load(%{assigns: %{tenant_id: nil}} = socket),
    do:
      socket
      |> assign(:definitions, [])
      |> assign(:schemas_by_namespace, %{})
      |> assign(:example_counts, %{})
      |> assign(:api_versions, %{})
      |> assign(:release_control?, false)
      |> assign(:loose_schemas, [])
      |> assign(:sites, [])
      |> forget_gone()
      |> publish_views()

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    socket =
      case ApiDefinitions.list(tenant_id, user) do
        {:ok, definitions} ->
          assign(socket, :definitions, definitions)

        {:error, error} ->
          Logger.error(
            "#{@log} API definitions of tenant #{tenant_id} not read for #{user_id(user)}: " <>
              inspect(error)
          )

          socket
          |> assign(:definitions, [])
          |> assign(:error, "The tenant's API definitions could not be read.")
      end

    socket
    |> assign_schemas()
    |> assign_example_counts()
    |> assign(:sites, ApiDefinitionForm.sites(tenant_id, user))
    |> forget_gone()
    |> load_api_versions()
    |> load_releases()
    |> load_drifts()
    |> reload_details()
    |> publish_views()
  end

  # How many definitions each quick filter leaves, for the page's sidebar;
  # nil while a definition's drift, or the versions, are still being read.
  defp publish_views(socket) do
    %{definitions: definitions, drifts: drifts, api_versions: versions} = socket.assigns
    count = fn view -> Enum.count(definitions, &in_view?(&1, socket.assigns, view)) end
    drifts_read? = Enum.all?(definitions, &(ApiDefinitionDrifts.get(drifts, &1.id) != nil))

    views = %{
      all: length(definitions),
      drifting: if(drifts_read?, do: count.(:drifting)),
      changed: if(is_map(versions), do: count.(:changed))
    }

    if views != socket.assigns.published_views, do: send(self(), {:tab_views, "apis", views})

    assign(socket, :published_views, views)
  end

  defp in_view?(_definition, _assigns, nil), do: true

  defp in_view?(definition, assigns, :drifting),
    do:
      match?(
        {:ok, %{drifting: n}} when n > 0,
        ApiDefinitionDrifts.get(assigns.drifts, definition.id)
      )

  defp in_view?(definition, assigns, :changed),
    do: match?(%{draft_changed: true}, api_versions(assigns.api_versions, definition.id))

  # What the table says when the quick filter leaves nothing.
  defp none_left(:drifting, nil), do: "The drift is still being read."
  defp none_left(:drifting, _count), do: "No API is drifting."
  defp none_left(:changed, nil), do: "Which APIs changed since their release is not known."
  defp none_left(:changed, _count), do: "No API changed since its release."

  # What is kept per definition, less the definitions that are gone. What
  # is kept of the others shows until it is read again.
  defp forget_gone(socket) do
    ids = Enum.map(socket.assigns.definitions, & &1.id)
    id_set = MapSet.new(ids)

    socket
    |> assign(:drifts, ApiDefinitionDrifts.keep(socket.assigns.drifts, ids))
    |> assign(:releases, Map.take(socket.assigns.releases, ids))
    |> assign(:details, Map.take(socket.assigns.details, ids))
    |> assign(:open_operations, Map.take(socket.assigns.open_operations, ids))
    |> assign(:expanded_ids, MapSet.intersection(socket.assigns.expanded_ids, id_set))
    |> assign(
      :selected_examples,
      Map.filter(socket.assigns.selected_examples, fn {{id, _operation}, _example} ->
        MapSet.member?(id_set, id)
      end)
    )
  end

  ## What the list does not wait for

  # Every definition's newest release, read in one task after the list (a
  # second read drops the first one's result).
  defp load_releases(%{assigns: %{definitions: []}} = socket), do: socket

  defp load_releases(socket) do
    %{tenant_id: tenant_id, current_user: user, definitions: definitions} = socket.assigns
    start_async(socket, :releases, fn -> newest_releases(definitions, tenant_id, user) end)
  end

  # The drift of each definition whose held one is not fresh
  # (`ApiDefinitionDrifts`), in one task: none after a list read that
  # changed nothing a report reads. A second read drops the first one's
  # result, and reads again what the first had not brought.
  defp load_drifts(socket) do
    %{drifts: drifts, definitions: definitions, sites: sites} = socket.assigns

    case ApiDefinitionDrifts.stale(drifts, definitions, sites) do
      [] ->
        socket

      stale ->
        start_async(socket, :drifts, fn ->
          Enum.map(stale, fn {definition, basis} -> {definition.id, drift(definition), basis} end)
        end)
    end
  end

  # A pipeline was written: every drift is read again @drift_refresh_ms
  # after the first write of a burst. The page's process takes the timer's
  # message for this component (`send_update_after/3`); one for a tab no
  # longer shown is dropped there.
  defp schedule_drift_refresh(%{assigns: %{drift_refresh: :scheduled}} = socket), do: socket

  defp schedule_drift_refresh(socket) do
    send_update_after(
      __MODULE__,
      [id: socket.assigns.id, drift_refresh: true],
      @drift_refresh_ms
    )

    assign(socket, :drift_refresh, :scheduled)
  end

  # A definition's drift on the saved side: `:library` (nothing to
  # compare), `{:ok, drift_summary}` or `:error` (logged).
  defp drift(definition) do
    if ApiDefinitionForm.schemas_only?(definition) do
      :library
    else
      case Drift.report(definition, side: :saved) do
        {:ok, report} ->
          {:ok, drift_summary(report)}

        {:error, message} ->
          # `Drift.report/2` logged the failed read; this is what the list does with it.
          Logger.warning(
            "#{@log} no drift report of API definition #{definition.id} of tenant " <>
              "#{definition.tenant_id}, shown as unknown: #{message}"
          )

          :error
      end
    end
  end

  # What the tab keeps of a drift report: how many operations it has, how
  # many drift, and each operation's row by its key, with only what its
  # pills, its fact table and its pipeline links read (a report's chains
  # hold whole pipelines: of each, its id and name).
  defp drift_summary(report) do
    %{
      total: length(report.operations),
      drifting: Enum.count(report.operations, & &1.drift?),
      rows:
        Map.new(report.operations, fn row ->
          {row.operation.key,
           %{
             drift?: row.drift?,
             link: %{kind: row.link.kind, chain: Enum.map(row.link.chain, &chain_pipeline/1)},
             facts: differing_facts(row)
           }}
        end)
    }
  end

  defp chain_pipeline(pipeline), do: %{id: to_string(pipeline.id), name: pipeline.name}

  # The highest release of each definition, by its id (nil with none):
  # `%{version:, by:, at:}`. One read of the tenant's releases, of the
  # fields shown and not the documents they pin, and one of the users who
  # made them. Every definition is `:error` when the read fails (logged).
  defp newest_releases(definitions, tenant_id, user) do
    ApiDefinitionRelease
    |> Ash.Query.for_read(:for_tenant, %{tenant_id: tenant_id})
    |> Ash.Query.select([
      :id,
      :api_definition_id,
      :version,
      :released_by_id,
      :imported,
      :inserted_at
    ])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, releases} ->
        newest =
          releases
          |> Enum.group_by(& &1.api_definition_id)
          |> Map.new(fn {id, list} ->
            {id, Enum.max_by(list, &Semver.sort_key(&1.version))}
          end)

        emails = released_by(Map.values(newest))

        Map.new(definitions, fn definition ->
          case Map.get(newest, definition.id) do
            nil ->
              {definition.id, nil}

            release ->
              {definition.id,
               %{
                 version: release.version,
                 by: released_by_label(release, emails),
                 at: release.inserted_at
               }}
          end
        end)

      {:error, error} ->
        Logger.error(
          "#{@log} releases of the API definitions of tenant #{tenant_id} not read for " <>
            "#{user_id(user)}: #{inspect(error)}"
        )

        Map.new(definitions, &{&1.id, :error})
    end
  end

  # The names of the users who made `releases`, by user id.
  defp released_by(releases) do
    case releases |> Enum.map(& &1.released_by_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :name])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, MemberName.shown(&1)})

          {:error, error} ->
            Logger.error(
              "#{@log} the users who made releases #{inspect(ids)} not read: #{inspect(error)}"
            )

            %{}
        end
    end
  end

  defp released_by_label(%{released_by_id: nil, imported: true}, _emails), do: "import"
  defp released_by_label(%{released_by_id: nil}, _emails), do: "system"
  defp released_by_label(%{released_by_id: id}, emails), do: Map.get(emails, id, "a removed user")

  # The opened rows' examples read again, after the list was.
  defp reload_details(socket),
    do: Enum.reduce(socket.assigns.expanded_ids, socket, &load_details(&2, &1))

  # An opened row's examples, read in a task of its own (the listing
  # compiles the document), and its drift when the one held is not fresh:
  # the list's task has not brought it yet, or it failed.
  defp load_details(socket, id) do
    %{current_user: user, drifts: drifts, sites: sites} = socket.assigns

    case Enum.find(socket.assigns.definitions, &(to_string(&1.id) == id)) do
      nil ->
        Logger.warning(
          "#{@log} no API definition #{inspect(id)} to open in tenant #{socket.assigns.tenant_id}"
        )

        socket

      definition ->
        basis =
          if not ApiDefinitionDrifts.fresh?(drifts, definition, sites),
            do: ApiDefinitionDrifts.basis(drifts, definition, sites)

        start_async(socket, {:details, definition.id}, fn ->
          %{
            examples: examples(definition, user),
            drift: if(basis, do: {drift(definition), basis})
          }
        end)
    end
  end

  # `Listing.list/3` logged a failed read.
  defp examples(definition, user) do
    case Listing.list(definition, user) do
      {:ok, rows} -> rows
      :error -> :error
    end
  end

  # Every definition's Draft, Active and Live, read once per load in a
  # task (`:api_versions`); a second read drops the first one's result.
  # What was shown stays until the new ones arrive.
  defp load_api_versions(%{assigns: %{definitions: []}} = socket),
    do: assign(socket, :release_control?, Releases.control?(socket.assigns.tenant_id))

  defp load_api_versions(socket) do
    tenant_id = socket.assigns.tenant_id

    socket
    |> assign(:release_control?, Releases.control?(tenant_id))
    |> start_async(:api_versions, fn -> ApiVersions.overview(tenant_id) end)
  end

  # How many examples each definition has, by its id, counted in the
  # database (`ApiDefinition.example_count`); `:unknown` when the count
  # failed (logged).
  defp assign_example_counts(%{assigns: %{definitions: []}} = socket),
    do: assign(socket, :example_counts, %{})

  defp assign_example_counts(socket) do
    %{tenant_id: tenant_id, current_user: user, definitions: definitions} = socket.assigns

    case Ash.load(definitions, :example_count, actor: user, tenant: tenant_id) do
      {:ok, counted} ->
        assign(socket, :example_counts, Map.new(counted, &{&1.id, &1.example_count}))

      {:error, error} ->
        Logger.error(
          "#{@log} examples of tenant #{tenant_id} not counted for #{user_id(user)}: " <>
            inspect(error)
        )

        assign(socket, :example_counts, :unknown)
    end
  end

  defp example_count(:unknown, _id), do: "?"
  defp example_count(counts, id), do: Map.get(counts, id, 0)

  # One read of the tenant's schemas (names and what the list shows, not
  # their bodies): the ones each namespace holds, and the ones no
  # definition owns.
  defp assign_schemas(socket) do
    %{tenant_id: tenant_id, current_user: user, definitions: definitions} = socket.assigns

    Schema
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name, :description, :revision])
    |> Ash.Query.sort(:name)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, schemas} ->
        namespaces = MapSet.new(definitions, & &1.namespace)
        by_namespace = Enum.group_by(schemas, &ApiDefinitions.namespace_of(&1.name))

        socket
        |> assign(:schemas_by_namespace, by_namespace)
        |> assign(
          :loose_schemas,
          Enum.reject(schemas, fn schema ->
            namespace = ApiDefinitions.namespace_of(schema.name)
            namespace != nil and MapSet.member?(namespaces, namespace)
          end)
        )

      {:error, error} ->
        Logger.error(
          "#{@log} schema names of tenant #{tenant_id} not read for #{user_id(user)}: " <>
            inspect(error)
        )

        socket
        |> assign(:schemas_by_namespace, :unknown)
        |> assign(:loose_schemas, [])
    end
  end

  ## Creating

  defp create(socket, :new, params) do
    %{tenant_id: tenant_id, current_user: user, library?: library?} = socket.assigns
    attrs = ApiDefinitionForm.attrs(params, %{})

    # A schema library answers no request: no hosts, no site, no base path,
    # whatever the API kind's fields held before the switch.
    attrs =
      if library?,
        do: %{attrs | reverse_site_id: nil, hosts: [], base_path: nil},
        else: attrs

    attrs = Map.put(attrs, :document, ApiDefinitionForm.blank_document(attrs.name))
    source = if library?, do: "ApiDefinitionsTab new library", else: "ApiDefinitionsTab new"

    case ApiDefinitionForm.create(attrs, tenant_id, user, source) do
      {:ok, definition} ->
        message =
          if library?,
            do: "Schema library #{definition.name} created",
            else: "API definition #{definition.name} created"

        created(socket, definition, message)

      {:error, field_errors, other} ->
        refused(socket, params, field_errors, other)
    end
  end

  defp create(socket, :import, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case read_upload(socket) do
      {:ok, text} ->
        attrs = ApiDefinitionForm.attrs(params, %{})

        case Import.run(tenant_id, user, text, {:new, attrs}) do
          {:ok, result} ->
            socket
            |> assign(:import_result, result)
            |> assign(:generate_result, nil)
            |> created(result.definition, "API definition #{result.definition.name} imported")

          {:error, messages} ->
            # `Import.run/4` logged the refusal; this is what the dialog shows.
            Logger.warning(
              "#{@log} import into tenant #{tenant_id} refused for #{user_id(user)}: " <>
                Enum.join(messages, "; ")
            )

            refused(socket, params, [], Enum.join(messages, " "))
        end

      {:error, message} ->
        refused(socket, params, [], message)
    end
  end

  defp create(socket, :generate, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    attrs = ApiDefinitionForm.attrs(params, %{})

    with {:ok, hosts} <- hosts_of(attrs, tenant_id),
         {:ok, pipelines} <- served(tenant_id) do
      title = blank_default(params["title"], attrs.name)

      only =
        case socket.assigns.generate_from do
          %{only?: true, id: id} -> [only: [id]]
          _all -> []
        end

      {document, skipped} =
        Generate.document(
          title,
          hosts,
          pipelines,
          tenant_id,
          BasePath.normalize(attrs.base_path),
          only
        )

      attrs = Map.put(attrs, :document, document)

      case ApiDefinitionForm.create(attrs, tenant_id, user, "ApiDefinitionsTab generate") do
        {:ok, definition} ->
          socket
          |> assign(:import_result, nil)
          |> assign(:generate_from, nil)
          |> assign(:generate_result, %{
            definition: definition,
            operations: ApiDefinitionForm.operation_count(document),
            skipped: skipped
          })
          |> created(definition, "API definition #{definition.name} generated")

        {:error, field_errors, other} ->
          refused(socket, params, field_errors, other)
      end
    else
      {:error, message} -> refused(socket, params, [], message)
    end
  end

  # The traffic is read and the document inferred in a task, so that the
  # page stays live; the definition is created when it is done.
  defp create(socket, :traffic, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    attrs = ApiDefinitionForm.attrs(params, %{})
    base_path = BasePath.normalize(attrs.base_path)
    title = blank_default(params["title"], attrs.name)

    case hosts_of(attrs, tenant_id) do
      {:ok, hosts} ->
        socket
        |> assign(:inferring, true)
        |> assign(:form_error, nil)
        |> start_async(:infer_traffic, fn ->
          {params, infer(tenant_id, hosts, user, title, base_path)}
        end)

      {:error, message} ->
        refused(socket, params, [], message)
    end
  end

  defp create(socket, dialog, params) do
    Logger.warning("#{@log} a save with no dialog open (#{inspect(dialog)}): #{inspect(params)}")
    socket
  end

  # The hosts a generated document is written for: the site's hostnames, or
  # the list. None is left to the save, which refuses it under the field.
  defp hosts_of(%{reverse_site_id: site_id}, tenant_id) when is_binary(site_id) do
    case SiteUpstream.site_hostnames(tenant_id, site_id) do
      {:ok, hosts} -> {:ok, hosts}
      :error -> {:error, "The reverse site's hostnames could not be read."}
    end
  end

  defp hosts_of(%{hosts: hosts}, _tenant_id), do: {:ok, hosts}

  defp served(tenant_id) do
    case Releases.served(tenant_id, :saved) do
      {:ok, pipelines, _unreadable} ->
        {:ok, pipelines}

      :error ->
        Logger.error("#{@log} the pipelines of tenant #{tenant_id} not read to generate from")
        {:error, "The pipelines could not be read."}
    end
  end

  defp infer(tenant_id, hosts, user, title, base_path) do
    with {:ok, samples} <- traffic_samples(tenant_id, hosts, user),
         {document, summary} = Infer.document(title, samples, base_path),
         :ok <- some_traffic(summary) do
      {:ok, YamlSource.write(document), summary}
    end
  end

  @impl true
  # From traffic's result: the definition is created (empty) and its editor
  # handed the inferred text, unsaved. A result for a dialog closed since
  # is dropped.
  def handle_async(:infer_traffic, {:ok, {params, result}}, socket) do
    socket = assign(socket, :inferring, false)

    case {socket.assigns.dialog, result} do
      {:traffic, {:ok, text, summary}} ->
        {:noreply, created_from_traffic(socket, params, text, summary)}

      {:traffic, {:error, message}} ->
        {:noreply, refused(socket, params, [], message)}

      {_closed, _result} ->
        Logger.info("#{@log} From traffic finished after its dialog closed; nothing created")
        {:noreply, socket}
    end
  end

  # The list's Draft, Active and Live versions.
  def handle_async(:api_versions, {:ok, {:ok, rows}}, socket),
    do:
      {:noreply, socket |> assign(:api_versions, Map.new(rows, &{&1.id, &1})) |> publish_views()}

  # Logged by `overview/1`.
  def handle_async(:api_versions, {:ok, :error}, socket) do
    Logger.warning("#{@log} API versions of tenant #{socket.assigns.tenant_id} not shown")
    {:noreply, socket |> assign(:api_versions, :unknown) |> publish_views()}
  end

  def handle_async(:api_versions, {:exit, reason}, socket) do
    Logger.error(
      "#{@log} API versions of tenant #{socket.assigns.tenant_id} stopped: #{inspect(reason)}"
    )

    {:noreply, socket |> assign(:api_versions, :unknown) |> publish_views()}
  end

  # The list's releases.
  def handle_async(:releases, {:ok, releases}, socket) do
    ids = Enum.map(socket.assigns.definitions, & &1.id)

    {:noreply,
     assign(socket, :releases, Map.merge(socket.assigns.releases, Map.take(releases, ids)))}
  end

  def handle_async(:releases, {:exit, reason}, socket) do
    Logger.error(
      "#{@log} releases of the API definitions of tenant #{socket.assigns.tenant_id} " <>
        "stopped: #{inspect(reason)}"
    )

    {:noreply, assign(socket, :releases, Map.new(socket.assigns.definitions, &{&1.id, :error}))}
  end

  # The list's drifts, each taken while what it was read on still stands
  # (`ApiDefinitionDrifts.put/5`).
  def handle_async(:drifts, {:ok, results}, socket) do
    {:noreply,
     results
     |> Enum.reduce(socket, fn {id, drift, basis}, socket ->
       put_drift(socket, id, drift, basis)
     end)
     |> publish_views()}
  end

  def handle_async(:drifts, {:exit, reason}, socket) do
    %{drifts: drifts, definitions: definitions, sites: sites, tenant_id: tenant_id} =
      socket.assigns

    Logger.error(
      "#{@log} drift of the API definitions of tenant #{tenant_id} stopped: #{inspect(reason)}"
    )

    {:noreply,
     socket
     |> assign(:drifts, ApiDefinitionDrifts.fail(drifts, definitions, sites))
     |> publish_views()}
  end

  # An opened row's examples and, when it read one, its drift, which
  # replaces the one held (a failed one too). The examples of a row closed
  # meanwhile are dropped: it reads them again when it is opened.
  def handle_async({:details, id}, {:ok, %{examples: examples, drift: drift}}, socket) do
    socket =
      case drift do
        {drift, basis} -> put_drift(socket, id, drift, basis)
        nil -> socket
      end

    if MapSet.member?(socket.assigns.expanded_ids, id) do
      {:noreply,
       assign(socket, :details, Map.put(socket.assigns.details, id, %{examples: examples}))}
    else
      Logger.debug("#{@log} examples of API definition #{id} arrived after its row was closed")
      {:noreply, socket}
    end
  end

  def handle_async({:details, id}, {:exit, reason}, socket) do
    Logger.error(
      "#{@log} reading the examples of API definition #{id} of tenant " <>
        "#{socket.assigns.tenant_id} stopped: #{inspect(reason)}"
    )

    if MapSet.member?(socket.assigns.expanded_ids, id),
      do:
        {:noreply,
         assign(socket, :details, Map.put(socket.assigns.details, id, %{examples: :error}))},
      else: {:noreply, socket}
  end

  def handle_async(:infer_traffic, {:exit, reason}, socket) do
    Logger.error("#{@log} From traffic stopped: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:inferring, false)
     |> assign(:form_error, "The traffic could not be read and inferred.")}
  end

  # A drift read on `basis`, held for definition `id` when the definition
  # is still listed.
  defp put_drift(socket, id, drift, basis) do
    %{drifts: drifts, definitions: definitions, sites: sites} = socket.assigns

    case Enum.find(definitions, &(&1.id == id)) do
      nil ->
        socket

      definition ->
        assign(
          socket,
          :drifts,
          ApiDefinitionDrifts.put(drifts, definition, sites, drift, basis)
        )
    end
  end

  defp created_from_traffic(socket, params, text, summary) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    attrs = ApiDefinitionForm.attrs(params, %{})
    attrs = Map.put(attrs, :document, ApiDefinitionForm.blank_document(attrs.name))

    case ApiDefinitionForm.create(attrs, tenant_id, user, "ApiDefinitionsTab from traffic") do
      {:ok, definition} ->
        socket =
          socket
          |> assign(:import_result, nil)
          |> assign(:generate_result, nil)
          |> created(definition, "API definition #{definition.name} created from traffic")

        key = ApiDefinitionItem.key(tenant_id, definition.id)

        case Workbench.send_item(socket, key, {:inferred, text, summary}) do
          :ok ->
            socket

          {:error, error} ->
            Logger.error(
              "#{@log} inferred document not handed to API definition #{definition.id}: " <>
                inspect(error)
            )

            assign(socket, :error, "The inferred document could not be opened in the editor.")
        end

      {:error, field_errors, other} ->
        refused(socket, params, field_errors, other)
    end
  end

  # Logged by `Traffic.samples/4`.
  defp traffic_samples(tenant_id, hosts, user) do
    case Traffic.samples(tenant_id, hosts, user) do
      {:ok, samples} -> {:ok, samples}
      {:error, message} -> {:error, message <> "."}
    end
  end

  defp some_traffic(%{requests: 0, outside_base: 0}),
    do:
      {:error,
       "No request to these hosts was recorded in the last #{Traffic.window_days()} days."}

  defp some_traffic(%{requests: 0}),
    do: {:error, "No request recorded to these hosts falls under the base path."}

  defp some_traffic(_summary), do: :ok

  # The uploaded file's text: `{:ok, text}` or `{:error, message}`.
  defp read_upload(socket) do
    case uploaded_entries(socket, :openapi) do
      {[_entry], []} ->
        [result] =
          consume_uploaded_entries(socket, :openapi, fn %{path: path}, entry ->
            case File.read(path) do
              {:ok, text} ->
                {:ok, {:ok, text}}

              {:error, reason} ->
                Logger.error(
                  "#{@log} uploaded file #{entry.client_name} not read: #{inspect(reason)}"
                )

                {:ok, {:error, "The file could not be read."}}
            end
          end)

        result

      {[], [_entry | _]} ->
        {:error, "The file is still uploading; try again in a moment."}

      {[], []} ->
        {:error, "Choose an OpenAPI file to import."}
    end
  end

  defp cancel_uploads(socket) do
    Enum.reduce(socket.assigns.uploads.openapi.entries, socket, fn entry, socket ->
      cancel_upload(socket, :openapi, entry.ref)
    end)
  end

  defp created(socket, definition, message) do
    socket =
      socket
      |> assign(:dialog, nil)
      |> assign(:form_error, nil)
      |> assign(:error, nil)
      |> NotificationHelpers.notify_success(message)
      |> load()

    open_editor(socket, definition.id)
  end

  defp refused(socket, params, field_errors, other) do
    socket
    |> assign(:form_error, other)
    |> assign_form(params, field_errors)
  end

  ## Deleting

  defp delete(socket, definition) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case ApiDefinitionForm.delete(definition, tenant_id, user, "ApiDefinitionsTab") do
      :ok ->
        socket
        |> assign(:error, nil)
        |> NotificationHelpers.notify_success("API definition #{definition.name} deleted")
        |> load()

      {:error, message} ->
        socket |> assign(:error, message) |> load()
    end
  end

  ## The Workbench

  defp open_editor(socket, id) do
    key = ApiDefinitionItem.key(socket.assigns.tenant_id, id)
    Workbench.open_or_queue(socket, key, tenant: :key)
  end

  ## Forms

  defp dialog_params, do: Map.put(ApiDefinitionForm.blank_params(), "title", "")

  # A create dialog fills the namespace from the name until the user types
  # one of their own (`namespace_edited?`).
  defp suggest_namespace(%{assigns: %{namespace_edited?: true}}, params), do: params

  defp suggest_namespace(socket, params) do
    kind = if socket.assigns.library?, do: :library, else: :api
    Map.put(params, "namespace", ApiDefinitionForm.suggest_namespace(params["name"], kind))
  end

  defp assign_form(socket, params, errors) do
    assign(socket, :form, to_form(params, as: :api_definition, errors: errors))
  end

  ## Guards

  defp with_write(socket, action, fun) do
    %{write_access: access, current_user: user, tenant_id: tenant_id} = socket.assigns

    if PipelineWriteAccess.granted?(access) do
      {:noreply, fun.(socket)}
    else
      PipelineWriteAccess.log_refusal("ApiDefinitionsTab #{action}", user, tenant_id, access)
      {:noreply, assign(socket, :error, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp with_definition(socket, id, action, fun) do
    case Enum.find(socket.assigns.definitions, &(to_string(&1.id) == id)) do
      nil ->
        Logger.warning(
          "#{@log} no API definition #{inspect(id)} to #{action} in tenant " <>
            "#{socket.assigns.tenant_id}"
        )

        socket |> assign(:error, "That API definition is gone; the list is read again.") |> load()

      definition ->
        fun.(definition)
    end
  end

  defp blank_default(value, default) do
    case String.trim(value || "") do
      "" -> default
      value -> value
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  ## Template helpers

  defp dialog_title(:new, true), do: "New schema library"
  defp dialog_title(:new, _library?), do: "New API definition"
  defp dialog_title(:import, _library?), do: "Import an OpenAPI file"
  defp dialog_title(:generate, _library?), do: "Generate from the pipelines"
  defp dialog_title(:traffic, _library?), do: "Infer from recorded traffic"
  defp dialog_title(_none, _library?), do: ""

  defp submit_label(:import), do: "Import"
  defp submit_label(:generate), do: "Generate"
  defp submit_label(:traffic), do: "Infer"
  defp submit_label(_new), do: "Create"

  defp upload_error_text(:too_large), do: "The file is larger than the import takes."
  defp upload_error_text(:not_accepted), do: "Choose a .json, .yaml or .yml file."
  defp upload_error_text(:too_many_files), do: "Choose one file."
  defp upload_error_text(error), do: "The file was not taken: #{inspect(error)}"

  defp entry_errors(upload),
    do: Enum.flat_map(upload.entries, &upload_errors(upload, &1))

  defp sorted_labels(definition), do: Enum.sort(definition.labels || %{})

  # A count in words: "1 operation", "4 operations", "? examples".
  defp counted(1, noun), do: "1 " <> noun
  defp counted(count, noun), do: "#{count} #{noun}s"

  # The registry's schemas under the namespace and the document's own
  # `components.schemas`.
  defp schema_count(:unknown, _definition), do: "?"

  defp schema_count(by_namespace, definition),
    do:
      length(Map.get(by_namespace, definition.namespace, [])) +
        length(ApiDefinitionForm.component_schema_names(definition.document))

  # The schemas a definition owns (the ones directly under its namespace),
  # or `:unknown` when the schema names could not be read.
  defp schemas_of(:unknown, _namespace), do: :unknown
  defp schemas_of(by_namespace, namespace), do: Map.get(by_namespace, namespace, [])

  # The table's rows in the chosen order; ties by name.
  defp sorted_definitions(definitions, field, direction) do
    definitions
    |> Enum.sort_by(&String.downcase(&1.name))
    |> Enum.sort_by(&sort_key(&1, field), sorter(field, direction))
  end

  defp sort_key(definition, :name), do: String.downcase(definition.name)
  defp sort_key(definition, :updated_at), do: definition.updated_at

  defp sorter(:updated_at, direction), do: {direction, DateTime}
  defp sorter(_field, direction), do: direction

  ## Components

  attr :definition, :map, required: true
  attr :sites, :list, required: true

  # Where a definition answers: its site's name or its hosts, and its base
  # path; "schemas only" for a library.
  defp definition_hosts(assigns) do
    ~H"""
    <span
      :if={ApiDefinitionForm.schemas_only?(@definition)}
      id={"pipelines-api-schemas-only-#{@definition.id}"}
      class="text-xs text-gray-500 dark:text-gray-300 italic"
    >
      schemas only
    </span>
    <span
      :if={not ApiDefinitionForm.schemas_only?(@definition)}
      class={@definition.reverse_site_id == nil && "font-mono text-xs"}
    >
      {ApiDefinitionForm.hosts_text(@definition, @sites)}
    </span>
    <span
      :if={@definition.base_path}
      class="block font-mono text-xs text-gray-500 dark:text-gray-300"
    >
      {@definition.base_path}
    </span>
    """
  end

  attr :id, :string, required: true
  attr :drift, :any, required: true, doc: "`drift/1`'s result, nil until it is read"

  # The Drift cell: the definition's drift in words.
  defp drift_cell(assigns) do
    ~H"""
    <%= case @drift do %>
      <% nil -> %>
        <span id={@id} class="text-gray-400 dark:text-gray-500" title="Reading the drift…">…</span>
      <% :library -> %>
        <span
          id={@id}
          class="text-gray-400 dark:text-gray-500"
          title="A schema library has no operations to compare"
        >
          -
        </span>
      <% :error -> %>
        <span
          id={@id}
          class="text-gray-500 dark:text-gray-300"
          title="The drift report could not be made"
        >
          ?
        </span>
      <% {:ok, %{total: 0}} -> %>
        <span id={@id} class="text-xs text-gray-500 dark:text-gray-300">No operations</span>
      <% {:ok, %{drifting: 0}} -> %>
        <.alternera_badge id={@id} color="sky" title="Every operation agrees with its pipeline">
          In step
        </.alternera_badge>
      <% {:ok, summary} -> %>
        <.alternera_badge
          id={@id}
          color="orange"
          title="Operations whose pipeline differs from the definition, or that no pipeline answers"
        >
          Drift in {summary.drifting} of {summary.total}
        </.alternera_badge>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :definition, :map, required: true
  attr :release, :any, required: true, doc: "`newest_releases/3`'s entry, `:pending` until read"

  # The Version cell: the highest released version over the revision.
  defp version_cell(assigns) do
    ~H"""
    <div class="tabular-nums">
      <span :if={is_map(@release)} id={@id <> "-release"} class="block font-mono">
        {@release.version}
      </span>
      <span
        :if={@release == :error}
        id={@id <> "-release"}
        class="block text-gray-500 dark:text-gray-300"
        title="The releases could not be read"
      >
        ?
      </span>
      <span
        id={@id}
        class={[
          "block",
          @release != nil && @release != :pending && "text-xs text-gray-500 dark:text-gray-300"
        ]}
      >
        rev {@definition.revision}
      </span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :labels, :list, required: true

  defp label_pills(assigns) do
    ~H"""
    <div :if={@labels != []} id={@id} class="flex flex-wrap items-center gap-1">
      <span
        :for={{key, value} <- @labels}
        title={"#{key}: #{value}"}
        class="alternera-pill alternera-pill-indigo inline-block max-w-[14rem] truncate px-1.5 text-[10px] font-normal"
      >
        <span class="opacity-70">{key}:</span> {value}
      </span>
    </div>
    """
  end

  ## Render

  # A definition's versions, one per line: Active, Live and Draft (whether
  # it changed since the Active version), and under release control a note
  # while Active has not gone live yet.
  attr :id, :string, required: true
  attr :versions, :any, required: true, doc: "an `ApiVersions.row()`, nil, :pending or :unknown"
  attr :release_control?, :boolean, required: true

  defp definition_versions(%{versions: :unknown} = assigns) do
    ~H"""
    <span id={@id} class="text-xs text-gray-500 dark:text-gray-300">Could not be read</span>
    """
  end

  defp definition_versions(%{versions: :pending} = assigns) do
    ~H"""
    <span id={@id} class="text-xs text-gray-500 dark:text-gray-300" title="Being read">…</span>
    """
  end

  defp definition_versions(%{versions: nil} = assigns) do
    ~H"""
    <span id={@id} class="text-xs text-gray-500 dark:text-gray-300">—</span>
    """
  end

  defp definition_versions(assigns) do
    %{active: active, live: live} = assigns.versions

    assigns =
      assign(assigns,
        active: active,
        live: live,
        draft: draft_text(assigns.versions),
        pending?: assigns.release_control? and not is_nil(active) and active != live
      )

    ~H"""
    <div id={@id} class="text-xs text-gray-700 dark:text-gray-200 space-y-0.5">
      <div id={"#{@id}-active"}>
        <span class="text-gray-500 dark:text-gray-300">Active</span>
        <span class="font-mono">{@active || "none"}</span>
      </div>
      <div id={"#{@id}-live"}>
        <span class="text-gray-500 dark:text-gray-300">Live</span>
        <span class="font-mono">{@live || "—"}</span>
      </div>
      <div id={"#{@id}-draft"}>
        <span class="text-gray-500 dark:text-gray-300">Draft</span> {@draft}
      </div>
      <div
        :if={@pending?}
        id={"#{@id}-pending"}
        class="text-amber-700 dark:text-amber-400"
      >
        {@active} goes live with the next pipeline release
      </div>
    </div>
    """
  end

  defp api_versions(:unknown, _id), do: :unknown
  defp api_versions(:pending, _id), do: :pending
  defp api_versions(versions, id), do: Map.get(versions, id)

  defp draft_text(%{active: nil}), do: "—"
  defp draft_text(%{draft_changed: true, active: active}), do: "changed since #{active}"
  defp draft_text(%{draft_changed: false, active: active}), do: "same as #{active}"
  defp draft_text(%{draft_changed: nil}), do: "unknown"

  @impl true
  def render(assigns) do
    shown = Enum.filter(assigns.definitions, &in_view?(&1, assigns, assigns.show_only))
    assigns = assign(assigns, :shown, shown)

    ~H"""
    <div id="pipelines-apis-tab" class="w-full space-y-6" data-palette-section="APIs">
      <div class="flex justify-between items-start gap-4">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          OpenAPI definitions of the APIs this tenant runs through the proxy, each compared with the pipelines under its hosts.
        </p>
        <div class="flex items-center gap-2 shrink-0">
          <.alternera_button
            :if={@can_write}
            id="pipelines-apis-traffic"
            variant="secondary"
            size="sm"
            phx-click="open_dialog"
            phx-value-kind="traffic"
            phx-target={@myself}
          >
            <.icon name="hero-signal" class="w-3.5 h-3.5 mr-1" /> From traffic
          </.alternera_button>
          <.alternera_button
            :if={@can_write}
            id="pipelines-apis-generate"
            variant="secondary"
            size="sm"
            phx-click="open_dialog"
            phx-value-kind="generate"
            phx-target={@myself}
          >
            <.icon name="hero-sparkles" class="w-3.5 h-3.5 mr-1" /> Generate
          </.alternera_button>
          <.alternera_button
            :if={@can_write}
            id="pipelines-apis-import"
            variant="secondary"
            size="sm"
            phx-click="open_dialog"
            phx-value-kind="import"
            phx-target={@myself}
          >
            <.icon name="hero-arrow-up-tray" class="w-3.5 h-3.5 mr-1" /> Import
          </.alternera_button>
          <.actions_menu
            :if={@can_write}
            id="pipelines-apis-new-menu"
            palette_scope="New API definition"
            trigger_id="pipelines-apis-new"
            trigger_class="alternera-btn alternera-btn-primary alternera-btn-sm"
            menu_id="pipelines-apis-new-menu-items"
            width="w-48"
          >
            <:trigger>
              <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New
              <.icon name="hero-chevron-down" class="w-3.5 h-3.5 ml-1" />
            </:trigger>
            <:group>
              <button
                type="button"
                id="pipelines-apis-new-api"
                phx-click="open_dialog"
                phx-value-kind="new"
                phx-target={@myself}
                class="alternera-menu-item"
              >
                <.icon name="hero-document-text" class="w-4 h-4 mr-2" /> API
              </button>
              <button
                type="button"
                id="pipelines-apis-new-library"
                phx-click="open_dialog"
                phx-value-kind="library"
                phx-target={@myself}
                class="alternera-menu-item"
              >
                <.icon name="hero-rectangle-stack" class="w-4 h-4 mr-2" /> Schema library
              </button>
            </:group>
          </.actions_menu>
          <.help_link topic={:pipeline_apis} />
        </div>
      </div>

      <.callout :if={@error} id="pipelines-apis-error" kind={:error} size={:sm}>
        <div class="flex items-start justify-between gap-2">
          <span id="pipelines-apis-error-text">{@error}</span>
          <button
            type="button"
            phx-click="dismiss_error"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <.callout
        :if={@import_result}
        id="pipelines-apis-import-result"
        kind={ApiDefinitionForm.import_result_kind(@import_result)}
        size={:sm}
      >
        <:title>Imported {@import_result.definition.name}</:title>
        <div class="flex items-start justify-between gap-2">
          <ApiDefinitionForm.import_summary
            id="pipelines-apis-import-summary"
            result={@import_result}
          />
          <button
            type="button"
            phx-click="dismiss_result"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <.callout
        :if={@generate_result}
        id="pipelines-apis-generate-result"
        kind={if(@generate_result.skipped == [], do: :success, else: :info)}
        size={:sm}
      >
        <:title>Generated {@generate_result.definition.name}</:title>
        <div class="flex items-start justify-between gap-2">
          <div class="space-y-1">
            <p>
              {@generate_result.operations} {if @generate_result.operations == 1,
                do: "operation",
                else: "operations"} written from the pipelines.
            </p>
            <div :if={@generate_result.skipped != []} id="pipelines-apis-generate-skipped">
              <p>Left out, with the reason:</p>
              <ul class="list-disc pl-5">
                <li :for={skip <- @generate_result.skipped}>
                  <span class="font-medium">{skip.name}</span>: {skip.reason}
                </li>
              </ul>
            </div>
          </div>
          <button
            type="button"
            phx-click="dismiss_result"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <%= if @definitions == [] do %>
        <div id="pipelines-apis-card" class="alternera-card">
          <div id="pipelines-apis-empty" class="p-6">
            <.alternera_empty_state
              message="No API definitions"
              description={
                if @can_write,
                  do:
                    "Import an OpenAPI file, or generate one from the pipelines, to see where the API and its pipelines disagree.",
                  else: "This tenant has no API definitions. Tenant admins add them here."
              }
              icon="hero-document-text"
            />
          </div>
        </div>
      <% else %>
        <.quick_filter_empty :if={@shown == []} id="pipelines-apis-none-left">
          {none_left(@show_only, @published_views[@show_only])}
        </.quick_filter_empty>
        <%!-- As the Tests table: sortable columns, a row opening its
             details in place, Edit in the row's gutter. A list, not a
             stream: a tenant has a handful of definitions. --%>
        <div :if={@shown != []} id="pipelines-apis-card" data-palette-section="APIs">
          <.alternera_expandable_table
            id="pipelines-apis-table"
            rows={sorted_definitions(@shown, @sort_field, @sort_direction)}
            row_id={& &1.id}
            row_label={& &1.name}
            timezone={@timezone}
            sort_field={@sort_field}
            sort_direction={@sort_direction}
            sort_event="sort"
            sort_target={@myself}
            expanded_ids={@expanded_ids}
            expand_event="toggle_expand"
            expand_target={@myself}
          >
            <:col
              :let={definition}
              label="Name"
              field={:name}
              sortable={true}
              class="flex-1 min-w-64"
            >
              <div id={"pipelines-api-#{definition.id}"} class="min-w-0 space-y-0.5">
                <div class="flex items-center gap-2 font-medium text-gray-900 dark:text-white">
                  <span class="truncate" title={definition.name}>{definition.name}</span>
                  <.alternera_badge
                    :if={ApiDefinitionForm.schemas_only?(definition)}
                    id={"pipelines-api-library-#{definition.id}"}
                    color="sky"
                    variant="small"
                    title="A schema library: schemas other definitions refer to, no operations and no hosts"
                  >
                    Library
                  </.alternera_badge>
                </div>
                <div
                  class="truncate text-xs text-gray-500 dark:text-gray-300"
                  title={definition.description}
                >
                  <span class="font-mono">{definition.namespace}</span>
                  <span :if={definition.description not in [nil, ""]}>
                    · {definition.description}
                  </span>
                </div>
                <%!-- Where it answers, on a window too narrow for the Hosts
                     column. --%>
                <div
                  :if={not ApiDefinitionForm.schemas_only?(definition)}
                  class="lg:hidden truncate font-mono text-xs text-gray-500 dark:text-gray-300"
                >
                  {ApiDefinitionForm.hosts_text(definition, @sites)}{definition.base_path}
                </div>
                <%!-- The counts the columns used to hold; a library has
                     only schemas. --%>
                <div
                  id={"pipelines-api-counts-#{definition.id}"}
                  class="truncate text-xs text-gray-600 dark:text-gray-300 tabular-nums"
                >
                  <%= if not ApiDefinitionForm.schemas_only?(definition) do %>
                    <span id={"pipelines-api-operations-#{definition.id}"}>{counted(
                      ApiDefinitionForm.operation_count(definition.document),
                      "operation"
                    )}</span>
                    ·
                    <span id={"pipelines-api-examples-#{definition.id}"}>{counted(
                      example_count(@example_counts, definition.id),
                      "example"
                    )}</span> ·
                  <% end %>
                  <span id={"pipelines-api-schemas-#{definition.id}"}>{counted(
                    schema_count(@schemas_by_namespace, definition),
                    "schema"
                  )}</span>
                </div>
                <.label_pills
                  id={"pipelines-api-labels-#{definition.id}"}
                  labels={sorted_labels(definition)}
                />
              </div>
            </:col>
            <:col :let={definition} label="Hosts" class="hidden lg:block w-64">
              <div
                id={"pipelines-api-hosts-#{definition.id}"}
                class="break-words text-gray-700 dark:text-gray-200"
              >
                <.definition_hosts definition={definition} sites={@sites} />
              </div>
            </:col>
            <:col :let={definition} label="Drift" class="w-40">
              <.drift_cell
                id={"pipelines-api-drift-#{definition.id}"}
                drift={ApiDefinitionDrifts.get(@drifts, definition.id)}
              />
            </:col>
            <:col :let={definition} label="Version" class="hidden md:block w-40">
              <.version_cell
                id={"pipelines-api-revision-#{definition.id}"}
                definition={definition}
                release={Map.get(@releases, definition.id, :pending)}
              />
              <.definition_versions
                id={"pipelines-api-versions-#{definition.id}"}
                versions={api_versions(@api_versions, definition.id)}
                release_control?={@release_control?}
              />
            </:col>
            <:col
              :let={_definition}
              label="Updated"
              type="datetime"
              field={:updated_at}
              sortable={true}
              class="hidden 2xl:block w-52"
            >
            </:col>

            <:row_action :let={definition}>
              <%!-- Edit without opening the row, as on a test's row. --%>
              <button
                :if={@can_write}
                id={"pipelines-api-edit-#{definition.id}"}
                type="button"
                data-no-expand
                data-palette-exclude
                phx-click="edit"
                phx-value-id={definition.id}
                phx-target={@myself}
                title="Edit"
                aria-label={"Edit #{definition.name}"}
                class="alternera-icon-btn p-1"
              >
                <.icon name="hero-pencil-square" class="h-4 w-4" />
              </button>
            </:row_action>

            <:expanded :let={definition}>
              <ApiDefinitionDetails.definition_details
                definition={definition}
                drift={ApiDefinitionDrifts.get(@drifts, definition.id)}
                release={Map.get(@releases, definition.id, :pending)}
                details={Map.get(@details, definition.id)}
                schemas={schemas_of(@schemas_by_namespace, definition.namespace)}
                component_schemas={ApiDefinitionForm.component_schema_names(definition.document)}
                open={Map.get(@open_operations, definition.id, MapSet.new())}
                selected={@selected_examples}
                can_write={@can_write}
                history?={@history?}
                tenant_id={@tenant_id}
                timezone={@timezone}
                myself={@myself}
                current_user={@current_user}
              />
            </:expanded>
          </.alternera_expandable_table>
        </div>
      <% end %>

      <%!-- Schemas no definition owns: names stored before a schema's name
           took a namespace, or a namespace without a definition. --%>
      <section :if={@loose_schemas != []} id="pipelines-apis-loose-schemas" class="space-y-2">
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-200">
          Schemas not in a definition
        </h3>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Their names have no namespace an API definition owns. They stay usable and editable.
        </p>
        <div class="alternera-card overflow-x-auto">
          <table id="pipelines-apis-loose-schemas-table" class="alternera-table text-sm">
            <thead>
              <tr>
                <th>Name</th>
                <th>Description</th>
                <th class="text-right">Revision</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={schema <- @loose_schemas} id={"pipelines-apis-loose-schema-#{schema.id}"}>
                <td class="whitespace-nowrap">
                  <button
                    type="button"
                    id={"pipelines-apis-loose-schema-open-#{schema.id}"}
                    data-workbench-open={SchemaItem.key(@tenant_id, schema.id)}
                    class="font-mono text-blue-700 dark:text-blue-300 hover:underline"
                  >
                    {schema.name}
                  </button>
                </td>
                <td class="min-w-[12rem] text-gray-700 dark:text-gray-200">
                  {schema.description}
                </td>
                <td class="text-right tabular-nums">{schema.revision}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <.alternera_modal
        :if={@can_write}
        id="pipelines-apis-dialog"
        show={@dialog != nil}
        title={dialog_title(@dialog, @library?)}
        on_cancel="cancel"
        on_cancel_target={@myself}
        size="lg"
      >
        <:body>
          <.form
            for={@form}
            id="pipelines-apis-dialog-form"
            phx-change="validate"
            phx-submit="save"
            phx-target={@myself}
            class="space-y-4"
          >
            <p
              :if={@dialog == :generate}
              id="pipelines-apis-generate-note"
              class="text-sm text-gray-600 dark:text-gray-300"
            >
              {if(@generate_from && @generate_from.only?,
                do:
                  "Writes the pipeline's operations, from its method and its path template or exact path, with its path parameters and the bodies its Validate JSON steps check.",
                else:
                  "Writes an operation for every stored pipeline under the hosts that has a method and a path template or exact path, with its path parameters and the bodies its Validate JSON steps check."
              )}
            </p>

            <div
              :if={@dialog == :generate and @generate_from}
              class="flex justify-center"
            >
              <div
                id="pipelines-apis-generate-scope"
                role="radiogroup"
                aria-label="Which pipelines to write"
                class="alternera-segmented"
              >
                <button
                  type="button"
                  id="pipelines-apis-generate-scope-pipeline"
                  role="radio"
                  aria-checked={to_string(@generate_from.only?)}
                  phx-click="set_generate_scope"
                  phx-value-scope="pipeline"
                  phx-target={@myself}
                  class="alternera-segment px-3"
                >
                  Only {@generate_from.name}
                </button>
                <button
                  type="button"
                  id="pipelines-apis-generate-scope-all"
                  role="radio"
                  aria-checked={to_string(not @generate_from.only?)}
                  phx-click="set_generate_scope"
                  phx-value-scope="all"
                  phx-target={@myself}
                  class="alternera-segment px-3"
                >
                  Every pipeline under the hosts
                </button>
              </div>
            </div>

            <p
              :if={@dialog == :traffic}
              id="pipelines-apis-traffic-note"
              class="text-sm text-gray-600 dark:text-gray-300"
            >
              Reads the requests recorded to the hosts in the last {Traffic.window_days()} days (the newest {Traffic.limit()}) and writes an operation for each method and path, with the parameters seen and the JSON bodies' schemas. Values are never written into it. It opens unsaved, for you to review before saving.
            </p>

            <div :if={@dialog == :import} id="pipelines-apis-upload">
              <label
                for={@uploads.openapi.ref}
                class="block text-sm font-medium text-gray-700 dark:text-gray-200"
              >
                OpenAPI file
              </label>
              <p class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">
                OpenAPI 3.0 or 3.1, JSON or YAML. A 3.0 file is converted to 3.1, and its
                <code class="font-mono">components.schemas</code> become schemas under the namespace.
              </p>
              <%!-- The browser's own input is hidden: its "Choose File No
                   file chosen" does not look like a control. --%>
              <.live_file_input upload={@uploads.openapi} class="hidden" />
              <div class="mt-2 flex flex-wrap items-center gap-2">
                <label
                  :if={@uploads.openapi.entries == []}
                  for={@uploads.openapi.ref}
                  id="pipelines-apis-upload-choose"
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm cursor-pointer"
                >
                  <.icon name="hero-arrow-up-tray" class="w-4 h-4 mr-1" /> Choose a file…
                </label>
                <span
                  :for={entry <- @uploads.openapi.entries}
                  id="pipelines-apis-upload-file"
                  class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-200"
                >
                  <.icon name="hero-document" class="w-3.5 h-3.5 text-gray-400" />
                  <span class="font-mono">{entry.client_name}</span>
                  <button
                    type="button"
                    phx-click="cancel_upload"
                    phx-value-ref={entry.ref}
                    phx-target={@myself}
                    aria-label="Choose another file"
                    title="Choose another file"
                    class="alternera-icon-btn"
                  >
                    <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
                  </button>
                </span>
                <span
                  :if={@uploads.openapi.entries == []}
                  class="text-xs text-gray-500 dark:text-gray-300"
                >
                  No file chosen
                </span>
              </div>
              <.error :for={error <- upload_errors(@uploads.openapi)}>
                {upload_error_text(error)}
              </.error>
              <.error :for={error <- entry_errors(@uploads.openapi)}>
                {upload_error_text(error)}
              </.error>
            </div>

            <div :if={@dialog == :new} class="flex justify-center">
              <div
                id="pipelines-apis-dialog-kind"
                role="radiogroup"
                aria-label="What to create"
                class="alternera-segmented"
              >
                <button
                  type="button"
                  id="pipelines-apis-dialog-kind-api"
                  role="radio"
                  aria-checked={to_string(not @library?)}
                  phx-click="set_definition_kind"
                  phx-value-kind="api"
                  phx-target={@myself}
                  class="alternera-segment px-3"
                >
                  API
                </button>
                <button
                  type="button"
                  id="pipelines-apis-dialog-kind-library"
                  role="radio"
                  aria-checked={to_string(@library?)}
                  phx-click="set_definition_kind"
                  phx-value-kind="library"
                  phx-target={@myself}
                  class="alternera-segment px-3"
                >
                  Schema library
                </button>
              </div>
            </div>

            <ApiDefinitionForm.fields
              form={@form}
              sites={@sites}
              form_error={@form_error}
              target={@myself}
              library={@dialog == :new and @library?}
            />

            <.input
              :if={@dialog in [:generate, :traffic]}
              field={@form[:title]}
              id="pipelines-apis-generate-title"
              type="text"
              label="Title"
              placeholder="The name, when left blank"
            />
          </.form>
        </:body>
        <:actions>
          <.alternera_button
            id="pipelines-apis-dialog-cancel"
            type="button"
            variant="secondary"
            phx-click="cancel"
            phx-target={@myself}
          >
            Cancel
          </.alternera_button>
          <.alternera_button
            id="pipelines-apis-dialog-save"
            type="submit"
            variant="primary"
            form="pipelines-apis-dialog-form"
            disabled={@inferring}
          >
            {if(@inferring, do: "Inferring…", else: submit_label(@dialog))}
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
