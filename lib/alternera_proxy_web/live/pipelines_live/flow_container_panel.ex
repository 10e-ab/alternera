defmodule AlterneraProxyWeb.PipelinesLive.FlowContainerPanel do
  @moduledoc """
  A choice's, try's or cache's own settings in the flow's step details,
  in edit mode (`FlowComponents`; the steps inside are the canvas's):

    * a choice's branches, each its id, description and When conditions,
      Remove (not the last), **Add branch**, and **Otherwise** on or off;
    * a try's catches, each the errors it catches, its When conditions and
      what happens Then, Remove (not the last), and **Add catch**;
    * a cache's key, store, TTL, wait and limits, its two condition lists
      (Skip the lookup when, Keep only when), and, around the Upstream
      step, its response rules;
    * a throttle's or circuit breaker's settings (`set_guard`), each blank
      at its default, shown as the placeholder.

  Its fields suggest what the pipeline editor's do: a catch's Errors the
  error types (`Draft.catch_error_suggestions/0`), a cache's Key the
  `${…}` references (`TemplateSuggestions`, with the pipeline's names and
  the steps before), its Store the tenant's stores (`store_names`), and a
  guard's Name the names steps of its kind share state under
  (`shared_names`, the other pipelines', and this pipeline's as drawn).
  `FlowContainerEditor` reads the tenant's names once and renders this.

  Read from the draft document (`FlowEditing.doc_container/2`, the parts'
  editing ids on them); every change is an operation on the draft
  (`FlowEditing.change_container/4`, the conditions'
  `FlowEditing.add_part_condition/5` and the condition editor's own
  events). Each part's fields sit in a form of their own, as their inputs
  send their own `phx-change`.
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.SharedNames
  alias AlterneraProxy.Plugin.Editor, as: PluginEditor
  alias AlterneraProxy.Plugin.Editor.StatusSuggestions
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxyWeb.Components.ConditionEditor
  alias AlterneraProxyWeb.Components.ProxyUserCondition
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing
  alias AlterneraProxyWeb.PipelinesLive.GuardText
  alias AlterneraProxyWeb.PipelinesLive.NameHints

  @rules [
    {"cache_authorized", "Cache authorized requests"},
    {"allow_set_cookie", "Allow Set-Cookie"},
    {"status_header", "Add X-Cache-Status"}
  ]

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :node, :map, required: true
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true
  attr :store_names, :list, default: [], doc: "the tenant's store names (`StoreRefs`)"

  attr :shared_names, :map,
    default: %{},
    doc: "the names the tenant's other pipelines share state under (`SharedNames.by_plugin/1`)"

  attr :input_fields, :list,
    default: [],
    doc: "the fields the pipeline's json parameters' schemas declare (`Editor.input_fields/2`)"

  def panel(assigns) do
    # An around's settings read beside its own keys.
    stored =
      assigns.flow
      |> FlowEditing.doc_container(assigns.node.path)
      |> Node.with_settings_inline()

    assigns =
      assign(assigns,
        stored: stored,
        dom: "#{assigns.id}-container",
        types: ConditionEditor.node_types(Map.get(assigns.node, :side) || "request"),
        steps_before: steps_before(stored, assigns.flow, assigns.node),
        proxy_users: ProxyUserCondition.options(assigns.flow.tenant_id, assigns.current_user)
      )

    ~H"""
    <section :if={@stored} id={@dom} class="space-y-3">
      <%= case @node.kind do %>
        <% :choice -> %>
          <.choice
            dom={@dom}
            node={@node}
            stored={@stored}
            types={@types}
            target={@target}
            proxy_users={@proxy_users}
            steps_before={@steps_before}
            gen={@flow.edit_gen}
          />
        <% :try -> %>
          <.try_parts
            dom={@dom}
            node={@node}
            stored={@stored}
            types={@types}
            target={@target}
            proxy_users={@proxy_users}
            steps_before={@steps_before}
            gen={@flow.edit_gen}
          />
        <% :cache -> %>
          <.cache
            dom={@dom}
            node={@node}
            stored={@stored}
            types={@types}
            target={@target}
            proxy_users={@proxy_users}
            steps_before={@steps_before}
            gen={@flow.edit_gen}
            key_suggestions={key_suggestions(@flow, @node, @steps_before, @input_fields)}
            store_names={@store_names}
          />
        <% guard when guard in [:throttle, :circuit_breaker] -> %>
          <.guard
            dom={@dom}
            node={@node}
            stored={@stored}
            target={@target}
            gen={@flow.edit_gen}
            name_suggestions={name_suggestions(@flow, @node, @shared_names)}
          />
        <% _other -> %>
      <% end %>
    </section>
    """
  end

  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :stored, :map, required: true
  attr :types, :list, required: true
  attr :target, :any, required: true
  attr :proxy_users, :list, required: true
  attr :steps_before, :list, required: true
  attr :gen, :integer, required: true

  defp choice(assigns) do
    branches = List.wrap(assigns.stored["branches"])

    assigns =
      assign(assigns, branches: branches, otherwise?: is_list(assigns.stored["otherwise"]))

    ~H"""
    <h3 class="alternera-flow-details-heading">Branches</h3>
    <p class="text-xs text-gray-500 dark:text-gray-400">
      The first branch whose conditions all hold runs; reorder them by dragging on the diagram.
    </p>
    <div
      :for={{branch, i} <- Enum.with_index(@branches)}
      id={"#{@dom}-branch-#{i}"}
      data-palette-scope={"Branch #{i + 1}"}
      class="space-y-2 rounded border border-gray-200 p-2 dark:border-gray-700"
    >
      <div class="flex items-center gap-2">
        <span class="flex-1 text-xs font-semibold text-gray-700 dark:text-gray-200">Branch {i + 1}</span>
        <button
          type="button"
          id={"#{@dom}-branch-#{i}-remove"}
          phx-click="flow_container"
          phx-value-do="remove_branch"
          phx-value-path={@node.path}
          phx-value-part={branch["_eid"]}
          phx-target={@target}
          disabled={length(@branches) == 1}
          data-confirm={"Remove branch #{i + 1} and every step in it from the draft?"}
          title={if length(@branches) == 1, do: "A choice needs a branch", else: "Remove this branch"}
          aria-label={"Remove branch #{i + 1}"}
          class="alternera-icon-btn text-red-600 dark:text-red-400"
        >
          <.icon name="hero-trash" class="h-3.5 w-3.5" />
        </button>
      </div>
      <form
        id={"#{@dom}-branch-#{i}-fields-#{@gen}"}
        phx-change="flow_set_part"
        phx-target={@target}
        phx-submit="flow_noop"
        class="grid grid-cols-2 gap-2"
      >
        <input type="hidden" name="path" value={@node.path} />
        <input type="hidden" name="part" value={branch["_eid"]} />
        <.input
          id={"#{@dom}-branch-#{i}-id"}
          name="step_id"
          label="Id"
          value={branch["id"]}
          phx-debounce="blur"
          control_size="xs"
          class="mt-1 block w-full font-mono"
        />
        <.input
          id={"#{@dom}-branch-#{i}-description"}
          name="description"
          label="Description"
          value={branch["description"]}
          phx-debounce="500"
          control_size="xs"
          class="mt-1 block w-full"
        />
      </form>
      <.when_list
        dom={"#{@dom}-branch-#{i}"}
        owner={FlowEditing.part_owner(@node.path, branch["_eid"])}
        conditions={keyed(branch["when"])}
        types={@types}
        target={@target}
        proxy_users={@proxy_users}
        steps_before={@steps_before}
        label="When"
      />
    </div>
    <div class="flex flex-wrap items-center gap-2">
      <button
        type="button"
        id={"#{@dom}-add-branch"}
        phx-click="flow_container"
        phx-value-do="add_branch"
        phx-value-path={@node.path}
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> Add branch
      </button>
      <button
        type="button"
        id={"#{@dom}-otherwise"}
        phx-click="flow_container"
        phx-value-do="toggle_otherwise"
        phx-value-path={@node.path}
        phx-target={@target}
        data-confirm={@otherwise? && "Remove Otherwise and every step in it from the draft?"}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        {if @otherwise?, do: "Remove Otherwise", else: "Add Otherwise"}
      </button>
    </div>
    """
  end

  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :stored, :map, required: true
  attr :types, :list, required: true
  attr :target, :any, required: true
  attr :proxy_users, :list, required: true
  attr :steps_before, :list, required: true
  attr :gen, :integer, required: true

  defp try_parts(assigns) do
    assigns =
      assign(assigns,
        catches: List.wrap(assigns.stored["catches"]),
        error_suggestions: Draft.catch_error_suggestions()
      )

    ~H"""
    <h3 class="alternera-flow-details-heading">Catches</h3>
    <p class="text-xs text-gray-500 dark:text-gray-400">
      When a step inside fails, the first catch whose errors and conditions match runs its steps.
    </p>
    <div
      :for={{handler, i} <- Enum.with_index(@catches)}
      id={"#{@dom}-catch-#{i}"}
      data-palette-scope={"Catch #{i + 1}"}
      class="space-y-2 rounded border border-gray-200 p-2 dark:border-gray-700"
    >
      <div class="flex items-center gap-2">
        <span class="flex-1 text-xs font-semibold text-gray-700 dark:text-gray-200">Catch {i + 1}</span>
        <button
          type="button"
          id={"#{@dom}-catch-#{i}-remove"}
          phx-click="flow_container"
          phx-value-do="remove_catch"
          phx-value-path={@node.path}
          phx-value-part={handler["_eid"]}
          phx-target={@target}
          disabled={length(@catches) == 1}
          data-confirm={"Remove catch #{i + 1} and every step in it from the draft?"}
          title={if length(@catches) == 1, do: "A try needs a catch", else: "Remove this catch"}
          aria-label={"Remove catch #{i + 1}"}
          class="alternera-icon-btn text-red-600 dark:text-red-400"
        >
          <.icon name="hero-trash" class="h-3.5 w-3.5" />
        </button>
      </div>
      <form
        id={"#{@dom}-catch-#{i}-fields-#{@gen}"}
        phx-change="flow_set_part"
        phx-target={@target}
        phx-submit="flow_noop"
        class="grid grid-cols-2 gap-2"
      >
        <input type="hidden" name="path" value={@node.path} />
        <input type="hidden" name="part" value={handler["_eid"]} />
        <.suggest_field
          id={"#{@dom}-catch-#{i}-errors"}
          name="errors"
          label="Errors"
          value={Enum.join(List.wrap(handler["errors"]), ", ")}
          suggestions={@error_suggestions}
          mode="list"
          placeholder="any error (or e.g. timeout, not_found)"
        />
        <.input
          id={"#{@dom}-catch-#{i}-then"}
          type="select"
          name="then"
          label="Then"
          value={handler["then"] || "continue"}
          options={[
            {"Go on: the steps after the try run", "continue"},
            {"Propagate the error", "propagate"}
          ]}
          control_size="xs"
          class="mt-1 block w-full"
        />
      </form>
      <.when_list
        dom={"#{@dom}-catch-#{i}"}
        owner={FlowEditing.part_owner(@node.path, handler["_eid"])}
        conditions={keyed(handler["when"])}
        types={@types}
        target={@target}
        proxy_users={@proxy_users}
        steps_before={@steps_before}
        label="When"
      />
    </div>
    <button
      type="button"
      id={"#{@dom}-add-catch"}
      phx-click="flow_container"
      phx-value-do="add_catch"
      phx-value-path={@node.path}
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary alternera-btn-xs"
    >
      <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> Add catch
    </button>
    """
  end

  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :stored, :map, required: true
  attr :types, :list, required: true
  attr :target, :any, required: true
  attr :proxy_users, :list, required: true
  attr :steps_before, :list, required: true
  attr :gen, :integer, required: true
  attr :key_suggestions, :any, default: nil
  attr :store_names, :list, default: []

  defp cache(assigns) do
    stored = assigns.stored
    limits = if is_map(stored["limits"]), do: stored["limits"], else: %{}
    response = if is_map(stored["response"]), do: stored["response"], else: %{}

    assigns =
      assign(assigns,
        limits: limits,
        response: response,
        rules: @rules,
        statuses:
          response |> Map.get("statuses") |> List.wrap() |> Enum.map_join(", ", &to_string/1)
      )

    ~H"""
    <h3 class="alternera-flow-details-heading">Cache</h3>
    <form
      id={"#{@dom}-cache-fields-#{@gen}"}
      phx-change="flow_set_cache"
      phx-target={@target}
      phx-submit="flow_noop"
      class="grid grid-cols-2 gap-2"
    >
      <input type="hidden" name="path" value={@node.path} />
      <.suggest_field
        id={"#{@dom}-cache-key"}
        name="key"
        label="Key"
        value={@stored["key"]}
        suggestions={@key_suggestions}
        mode="template"
        placeholder={TemplateSuggestions.cache_key_placeholder()}
        hint={TemplateSuggestions.cache_key_hint()}
      />
      <.suggest_field
        id={"#{@dom}-cache-store"}
        name="store"
        label="Store"
        value={@stored["store"]}
        suggestions={@store_names}
        placeholder="its own entries"
      />
      <.input
        id={"#{@dom}-cache-ttl"}
        type="number"
        name="ttl"
        label="TTL (seconds)"
        value={@stored["ttl"]}
        min="0"
        placeholder="store default"
        phx-debounce="blur"
        control_size="xs"
        class="mt-1 block w-full"
      />
      <.input
        id={"#{@dom}-cache-wait_ms"}
        type="number"
        name="wait_ms"
        label="Wait (ms)"
        value={@stored["wait_ms"]}
        min="0"
        max="60000"
        placeholder="default"
        phx-debounce="blur"
        control_size="xs"
        class="mt-1 block w-full"
      />
      <.input
        :for={
          {field, label} <- [
            {"max_entries", "Max entries"},
            {"max_value_bytes", "Max value (bytes)"},
            {"max_bytes", "Max total (bytes)"}
          ]
        }
        id={"#{@dom}-cache-#{field}"}
        type="number"
        name={field}
        label={label}
        value={@limits[field]}
        min="1"
        placeholder="store default"
        phx-debounce="blur"
        control_size="xs"
        class="mt-1 block w-full"
      />
    </form>
    <p class="text-xs text-gray-500 dark:text-gray-400">
      Key is a template; blank, the request's method, scheme, host, port, path and query. A TTL of 0 never expires. Store names a tenant store to share entries in. Wait is how long a request waits for the same key's run already under way.
    </p>
    <.when_list
      dom={"#{@dom}-skip-lookup"}
      owner={FlowEditing.cache_condition_key(@node.path, "skip_lookup_when", nil)}
      conditions={cache_keyed(@node.path, "skip_lookup_when", @stored["skip_lookup_when"])}
      types={@types}
      target={@target}
      proxy_users={@proxy_users}
      steps_before={@steps_before}
      label="Skip the lookup when"
    />
    <.when_list
      dom={"#{@dom}-store-when"}
      owner={FlowEditing.cache_condition_key(@node.path, "store_when", nil)}
      conditions={cache_keyed(@node.path, "store_when", @stored["store_when"])}
      types={@types}
      target={@target}
      proxy_users={@proxy_users}
      steps_before={@steps_before}
      label="Keep only when"
    />
    <%!-- A response cache, around the Upstream step: its rules. --%>
    <form
      :if={@node.pivot?}
      id={"#{@dom}-cache-response-#{@gen}"}
      phx-change="flow_set_cache"
      phx-target={@target}
      phx-submit="flow_noop"
      class="space-y-2"
    >
      <input type="hidden" name="path" value={@node.path} />
      <h3 class="alternera-flow-details-heading">Response rules</h3>
      <.suggest_field
        id={"#{@dom}-cache-statuses"}
        name="statuses"
        label="Statuses"
        value={@statuses}
        mode="list"
        suggestions={StatusSuggestions.codes()}
        placeholder="200, 203, 204, 301, 404, 410"
      />
      <div class="flex flex-wrap items-center gap-4">
        <label
          :for={{rule, label} <- @rules}
          class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
        >
          <input type="hidden" name={rule} value="false" />
          <input
            type="checkbox"
            id={"#{@dom}-cache-#{rule}"}
            name={rule}
            value="true"
            checked={@response[rule] == true}
            class="alternera-check"
          /> {label}
        </label>
      </div>
    </form>
    """
  end

  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :stored, :map, required: true
  attr :target, :any, required: true
  attr :gen, :integer, required: true
  attr :name_suggestions, :any, default: nil

  defp guard(assigns) do
    kind = assigns.node.kind

    assigns =
      assign(assigns,
        kind: kind,
        fields: GuardText.fields(kind),
        counted: GuardText.failures_counted(assigns.stored["on"])
      )

    ~H"""
    <h3 class="alternera-flow-details-heading">{GuardText.name(@kind)}</h3>
    <form
      id={"#{@dom}-guard-fields-#{@gen}"}
      phx-change="flow_set_guard"
      phx-target={@target}
      phx-submit="flow_noop"
      class="grid grid-cols-2 gap-2"
    >
      <input type="hidden" name="path" value={@node.path} />
      <%= for {field, label, input} <- @fields do %>
        <%= case input do %>
          <% :text -> %>
            <.suggest_field
              id={"#{@dom}-guard-#{field}"}
              name={field}
              label={label}
              value={@stored[field]}
              suggestions={if(field == "name", do: @name_suggestions)}
              placeholder={GuardText.placeholder(@kind, field)}
            />
          <% :number -> %>
            <.input
              id={"#{@dom}-guard-#{field}"}
              type="number"
              name={field}
              label={label}
              value={@stored[field]}
              min={elem(GuardText.range(field), 0)}
              max={elem(GuardText.range(field), 1)}
              placeholder={GuardText.placeholder(@kind, field)}
              phx-debounce="blur"
              control_size="xs"
              class="mt-1 block w-full"
            />
          <% :failures -> %>
            <fieldset id={"#{@dom}-guard-#{field}"} class="col-span-2">
              <legend class="text-xs font-medium text-gray-700 dark:text-gray-300">{label}</legend>
              <div class="mt-1 flex flex-wrap items-center gap-x-4 gap-y-1">
                <label
                  :for={{outcome, outcome_label} <- GuardText.failure_options()}
                  class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
                >
                  <input type="hidden" name={"on[#{outcome}]"} value="false" />
                  <input
                    type="checkbox"
                    id={"#{@dom}-guard-on-#{outcome}"}
                    name={"on[#{outcome}]"}
                    value="true"
                    checked={outcome in @counted}
                    disabled={@counted == [outcome]}
                    title={@counted == [outcome] && "A breaker counts at least one outcome"}
                    class="alternera-check"
                  /> {outcome_label}
                </label>
              </div>
            </fieldset>
        <% end %>
      <% end %>
    </form>
    <p class="text-xs text-gray-500 dark:text-gray-400">{GuardText.help(@kind)}</p>
    """
  end

  # A text field with a label, as `<.input control_size="xs">` draws one,
  # whose suggestions (`SuggestInput`) drop down as it is typed in; it
  # sends its value on blur, as the panel's other fields do.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :suggestions, :any, default: nil
  attr :mode, :string, default: "value"
  attr :placeholder, :string, default: nil
  attr :hint, :string, default: nil, doc: "a line under the field"

  defp suggest_field(assigns) do
    ~H"""
    <div>
      <label for={@id} class="block text-xs font-medium text-gray-700 dark:text-gray-300">
        {@label}
      </label>
      <.suggest_input
        id={@id}
        name={@name}
        value={@value}
        suggestions={@suggestions}
        mode={@mode}
        placeholder={@placeholder}
        spellcheck="false"
        phx-debounce="blur"
        class="alternera-input-xs w-full font-mono"
        wrapper_class="mt-1"
      />
      <p
        :if={@hint}
        id={"#{@id}-hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300 break-words"
      >
        {@hint}
      </p>
    </div>
    """
  end

  # The cache Key's `${…}` references: the pipeline's names, the fields
  # its json parameters' schemas declare (read by `FlowContainerEditor`,
  # not per render), the handled error's fields inside a catch or On
  # error, and the steps before, as the pipeline editor gives them
  # (`FlowEditing.with_error_hints/3`).
  defp key_suggestions(flow, node, steps_before, input_fields) do
    pipeline = drawn(flow)

    hints =
      NameHints.none()
      |> Editor.with_path_hints(pipeline)
      |> Map.put(:input_fields, input_fields)
      |> FlowEditing.with_error_hints(pipeline, node.step_id)

    TemplateSuggestions.for_cache_key(%{name_hints: hints, steps_before: steps_before})
  end

  # A guard container's Name: the names steps and containers of its kind
  # share a gate under, elsewhere and in this pipeline as drawn.
  defp name_suggestions(flow, node, elsewhere) do
    elsewhere
    |> SharedNames.for_plugin(Atom.to_string(node.kind), SharedNames.in_lists(drawn(flow)))
    |> PluginEditor.shared_name_suggestions()
  end

  @doc "The pipeline as the flow draws it: its draft, or the saved one."
  @spec drawn(map()) :: map()
  def drawn(flow), do: Map.get(flow, :drawn_from) || flow.pipeline

  # A part's condition list: the picker (its owner names the container's
  # path and the part) and the condition editor's rows, in a form, as
  # their inputs send their own `phx-change`.
  attr :dom, :string, required: true
  attr :owner, :string, required: true
  attr :conditions, :map, required: true
  attr :types, :list, required: true
  attr :target, :any, required: true
  attr :proxy_users, :list, required: true
  attr :steps_before, :list, required: true
  attr :label, :string, required: true

  defp when_list(assigns) do
    ~H"""
    <form
      id={"#{@dom}-when"}
      phx-submit="flow_noop"
      phx-target={@target}
      class="space-y-1 rounded-md border border-gray-200 bg-gray-50 p-2 dark:border-gray-700 dark:bg-gray-900/40"
    >
      <div class="flex flex-wrap items-center gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-gray-700 dark:text-gray-200">
          {@label}
        </span>
        <ConditionEditor.picker
          id={"#{@dom}-add-condition"}
          owner={@owner}
          types={@types}
          target={@target}
          aria_label={"Add a #{@label} condition"}
        />
      </div>
      <p :if={@conditions == %{}} class="text-xs text-gray-500 dark:text-gray-400">No conditions.</p>
      <ConditionEditor.rows
        id_prefix={"#{@dom}-condition-"}
        conditions={@conditions}
        target={@target}
        proxy_user_options={@proxy_users}
        steps_before={@steps_before}
        numbered_labels
      />
    </form>
    """
  end

  # The earlier steps a `step` condition of this container may read
  # (`FlowEditing.steps_before/2`), from the pipeline as drawn: its draft
  # in edit mode. The panel shows only the flow's own pipeline's
  # containers (`FlowEditing.node_fields?/2`). Not worked out when the
  # panel shows nothing, as it walks the whole pipeline.
  defp steps_before(nil, _flow, _node), do: []

  defp steps_before(_stored, flow, node),
    do: FlowEditing.steps_before(drawn(flow), node.step_id)

  # A branch's or catch's conditions by their editing ids, in order.
  defp keyed(conditions) do
    conditions
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Map.new(&{&1["_eid"], &1})
  end

  # A cache list's, which carry no editing ids, by their place.
  defp cache_keyed(path, list, conditions) do
    conditions
    |> List.wrap()
    |> Enum.with_index()
    |> Map.new(fn {condition, index} ->
      {FlowEditing.cache_condition_key(path, list, index), condition}
    end)
  end
end
