defmodule AlterneraProxyWeb.PipelinesLive.Editor.StepFields do
  @moduledoc """
  The chrome every node card of the pipeline editor
  (`PipelinesLive.Editor`) shares, whatever its plugin or container kind:
  the Enabled switch (`step_enabled_switch/1`), the Id & description
  toggle and its fields (`step_meta/1`, `step_id_field/1`,
  `step_description_field/1`, and a branch's `branch_id_field/1`,
  `branch_description_field/1`), the save errors under a card's header
  (`step_errors/1`), a branch's or catch's header (`part_header/1`), the
  note a folded header shows of what another client just did inside it
  (`folded_note/1`), the subsection toggles (`disclosure/1`,
  `section_toggle/1`, which the plugin editors use too), and the notes
  under a step or above the form (`body_transformations_off_note/1`,
  `skipped_entries/1`, `variable_warnings/1`).

  Function components only: the editor's events go to the editor, whose
  `myself` each component takes as `myself` or in `ctx`.
  """

  use Phoenix.Component
  use AlterneraProxyWeb, :verified_routes

  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxyWeb.PipelinesLive.EditingInside
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.EditorTree
  alias Phoenix.LiveView.JS

  # The fields of a card's Id & description subsection, as
  # `data-editing-field` marks them inside it: who is in one of them shows
  # on the subsection's heading line (`disclosure/1`).
  @meta_fields ["step_id", "description"]

  @doc "The fields of the Id & description subsection (`step_meta/1`)."
  def meta_fields, do: @meta_fields

  # A save error about a node's id ("id …", `Pipelines.FlowCheck`)
  # shows under its Id field, one about its description ("description …")
  # under that field; the others under its settings.
  @own_field_prefixes ["id ", "description "]

  @doc """
  The error of one of a node's own fields (`:id`, `:description`,
  `:timeout_ms`) in the editor's `field_errors` (`key => %{field =>
  message}`), nil for none.
  """
  def field_error(field_errors, key, field),
    do: field_errors |> Map.get(key, %{}) |> Map.get(field)

  @doc """
  A node's save errors (`step_errors`, `key => [message]`) less the ones
  its Id and Description fields show: what goes under its settings.
  """
  def settings_errors(step_errors, key) do
    step_errors
    |> Map.get(key, [])
    |> Enum.reject(&String.starts_with?(&1, @own_field_prefixes))
  end

  @doc """
  On a folded header (a section's, a container card's, a branch's or a
  catch's), the note of what another client just did inside `region`
  (`ctx.notes`), nil when there is none.
  """
  attr :dom, :string, required: true
  attr :region, :any, required: true
  attr :ctx, :map, required: true

  def folded_note(assigns) do
    assigns = assign(assigns, :note, Map.get(assigns.ctx.notes, assigns.region))

    ~H"""
    <span
      :if={@note}
      id={"#{@dom}-editing-note"}
      data-note-id={@note.id}
      role="status"
      class={[
        "inline-flex h-5 min-w-0 flex-[0_1000_auto] items-center gap-1 px-2 rounded-full text-xs leading-none font-medium text-white whitespace-nowrap overflow-hidden",
        @note.color
      ]}
    >
      <span class="truncate">
        {@note.text}<code :if={@note.code} class="ml-1 font-mono">{@note.code}</code>
      </span>
    </span>
    """
  end

  @doc """
  A node's Enabled switch: `switch_button/1`, a button with the switch
  role (not a checkbox: the cards sit inside the pipeline form, whose
  change event a checkbox would also fire). Its accessible name says which
  node it switches, and its tooltip what a click does.
  """
  attr :dom, :string, required: true
  attr :label, :string, required: true
  attr :node, :map, required: true
  attr :myself, :any, required: true

  def step_enabled_switch(assigns) do
    assigns = assign(assigns, :enabled?, EditorTree.enabled?(assigns.node))

    ~H"""
    <.switch_button
      id={"#{@dom}-enabled"}
      checked={@enabled?}
      aria-label={"#{@label} enabled"}
      title={
        if @enabled?,
          do: "Enabled: click to disable this step",
          else: "Disabled: click to enable this step"
      }
      phx-click="toggle_step_enabled"
      phx-value-key={@node.key}
      phx-target={@myself}
    />
    """
  end

  @doc """
  A node's Id and Description fields, collapsed under a toggle
  (`disclosure/1`); a section whose fields have an error is shown.
  """
  attr :dom, :string, required: true
  attr :node, :string, default: nil
  attr :collab, :map, default: nil
  attr :error?, :boolean, required: true
  slot :inner_block, required: true

  def step_meta(assigns) do
    assigns = assign(assigns, :fields, @meta_fields)

    ~H"""
    <.disclosure
      id={"#{@dom}-meta"}
      label="Id & description"
      fold="meta"
      error?={@error?}
      class="mb-2"
      node={@node}
      fields={@fields}
      clients={EditingPresence.in_fields(@collab, @node, @fields)}
    >
      {render_slot(@inner_block)}
    </.disclosure>
    """
  end

  @doc """
  A part of a step card behind a small chevron toggle, collapsed at first:
  the step's Id & description (`step_meta/1`) and a step editor's help
  (`Plugins.ScriptEditor`). The toggle flips `data-open` on the section
  (`<id>`) and `aria-expanded` on the button (`<id>-toggle`) with `JS`, on
  the client; LiveView keeps both through the re-render every edit brings.
  `error?` (the server's) shows the content whatever the toggle says, and a
  focused field inside keeps it shown while it is edited (`focus-within`
  on the content, `<id>-fields`, not the section: the toggle keeps focus
  after a click, and would hold it open). With `remember`, the
  `RememberCollapse` hook keeps the open or closed state per browser under
  that `localStorage` key and puts it back when the toggle is drawn.
  Inside a step card, `fold` names its kind (`"meta"`, `"advanced"`) as
  the toggle's `data-fold-kind`: a section's ⋮ menu folds every toggle of
  a kind, and the `PipelineFolds` hook remembers each per step
  (`Editor.Folds`).

  `clients`, the others in one of its `fields` of `node`
  (`EditingPresence.in_fields/3`), show on its heading line
  (`<id>-editing`), open or closed, in a row that never changes the
  line's height.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :error?, :boolean, default: false
  attr :remember, :string, default: nil
  attr :fold, :string, default: nil
  attr :class, :string, default: nil
  attr :clients, :list, default: []
  attr :node, :string, default: nil
  attr :fields, :list, default: nil
  slot :inner_block, required: true

  def disclosure(assigns) do
    ~H"""
    <div id={@id} data-error={@error? && "true"} class={["group/meta", @class]}>
      <div class="flex items-center gap-2">
        <%!-- The button spans the row, so the whole line toggles, as the
             Configuration toggle's row does. --%>
        <button
          type="button"
          id={"#{@id}-toggle"}
          aria-controls={"#{@id}-fields"}
          aria-expanded={to_string(@error?)}
          phx-hook={@remember && "RememberCollapse"}
          data-remember={@remember}
          data-fold-kind={@fold}
          phx-click={
            JS.toggle_attribute({"data-open", "true"}, to: "##{@id}")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class="flex flex-1 items-center gap-1 -mx-1 px-1 py-0.5 rounded text-left text-xs font-medium text-gray-600 hover:bg-gray-100 hover:text-gray-900 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white"
        >
          <.disclosure_chevron
            size={:sm}
            spin={false}
            class="group-data-[open]/meta:rotate-90 group-data-[error]/meta:rotate-90"
          /> {@label}
        </button>
        <EditingPresence.chips
          id={"#{@id}-editing"}
          clients={@clients}
          node={@node}
          fields={@fields}
          where={"in " <> @label}
          size={:sm}
        />
      </div>
      <div
        id={"#{@id}-fields"}
        class="hidden mt-1 group-data-[open]/meta:block group-data-[error]/meta:block focus-within:block"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  The toggle of a step editor's Configuration section (a Transform or
  Rewrite step's direction and list, a Script step's direction and code, a
  Configuration step's overrides), open at first: a chevron, and the inner
  block as its text. It flips `data-collapsed` on the section
  (`<id>`, which carries `group/code`) and `aria-expanded` on itself
  (`<id>-toggle`) with `JS`, on the client, so LiveView keeps both through
  the re-render every edit brings. The section's content (`<id>-content`)
  hides with `group-data-[collapsed]/code:hidden`. The toggle's
  `data-fold-kind="configuration"` is what a section's ⋮ menu and the
  `PipelineFolds` hook find it by (`Editor.Folds`).

  `editing` (`%{node, clients}`, what the pipeline editor hands a plugin's
  editor as `editing_in`) puts the others in the step's settings on the
  toggle's line (`<id>-editing`), open or closed; the line carries
  `data-settings-heading`, which hides the settings fieldset's own field
  chips while it is there.
  """
  attr :id, :string, required: true
  attr :aria_label, :string, default: nil
  attr :class, :string, default: nil
  attr :editing, :map, default: nil
  slot :inner_block

  def section_toggle(assigns) do
    ~H"""
    <div class="flex items-center gap-2" data-settings-heading>
      <button
        type="button"
        id={"#{@id}-toggle"}
        aria-controls={"#{@id}-content"}
        aria-expanded="true"
        aria-label={@aria_label}
        data-fold-kind="configuration"
        phx-click={
          JS.toggle_attribute({"data-collapsed", "true"}, to: "##{@id}")
          |> JS.toggle_attribute({"aria-expanded", "false", "true"})
        }
        class={[
          "flex flex-1 items-center gap-1 -mx-1 px-1 py-0.5 rounded text-left text-xs font-medium text-gray-700 hover:bg-gray-100 hover:text-gray-900 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white",
          @class
        ]}
      >
        <.disclosure_chevron
          open
          size={:sm}
          spin={false}
          class="group-data-[collapsed]/code:rotate-0"
        />
        {render_slot(@inner_block)}
      </button>
      <EditingPresence.chips
        :if={@editing}
        id={"#{@id}-editing"}
        clients={@editing.clients}
        node={@editing.node}
        fields={["settings"]}
        where="in this step's configuration"
        size={:sm}
      />
    </div>
    """
  end

  @doc """
  The header of a branch or catch: a chevron and a title that fold the
  block (`toggle_part_collapsed`), with a summary of what is folded. Who
  else is in it (on the part, a condition of it or a node inside,
  `EditingInside.clients_inside/3`) shows after the title, open or
  folded (`<dom>-editing-inside`); folded, so does what one of them just
  did there (`<dom>-editing-note`). The title keeps its width; those give
  way first.
  """
  attr :dom, :string, required: true
  attr :part, :map, required: true
  attr :label, :string, required: true
  attr :id_text, :string, default: nil
  attr :summary, :string, required: true
  attr :ctx, :map, required: true

  def part_header(assigns) do
    assigns =
      assigns
      |> assign(:collapsed?, Map.get(assigns.part, :collapsed, false))
      |> assign(
        :inside,
        EditingInside.clients_inside(
          assigns.ctx.collab,
          assigns.ctx.places,
          {:part, assigns.part.key}
        )
      )

    ~H"""
    <span class="flex min-w-0 flex-1 items-center gap-1">
      <button
        type="button"
        id={"#{@dom}-collapse"}
        phx-click="toggle_part_collapsed"
        phx-value-key={@part.key}
        phx-target={@ctx.myself}
        aria-controls={"#{@dom}-body"}
        aria-expanded={to_string(not @collapsed?)}
        aria-label={"#{@label} details"}
        title={if @collapsed?, do: "Expand", else: "Collapse"}
        class="p-0.5 -ml-0.5 text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white"
      >
        <.disclosure_chevron open={not @collapsed?} size={:sm} />
      </button>
      <span
        id={"#{@dom}-title"}
        phx-click="toggle_part_collapsed"
        phx-value-key={@part.key}
        phx-target={@ctx.myself}
        class="min-w-0 flex-[1_1_auto] truncate rounded px-1 -mx-1 py-0.5 cursor-pointer select-none text-xs font-semibold text-gray-700 hover:bg-gray-100 dark:text-gray-200 dark:hover:bg-gray-700"
      >
        {@label}<span :if={@id_text}> · {@id_text}</span>
        <span
          :if={@collapsed?}
          id={"#{@dom}-summary"}
          class="ml-1 font-normal text-gray-500 dark:text-gray-400"
        >
          {@summary}
        </span>
      </span>
      <span class="flex h-5 min-w-0 flex-[0_1000_auto] items-center gap-1 overflow-hidden">
        <EditingPresence.chips
          id={"#{@dom}-editing-inside"}
          clients={@inside}
          where={"in " <> String.downcase(@label)}
          size={:sm}
        />
        <.folded_note :if={@collapsed?} dom={@dom} region={{:part, @part.key}} ctx={@ctx} />
      </span>
    </span>
    """
  end

  @doc "A branch's optional Id field (`set_branch_id`)."
  attr :dom, :string, required: true
  attr :branch, :map, required: true
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  def branch_id_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_id_length())

    ~H"""
    <div class="relative mb-2">
      <label for={"#{@dom}-id"} class="block text-xs font-medium text-gray-600 dark:text-gray-300">
        Id <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
      </label>
      <input
        type="text"
        id={"#{@dom}-id"}
        name={"branch_id[#{@branch.key}]"}
        value={@branch.step_id}
        data-editing-node={Map.get(@branch, :eid)}
        data-editing-field="step_id"
        maxlength={@max_length}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_branch_id"
        phx-target={@myself}
        phx-debounce="300"
        class="alternera-input-sm mt-1 w-full font-mono"
      />
      <EditingPresence.in_field collab={@collab} node={Map.get(@branch, :eid)} field="step_id" />
    </div>
    """
  end

  @doc "A branch's optional Description field (`set_branch_description`)."
  attr :dom, :string, required: true
  attr :branch, :map, required: true
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  def branch_description_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_description_length())

    ~H"""
    <div class="relative mb-2">
      <label
        for={"#{@dom}-description"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Description <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
      </label>
      <textarea
        id={"#{@dom}-description"}
        name={"branch_description[#{@branch.key}]"}
        rows="2"
        data-editing-node={Map.get(@branch, :eid)}
        data-editing-field="description"
        maxlength={@max_length}
        phx-change="set_branch_description"
        phx-target={@myself}
        phx-debounce="300"
        class="alternera-input-sm mt-1 w-full"
      >{Phoenix.HTML.Form.normalize_value("textarea", @branch.description)}</textarea>
      <EditingPresence.in_field collab={@collab} node={Map.get(@branch, :eid)} field="description" />
    </div>
    """
  end

  @doc """
  A node's Id field. Its own `phx-change` (`set_step_id`) inside the
  pipeline form, which names the field in `_target`; save reads it from
  the submitted form too.
  """
  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :placeholder, :string, default: nil
  attr :error, :string, default: nil
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  def step_id_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_id_length())

    ~H"""
    <div class="relative mb-2">
      <label for={"#{@dom}-id"} class="block text-xs font-medium text-gray-600 dark:text-gray-300">
        Id
      </label>
      <input
        type="text"
        id={"#{@dom}-id"}
        name={"step_id[#{@node.key}]"}
        value={@node.step_id}
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field="step_id"
        placeholder={@placeholder}
        maxlength={@max_length}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_step_id"
        phx-target={@myself}
        phx-debounce="300"
        aria-invalid={to_string(@error != nil)}
        aria-describedby={@error && "#{@dom}-id-error"}
        class={[
          "alternera-input-sm mt-1 w-full font-mono",
          @error && "alternera-input-error"
        ]}
      />
      <p
        :if={@error}
        id={"#{@dom}-id-error"}
        role="alert"
        class="mt-1 text-xs text-red-600 dark:text-red-400"
      >
        {@error}
      </p>
      <EditingPresence.in_field collab={@collab} node={Map.get(@node, :doc_id)} field="step_id" />
    </div>
    """
  end

  @doc """
  A node's Description field, under its Id: `set_step_description`, as
  the Id field.
  """
  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :error, :string, default: nil
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  def step_description_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_description_length())

    ~H"""
    <div class="relative mb-2">
      <label
        for={"#{@dom}-description"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Description <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
      </label>
      <textarea
        id={"#{@dom}-description"}
        name={"step_description[#{@node.key}]"}
        rows="2"
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field="description"
        maxlength={@max_length}
        phx-change="set_step_description"
        phx-target={@myself}
        phx-debounce="300"
        aria-invalid={to_string(@error != nil)}
        aria-describedby={@error && "#{@dom}-description-error"}
        class={[
          "alternera-input-sm mt-1 w-full",
          @error && "alternera-input-error"
        ]}
      >{Phoenix.HTML.Form.normalize_value("textarea", @node.description)}</textarea>
      <p
        :if={@error}
        id={"#{@dom}-description-error"}
        role="alert"
        class="mt-1 text-xs text-red-600 dark:text-red-400"
      >
        {@error}
      </p>
      <EditingPresence.in_field collab={@collab} node={Map.get(@node, :doc_id)} field="description" />
    </div>
    """
  end

  @doc """
  The save errors of one node, in a red box under the node's header (the
  pipeline editor renders it there, for every plugin and container), so
  the message is the first thing in the marked node, however long its
  editor. `id` is the box's DOM id (`<node dom id>-errors`).
  """
  attr :id, :string, required: true
  attr :errors, :list, required: true

  def step_errors(assigns) do
    ~H"""
    <.callout
      :if={@errors != []}
      id={@id}
      role="alert"
      kind={:error}
      size={:sm}
      icon="hero-exclamation-triangle"
      class="mb-2"
    >
      <ul class="space-y-1 break-words">
        <li :for={error <- @errors}>{error}</li>
      </ul>
    </.callout>
    """
  end

  @doc """
  Under the first step that works on a body while the tenant has body
  transformations off: the proxy holds no body for it, so the pipeline's
  Over the limit decides (`Runner.refuses_unheld?/1`) whether the body
  steps fail with body_unavailable or are skipped, and the setting that
  turns transformations on.
  """
  attr :dom, :string, required: true
  attr :tenant_id, :string, default: nil
  attr :over_limit, :string, default: nil

  def body_transformations_off_note(assigns) do
    ~H"""
    <.callout
      id={"#{@dom}-body-transformation-off-note"}
      data-note="body-transformation-off"
      role="alert"
      kind={:warning}
      size={:sm}
      class="mt-3"
    >
      <:title>
        <%= if @over_limit == "bypass" do %>
          Body transformations are off for this tenant, so this pipeline's body steps are skipped and the body goes on unchanged (Over the limit: Bypass).
        <% else %>
          Body transformations are off for this tenant, so this pipeline's body steps fail with body_unavailable (Over the limit: Refuse).
        <% end %>
      </:title>
      Turn on
      <.link
        :if={@tenant_id}
        id={"#{@dom}-body-transformation-settings-link"}
        navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
        class="font-medium underline"
      >
        Allow body transformations
      </.link>
      <span :if={!@tenant_id}>Allow body transformations</span>
      in the tenant's Proxy Settings to apply it.
    </.callout>
    """
  end

  @doc """
  The tenant variables the pipeline references that the tenant does not
  define (the editor's `assign_variable_warnings/1`): a note above the
  form, never a refusal, since the variable can be added after the
  pipeline.
  """
  attr :warnings, :list, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def variable_warnings(assigns) do
    ~H"""
    <.callout
      :if={@warnings != []}
      id={@dom_prefix <> "pipeline-editor-variable-warnings"}
      role="status"
      kind={:warning}
      size={:sm}
      class="mb-4"
    >
      <:title>
        Some tenant variable references do not resolve. The pipeline still saves; a step that reads such a variable fails with <code>unresolved_variable</code>.
      </:title>
      <ul class="list-disc pl-4">
        <li :for={warning <- @warnings} data-variable-warning>{warning}</li>
      </ul>
    </.callout>
    """
  end

  @doc """
  The entries of a stored step that traffic skips, under the step.
  """
  attr :dom, :string, required: true
  attr :skipped, :list, required: true

  def skipped_entries(assigns) do
    ~H"""
    <div
      :if={@skipped != []}
      id={"#{@dom}-skipped"}
      class="mt-2 text-xs text-amber-700 dark:text-amber-300"
    >
      <p>
        {length(@skipped)} {if length(@skipped) == 1,
          do: "entry is not applied",
          else: "entries are not applied"}: {Enum.join(@skipped, "; ")}
      </p>
      <p class="text-gray-500 dark:text-gray-300">
        The step's other entries apply. Fix or remove the entry to save a change to this step.
      </p>
    </div>
    """
  end

  @doc """
  Who else is in a condition row, and who is typing in it: a row is one
  field, `condition` (`Editing.Fields`), drawn left of its remove button.
  """
  attr :collab, :map, default: nil
  attr :condition, :map, required: true

  def condition_presence(assigns) do
    ~H"""
    <EditingPresence.in_field
      collab={@collab}
      node={@condition["_eid"]}
      field="condition"
      class="right-7 top-1.5"
      overlay
    />
    """
  end
end
