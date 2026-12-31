defmodule AlterneraWeb.Components.YamlTextEditor do
  @moduledoc """
  The Text layouts' editor: a document as YAML in CodeMirror (the
  `YamlText` hook, `assets/js/hooks/yaml_text.js`, in the `lua_editor.js`
  bundle), a pipeline's (`PipelinesLive.Editor.TextMode`) or a test's
  (`TestsLive.Editor.TextMode`).

  The element is `phx-update="ignore"`: the text is rendered once, into a
  textarea that stands in until the bundle has loaded, and the editor
  component it targets (`target`) answers the hook's events, named by
  `events` (`"<events>_change"`, `"<events>_open"`, `"<events>_suggest"`;
  back `"<events>:set"`, `":diagnostics"`, `":schema"`, `":suggestion"`,
  `":marks"`, the others' places, `EditingTextMarks`).

  Text that does not read goes nowhere: it is in this browser alone, not in
  the draft, so while it is (`unreadable`) the `UnsavedGuard` hook asks
  before the page is left, and Open in Workbench by `data-unsaved-text`
  (`workbench.js`), since the page goes elsewhere then.
  With `name`, the textarea is a form field: the hook keeps its value as
  the editor's text (hidden once the editor has loaded, it is still
  posted), so a form around it submits the text as it is at that moment,
  without waiting for the next `"<events>_change"` (a tenant's recipe
  form, `TenantShow.RecipesSection`).
  Its ids are `id` and, under it, `-source` (the textarea), `-editor` (the
  editor's parent), `-suggest` and `-suggest-status` (the Suggest mode's
  switch and what it is doing, when `ai`),
  and `-find` (the find box, `Components.EditorFind`).
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraWeb.Components.EditorFind

  attr :id, :string, required: true, doc: "the hook element's DOM id"
  attr :events, :string, required: true, doc: "the prefix of the hook's events"

  attr :language, :string,
    required: true,
    doc:
      ~s("pipeline_yaml" or "test_yaml"; the hook also takes "camel_yaml", plain YAML with no ) <>
        ~s(completion or hover, which `PluginHosts.StepEditor` writes out by hand)

  attr :text, :string, required: true, doc: "the text the textarea starts with"
  attr :label, :string, required: true, doc: "the textarea's accessible name"
  attr :read_only, :boolean, required: true
  attr :ai, :boolean, default: false, doc: "whether Suggest is offered"
  attr :unreadable, :boolean, default: false, doc: "the last change's text did not read"
  attr :target, :any, required: true, doc: "the component the hook's events go to"

  attr :name, :string,
    default: nil,
    doc:
      "the textarea's form name, for an editor that is a form's field: the hook keeps the " <>
        "textarea's value as the editor's text, so the form posts it on submit"

  slot :note, doc: "the line above the editor, beside the find box and Suggest"

  def yaml_text_editor(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <p class="flex-1 text-xs text-gray-500 dark:text-gray-400">{render_slot(@note)}</p>
      <EditorFind.editor_find id={@id <> "-find"} target_id={@id} />
      <%!-- A suggestion at the cursor (`Assistant.Completion`); the
           YamlText hook sends it and shows the answer as ghost text. --%>
      <span
        :if={@ai and not @read_only}
        id={@id <> "-suggest-status"}
        data-text-suggest-status
        class="text-xs text-gray-500 dark:text-gray-400"
        aria-live="polite"
      ></span>
      <%!-- Suggest mode: on, a pause in typing asks the assistant for the
           text at the cursor (the YamlText hook flips the switch and keeps
           the choice in this browser); Alt+\ asks at once either way. --%>
      <%!-- `data-busy` (set by the hook while a suggestion is on its way)
           turns the sparkles into a spinner. --%>
      <label
        :if={@ai and not @read_only}
        id={@id <> "-suggest-label"}
        class="group inline-flex cursor-pointer items-center gap-1.5 text-xs text-gray-700 dark:text-gray-200"
        title="Suggest as you type: when you pause, the assistant proposes the text at the cursor, dimmed until Tab takes it (Esc drops it). A comment above the cursor says what you want. Alt+\ asks at once."
      >
        <.switch_button
          id={@id <> "-suggest"}
          checked={false}
          data-text-suggest
          aria-label="Suggest as you type"
        />
        <.icon name="hero-sparkles" class="h-3.5 w-3.5 group-data-[busy=true]:hidden" />
        <.icon
          name="hero-arrow-path"
          class="hidden h-3.5 w-3.5 animate-spin group-data-[busy=true]:inline-block"
        /> Suggest
      </label>
      <%!-- Inside this row, never a sibling of the editor: a keyed sibling
           that goes away ahead of it makes LiveView's patch move the
           editor's element, and a moved element loses the focus mid-typing;
           one after it would change the spacing under it. --%>
      <div
        :if={@unreadable}
        id={@id <> "-unreadable"}
        phx-hook="UnsavedGuard"
        data-unsaved-text
        data-message="The text has errors, so your latest changes are not in the draft. Leave and lose them?"
        class="hidden"
      >
      </div>
    </div>
    <div
      id={@id}
      phx-hook="YamlText"
      phx-update="ignore"
      phx-target={@target}
      data-events={@events}
      data-language={@language}
      data-editor-src={~p"/assets/js/lua_editor.js"}
      data-read-only={to_string(@read_only)}
      data-ai={to_string(@ai and not @read_only)}
      data-editor-parent={@id <> "-editor"}
    >
      <textarea
        id={@id <> "-source"}
        name={@name}
        aria-label={@label}
        spellcheck="false"
        readonly={@read_only}
        class="alternera-input font-mono text-xs w-full min-h-[24rem]"
      >{@text}</textarea>
      <div id={@id <> "-editor"}></div>
    </div>
    """
  end
end
