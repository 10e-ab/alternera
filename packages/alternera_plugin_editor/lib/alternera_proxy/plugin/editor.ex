defmodule AlterneraProxy.Plugin.Editor do
  @moduledoc """
  What a plugin's step editor builds on: the props the pipeline editor gives
  it, the ways back to the pipeline editor (`notify_step_settings_changed/2`,
  `request_step_input/3`), `icon/1` and the step editor's own chrome
  (`disclosure/1`, `section_toggle/1`, `copy_button/1`).

  A step editor is a LiveComponent the pipeline editor mounts once per step,
  inside its own form. A plugin writes one like this, and its `editor/0`
  returns the module:

      defmodule MyPlugin.Editor do
        use Phoenix.LiveComponent
        import AlterneraProxy.Plugin.Editor

        @impl true
        def render(assigns) do
          ~H\"\"\"
          <div id={@id}>
            <button type="button" id={@prefix <> "-add"} phx-click="add" phx-target={@myself}>
              <.icon name="hero-plus" class="h-3 w-3" /> Add
            </button>
          </div>
          \"\"\"
        end

        @impl true
        def handle_event("add", _params, socket) do
          notify_step_settings_changed(socket.assigns, %{"added" => true})
          {:noreply, socket}
        end
      end

  ## Props

  Every step editor gets all of these on every update, whichever plugin it
  edits (`props/0` lists them). An editor reads what it needs and ignores the
  rest. Several exist for one or two editors, named below.

  The step:

    * `id`: the LiveComponent's id, `pipeline-step-editor-<node_key>`, with a
      prefix where the pipeline is drawn more than once on a page. Put it on
      the root element.
    * `prefix`: the step card's DOM id. Start every DOM id and input name in
      the editor with it, so that two steps never collide.
    * `node_key`: the step's key in the editor's tree. It is not the step id
      shown on the card, and it is what `notify_step_settings_changed/2` names
      the step by.
    * `plugin`: the plugin id, a string. It tells apart plugins that share an
      editor (Rewrite and Transform, Call and For each).
    * `section`: the section the step sits in, `"before"`, `"implementation"`,
      `"after"` or `"on_error"`. No editor reads it today: a directional
      plugin's side arrives in `settings` instead.
    * `settings`: the step's settings, a map, never nil. See "Settings".
    * `errors`: the messages the last save was refused with for this step, a
      list of strings, `[]` without any. The messages about its Id and
      Description, which the card shows, are left out.
    * `read_only`: a boolean. When true the pipeline editor ignores what an
      editor reports, so an editor refuses its events and logs them.
    * `starter`: the source last generated for the step, or nil. An editor
      with a starter asks before replacing a source unless it equals this one,
      as Script's does.
    * `input_as_recorded?`: whether the step's body is the one the exchange
      recorded: no enabled body step comes before it on its side. Only then
      do `json_paths` describe the step's input.
    * `steps_before`: the earlier steps whose outputs this step may read, in
      flow order, as `%{id, outputs}`: the step's id and its plugin's outputs
      as `%{name, label, keyed?, kind, keys}`, `keys` the keys its settings
      are known to give a keyed output (`Plugin.output_keys/1`, `[]` when
      none). A step without an id or without outputs is left out.
    * `step_id`: this step's own id, nil before it has one (Script lists its
      named values as `steps.<id>.outputs.<name>`).
    * `editing_in`: who else is in this step's settings, as `%{node, clients}`:
      the step's id in the editing session, nil before it has one, and the
      other clients, `[]` without any. Pass it to `section_toggle/1`'s
      `editing` and the host draws them on the Configuration line; for an
      editor without one the step card shows them above it.

  The preview exchange, the exchange the pipeline editor previews against:

    * `exchange_id`: its id, or nil without one. The Call editor passes it on
      in its link to the called pipeline.
    * `step_input?`: whether there is one, that is `exchange_id` is not nil;
      in the flow, whether the step's plugin has a starter and the step is being
      edited. Script's editor offers "Generate from step input" only then.
    * `json_paths`: the JSON paths of its bodies, as `%{request: [path],
      response: [path]}`, both empty without an exchange, for suggestions.
      Paths, never values.
    * `name_hints`: names to suggest, a map from `:request_headers`,
      `:response_headers` and `:query` to `[{name, masked_value}]`, and from
      `:path` (the parameters of the pipeline's path template), `:context`
      (its declared context names), `:input` (its declared parameters) and
      `:vars` (the variables its steps write) to `[{name, nil}]`. For a step
      inside a Try's catch or On error, where `${error.<field>}` is set,
      `:error` holds the error's fields the same way. A template field
      passes the editor's assigns to `Editor.TemplateSuggestions.for_step/2`
      for the `${…}` references it suggests.
    * `played_header_names`: the response header names of this step's own
      played call or saved output, a list of strings, `[]` without one. The
      Request editor suggests them for a To row. Names, never values.

  The pipeline and the tenant:

    * `tenant_id`: the tenant's id.
    * `pipeline_id`: this pipeline's id, nil for a pipeline not saved yet.
    * `pipelines`: the tenant's other pipelines, `[]` until the page's socket
      connects, as `%{id, name, private?, inputs, parameters}`:
      `inputs` the names each reads, `parameters` its declaration. The Call
      editor's targets.
    * `calls_back`: a `MapSet` of the ids of those that call this pipeline
      back, directly or through others. A Call step naming one closes a cycle.
    * `granted_proxy_users`: the tenant's active proxy users granted to
      pipelines, records with at least `id` and `display_name`, read once when
      the pipeline editor mounts. The Request editor's picker.
    * `cache_ids`: the ids of the pipeline's caches, as they are or will be on
      save, a list of strings. The Store editor's Invalidate picker.
    * `store_names`: the tenant's store names, a sorted list of strings, `[]`
      until they are read: the stores the instance holds and those
      configured. The Store and Response cache editors suggest them.
    * `current_user_id`: the signed-in user's id, nil where none is known:
      who uploaded a file into a step (`Plugin.Provisional.Files`). Never a
      permission: the application checks that itself.
    * `api_definitions`: the tenant's API definitions, `%{id, name,
      namespace, base_path, operations, versions, active_version, href,
      open_key}` (`operations` as `"GET /orders/{id}"`, `namespace` the one
      its schemas are referred to under, `versions` its releases highest
      first, `active_version` its Active version or nil, `href` the page that lists it and `open_key` its Workbench
      tab, nil without the Workbench), sorted by name, `[]` until they are
      read; only for a plugin that names a definition or has a JSON
      Schema setting. The Validate API and Serve API editors' picker and
      the Validate JSON editor's schema versions
      (`Plugin.Editor.DefinitionVersion`).
    * `shared_names`: the names steps of this step's plugin share state
      under across the tenant's pipelines
      (`c:AlterneraProxy.Plugin.Provisional.Analysis.shared_names/1`, and a
      Throttle or Circuit breaker container's name for the plugin of its
      kind), as `%{name, used_in}`, `used_in` the names of the pipelines
      that give it (this one as `"this pipeline"`), sorted by name; `[]`
      for a plugin that shares nothing by name. The Throttle and Circuit
      breaker editors suggest them, so a step joins a gate by its exact
      name.
    * `configured`: by setting key, the Configuration steps that may set
      this step's settings before it runs ("Settings by match"), each
      `%{value, from, certain?}` (`t:AlterneraProxy.Plugin.Editor.ByMatch.source/0`):
      the value it sets, where it is in words, and whether it runs on every
      request the step runs on; `%{}` when none does. `ByMatch` names the
      effective value from it in a From Configuration choice and its hover.
    * `pair`: for a step that opens the rest of the exchange in Before, or
      its Close in After, the pair it belongs to: a map with at least `role`
      (`:opener` or `:close`), `id` (the opener's id), `kind` (the opener's
      plugin id, nil when it is gone) and `on_refusal` (the opener's,
      `"fail"` or `"skip_to_after"`); nil for any other step. The Close
      editor's text.

  The way back:

    * `notify`: the pipeline editor's `@myself`, for `send_update/2`.

  ## JS hooks and CSS

  An editor in a package has no `assets/` directory in the proxy. Its
  JavaScript is a colocated hook, written inside the HEEx next to the
  element it serves and named with a leading dot, which the LiveView
  compiler scopes to the module:

      <details id={@prefix <> "-panel"} phx-hook=".PasteFocus">
        <script :type={Phoenix.LiveView.ColocatedHook} name=".PasteFocus">
          export default {
            mounted() { ... }
          };
        </script>
        ...
      </details>

  The compiler writes the hook under
  `_build/<env>/phoenix-colocated/<app>/`, and the proxy's
  `mix alternera.plugin_assets` imports every package application's hooks
  into its bundle and adds the package's `lib` to the Tailwind `@source`
  list, so a class used only in a package is generated. The proxy runs the
  task before each asset build, and its two generated files are git-ignored;
  a package adds nothing else. The proxy's own rule against `<script>` in
  HEEx does not reach into a package: colocated is how a package ships JS.

  A patch writes an element as the server rendered it, so client-side
  state the server never renders (a `<details>` the user opened) is gone
  after the next re-render, and the pipeline editor re-renders often: a
  focus alone reports the editing presence, a keystroke the change. A hook
  that owns such state keeps it across patches (`beforeUpdate`/`updated`),
  as Map's Paste rows panel does.

  ## Settings

  `settings` has string keys, as stored: a stored step goes through a
  normalisation that turns its settings' keys to strings at every level. It is
  `%{}` for a step with none. A directional plugin's settings carry a
  `"direction"` no stored step has: `"request"`, `"answer"` or `"response"`, by
  the section the step sits in. An editor sends it back like any other key,
  and the pipeline editor drops it again.
  """

  use Phoenix.Component

  import Phoenix.LiveView, only: [send_update: 2]

  alias Phoenix.LiveView.JS
  alias Phoenix.LiveView.TagEngine

  @props ~w(id prefix node_key plugin section settings errors tenant_id read_only
            json_paths name_hints played_header_names step_input? input_as_recorded?
            starter pipelines pipeline_id calls_back exchange_id granted_proxy_users
            editing_in steps_before step_id cache_ids store_names current_user_id api_definitions
            shared_names configured pair notify)a

  @doc "The assigns every step editor gets, in the order the pipeline editor passes them."
  @spec props() :: [atom()]
  def props, do: @props

  @doc """
  Reports a step's new settings to the pipeline editor. `assigns` are the step
  editor's own: `notify` names the pipeline editor and `node_key` the step.
  Send string keys, as the settings are stored.
  """
  @spec notify_step_settings_changed(map(), map()) :: :ok
  def notify_step_settings_changed(%{notify: notify, node_key: key}, settings)
      when is_map(settings) do
    send_update(notify, %{step_settings_changed: {key, settings}})
    :ok
  end

  @doc """
  `settings` with a text field as typed into an input: trimmed, and left
  out when blank, so a cleared field falls back to the setting's default.

      put_text(%{}, "name", "  erp ")  #=> %{"name" => "erp"}
      put_text(%{"name" => "erp"}, "name", " ")  #=> %{}
  """
  @spec put_text(map(), String.t(), String.t()) :: map()
  def put_text(settings, field, value) when is_binary(value) do
    case String.trim(value) do
      "" -> Map.delete(settings, field)
      text -> Map.put(settings, field, text)
    end
  end

  @doc """
  `settings` with a number field as typed into an input: an integer when
  the text is one, else the text as typed, so the save refuses it by name
  instead of the editor dropping it; left out when blank.

      put_number(%{}, "ttl", " 60")  #=> %{"ttl" => 60}
      put_number(%{}, "ttl", "6O")  #=> %{"ttl" => "6O"}
      put_number(%{"ttl" => 60}, "ttl", "")  #=> %{}
  """
  @spec put_number(map(), String.t(), String.t()) :: map()
  def put_number(settings, field, value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        Map.delete(settings, field)

      typed ->
        case Integer.parse(typed) do
          {number, ""} -> Map.put(settings, field, number)
          _not_a_number -> Map.put(settings, field, typed)
        end
    end
  end

  @doc """
  The `shared_names` prop as a `SuggestInput`'s entries: each name, with the
  pipelines that use it on the line under it (the first three, then how
  many more). nil without any, so the input renders plain.

      shared_name_suggestions([%{name: "erp", used_in: ["this pipeline", "Orders"]}])
      #=> [%{value: "erp", description: "Used in this pipeline, Orders"}]
  """
  @spec shared_name_suggestions([%{name: String.t(), used_in: [String.t()]}] | nil) ::
          [map()] | nil
  def shared_name_suggestions(names) when is_list(names) and names != [] do
    Enum.map(names, fn %{name: name, used_in: used_in} ->
      %{value: name, description: "Used in " <> used_in_text(used_in)}
    end)
  end

  def shared_name_suggestions(_names), do: nil

  defp used_in_text(pipelines) do
    case Enum.split(pipelines, 3) do
      {shown, []} -> Enum.join(shown, ", ")
      {shown, rest} -> Enum.join(shown, ", ") <> " and #{length(rest)} more"
    end
  end

  @doc """
  Asks the pipeline editor for the starter of a step, for a plugin that has
  one (`AlterneraProxy.Plugin.Provisional.Editing`): `mode` is passed on to its
  `starter/3`, and `source` names the body it is built from, `:step_input` for
  the body the step gets, `:request` or `:response` for the exchange's body as
  recorded.

  The pipeline editor puts the starter in the step's settings, which come back
  as a new `settings`. Without a body to build from it sends the step editor
  (`myself`, which a LiveComponent's `assigns` hold) a `generate_note` saying
  why, and it clears the note when one is built: an editor keeps
  `generate_note` as an assign and shows it.
  """
  @spec request_step_input(map(), atom(), :step_input | :request | :response) :: :ok
  def request_step_input(
        %{notify: notify, node_key: key, myself: myself},
        mode \\ :full_body,
        source \\ :step_input
      ) do
    send_update(notify, %{step_input_requested: {key, myself, mode, source}})
    :ok
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com), the `hero-*` class on a span.

      <.icon name="hero-x-mark-solid" />
      <.icon name="hero-arrow-path" class="ml-1 w-3 h-3 animate-spin" />
  """
  @doc type: :component
  attr :name, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global, doc: "further attributes for the span"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} {@rest} />
    """
  end

  @doc """
  The status box for a warning, an error, a notice or a success message shown
  as a block: a neutral card with a coloured left stripe, icon and title. A
  tinted background turns muddy on the dark theme, so the colour stays in the
  stripe, the icon and the title. The proxy's own `<.callout>` is this one.

  `size` is `:md` (a banner) or `:sm` (inline, inside a step editor). `icon`
  overrides the kind's icon; `nil` drops it. The `title` slot is optional.

      <.callout kind={:warning} size={:sm} id={@prefix <> "-no-hosts"}>
        <:title>No hosts</:title>
        Nothing is configured to call.
      </.callout>
  """
  @doc type: :component
  attr :kind, :atom, values: [:info, :warning, :error, :success], default: :info
  attr :size, :atom, values: [:sm, :md], default: :md
  attr :icon, :any, default: :default
  attr :class, :any, default: nil
  attr :rest, :global
  slot :title
  slot :inner_block, required: true

  def callout(assigns) do
    assigns =
      update(assigns, :icon, &if(&1 == :default, do: callout_icon(assigns.kind), else: &1))

    ~H"""
    <div
      class={[
        "flex items-start rounded-lg border border-l-4 bg-white dark:bg-gray-900/60",
        "border-gray-200 dark:border-gray-700",
        callout_stripe(@kind),
        if(@size == :sm, do: "gap-2 p-2 text-xs", else: "gap-3 p-4 text-sm"),
        @class
      ]}
      {@rest}
    >
      <.icon
        :if={@icon}
        name={@icon}
        class={[
          "flex-shrink-0",
          if(@size == :sm, do: "w-4 h-4 mt-px", else: "w-5 h-5 mt-0.5"),
          callout_accent(@kind)
        ]}
      />
      <div class="min-w-0 flex-1 text-gray-700 dark:text-gray-300">
        <p :for={title <- @title} class={["font-semibold", callout_accent(@kind)]}>
          {render_slot(title)}
        </p>
        <div class={@title != [] && "mt-0.5"}>{render_slot(@inner_block)}</div>
      </div>
    </div>
    """
  end

  @doc """
  The text colour of a callout kind's title and icon, for a line inside the
  callout that should read as part of the title.
  """
  @spec callout_accent(:info | :warning | :error | :success) :: String.t()
  def callout_accent(:info), do: "text-blue-700 dark:text-blue-400"
  def callout_accent(:warning), do: "text-amber-700 dark:text-amber-400"
  def callout_accent(:error), do: "text-red-700 dark:text-red-400"
  def callout_accent(:success), do: "text-emerald-700 dark:text-emerald-400"

  defp callout_icon(:info), do: "hero-information-circle"
  defp callout_icon(:warning), do: "hero-exclamation-triangle"
  defp callout_icon(:error), do: "hero-x-circle"
  defp callout_icon(:success), do: "hero-check-circle"

  defp callout_stripe(:info), do: "border-l-blue-500 dark:border-l-blue-500"
  defp callout_stripe(:warning), do: "border-l-amber-500 dark:border-l-amber-500"
  defp callout_stripe(:error), do: "border-l-red-500 dark:border-l-red-500"
  defp callout_stripe(:success), do: "border-l-emerald-500 dark:border-l-emerald-500"

  @badge_colors ~w(green red blue purple yellow gray indigo amber orange cyan sky emerald teal pink fuchsia)

  @doc """
  A badge or pill: the proxy's `alternera-pill` look in `assets/css/app.css`,
  one `alternera-pill-<color>` per colour. The proxy's `<.alternera_badge>` is
  this one. Say an outcome in words, never by colour alone: a pass/fail pair
  is sky and orange, which red-green colour blindness tells apart.

      <.badge color="sky">Recorded</.badge>
      <.badge color="orange" variant="pill">Not recorded</.badge>
  """
  @doc type: :component
  attr :color, :string, default: "gray", values: @badge_colors
  attr :variant, :string, default: "default", values: ["default", "pill", "small"]
  attr :class, :string, default: nil
  attr :rest, :global, include: ~w(title)
  slot :inner_block, required: true

  def badge(assigns) do
    ~H"""
    <span
      class={[
        "alternera-pill",
        @variant == "pill" && "alternera-pill-round",
        "alternera-pill-#{@color}",
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  @doc "The colours `badge/1` takes."
  @spec badge_colors() :: [String.t()]
  def badge_colors, do: @badge_colors

  @doc """
  An icon button that copies to the clipboard: `text`, or, with `selector`, that
  element's text or a form field's current value. It runs on the proxy's
  `CopyContent` hook, which swaps the icon for a check mark once it is done.

      <.copy_button id={@prefix <> "-copy"} selector={"#" <> @prefix <> "-source"} />
  """
  @doc type: :component
  attr :id, :string, required: true
  attr :text, :string, default: nil
  attr :selector, :string, default: nil
  attr :title, :string, default: "Copy to clipboard"
  attr :class, :string, default: nil
  attr :rest, :global

  def copy_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-hook="CopyContent"
      id={@id}
      data-copy-text={@text}
      data-copy-selector={@selector}
      data-no-expand="true"
      class={["alternera-icon-btn", @class]}
      title={@title}
      aria-label={@title}
      {@rest}
    >
      <.icon name="hero-clipboard-document" class="w-4 h-4" />
    </button>
    """
  end

  @doc """
  A find box: every case-insensitive match is marked, Enter and Shift+Enter
  step through them, Escape or the × clears the box. It runs on the proxy's
  `EditorFind` hook, client-side only; nothing is sent to the server.

  `mode` is what `target_id` names:

    * `"editor"` - the textarea of a code editor (the `LuaEditor` hook with
      `data-find="true"`); Ctrl/Cmd+F in the editor comes to the box with
      the selected text
    * `"text"` - an element whose rendered text is searched, such as a body's
      `<pre>`; matches are painted with the CSS Custom Highlight API, so the
      element's markup is never touched and found again when it changes
    * `"textarea"` - a plain textarea (a body field, editable or not), which
      the page's highlights cannot reach inside: they are painted on a
      `find_mirror/1` laid over it, which the template puts beside the
      textarea in a `relative` wrapper

  Ignored by patches, so a re-render cannot clear what is being typed; it
  may stand inside a form, since its typing is kept from the form's change
  event.

      <.editor_find id={@prefix <> "-source-find"} target_id={@prefix <> "-source"} />
  """
  @doc type: :component
  attr :id, :string, required: true
  attr :target_id, :string, required: true, doc: "The editor's textarea, or the text's element"
  attr :mode, :string, default: "editor", values: ["editor", "text", "textarea"]
  attr :placeholder, :string, default: "Find in text"
  attr :class, :string, default: nil
  attr :input_class, :string, default: "w-52", doc: "The input's width"

  def editor_find(assigns) do
    ~H"""
    <span
      id={@id}
      phx-hook="EditorFind"
      phx-update="ignore"
      data-target-id={@target_id}
      data-mode={@mode}
      data-no-expand="true"
      class={["inline-flex items-center gap-1.5 font-normal", @class]}
    >
      <span data-find-count class="text-xs tabular-nums text-gray-500 dark:text-gray-400"></span>
      <span class="relative inline-flex items-center">
        <.icon
          name="hero-magnifying-glass"
          class="pointer-events-none absolute left-2 h-3.5 w-3.5 text-gray-400"
        />
        <input
          id={@id <> "-input"}
          type="text"
          placeholder={@placeholder}
          aria-label={@placeholder}
          autocomplete="off"
          spellcheck="false"
          title={
            if @mode == "editor",
              do:
                "Enter for the next match, Shift+Enter for the previous, Esc to clear; Ctrl/Cmd+F in the editor comes here",
              else:
                "Enter for the next match, Shift+Enter for the previous, Esc to clear; Ctrl/Cmd+F in the text comes here"
          }
          class={["alternera-input-xs pl-7 pr-6", @input_class]}
        />
        <button
          type="button"
          data-find-clear
          hidden
          class="absolute right-1.5 inline-flex items-center text-gray-400 hover:text-gray-600 dark:hover:text-gray-200"
          title="Clear"
          aria-label="Clear the find box"
        >
          <.icon name="hero-x-mark" class="h-3.5 w-3.5" />
        </button>
      </span>
    </span>
    """
  end

  @doc """
  The layer a find box in `mode="textarea"` paints its matches on: laid
  over the textarea `for` names, its text kept in step with the textarea's
  (`text_find.js`), transparent but for the marks, and blind to the pointer.
  It goes beside the textarea, inside a wrapper with `relative`:

      <div class="relative">
        <textarea id="body" ...></textarea>
        <.find_mirror for="body" />
      </div>
  """
  @doc type: :component
  attr :for, :string, required: true, doc: "The textarea's id"

  def find_mirror(assigns) do
    ~H"""
    <div
      id={@for <> "-find-mirror"}
      phx-update="ignore"
      aria-hidden="true"
      hidden
      class="alternera-find-mirror"
    >
    </div>
    """
  end

  @doc """
  A collapsible group of fields under a small heading, closed until the
  heading is clicked: the proxy's step editors draw their Advanced and
  Id & description groups with it. The toggle flips `data-open` on the
  group (`<id>`) and `aria-expanded` on itself (`<id>-toggle`) on the
  client, so the state survives the re-render every edit brings; the
  content (`<id>-fields`) shows while open, while `error?` (the server's)
  is set, and while a field inside has focus.

  `remember` keeps the open or closed state per browser under that
  `localStorage` key (the proxy's `RememberCollapse` hook). `fold` names
  the group's kind for a section's ⋮ menu (`"meta"`, `"advanced"`), as the
  toggle's `data-fold-kind`. The `heading` slot renders after the label on
  the heading's line, for what a host puts there (the proxy: who else is
  editing the group's fields).

      <.disclosure id={@prefix <> "-advanced"} label="Advanced" fold="advanced">
        ...fields...
      </.disclosure>
  """
  @doc type: :component
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :error?, :boolean, default: false
  attr :remember, :string, default: nil
  attr :fold, :string, default: nil
  attr :class, :string, default: nil
  slot :heading
  slot :inner_block, required: true

  def disclosure(assigns) do
    ~H"""
    <div id={@id} data-error={@error? && "true"} class={["group/meta", @class]}>
      <div class="flex items-center gap-2">
        <%!-- The button spans the row, so the whole line toggles. --%>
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
          <%!-- The proxy's `<.disclosure_chevron size={:sm} spin={false}>`,
               written out: the component is the web application's. --%>
          <span
            class="hero-chevron-right alternera-chevron w-3.5 h-3.5 group-data-[open]/meta:rotate-90 group-data-[error]/meta:rotate-90"
            aria-hidden="true"
          /> {@label}
        </button>
        {render_slot(@heading)}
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
  The toggle of a step editor's Configuration section, open at first: a
  chevron, and the inner block as its text. It flips `data-collapsed` on the
  section (`<id>`, which carries `group/code`) and `aria-expanded` on itself
  (`<id>-toggle`) on the client, so the state survives the re-render every edit
  brings. Hide the section's content (`<id>-content`) with
  `group-data-[collapsed]/code:hidden`:

      <div id={@prefix <> "-code"} class="group/code">
        <.section_toggle id={@prefix <> "-code"}>Configuration</.section_toggle>
        <div id={@prefix <> "-code-content"} class="group-data-[collapsed]/code:hidden">
          ...fields...
        </div>
      </div>

  The toggle's `data-fold-kind="configuration"` is what a section's ⋮ menu folds
  it by, for a plugin that says it draws one
  (`c:AlterneraProxy.Plugin.Provisional.Editing.configuration_toggle?/0`).

  `editing` takes the `editing_in` the editor was given: the others in the
  step's settings then show on the toggle's line, open or closed, drawn by the
  host's component (`config :alternera_plugin_editor, :presence, Module`,
  whose `settings_chips/1` takes `id` and `editing`); without a host, as in a
  plugin's own tests, nothing is drawn. The `heading` slot renders after the
  toggle on its line too, for anything else. With either, the line carries
  `data-settings-heading`, which tells the step card not to show the others
  itself.
  """
  @doc type: :component
  attr :id, :string, required: true
  attr :aria_label, :string, default: nil
  attr :class, :string, default: nil
  attr :editing, :map, default: nil
  slot :heading
  slot :inner_block

  def section_toggle(assigns) do
    assigns = assign(assigns, :chips, presence_chips(assigns.editing))

    ~H"""
    <div
      class="flex items-center gap-2"
      data-settings-heading={@heading != [] or @chips != nil}
    >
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
        <%!-- The proxy's `<.disclosure_chevron open size={:sm} spin={false}>`,
             written out, as in `disclosure/1`. --%>
        <span
          class="hero-chevron-right alternera-chevron w-3.5 h-3.5 group-data-[collapsed]/code:rotate-0"
          data-open
          aria-hidden="true"
        />
        {render_slot(@inner_block)}
      </button>
      {render_slot(@heading)}
      {@chips &&
        TagEngine.component(
          @chips,
          [id: "#{@id}-editing", editing: @editing],
          {__MODULE__, __ENV__.function, __ENV__.file, __ENV__.line}
        )}
    </div>
    """
  end

  # The host's component for the others in a step's settings, nil without
  # a host or without `editing`.
  defp presence_chips(nil), do: nil

  defp presence_chips(%{}) do
    case Application.get_env(:alternera_plugin_editor, :presence) do
      nil -> nil
      module -> Function.capture(module, :settings_chips, 1)
    end
  end
end
