defmodule AlterneraProxyWeb.Components.YamlTextEditor do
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
  before the page is left.
  With `name`, the textarea is a form field: the hook keeps its value as
  the editor's text (hidden once the editor has loaded, it is still
  posted), so a form around it submits the text as it is at that moment,
  without waiting for the next `"<events>_change"` (a tenant's recipe
  form, `TenantShow.RecipesSection`).
  Its ids are `id` and, under it, `-source` (the textarea), `-editor` (the
  editor's parent), `-suggest` and `-suggest-status` (Suggest, when `ai`).
  """

  use AlterneraProxyWeb, :html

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

  slot :note, doc: "the line above the editor, beside Suggest"

  def yaml_text_editor(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <p class="flex-1 text-xs text-gray-500 dark:text-gray-400">{render_slot(@note)}</p>
      <%!-- A suggestion at the cursor (`Assistant.Completion`); the
           YamlText hook sends it and shows the answer as ghost text. --%>
      <span
        :if={@ai and not @read_only}
        id={@id <> "-suggest-status"}
        data-text-suggest-status
        class="text-xs text-gray-500 dark:text-gray-400"
        aria-live="polite"
      ></span>
      <button
        :if={@ai and not @read_only}
        type="button"
        id={@id <> "-suggest"}
        data-text-suggest
        class="alternera-btn alternera-btn-outline alternera-btn-xs"
        title="Ask the assistant for the text at the cursor (Alt+\); Tab takes it, Esc drops it"
      >
        <.icon name="hero-sparkles" class="w-3.5 h-3.5 mr-1" /> Suggest
      </button>
    </div>
    <div
      :if={@unreadable}
      id={@id <> "-unreadable"}
      phx-hook="UnsavedGuard"
      data-message="The text has errors, so your latest changes are not in the draft. Leave and lose them?"
      class="hidden"
    >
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
