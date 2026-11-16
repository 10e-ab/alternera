defmodule AlterneraProxyWeb.PipelinesLive.Editor.Panels do
  @moduledoc """
  The pipeline editor's Details column (`PipelinesLive.Editor`), apart
  from the linked exchange: the pipeline's Enabled switch in the heading
  (`pipeline_enabled_switch/1`), a field's help mark (`field_hint/1`),
  the host pattern (`host_pattern_field/1`), the note under the match
  conditions when one reads the body (`pipeline_body_matching_note/1`,
  which the tests editor's note mirrors), and the panels under the
  form: **Parameters** (`parameters_panel/1`), **Context**
  (`context_panel/1`) and the nesting over the tenant's other pipelines
  (`nesting_section/1`).

  Function components only: the editor's events go to the editor, whose
  `myself` each takes as `myself`.

  ## Parameters

  The **Parameters** panel (`#pipeline-parameters`, spec 059 FR-008,
  Q10) edits the pipeline's `parameters` (`Pipelines.Declarations`): one
  row per parameter (`pipeline-parameter-<index>-<field>`: name, kind,
  type, required, default, description; a required one has no default
  field), **Add** and a row's remove. A row's kind (spec 063 D5, D7) is
  `input`, "From the caller", a value a Call step
  passes, or `inner`, "From the inner pipelines", a value the pipelines
  inside this one fill with a To row to Outer pipeline parameter and this
  one reads as `input.<name>` after its Continue. A new row is `input`;
  the kind select offers `inner` only while the Implementation is a
  Continue, and an inner row left on a pipeline without one stays shown
  (save refuses it). **Declare from the steps** adds every input the
  steps read (`CallInputs.refs/1`) that is not declared, as an optional
  text parameter: of kind `inner` on a wrapper when it is read only once
  the pipelines inside have answered
  (`CallInputs.read_after_continue_only/1`), else `input`. While the
  declaration is not empty, a line names the inputs
  the steps read that it lacks (`#pipeline-parameters-undeclared`); save
  refuses those. A save refusal on `parameters` is shown under the panel
  too (`#pipeline-parameters-errors`). The rows are one editing field,
  `{"meta", "parameters"}`, sent to the session whole (`set_parameters`).

  Under it, the nesting (`Pipelines.Nesting`) over the tenant's other
  pipelines, read with the Call editor's list (`nesting_pipelines`): on a
  wrapper, the endpoints inside it (`#pipeline-nesting-inner`, rows
  `pipeline-nesting-inner-<id>`), each classed matches or may match, with
  whether it fills each inner parameter; on any pipeline, the wrappers
  around it (`#pipeline-nesting-wrappers`, rows
  `pipeline-nesting-wrapper-<id>`) with their inner parameters and
  whether this pipeline, as edited, fills each.

  ## Context

  The **Context** panel (`#pipeline-context`, spec 063 FR-020) edits the
  pipeline's `context` (`Pipelines.ContextDeclarations`): one row per
  name (`pipeline-context-<index>-<field>`: name, type, description),
  **Add** and a row's remove. The rows are one editing field,
  `{"meta", "context"}`, sent to the session whole (`set_context`). A
  line names the context names the steps write (`ContextRefs.write_sites/1`)
  that the rows do not declare (`#pipeline-context-undeclared`); save
  refuses those, and a save refusal on `context` is shown under the panel
  (`#pipeline-context-errors`). The declared names are the To place
  Context's suggestions (`LocationPicker`, `name_hints[:context]`), which
  is offered as a To place only while there are any. In the nesting lists
  a wrapper row names the context it declares, the names this pipeline
  reads marked (`-context-<name>`, `data-reads`), and an endpoint row the
  context names it reads (`-reads-<name>`).
  """

  use Phoenix.Component
  use AlterneraProxyWeb, :verified_routes

  require Logger

  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxyWeb.Components.EnabledSwitch
  alias AlterneraProxyWeb.Components.HostPatternField
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft

  @doc """
  The pipeline's Enabled field, in the sticky heading (`EnabledSwitch`).
  The heading sits outside `#pipeline-editor-form`, so the switch joins
  it through `form`, and outside the fieldset that disables the form for
  a reader, so it takes `read_only` itself.
  """
  attr :form, Phoenix.HTML.Form, required: true
  attr :read_only, :boolean, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def pipeline_enabled_switch(assigns) do
    # The value is the saved boolean or, after a change, the posted string.
    assigns = assign(assigns, :checked, assigns.form[:enabled].value in [true, "true"])

    ~H"""
    <EnabledSwitch.enabled_switch
      id={@dom_prefix <> "pipeline_enabled"}
      name="pipeline[enabled]"
      checked={@checked}
      form={@dom_prefix <> "pipeline-editor-form"}
      read_only={@read_only}
    />
    """
  end

  @doc """
  The pipeline's Private field (`Pipelines.Private`), under the host: a
  private pipeline keeps its host but matches no request, and runs only
  when another pipeline's Call step calls it.
  """
  attr :form, Phoenix.HTML.Form, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def pipeline_private_switch(assigns) do
    # The value is the saved boolean or, after a change, the posted string.
    assigns = assign(assigns, :checked, assigns.form[:private].value in [true, "true"])

    ~H"""
    <div id={@dom_prefix <> "pipeline-private-field"} class="mb-4">
      <EnabledSwitch.enabled_switch
        id={@dom_prefix <> "pipeline_private"}
        name="pipeline[private]"
        checked={@checked}
      >
        Private
      </EnabledSwitch.enabled_switch>
      <p
        id={@dom_prefix <> "pipeline-private-note"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-400"
      >
        <%= if @checked do %>
          Matches no request, whatever its host and conditions: it runs only when another
          pipeline's Call step calls it. The host still groups it and names its site.
        <% else %>
          On: the pipeline matches no request and runs only when another pipeline calls it.
        <% end %>
      </p>
    </div>
    """
  end

  @doc """
  An ⓘ beside a field label whose help text opens on hover or keyboard
  focus. The text stays in the DOM, so the field's aria-describedby
  reads it out. The popover anchors to the field's nearest positioned
  ancestor (its column), not the icon, so `align` keeps a popover wider
  than its column inside the panel: left for the first column, center
  for the middle, right for the last.
  """
  attr :id, :string, required: true
  attr :align, :string, default: "left", values: ~w(left center right)
  slot :inner_block, required: true

  def field_hint(assigns) do
    ~H"""
    <%!-- The icon is named by sr-only text, as a span with no role may
         carry no aria-label, and described by the help it reveals. --%>
    <span class="group inline-flex flex-shrink-0">
      <span
        tabindex="0"
        aria-describedby={@id}
        class="inline-flex text-gray-400 hover:text-gray-600 focus:text-gray-600 focus:outline-none dark:text-gray-500 dark:hover:text-gray-300 dark:focus:text-gray-300 cursor-help"
      >
        <.icon name="hero-information-circle" class="w-3.5 h-3.5" />
        <span class="sr-only">More about this field</span>
      </span>
      <span
        id={@id}
        role="tooltip"
        class={[
          "invisible opacity-0 group-hover:visible group-hover:opacity-100 group-focus-within:visible group-focus-within:opacity-100",
          "absolute top-6 z-20 w-64 max-w-[calc(100vw-2rem)] rounded-md border border-gray-200 bg-white px-2.5 py-2 text-xs font-normal text-gray-600 shadow-lg transition-opacity",
          "dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300",
          case @align do
            "left" -> "left-0"
            "center" -> "left-1/2 -translate-x-1/2"
            "right" -> "right-0"
          end
        ]}
      >
        {render_slot(@inner_block)}
      </span>
    </span>
    """
  end

  @doc """
  The Parameters panel (spec 059 FR-008, Q10): the parameters a Call
  passes and, on a wrapper, the ones the pipelines inside it fill, one
  row each, `parameters[<index>][<field>]`, each field its own change
  (`parameter_change`). One editing field, `{"meta", "parameters"}`: the
  rows travel to the session as one `set_parameters`. The kind select
  offers From the inner pipelines only while the Implementation is a Continue
  (`continue?`); a wrapper row on another pipeline keeps its kind shown,
  and save refuses it.
  """
  attr :parameters, :list, required: true
  attr :continue?, :boolean, required: true
  attr :undeclared, :list, required: true
  attr :errors, :list, required: true
  attr :read_only, :boolean, required: true
  attr :collab, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  attr :headed, :boolean,
    default: true,
    doc:
      "false where the panel around it is headed Parameters already (`FlowMatchPanel`): " <>
        "no heading of its own (kept for screen readers) and no rule above"

  def parameters_panel(assigns) do
    assigns =
      assign(assigns,
        caption_class: "truncate text-xs text-gray-600 dark:text-gray-300",
        types: Declarations.types(),
        full?: length(assigns.parameters) >= Declarations.max()
      )

    ~H"""
    <div
      id={@dom_prefix <> "pipeline-parameters"}
      data-editing-node="meta"
      data-editing-field="parameters"
      class={["relative", @headed && "border-t border-gray-200 dark:border-gray-700 pt-4"]}
    >
      <div class={[
        "flex items-center gap-2 mb-1",
        if(@headed, do: "justify-between", else: "justify-end")
      ]}>
        <h3 class={
          if(@headed, do: "text-sm font-medium text-gray-700 dark:text-gray-300", else: "sr-only")
        }>
          Parameters
        </h3>
        <div :if={not @read_only} class="flex items-center gap-2">
          <button
            type="button"
            id={@dom_prefix <> "pipeline-parameters-declare"}
            phx-click="declare_parameters"
            phx-target={@myself}
            disabled={@undeclared == [] or @full?}
            class="text-xs text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 disabled:opacity-50 disabled:cursor-not-allowed"
          >
            Declare from the steps
          </button>
          <button
            type="button"
            id={@dom_prefix <> "pipeline-parameters-add"}
            phx-click="add_parameter"
            phx-target={@myself}
            disabled={@full?}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
          </button>
        </div>
      </div>
      <EditingPresence.in_field collab={@collab} node="meta" field="parameters" />
      <p
        id={@dom_prefix <> "pipeline-parameters-kinds"}
        class="mb-2 text-xs text-gray-500 dark:text-gray-300"
      >
        What this pipeline takes, like a function's arguments, each read as <code class="font-mono">input.&lt;name&gt;</code>.
        A parameter from the caller is passed by a Call step.<span :if={@continue?}> A parameter from the inner pipelines is filled by the pipelines inside this one with a To row to Outer pipeline parameter, and read once they have answered: in After, On error, or a catch around the Continue.</span>
        Once one is declared, the steps may read only the declared names, an omitted optional one gets its default, and each value is converted to its type.
      </p>
      <p
        :if={@parameters == []}
        id={@dom_prefix <> "pipeline-parameters-empty"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        None declared: a Call passes any input.
      </p>
      <div class="space-y-2">
        <div
          :for={{row, index} <- Enum.with_index(@parameters)}
          id={"#{@dom_prefix}pipeline-parameter-#{index}-row"}
          class="alternera-field-group relative space-y-1.5"
        >
          <%!-- Remove, in the row's top right corner, beside the Name caption. --%>
          <button
            :if={not @read_only}
            type="button"
            id={"#{@dom_prefix}pipeline-parameter-#{index}-remove"}
            phx-click="remove_parameter"
            phx-value-index={index}
            phx-target={@myself}
            class="alternera-icon-btn absolute top-0.5 right-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            aria-label={"Remove parameter #{row["name"]}"}
            title="Remove parameter"
          >
            <.icon name="hero-trash" class="h-3.5 w-3.5" />
          </button>
          <%!-- One line while the column has room; the kind, type, Required
               and remove wrap to a second line together before the name
               shrinks below ~8rem (basis-32 / basis-[26rem]). The kind takes
               what the type leaves; the type needs 6rem for its longest
               option. --%>
          <div class="flex flex-wrap items-end gap-2">
            <label class="flex flex-col gap-0.5 grow basis-32 min-w-0">
              <span class={@caption_class}>Name</span>
              <input
                type="text"
                id={"#{@dom_prefix}pipeline-parameter-#{index}-name"}
                name={"parameters[#{index}][name]"}
                value={row["name"]}
                placeholder="name"
                aria-label="Parameter name"
                autocomplete="off"
                spellcheck="false"
                phx-change="parameter_change"
                phx-debounce="blur"
                phx-target={@myself}
                class="alternera-input-sm w-full min-w-0 font-mono"
              />
            </label>
            <div class="flex flex-wrap grow basis-[26rem] items-end gap-2 min-w-0">
              <label class="flex flex-col gap-0.5 flex-1 min-w-[8rem]">
                <span class={@caption_class}>Comes from</span>
                <select
                  id={"#{@dom_prefix}pipeline-parameter-#{index}-kind"}
                  name={"parameters[#{index}][kind]"}
                  aria-label="Parameter kind"
                  phx-change="parameter_change"
                  phx-target={@myself}
                  class="alternera-input-sm w-full min-w-0"
                >
                  {Phoenix.HTML.Form.options_for_select(
                    kind_options(@continue?, row["kind"]),
                    row["kind"] || "input"
                  )}
                </select>
              </label>
              <label class="flex flex-col gap-0.5 w-24 shrink-0">
                <span class={@caption_class}>Type</span>
                <select
                  id={"#{@dom_prefix}pipeline-parameter-#{index}-type"}
                  name={"parameters[#{index}][type]"}
                  aria-label="Parameter type"
                  phx-change="parameter_change"
                  phx-target={@myself}
                  class="alternera-input-sm w-full"
                >
                  {Phoenix.HTML.Form.options_for_select(@types, row["type"] || "text")}
                </select>
              </label>
              <label class="inline-flex items-center gap-1 pb-1.5 text-xs text-gray-700 dark:text-gray-300">
                <input type="hidden" name={"parameters[#{index}][required]"} value="false" />
                <input
                  type="checkbox"
                  id={"#{@dom_prefix}pipeline-parameter-#{index}-required"}
                  name={"parameters[#{index}][required]"}
                  value="true"
                  checked={row["required"] == true}
                  phx-change="parameter_change"
                  phx-target={@myself}
                  class="alternera-check"
                /> Required
              </label>
            </div>
          </div>
          <div class="flex items-end gap-2">
            <label :if={row["type"] == "json"} class="flex flex-col gap-0.5 w-1/3 min-w-[6rem]">
              <span class={@caption_class}>Schema</span>
              <input
                type="text"
                id={"#{@dom_prefix}pipeline-parameter-#{index}-schema"}
                name={"parameters[#{index}][schema]"}
                value={schema_text(row)}
                placeholder="orders/Order"
                title="The name of a stored schema (an API definition's Schemas tab); the value must match it"
                aria-label="Parameter schema"
                autocomplete="off"
                spellcheck="false"
                disabled={is_map(row["schema"])}
                phx-change="parameter_change"
                phx-debounce="300"
                phx-target={@myself}
                class="alternera-input-sm w-full min-w-0 font-mono"
              />
            </label>
            <label
              :if={row["required"] != true}
              class="flex flex-col gap-0.5 w-1/3 min-w-[5rem]"
            >
              <span class={@caption_class}>Default</span>
              <input
                type="text"
                id={"#{@dom_prefix}pipeline-parameter-#{index}-default"}
                name={"parameters[#{index}][default]"}
                value={default_text(row)}
                placeholder={default_placeholder(row)}
                aria-label="Parameter default"
                autocomplete="off"
                spellcheck="false"
                phx-change="parameter_change"
                phx-debounce="300"
                phx-target={@myself}
                class="alternera-input-sm w-full min-w-0 font-mono"
              />
            </label>
            <label class="flex flex-col gap-0.5 flex-1 min-w-0">
              <span class={@caption_class}>Description</span>
              <input
                type="text"
                id={"#{@dom_prefix}pipeline-parameter-#{index}-description"}
                name={"parameters[#{index}][description]"}
                value={row["description"]}
                placeholder={
                  if(row["kind"] == "inner",
                    do: "Description, shown to the pipelines inside",
                    else: "Description, shown to callers"
                  )
                }
                aria-label="Parameter description"
                autocomplete="off"
                phx-change="parameter_change"
                phx-debounce="300"
                phx-target={@myself}
                class="alternera-input-sm w-full min-w-0"
              />
            </label>
          </div>
        </div>
      </div>
      <p
        :if={@parameters != [] and @undeclared != []}
        id={@dom_prefix <> "pipeline-parameters-undeclared"}
        role="note"
        class="mt-2 flex items-start gap-1 text-xs text-amber-700 dark:text-amber-300"
      >
        <.icon name="hero-exclamation-triangle" class="mt-px h-3.5 w-3.5 shrink-0" />
        <span>Reads {Enum.join(@undeclared, ", ")}, not declared</span>
      </p>
      <.callout
        :if={@errors != []}
        id={@dom_prefix <> "pipeline-parameters-errors"}
        kind={:error}
        size={:sm}
        class="mt-2"
      >
        <p :for={message <- @errors}>{message}</p>
      </.callout>
    </div>
    """
  end

  @doc """
  The Context panel (spec 063 FR-020): the names this pipeline
  establishes for itself, the pipelines inside it and those they call,
  one row each, `context[<index>][<field>]`, each field its own change
  (`context_change`). One editing field, `{"meta", "context"}`: the rows
  travel to the session as one `set_context`.
  """
  attr :context, :list, required: true
  attr :undeclared, :list, required: true
  attr :errors, :list, required: true
  attr :read_only, :boolean, required: true
  attr :collab, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def context_panel(assigns) do
    assigns =
      assign(assigns,
        types: Declarations.types(),
        full?: length(assigns.context) >= ContextDeclarations.max()
      )

    ~H"""
    <div
      id={@dom_prefix <> "pipeline-context"}
      data-editing-node="meta"
      data-editing-field="context"
      class="relative border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <div class="flex items-center justify-between gap-2 mb-1">
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
          Context <.help_link topic={:pipeline_context} />
        </h3>
        <button
          :if={not @read_only}
          type="button"
          id={@dom_prefix <> "pipeline-context-add"}
          phx-click="add_context"
          phx-target={@myself}
          disabled={@full?}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
        >
          <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
        </button>
      </div>
      <EditingPresence.in_field collab={@collab} node="meta" field="context" />
      <p
        id={@dom_prefix <> "pipeline-context-note"}
        class="mb-2 text-xs text-gray-500 dark:text-gray-300"
      >
        Values this pipeline establishes once, from a Before step with a To row to Context, for itself, the pipelines inside it and the pipelines they call, each read as <code class="font-mono">context.&lt;name&gt;</code>.
      </p>
      <p
        :if={@context == []}
        id={@dom_prefix <> "pipeline-context-empty"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        None declared.
      </p>
      <div class="space-y-2">
        <div
          :for={{row, index} <- Enum.with_index(@context)}
          id={"#{@dom_prefix}pipeline-context-#{index}-row"}
          class="alternera-field-group flex flex-wrap items-center gap-2"
        >
          <input
            type="text"
            id={"#{@dom_prefix}pipeline-context-#{index}-name"}
            name={"context[#{index}][name]"}
            value={row["name"]}
            placeholder="name"
            aria-label="Context name"
            autocomplete="off"
            spellcheck="false"
            phx-change="context_change"
            phx-debounce="300"
            phx-target={@myself}
            class="alternera-input-sm w-40 min-w-0 font-mono"
          />
          <select
            id={"#{@dom_prefix}pipeline-context-#{index}-type"}
            name={"context[#{index}][type]"}
            aria-label="Context type"
            phx-change="context_change"
            phx-target={@myself}
            class="alternera-input-sm"
          >
            {Phoenix.HTML.Form.options_for_select(@types, row["type"] || "text")}
          </select>
          <input
            type="text"
            id={"#{@dom_prefix}pipeline-context-#{index}-description"}
            name={"context[#{index}][description]"}
            value={row["description"]}
            placeholder="Description, shown to the pipelines inside"
            aria-label="Context description"
            autocomplete="off"
            phx-change="context_change"
            phx-debounce="300"
            phx-target={@myself}
            class="alternera-input-sm flex-1 min-w-0"
          />
          <button
            :if={not @read_only}
            type="button"
            id={"#{@dom_prefix}pipeline-context-#{index}-remove"}
            phx-click="remove_context"
            phx-value-index={index}
            phx-target={@myself}
            class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
            aria-label={"Remove context #{row["name"]}"}
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
      </div>
      <p
        :if={@undeclared != []}
        id={@dom_prefix <> "pipeline-context-undeclared"}
        role="note"
        class="mt-2 flex items-start gap-1 text-xs text-amber-700 dark:text-amber-300"
      >
        <.icon name="hero-exclamation-triangle" class="mt-px h-3.5 w-3.5 shrink-0" />
        <span>Writes {Enum.join(@undeclared, ", ")}, not declared</span>
      </p>
      <.callout
        :if={@errors != []}
        id={@dom_prefix <> "pipeline-context-errors"}
        kind={:error}
        size={:sm}
        class="mt-2"
      >
        <p :for={message <- @errors}>{message}</p>
      </.callout>
    </div>
    """
  end

  # The kinds a parameter row's select offers (spec 063 D7): From the
  # inner pipelines only on a wrapper, or on a row that already is one
  # (kept shown; save refuses it).
  defp kind_options(continue?, kind) do
    inner? = continue? or kind == "inner"

    [{"From the caller", "input"}] ++
      if(inner?, do: [{"From the inner pipelines", "inner"}], else: [])
  end

  @doc """
  The nesting lists under the Parameters panel (spec 059 FR-027),
  worked out here from the pipeline as edited so the parent's render
  does not redo it on every change.
  """
  attr :pipeline, :map, required: true
  attr :sections, :any, required: true
  attr :form, :any, required: true
  attr :nesting_pipelines, :list, required: true

  attr :exchange_id, :string,
    default: nil,
    doc: "the preview's exchange; the Edit links carry it to the pipeline they open"

  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def nesting_section(assigns) do
    stored = Draft.stored_sections(assigns.sections)
    subject = Draft.nesting_subject(assigns.pipeline, stored, assigns.form)
    pipelines = assigns.nesting_pipelines

    inner =
      if Flow.pivot_kind(stored) == :continue,
        do:
          Enum.map(Nesting.inner(subject, pipelines), fn entry ->
            %{entry | outer_fills: entry.pipeline.outer_fills}
          end),
        else: []

    assigns =
      assign(assigns,
        inner: inner,
        wrappers: Nesting.wrappers(subject, pipelines),
        names: wrapper_names(Map.get(assigns.pipeline, :parameters) || []),
        fills: Nesting.outer_fills(stored),
        context_reads: ContextRefs.reads(stored)
      )

    ~H"""
    <.nesting_panel
      inner={@inner}
      wrappers={@wrappers}
      names={@names}
      fills={@fills}
      context_reads={@context_reads}
      exchange_id={@exchange_id}
      dom_prefix={@dom_prefix}
    />
    """
  end

  # How this pipeline nests with the tenant's others (`Pipelines.Nesting`):
  # on a wrapper, the endpoints inside it, each with whether it fills each
  # of this pipeline's inner parameters (`names`); on any pipeline, the
  # wrappers around it, each with its inner parameters and whether this
  # pipeline fills each (`fills`, from its sections as edited). Shown only
  # when there is either.
  attr :inner, :list, required: true
  attr :wrappers, :list, required: true
  attr :names, :list, required: true
  attr :fills, :list, required: true
  attr :context_reads, :list, default: []
  attr :exchange_id, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp nesting_panel(assigns) do
    ~H"""
    <div
      :if={@inner != [] or @wrappers != []}
      id={@dom_prefix <> "pipeline-nesting"}
      class="mt-3 space-y-3"
    >
      <div :if={@inner != []} id={@dom_prefix <> "pipeline-nesting-inner"}>
        <h4 class="text-xs font-medium text-gray-700 dark:text-gray-300 mb-1">
          Endpoints inside this pipeline
        </h4>
        <ul class="space-y-1">
          <li
            :for={entry <- @inner}
            id={"#{@dom_prefix}pipeline-nesting-inner-#{entry.pipeline.id}"}
            class="flex flex-wrap items-center gap-2 text-xs"
          >
            <span
              id={"#{@dom_prefix}pipeline-nesting-inner-#{entry.pipeline.id}-name"}
              class="font-medium text-gray-800 dark:text-gray-200"
            >
              {entry.pipeline.name}
            </span>
            <.nesting_class_badge
              id={"#{@dom_prefix}pipeline-nesting-inner-#{entry.pipeline.id}-class"}
              class={entry.class}
            />
            <.fills_mark
              :for={name <- @names}
              id={"#{@dom_prefix}pipeline-nesting-inner-#{entry.pipeline.id}-value-#{name}"}
              name={name}
              fills?={name in entry.outer_fills}
            />
            <span
              :if={entry.pipeline.context_reads != []}
              id={"#{@dom_prefix}pipeline-nesting-inner-#{entry.pipeline.id}-reads"}
              class="inline-flex flex-wrap items-center gap-1 text-gray-600 dark:text-gray-300"
            >
              reads
              <span
                :for={name <- entry.pipeline.context_reads}
                id={"#{@dom_prefix}pipeline-nesting-inner-#{entry.pipeline.id}-reads-#{name}"}
                class="font-mono"
              >
                context.{name}
              </span>
            </span>
            <%!-- The modal stack: the editor this opens goes on as a new
                 tab, and its Close comes back here (data-return-to-current,
                 assets/js/hooks/live_link_urls.js). A patch: the page stays
                 mounted. With the Workbench on, `data-workbench-open` opens
                 it as a Workbench tab after this one instead. --%>
            <.link
              id={"#{@dom_prefix}pipeline-nesting-inner-#{entry.pipeline.id}-open"}
              patch={
                PipelineExecutionComponents.pipeline_edit_path(
                  entry.pipeline.id,
                  nil,
                  nil,
                  @exchange_id
                )
              }
              data-workbench-open={
                PipelineExecutionComponents.pipeline_workbench_key(entry.pipeline.id, @exchange_id)
              }
              data-return-to-current
              title="Edit pipeline"
              aria-label={"Edit #{entry.pipeline.name}"}
              class="ml-auto inline-flex items-center gap-1 text-xs font-medium text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
            >
              <.icon name="hero-pencil" class="h-3.5 w-3.5" /> Edit
            </.link>
          </li>
        </ul>
      </div>
      <div :if={@wrappers != []} id={@dom_prefix <> "pipeline-nesting-wrappers"}>
        <h4 class="text-xs font-medium text-gray-700 dark:text-gray-300 mb-1">
          Wrappers around this pipeline
        </h4>
        <ul class="space-y-1">
          <li
            :for={entry <- @wrappers}
            id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}"}
            class="flex flex-wrap items-center gap-2 text-xs"
          >
            <span
              id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}-name"}
              class="font-medium text-gray-800 dark:text-gray-200"
            >
              {entry.pipeline.name}
            </span>
            <.nesting_class_badge
              id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}-class"}
              class={entry.class}
            />
            <span
              :if={wrapper_names(entry.parameters) == []}
              id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}-none"}
              class="text-gray-500 dark:text-gray-300"
            >
              no inner parameters
            </span>
            <.fills_mark
              :for={value <- entry.parameters}
              :if={CallInputs.name?(value["name"])}
              id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}-value-#{value["name"]}"}
              name={value["name"]}
              required?={value["required"] == true}
              fills?={value["name"] in @fills}
            />
            <span
              :if={entry.context != []}
              id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}-context"}
              class="inline-flex flex-wrap items-center gap-1 text-gray-600 dark:text-gray-300"
            >
              context
              <span
                :for={name <- entry.context}
                id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}-context-#{name}"}
                data-reads={to_string(name in @context_reads)}
                title={
                  if(name in @context_reads,
                    do: "this pipeline reads context.#{name}",
                    else: "this pipeline does not read context.#{name}"
                  )
                }
                class={[
                  "font-mono",
                  if(name in @context_reads,
                    do: "font-semibold text-green-700 dark:text-green-300",
                    else: "text-gray-500 dark:text-gray-400"
                  )
                ]}
              >
                {name}
              </span>
            </span>
            <%!-- The modal stack: the editor this opens goes on as a new
                 tab, and its Close comes back here (data-return-to-current,
                 assets/js/hooks/live_link_urls.js). A patch: the page stays
                 mounted. With the Workbench on, `data-workbench-open` opens
                 it as a Workbench tab after this one instead. --%>
            <.link
              id={"#{@dom_prefix}pipeline-nesting-wrapper-#{entry.pipeline.id}-open"}
              patch={
                PipelineExecutionComponents.pipeline_edit_path(
                  entry.pipeline.id,
                  nil,
                  nil,
                  @exchange_id
                )
              }
              data-workbench-open={
                PipelineExecutionComponents.pipeline_workbench_key(entry.pipeline.id, @exchange_id)
              }
              data-return-to-current
              title="Edit pipeline"
              aria-label={"Edit #{entry.pipeline.name}"}
              class="ml-auto inline-flex items-center gap-1 text-xs font-medium text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
            >
              <.icon name="hero-pencil" class="h-3.5 w-3.5" /> Edit
            </.link>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :class, :atom, required: true

  defp nesting_class_badge(assigns) do
    ~H"""
    <span
      id={@id}
      data-class={@class}
      class={[
        "px-1.5 py-0.5 rounded",
        if(@class == :matches,
          do: "alternera-pill-blue",
          else: "alternera-pill-gray"
        )
      ]}
    >
      {nesting_class(@class)}
    </span>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :fills?, :boolean, required: true
  attr :required?, :boolean, default: false

  defp fills_mark(assigns) do
    ~H"""
    <span
      id={@id}
      data-fills={to_string(@fills?)}
      title={if(@fills?, do: "fills #{@name}", else: "does not fill #{@name}")}
      class={[
        "inline-flex items-center gap-0.5 font-mono",
        if(@fills?,
          do: "text-green-700 dark:text-green-300",
          else: "text-gray-500 dark:text-gray-400"
        )
      ]}
    >
      <.icon
        name={if(@fills?, do: "hero-check-circle", else: "hero-minus-circle")}
        class="h-3.5 w-3.5"
      />
      {@name}{if(@required?, do: " (required)")}
    </span>
    """
  end

  @doc """
  The pipeline's host field (`Components.HostPatternField`): "Any host"
  is stored as `*`, never shown as one.
  """
  attr :form, :any, required: true
  attr :myself, :any, required: true
  attr :class, :any, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def host_pattern_field(assigns) do
    value = assigns.form[:host_pattern].value
    assigns = assign(assigns, value: value, any_host: HostPatternField.any_host_pattern?(value))

    ~H"""
    <HostPatternField.field
      id_prefix={@dom_prefix <> "pipeline-host"}
      input_id={@dom_prefix <> "pipeline_host_pattern"}
      name="pipeline[host_pattern]"
      value={@value}
      any_host={@any_host}
      any_value="*"
      target={@myself}
      group_label="Hosts this pipeline matches"
      class={@class}
    />
    """
  end

  @doc """
  The one note under a pipeline's match conditions when the pipeline has a
  body condition: that the condition never holds while the tenant has body
  matching off, or what evaluating it costs while it is on. Renders nothing
  without a body condition. The pipeline counterpart of
  `AlterneraProxyWeb.TestsLive.Editor.body_matching_note/1`, whose wording is
  about tests.
  """
  attr :conditions, :any, required: true
  attr :enabled, :boolean, required: true
  attr :max_bytes, :integer, required: true
  attr :tenant_id, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def pipeline_body_matching_note(assigns) do
    conditions =
      case assigns.conditions do
        map when is_map(map) -> Map.values(map)
        list when is_list(list) -> list
        _ -> []
      end

    assigns =
      assign(assigns, :body?, Enum.any?(conditions, &Pipelines.Matcher.body_condition?/1))

    ~H"""
    <.callout
      :if={@body? and not @enabled}
      id={@dom_prefix <> "pipeline-body-matching-off-note"}
      role="alert"
      kind={:warning}
      size={:sm}
      class="mt-3"
    >
      <:title>
        Body matching is off for this tenant, so a body condition never holds and this pipeline never applies.
      </:title>
      Turn on
      <.link
        :if={@tenant_id}
        id={@dom_prefix <> "pipeline-body-matching-settings-link"}
        navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
        class="font-medium underline"
      >
        Allow body matching
      </.link>
      <span :if={!@tenant_id}>Allow body matching</span>
      on the tenant's Settings page to use body conditions.
    </.callout>
    <.callout
      :if={@body? and @enabled}
      id={@dom_prefix <> "pipeline-body-matching-cost-note"}
      kind={:info}
      size={:sm}
      class="mt-3"
    >
      <div class="space-y-1">
        <p>
          To evaluate a body condition the proxy reads the request body, up to the tenant's body matching cap ({format_kb(
            @max_bytes
          )}), before it applies pipelines.
        </p>
        <p>
          This happens for every request that matches this pipeline's other conditions, and holds each of those requests until the client has sent the whole body, so keep those conditions narrow.
        </p>
      </div>
    </.callout>
    """
  end

  # A default as the panel's text field shows it.
  defp default_text(%{"default" => value}) when is_binary(value), do: value

  defp default_text(%{"default" => value}) do
    case Jason.encode(value) do
      {:ok, json} ->
        json

      {:error, reason} ->
        Logger.warning(
          "PipelinesLive.Editor: a parameter default is not JSON: #{inspect(reason)}"
        )

        inspect(value)
    end
  end

  defp default_text(_row), do: ""

  # A json parameter's schema as its field shows it: a registry name, or a
  # note for one written in (kept, and the field read-only).
  defp schema_text(%{"schema" => name}) when is_binary(name), do: name
  defp schema_text(%{"schema" => schema}) when is_map(schema), do: "(inline schema)"
  defp schema_text(_row), do: ""

  # What an empty Default says: none, so an omitted parameter reads as
  # missing; a boolean or number names what it takes.
  defp default_placeholder(%{"type" => "boolean"}), do: "none (true or false)"
  defp default_placeholder(%{"type" => "number"}), do: "none (a number)"
  defp default_placeholder(_row), do: "none"

  # The inner parameters' names that can be one (a row still being
  # typed may not), once each, in order.
  defp wrapper_names(parameters) do
    parameters
    |> Declarations.inner_parameters()
    |> Declarations.names()
    |> Enum.filter(&CallInputs.name?/1)
    |> Enum.uniq()
  end

  defp nesting_class(:matches), do: "matches"
  defp nesting_class(:may_match), do: "may match"

  # The cap as the note shows it: whole kilobytes when it is a multiple of
  # 1024 (the default 65,536 reads "64 KB"), one decimal otherwise.
  defp format_kb(bytes) when is_integer(bytes) and rem(bytes, 1024) == 0,
    do: "#{div(bytes, 1024)} KB"

  defp format_kb(bytes) when is_integer(bytes),
    do: "#{:erlang.float_to_binary(bytes / 1024, decimals: 1)} KB"
end
