defmodule AlterneraWeb.PipelinesLive.ApiDefinitionDetails do
  @moduledoc """
  An API definition to read: what a row of the APIs tab
  (`PipelinesLive.ApiDefinitionsTab`) shows when it is opened, for
  everyone who may read the definition. The tab reads the data and keeps
  the state; this draws it, and its only events are the tab's (`edit`,
  `delete`, `toggle_api_operation`, `select_example`, sent to `myself`).

    * A line of facts: the namespace, what the document depends on
      (`Versions.dependencies/1`) and the newest release, with Edit, Docs
      (`Workbench.ApiDocsItem`, or `PipelinesLive.ApiDocsLive` with the
      Workbench off), History and Delete beside it.
    * The operations (`Operations.list/1`), one line each: method, path,
      summary and whether it drifts ("Not
      implemented" when no pipeline answers it, else
      `ApiDefinitionComponents.drift_pill/1`). A line unfolds in place:
      the summary and description, Open in the docs (at that operation),
      the pipelines its request goes
      through (the drift row's chain, each linking to its flow), the
      examples in the order set by hand (`ApiExample.position`; a
      lone one named in plain text, two to four as a segmented control,
      more as a select)
      with the picked one's request (`ExampleRequest.build/3`, as Try
      would send it: method, path and query, headers, body) beside the
      responses it expects, its fit in words
      (`ApiDefinitionComponents.example_fit/1`) and, with the Workbench
      on, Open (`Workbench.ExampleItem`) and Try (`Workbench.ReplayItem`,
      as the editor's Try), and the drift facts that differ
      (`ApiDefinitionComponents.fact_table/1`).
    * The examples of operations the document no longer has.
    * The schemas the definition owns, each registry schema opening its
      Workbench tab, then the document's own `components.schemas` by name.
    * Its id and when it was made and saved.

  Each part says so while it is being read ("…") and when it could not be.
  """
  use AlterneraWeb, :html

  require Logger

  import AlterneraWeb.PipelinesLive.ApiDefinitionComponents

  alias Alternera.Pipelines.ApiDefinitions.ExampleRequest
  alias Alternera.Pipelines.ApiDefinitions.Operations
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias AlterneraWeb.PipelinesLive.ApiDocsLive
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraWeb.Workbench.ApiDocsItem
  alias AlterneraWeb.Workbench.ExampleItem
  alias AlterneraWeb.Workbench.ReplayItem
  alias AlterneraWeb.Workbench.SchemaItem

  @log "[PipelinesLive.ApiDefinitionDetails]"

  attr :definition, :map, required: true

  attr :drift, :any,
    required: true,
    doc: "`ApiDefinitionsTab`'s drift of it, nil until it is read"

  attr :release, :any, required: true, doc: "its newest release, `:pending` until read"
  attr :details, :any, required: true, doc: "`%{examples: rows | :error}`, nil until read"
  attr :schemas, :any, required: true, doc: "the schemas it owns, or `:unknown`"

  attr :component_schemas, :list,
    default: [],
    doc: "the names under the document's own `components.schemas`"

  attr :open, :any, required: true, doc: "a MapSet of the unfolded operations' keys"
  attr :selected, :map, required: true, doc: "the tab's `selected_examples`"
  attr :can_write, :boolean, required: true
  attr :workbench?, :boolean, required: true
  attr :history?, :boolean, required: true
  attr :tenant_id, :string, required: true
  attr :timezone, :string, required: true
  attr :myself, :any, required: true
  attr :current_user, :any, required: true, doc: "the actor of the Access section's save"

  @doc """
  An opened row: the definition to read. Its facts and actions, its
  operations (each unfolding its examples and drift), its schemas, and
  its id and times. Nothing here writes but Delete.
  """
  def definition_details(assigns) do
    document = if is_map(assigns.definition.document), do: assigns.definition.document, else: %{}
    operations = Operations.list(document)
    keys = MapSet.new(operations, & &1.key)

    examples =
      case assigns.details do
        nil -> nil
        %{examples: rows} -> rows
      end

    {by_operation, detached} =
      case examples do
        rows when is_list(rows) ->
          # In the listing's order (`ApiExamples.Listing`: each operation's
          # by the position set by hand), which the grouping keeps: the first
          # is the one an opened operation shows.
          {Enum.group_by(rows, & &1.example.operation),
           Enum.reject(rows, &MapSet.member?(keys, &1.example.operation))}

        _unread ->
          {%{}, []}
      end

    assigns =
      assign(assigns,
        document: document,
        operations: Enum.with_index(operations),
        examples: examples,
        by_operation: by_operation,
        detached: detached,
        dependencies: dependencies_text(document)
      )

    ~H"""
    <div id={"pipelines-api-details-#{@definition.id}"} class="space-y-4 text-sm">
      <div :if={@definition.description not in [nil, ""]} class="text-gray-700 dark:text-gray-200">
        {@definition.description}
      </div>

      <div class="flex flex-wrap items-center justify-between gap-2">
        <p
          id={"pipelines-api-details-facts-#{@definition.id}"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          Namespace <span class="font-mono">{@definition.namespace}</span>
          <span :if={@dependencies} id={"pipelines-api-details-depends-#{@definition.id}"}>
            · depends on <span class="font-mono">{@dependencies}</span>
          </span>
          <span :if={is_map(@release)} id={"pipelines-api-details-released-#{@definition.id}"}>
            · released <span class="font-mono">{@release.version}</span>
            by {@release.by}, {FormatHelpers.format_timestamp(@release.at, @timezone)}
          </span>
          <span :if={@release == nil}>· not released yet</span>
        </p>
        <div class="flex flex-wrap items-center gap-2">
          <.alternera_button
            :if={@can_write and @workbench?}
            id={"pipelines-api-details-edit-#{@definition.id}"}
            size="sm"
            phx-click="edit"
            phx-value-id={@definition.id}
            phx-target={@myself}
          >
            <.icon name="hero-pencil-square" class="mr-1 h-4 w-4" /> Edit
          </.alternera_button>
          <%!-- The docs (`Workbench.ApiDocsItem`, the Docs page with the
               Workbench off), for everyone who may read the definition. A
               link styled as a button: it navigates without the Workbench. --%>
          <.link
            id={"pipelines-api-docs-#{@definition.id}"}
            navigate={ApiDocsLive.path(@definition.id, @tenant_id)}
            data-workbench-open={ApiDocsItem.key(@tenant_id, @definition.id)}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            <.icon name="hero-book-open" class="mr-1 h-4 w-4" /> Docs
          </.link>
          <%!-- The definition's versions (`Workbench.ApiDefinitionHistoryItem`),
               for everyone who may read it; restoring asks for write access
               there. --%>
          <.alternera_button
            :if={@history?}
            id={"pipelines-api-history-#{@definition.id}"}
            variant="secondary"
            size="sm"
            data-workbench-open={ApiDefinitionHistoryItem.key(@tenant_id, @definition.id)}
          >
            <.icon name="hero-clock" class="mr-1 h-4 w-4" /> History
          </.alternera_button>
          <.alternera_button
            :if={@can_write}
            id={"pipelines-api-delete-#{@definition.id}"}
            variant="danger-outline"
            size="sm"
            phx-click="delete"
            phx-value-id={@definition.id}
            phx-target={@myself}
            data-confirm={"Delete the API definition #{@definition.name}? Its schemas stay in the registry, and its revisions stay readable for the releases that pinned them."}
          >
            <.icon name="hero-trash" class="mr-1 h-4 w-4" /> Delete
          </.alternera_button>
        </div>
      </div>

      <.live_component
        module={AlterneraWeb.PipelinesLive.ApiDefinitionAccess}
        id={"pipelines-api-access-component-#{@definition.id}"}
        definition={@definition}
        can_write={@can_write}
        tenant_id={@tenant_id}
        current_user={@current_user}
        parent={@myself}
      />

      <div :if={@operations != []} class="space-y-1">
        <h4 class="font-medium text-gray-900 dark:text-white">
          Operations ({length(@operations)})
        </h4>
        <ul
          id={"pipelines-api-details-operations-#{@definition.id}"}
          class="divide-y divide-gray-200 rounded border border-gray-200 dark:divide-gray-700 dark:border-gray-700"
        >
          <li :for={{operation, index} <- @operations}>
            <.operation_line
              id={"pipelines-api-op-#{@definition.id}-#{index}"}
              definition={@definition}
              document={@document}
              operation={operation}
              open={MapSet.member?(@open, operation.key)}
              examples={
                if(is_list(@examples), do: Map.get(@by_operation, operation.key, []), else: @examples)
              }
              selected={Map.get(@selected, {@definition.id, operation.key})}
              drift={@drift}
              tenant_id={@tenant_id}
              workbench?={@workbench?}
              myself={@myself}
            />
          </li>
        </ul>
      </div>

      <%!-- Examples whose operation the document no longer has: no line
           above shows them. --%>
      <div
        :if={@detached != []}
        id={"pipelines-api-details-detached-#{@definition.id}"}
        class="space-y-1"
      >
        <h4 class="font-medium text-gray-900 dark:text-white">
          Examples of operations the document no longer has ({length(@detached)})
        </h4>
        <ul class="space-y-0.5 text-xs">
          <li :for={row <- @detached} class="flex flex-wrap items-center gap-2">
            <span class="font-mono text-gray-700 dark:text-gray-200">{row.example.operation}</span>
            <button
              :if={@workbench?}
              type="button"
              id={"pipelines-api-detached-open-#{row.example.id}"}
              data-workbench-open={ExampleItem.key(@tenant_id, row.example.id)}
              class="font-mono text-blue-700 dark:text-blue-300 hover:underline"
            >
              {row.example.key}
            </button>
            <span :if={not @workbench?} class="font-mono">{row.example.key}</span>
            <.example_fit row={row} />
          </li>
        </ul>
      </div>

      <div
        :if={@schemas == :unknown or @schemas != [] or @component_schemas != []}
        id={"pipelines-api-details-schemas-#{@definition.id}"}
        class="space-y-1"
      >
        <h4 class="font-medium text-gray-900 dark:text-white">
          Schemas<span :if={is_list(@schemas)}> ({length(@schemas) + length(@component_schemas)})</span>
        </h4>
        <p :if={@schemas == :unknown} class="text-xs text-gray-500 dark:text-gray-300">
          The schemas could not be read.
        </p>
        <ul
          :if={is_list(@schemas) or @component_schemas != []}
          class="flex flex-wrap gap-x-4 gap-y-1 text-xs"
        >
          <li :for={schema <- if(is_list(@schemas), do: @schemas, else: [])}>
            <button
              :if={@workbench?}
              type="button"
              id={"pipelines-api-schema-open-#{schema.id}"}
              data-workbench-open={SchemaItem.key(@tenant_id, schema.id)}
              title={schema.description}
              class="font-mono text-blue-700 dark:text-blue-300 hover:underline"
            >
              {schema.name}
            </button>
            <span :if={not @workbench?} class="font-mono" title={schema.description}>
              {schema.name}
            </span>
          </li>
          <li
            :for={name <- @component_schemas}
            id={"pipelines-api-component-schema-#{@definition.id}-#{name}"}
            class="font-mono"
            title="In the document's components.schemas"
          >
            {name}
          </li>
        </ul>
      </div>

      <div class="flex flex-wrap items-center gap-x-1 text-xs text-gray-600 dark:text-gray-300">
        <span>ID</span>
        <span class="font-mono">{@definition.id}</span>
        <.copy_button
          id={"copy-api-definition-id-#{@definition.id}"}
          text={@definition.id}
          size={:sm}
        />
        <span :if={@definition.inserted_at}>
          · Created {FormatHelpers.format_timestamp(@definition.inserted_at, @timezone)}
        </span>
        <span :if={@definition.updated_at}>
          · Updated {FormatHelpers.format_timestamp(@definition.updated_at, @timezone)}
        </span>
      </div>
    </div>
    """
  end

  # What the document says it depends on, in words; nil with nothing (or
  # with a key the editor refuses, which it says there).
  defp dependencies_text(document) do
    case Versions.dependencies(document) do
      {:ok, deps} when map_size(deps) > 0 ->
        deps
        |> Enum.sort()
        |> Enum.map_join(", ", fn {namespace, range} -> "#{namespace} #{range}" end)

      _none_or_unreadable ->
        nil
    end
  end

  attr :id, :string, required: true
  attr :definition, :map, required: true
  attr :document, :map, required: true
  attr :operation, :map, required: true, doc: "an `ApiDefinitions.Operations` operation"
  attr :open, :boolean, required: true
  attr :examples, :any, required: true, doc: "its `Listing` rows, `:error`, or nil until read"
  attr :selected, :any, required: true, doc: "the picked example's id, nil for the first"
  attr :drift, :any, required: true, doc: "the definition's drift, nil until read"
  attr :tenant_id, :string, required: true
  attr :workbench?, :boolean, required: true
  attr :myself, :any, required: true

  # One operation of an opened row: a line that says what it is
  # and whether it drifts; unfolded, its description, its
  # examples and the facts that differ. Read-only.
  defp operation_line(assigns) do
    drift_row =
      case assigns.drift do
        {:ok, %{rows: drift_rows}} -> Map.get(drift_rows, assigns.operation.key)
        _unread -> nil
      end

    picked =
      case assigns.examples do
        [first | _] = listed ->
          Enum.find(listed, &(to_string(&1.example.id) == assigns.selected)) || first

        _none ->
          nil
      end

    assigns =
      assign(assigns,
        row: drift_row,
        picked: picked,
        description: operation_description(assigns.document, assigns.operation)
      )

    ~H"""
    <button
      type="button"
      id={@id <> "-toggle"}
      phx-click="toggle_api_operation"
      phx-value-id={@definition.id}
      phx-value-operation={@operation.key}
      phx-target={@myself}
      aria-expanded={to_string(@open)}
      class="flex w-full items-center gap-2 px-3 py-1.5 text-left hover:bg-gray-50 dark:hover:bg-gray-700/40"
    >
      <.disclosure_chevron open={@open} size={:sm} spin={false} class="shrink-0 text-gray-400" />
      <.method_pill method={@operation.method} />
      <span class="max-w-[50%] shrink-0 truncate font-mono text-gray-900 dark:text-white">
        {@operation.path}
      </span>
      <span
        class="min-w-0 flex-1 truncate text-xs text-gray-500 dark:text-gray-300"
        title={@operation.summary}
      >
        {@operation.summary}
      </span>
      <%= cond do %>
        <% @drift == nil -> %>
          <span
            id={@id <> "-drift"}
            class="shrink-0 text-xs text-gray-400 dark:text-gray-500"
            title="Reading the drift…"
          >
            …
          </span>
        <% @row == nil -> %>
          <span
            id={@id <> "-drift"}
            class="shrink-0 text-xs text-gray-500 dark:text-gray-300"
            title="The drift report could not be made"
          >
            ?
          </span>
        <% @row.link.kind == :not_implemented -> %>
          <.kind_pill id={@id <> "-drift"} kind={:not_implemented} />
        <% true -> %>
          <.drift_pill id={@id <> "-drift"} row={@row} />
      <% end %>
    </button>

    <div :if={@open} id={@id <> "-details"} class="space-y-3 px-3 pb-3 pl-9 pt-1">
      <div
        :if={@operation.summary || @description}
        class="space-y-1 text-xs text-gray-700 dark:text-gray-200"
      >
        <p :if={@operation.summary} class="font-medium">{@operation.summary}</p>
        <p :if={@description} class="whitespace-pre-line">{@description}</p>
      </div>

      <.link
        id={@id <> "-docs"}
        navigate={ApiDocsLive.path(@definition.id, @tenant_id, @operation.key)}
        data-workbench-open={ApiDocsItem.key(@tenant_id, @definition.id, @operation.key)}
        class="inline-flex items-center gap-1 text-xs text-blue-700 hover:underline dark:text-blue-300"
      >
        <.icon name="hero-book-open" class="h-3.5 w-3.5" /> Open in the docs
      </.link>

      <%!-- The pipelines the operation's request goes through, the last
           one answering (`Links`), as the Workbench's Drift tab draws
           them. `data-workbench-open`: with the Workbench on, a tab
           instead of the page. --%>
      <div
        :if={@row && @row.link.chain != []}
        id={@id <> "-pipelines"}
        class="flex flex-wrap items-center gap-1 text-xs"
      >
        <span class="text-gray-500 dark:text-gray-300">Pipelines</span>
        <%= for {pipeline, position} <- Enum.with_index(@row.link.chain) do %>
          <.icon :if={position > 0} name="hero-chevron-right" class="w-3 h-3 text-gray-400" />
          <.link
            id={@id <> "-pipeline-#{position}"}
            navigate={FlowComponents.flow_path(pipeline.id, nil, tenant_id: @tenant_id)}
            data-workbench-open={FlowComponents.workbench_key(pipeline.id)}
            title={
              if position == length(@row.link.chain) - 1,
                do: "The endpoint: its Implementation answers",
                else: "Continues to the next pipeline"
            }
            class="text-blue-700 dark:text-blue-300 hover:underline"
          >
            {pipeline.name}
          </.link>
        <% end %>
      </div>

      <div id={@id <> "-example-rows"} class="space-y-2">
        <p class="text-xs font-medium text-gray-700 dark:text-gray-200">
          {if match?([_one], @examples), do: "Example", else: "Examples"}
        </p>
        <%= case @examples do %>
          <% nil -> %>
            <p class="text-xs text-gray-500 dark:text-gray-300">Reading the examples…</p>
          <% :error -> %>
            <p id={@id <> "-examples-unread"} class="text-xs text-gray-500 dark:text-gray-300">
              The examples could not be read.
            </p>
          <% [] -> %>
            <p id={@id <> "-examples-none"} class="text-xs text-gray-500 dark:text-gray-300">
              It has no examples.
            </p>
          <% [row] -> %>
            <%!-- One example needs no picker: a lone selected segment reads
                 as a button that does nothing. Its key is plain text. --%>
            <p
              id={"pipelines-api-example-#{row.example.id}"}
              class="font-mono text-xs text-gray-900 dark:text-white"
            >
              {row.example.key}
            </p>
            <.example_view
              id={@id <> "-example"}
              row={@picked}
              definition={@definition}
              document={@document}
              tenant_id={@tenant_id}
              workbench?={@workbench?}
            />
          <% rows when length(rows) > 4 -> %>
            <%!-- Past four, a row of buttons wraps into a block where the
                 picked one is lost: a select, in the same order. A plain
                 <form>, as it only carries the change event. --%>
            <form
              id={@id <> "-example-select-form"}
              phx-change="select_example"
              phx-target={@myself}
            >
              <input type="hidden" name="definition_id" value={@definition.id} />
              <input type="hidden" name="operation" value={@operation.key} />
              <select
                id={@id <> "-example-select"}
                name="example"
                aria-label={"The examples of #{@operation.key}"}
                class="alternera-input-sm w-72 max-w-full font-mono"
              >
                <option
                  :for={row <- rows}
                  id={"pipelines-api-example-#{row.example.id}"}
                  value={row.example.id}
                  selected={row.example.id == @picked.example.id}
                >
                  {row.example.key}
                </option>
              </select>
            </form>
            <.example_view
              id={@id <> "-example"}
              row={@picked}
              definition={@definition}
              document={@document}
              tenant_id={@tenant_id}
              workbench?={@workbench?}
            />
          <% rows -> %>
            <div
              id={@id <> "-example-picker"}
              role="radiogroup"
              aria-label={"The examples of #{@operation.key}"}
              class="alternera-segmented max-w-full flex-wrap"
            >
              <button
                :for={row <- rows}
                type="button"
                id={"pipelines-api-example-#{row.example.id}"}
                role="radio"
                aria-checked={to_string(row.example.id == @picked.example.id)}
                phx-click="select_example"
                phx-value-id={@definition.id}
                phx-value-operation={@operation.key}
                phx-value-example={row.example.id}
                phx-target={@myself}
                title={row.summary}
                class="alternera-segment px-3 font-mono"
              >
                {row.example.key}
              </button>
            </div>
            <.example_view
              id={@id <> "-example"}
              row={@picked}
              definition={@definition}
              document={@document}
              tenant_id={@tenant_id}
              workbench?={@workbench?}
            />
        <% end %>
      </div>

      <div id={@id <> "-drift-facts"} class="space-y-1">
        <p class="text-xs font-medium text-gray-700 dark:text-gray-200">Drift</p>
        <%= cond do %>
          <% @drift == nil -> %>
            <p class="text-xs text-gray-500 dark:text-gray-300">Reading the drift…</p>
          <% @row == nil -> %>
            <p id={@id <> "-drift-unread"} class="text-xs text-gray-500 dark:text-gray-300">
              The drift could not be read.
            </p>
          <% @row.link.kind == :not_implemented -> %>
            <p class="text-xs text-gray-600 dark:text-gray-300">No pipeline answers it.</p>
          <% @row.facts == [] -> %>
            <p class="text-xs text-gray-600 dark:text-gray-300">
              The definition and the pipeline agree on every fact.
            </p>
          <% true -> %>
            <div class="overflow-x-auto">
              <.fact_table id={@id <> "-facts"} facts={@row.facts} />
            </div>
        <% end %>
      </div>
    </div>
    """
  end

  # An operation's `description` as the document writes it; nil without
  # one (or behind a `$ref` this does not follow).
  defp operation_description(document, operation) do
    with %{} = paths <- document["paths"],
         %{} = item <- paths[operation.path],
         %{} = written <- item[String.downcase(operation.method)],
         description when is_binary(description) and description != "" <- written["description"] do
      description
    else
      _none -> nil
    end
  end

  attr :id, :string, required: true
  attr :row, :map, required: true, doc: "an `ApiExamples.Listing` row"
  attr :definition, :map, required: true
  attr :document, :map, required: true
  attr :tenant_id, :string, required: true
  attr :workbench?, :boolean, required: true

  # One example to read: its summary and fit, the request it sends
  # (`ExampleRequest.build/3`, as Try would send it) beside the responses
  # it expects.
  defp example_view(assigns) do
    body = assigns.row.example.body || %{}

    built =
      ExampleRequest.build(
        assigns.document,
        %{operation: assigns.row.example.operation, body: body},
        base_path: assigns.definition.base_path
      )

    responses =
      case body["responses"] do
        list when is_list(list) -> list |> Enum.filter(&is_map/1) |> Enum.with_index()
        _none -> []
      end

    assigns =
      assign(assigns,
        request: built,
        responses: responses,
        description: if(is_binary(body["description"]), do: body["description"])
      )

    ~H"""
    <div id={@id} data-example={@row.example.id} class="space-y-2 text-xs">
      <div class="flex flex-wrap items-center gap-2">
        <span :if={@row.summary} class="text-gray-700 dark:text-gray-200">{@row.summary}</span>
        <span id={@id <> "-fit"} class="inline-flex flex-wrap items-center gap-1">
          <.example_fit row={@row} />
        </span>
        <button
          :if={@workbench?}
          type="button"
          id={@id <> "-open"}
          data-workbench-open={ExampleItem.key(@tenant_id, @row.example.id)}
          title={"Open #{@row.example.key} in its editor"}
          class="text-blue-700 dark:text-blue-300 hover:underline"
        >
          Open
        </button>
        <%!-- As the editor's Try: the example as a request in the Replay tab. --%>
        <button
          :if={@workbench? and @row.missing == []}
          type="button"
          id={@id <> "-try"}
          data-workbench-open={ReplayItem.key_for(%{example: %{example_id: @row.example.id}})}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Try
        </button>
      </div>
      <p :if={@description} class="whitespace-pre-line text-gray-600 dark:text-gray-300">
        {@description}
      </p>
      <ul
        :if={@row.missing != [] or @row.misfits != []}
        id={@id <> "-findings"}
        class="list-disc pl-5 text-gray-600 dark:text-gray-300"
      >
        <li :for={what <- @row.missing}>The definition no longer has {what}</li>
        <li :for={misfit <- @row.misfits}>
          {misfit.at}<span :if={misfit.path != "$"} class="font-mono"> {misfit.path}</span>: {misfit.message}
        </li>
      </ul>

      <div class="grid gap-3 lg:grid-cols-2">
        <div
          id={@id <> "-request"}
          class="min-w-0 space-y-2 rounded border border-gray-200 p-3 dark:border-gray-700"
        >
          <p class="font-medium text-gray-700 dark:text-gray-200">Request</p>
          <%= case @request do %>
            <% {:ok, request} -> %>
              <div class="flex items-start gap-2">
                <.method_pill method={request.method} />
                <span
                  id={@id <> "-request-path"}
                  class="min-w-0 break-all font-mono text-gray-900 dark:text-white"
                >
                  {request_target(request.url)}
                </span>
              </div>
              <.alternera_detail_list
                :if={request.headers != %{}}
                layout="rows"
                size="xs"
                label_width="w-40"
              >
                <:item
                  :for={{name, value} <- Enum.sort(request.headers)}
                  label={name}
                  class="font-mono break-all"
                >
                  {value}
                </:item>
              </.alternera_detail_list>
              <.code_block
                :if={request.body not in [nil, ""]}
                id={@id <> "-request-body"}
                title="Copy the body"
                label="Request body"
                phx-no-format
              >{pretty(request.body)}</.code_block>
              <p :if={request.body in [nil, ""]} class="text-gray-500 dark:text-gray-300">
                No body.
              </p>
              <p
                :if={request.gaps != []}
                id={@id <> "-request-gaps"}
                class="text-gray-500 dark:text-gray-300"
              >
                Left to fill in: {Enum.join(request.gaps, "; ")}.
              </p>
            <% {:error, :no_operation} -> %>
              <p id={@id <> "-request-unbuilt"} class="text-gray-500 dark:text-gray-300">
                The document no longer has this operation, so the request cannot be shown.
              </p>
          <% end %>
        </div>

        <div
          id={@id <> "-expects"}
          class="min-w-0 space-y-3 rounded border border-gray-200 p-3 dark:border-gray-700"
        >
          <p class="font-medium text-gray-700 dark:text-gray-200">Expects</p>
          <p :if={@responses == []} class="text-gray-500 dark:text-gray-300">
            It names no response.
          </p>
          <div
            :for={{response, index} <- @responses}
            id={@id <> "-response-#{index}"}
            class="space-y-2"
          >
            <div class="flex flex-wrap items-center gap-2">
              <.alternera_badge color="gray" class="font-mono">
                {response["status"]}
              </.alternera_badge>
              <span :if={response["mediaType"]} class="font-mono text-gray-600 dark:text-gray-300">
                {response["mediaType"]}
              </span>
            </div>
            <.alternera_detail_list
              :if={is_map(response["headers"]) and response["headers"] != %{}}
              layout="rows"
              size="xs"
              label_width="w-40"
            >
              <:item
                :for={{name, value} <- Enum.sort(response["headers"])}
                label={name}
                class="font-mono break-all"
              >
                {value_text(value)}
              </:item>
            </.alternera_detail_list>
            <%= case example_value(response) do %>
              <% nil -> %>
                <p class="text-gray-500 dark:text-gray-300">No body.</p>
              <% text -> %>
                <.code_block
                  id={@id <> "-response-body-#{index}"}
                  title="Copy the body"
                  label={"Response #{response["status"]} body"}
                  phx-no-format
                >{text}</.code_block>
            <% end %>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # The request's path and query, without the scheme and the host Try asks for.
  defp request_target(url) do
    case URI.parse(url) do
      %URI{path: path, query: nil} -> path || "/"
      %URI{path: path, query: query} -> "#{path || "/"}?#{query}"
    end
  end

  # A body as text to read: JSON indented, anything else as it is.
  defp pretty(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, value} when is_map(value) or is_list(value) -> Jason.encode!(value, pretty: true)
      _not_json -> text
    end
  end

  # What a response (or a body) of an example gives as its value, as text;
  # nil with none. An Example Object's fields, in OpenAPI's order.
  defp example_value(%{"serializedValue" => text}) when is_binary(text), do: pretty(text)
  defp example_value(%{"value" => value}), do: value_text(value)
  defp example_value(%{"dataValue" => value}), do: value_text(value)
  defp example_value(%{"externalValue" => url}) when is_binary(url), do: "external: " <> url
  defp example_value(_part), do: nil

  # A value as text: words as they are, an Example Object's value, and
  # anything else as indented JSON.
  defp value_text(value) when is_binary(value), do: value
  defp value_text(%{"value" => value}), do: value_text(value)
  defp value_text(%{"serializedValue" => text}) when is_binary(text), do: text

  defp value_text(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, text} ->
        text

      {:error, error} ->
        Logger.error("#{@log} an example's value not written as JSON: #{inspect(error)}")
        inspect(value)
    end
  end
end
