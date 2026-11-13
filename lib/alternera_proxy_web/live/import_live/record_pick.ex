defmodule AlterneraProxyWeb.ImportLive.RecordPick do
  @moduledoc """
  Choosing what of a file's tests and settings to import, on the import
  page's preview, beside the pipelines' comparison (`ImportLive.PipelinePick`).

  A ticked test is imported; an unticked one is left out: the preview
  still lists it, marked, so that it can be ticked back in
  (`Importer.validate/3` with `:leave_out_tests`). The settings block is
  listed by section, each field whose value differs from what the tenant
  has with its old and new value (`VersionDiff`); an unticked section is
  left out whole, an unticked field stays as it is here
  (`:leave_out_settings`). Tick means "import this", as it does for
  pipelines and on the Export page; the state holds what is left out.

  Pure: the state (two `MapSet`s) and the events are the page's.
  """

  use AlterneraProxyWeb, :html

  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.PipelinesLive.ReleaseCompareView

  @doc "`set` with `value` added, or removed when it holds it."
  @spec flip(MapSet.t(), term()) :: MapSet.t()
  def flip(set, value),
    do:
      if(MapSet.member?(set, value), do: MapSet.delete(set, value), else: MapSet.put(set, value))

  @doc """
  A DOM id part for a key: the key itself for an id, and for a key made of
  a name a hash beside it, since two names can read alike once made safe.
  """
  @spec dom_id(String.t()) :: String.t()
  def dom_id(key) do
    case Ecto.UUID.cast(key) do
      {:ok, _uuid} -> key
      :error -> "#{ReleaseCompareView.dom_safe(key)}-#{:erlang.phash2(key)}"
    end
  end

  # ---- Tests -----------------------------------------------------------------

  attr :changes, :list, required: true, doc: "the preview's test changes"

  @doc "The file's new and changed tests, each with a tick that imports it."
  def tests(assigns) do
    assigns = assign(assigns, :left_out, Enum.count(assigns.changes, & &1.left_out))

    ~H"""
    <div id="import-tests-pick" class="space-y-3 mb-6">
      <div class="flex flex-wrap items-center gap-2">
        <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300">Tests</h3>
        <span class="text-xs text-gray-500 dark:text-gray-400">
          Tick the tests to import; untick one to leave it out.
        </span>
        <span class="flex-1"></span>
        <span id="import-tests-left-out" class="text-xs text-gray-500 dark:text-gray-400">
          {if @left_out == 0, do: "Every test is imported.", else: "#{@left_out} test(s) left out."}
        </span>
      </div>
      <div
        :for={change <- @changes}
        id={"import-test-#{dom_id(change.key)}"}
        class={[
          "flex items-start gap-2 border border-gray-200 dark:border-gray-700 rounded-lg p-3",
          change.left_out && "opacity-70"
        ]}
      >
        <input
          type="checkbox"
          id={"import-test-#{dom_id(change.key)}-pick"}
          checked={not change.left_out}
          phx-click="leave_out_test"
          phx-value-key={change.key}
          aria-label={"Import #{change.name}"}
          class="alternera-check mt-1"
        />
        <div class="min-w-0 flex-1">
          <div class="flex flex-wrap items-center gap-2">
            <.alternera_badge color={if change.action == :create, do: "green", else: "blue"}>
              {if change.action == :create, do: "new", else: "changed"}
            </.alternera_badge>
            <span class="text-sm font-medium text-gray-900 dark:text-white">{change.name}</span>
            <.alternera_badge :if={change.left_out} color="gray">left out</.alternera_badge>
          </div>
          <div :if={not change.left_out and change.diff != %{}} class="mt-2">
            <VersionDiff.version_changes changes={change.diff} />
          </div>
        </div>
      </div>
    </div>
    """
  end

  # ---- Recipes ---------------------------------------------------------------

  attr :changes, :list, required: true, doc: "the preview's recipe changes"

  @doc """
  The file's new recipes and the ones it replaces (matched by slug), each
  with what a replace changes. They are checked again as they land: one
  whose test fails here is kept stale rather than refused.
  """
  def recipes(assigns) do
    ~H"""
    <div id="import-recipes-pick" class="space-y-3 mb-6">
      <div class="flex flex-wrap items-center gap-2">
        <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300">Recipes</h3>
        <span class="text-xs text-gray-500 dark:text-gray-400">
          Each one's test runs again here; a recipe whose test fails lands stale.
        </span>
      </div>
      <div
        :for={change <- @changes}
        id={"import-recipe-#{dom_id(change.name || "")}"}
        class="border border-gray-200 dark:border-gray-700 rounded-lg p-3"
      >
        <div class="flex flex-wrap items-center gap-2">
          <.alternera_badge color={if change.action == :create, do: "green", else: "blue"}>
            {if change.action == :create, do: "new", else: "replaced"}
          </.alternera_badge>
          <span class="text-sm font-medium text-gray-900 dark:text-white">{change.name}</span>
        </div>
        <div :if={change.diff != %{}} class="mt-2">
          <VersionDiff.version_changes changes={change.diff} />
        </div>
      </div>
    </div>
    """
  end

  # ---- Settings --------------------------------------------------------------

  attr :sections, :list, required: true, doc: "the preview's `settings_changes`"
  attr :left_out, :any, required: true, doc: "the sections and fields ticked (a MapSet)"

  @doc """
  The settings block by section, the fields that differ from what is here
  with a tick each, and a tick per section that imports it (unticked, it
  is left out whole).
  """
  def settings(assigns) do
    assigns =
      assigns
      |> assign(:changed, Enum.filter(assigns.sections, &(&1.fields != [])))
      |> assign(:same, Enum.count(assigns.sections, &(&1.fields == [])))

    ~H"""
    <div id="import-settings-pick" class="space-y-3 mb-6">
      <div class="flex flex-wrap items-center gap-2">
        <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300">Settings</h3>
        <span :if={@changed != []} class="text-xs text-gray-500 dark:text-gray-400">
          Untick a section to leave it out, or a setting to keep it as it is here.
        </span>
      </div>
      <p
        :if={@changed == []}
        id="import-settings-same"
        class="text-sm text-gray-500 dark:text-gray-300"
      >
        The file's settings hold what this tenant has: importing them changes nothing.
      </p>
      <div
        :for={section <- @changed}
        id={"import-settings-#{section.section}"}
        class="border border-gray-200 dark:border-gray-700 rounded-lg p-3"
      >
        <% section_out = MapSet.member?(@left_out, section.section) %>
        <label class="flex items-center gap-2">
          <input
            type="checkbox"
            id={"import-settings-#{section.section}-pick"}
            checked={not section_out}
            phx-click="leave_out_setting"
            phx-value-pick={section.section}
            class="alternera-check"
          />
          <span class="text-sm font-medium text-gray-900 dark:text-white">
            {section_title(section.section)}
          </span>
          <span class="text-xs text-gray-500 dark:text-gray-400">
            {length(section.fields)} setting(s) differ
          </span>
          <.alternera_badge :if={section_out} color="gray">left out</.alternera_badge>
        </label>
        <div :if={not section_out} class="mt-2 ml-6 space-y-2">
          <div
            :for={field <- section.fields}
            id={"import-settings-#{section.section}-#{field.field}"}
            class="flex items-start gap-2"
          >
            <% pick = "#{section.section}.#{field.field}" %>
            <input
              type="checkbox"
              id={"import-settings-#{section.section}-#{field.field}-pick"}
              checked={not MapSet.member?(@left_out, pick)}
              phx-click="leave_out_setting"
              phx-value-pick={pick}
              aria-label={"Import #{field.field}"}
              class="alternera-check mt-2"
            />
            <div class={[
              "min-w-0 flex-1",
              MapSet.member?(@left_out, pick) && "opacity-70"
            ]}>
              <VersionDiff.version_changes changes={%{field.field => Map.take(field, [:from, :to])}} />
              <p
                :if={MapSet.member?(@left_out, pick)}
                class="mt-1 text-xs text-gray-500 dark:text-gray-400"
              >
                Kept as it is here.
              </p>
            </div>
          </div>
        </div>
      </div>
      <p :if={@same > 0 and @changed != []} class="text-xs text-gray-500 dark:text-gray-400">
        {@same} more section(s) hold what this tenant has.
      </p>
    </div>
    """
  end

  @doc "A settings section's title, as the import and the Export page show it."
  @spec section_title(String.t()) :: String.t()
  def section_title("assistant"), do: "Assistant context (the tenant's own texts)"
  def section_title("assistant_switches"), do: "Assistant context (items turned off)"
  def section_title("assistant_guides"), do: "Assistant migration guides (the tenant's own)"
  def section_title("assistant_plugin_notes"), do: "Assistant notes per plugin"

  def section_title(section),
    do: section |> String.replace("_", " ") |> String.capitalize()
end
