defmodule AlterneraWeb.TenantShow.SettingsFind do
  @moduledoc """
  The line over every page of the tenant page: the **Find a setting** box,
  and on a page of settings the choice between all of them, those not at
  their default and the unsaved ones; and the results that stand in the
  page's place while something is typed. `TenantShow.SettingsIndex` has the
  settings and does the searching; `TenantShowLive` answers the events.
  """

  use AlterneraWeb, :html

  attr :query, :string, required: true
  attr :tenant_name, :string, required: true
  attr :found, :integer, default: nil, doc: "how many settings match, while something is typed"
  attr :total, :integer, default: nil
  attr :filter?, :boolean, required: true, doc: "whether the page has settings to show a part of"
  attr :show, :atom, required: true, values: [:all, :not_default, :unsaved]
  attr :not_default, :integer, default: 0
  attr :unsaved, :integer, default: 0

  def find_bar(assigns) do
    ~H"""
    <div
      id="settings-find"
      class="alternera-card alternera-toolbar sticky top-[calc(var(--alternera-page-bar)+0.5rem)] z-30"
    >
      <div class="alternera-toolbar-row">
        <form
          id="settings-find-form"
          role="search"
          phx-change="find_setting"
          phx-submit="open_first_setting"
          class="relative min-w-[14rem] flex-1 sm:max-w-md"
        >
          <label for="settings-find-input" class="sr-only">Find a setting in {@tenant_name}</label>
          <.icon
            name="hero-magnifying-glass"
            class="pointer-events-none absolute left-2.5 top-1/2 h-4 w-4 -translate-y-1/2 text-gray-500 dark:text-gray-400"
          />
          <input
            type="search"
            id="settings-find-input"
            name="q"
            value={@query}
            placeholder={"Find a setting in #{@tenant_name}"}
            autocomplete="off"
            spellcheck="false"
            phx-debounce="150"
            class="alternera-input-sm w-full pl-8"
          />
        </form>
        <span
          id="settings-find-count"
          role="status"
          class="whitespace-nowrap text-xs text-gray-600 dark:text-gray-300"
        >
          {@found && "#{@found} of #{@total} settings"}
        </span>
        <div
          :if={@filter? and is_nil(@found)}
          id="settings-show"
          role="group"
          aria-label="Settings shown on this page"
          class="alternera-segmented ml-auto"
        >
          <button
            :for={
              {value, label} <- [
                all: "All",
                not_default: "Not default (#{@not_default})",
                unsaved: "Unsaved (#{@unsaved})"
              ]
            }
            type="button"
            id={"settings-show-#{value}"}
            phx-click="show_settings"
            phx-value-show={value}
            aria-pressed={to_string(@show == value)}
            class="alternera-segment px-3"
          >
            {label}
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :query, :string, required: true
  attr :groups, :list, required: true, doc: "`SettingsIndex.search/2`'s"
  attr :edited, :any, required: true, doc: "the open page's unsaved fields"

  def find_results(assigns) do
    ~H"""
    <div id="settings-results" class="space-y-6">
      <div :if={@groups == []} id="settings-results-empty" class="alternera-card p-6 text-sm">
        <p class="font-medium text-gray-900 dark:text-white">No setting matches “{@query}”.</p>
        <p class="mt-1 text-gray-600 dark:text-gray-300">
          Try fewer or other words: a setting is found by its name, its page and what it does.
        </p>
      </div>
      <section
        :for={{tab, group, label, entries} <- @groups}
        aria-labelledby={"settings-results-#{tab}"}
      >
        <h2
          id={"settings-results-#{tab}"}
          class="mb-2 text-sm font-semibold text-gray-900 dark:text-white"
        >
          {group} › {label}
        </h2>
        <div class="alternera-card alternera-card-rows overflow-hidden">
          <button
            :for={entry <- entries}
            type="button"
            id={"setting-result-" <> String.replace(entry.id, ~r/[^a-zA-Z0-9_-]/, "-")}
            phx-click="open_setting"
            phx-value-id={entry.id}
            class="flex w-full flex-wrap items-baseline gap-x-4 gap-y-1 px-4 py-2.5 text-left hover:bg-gray-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-blue-500 dark:hover:bg-gray-700/50"
          >
            <span class="min-w-0 flex-1 basis-64">
              <span class="text-sm font-medium text-gray-900 dark:text-white">{entry.label}</span>
              <span
                :if={entry.card_title && entry.card_title != entry.label}
                class="ml-2 text-xs text-gray-600 dark:text-gray-300"
              >
                {entry.card_title}
              </span>
              <span :if={entry.note} class="block text-xs text-gray-600 dark:text-gray-300">
                {entry.note}
              </span>
            </span>
            <span
              :if={entry.field && entry.field in @edited}
              class="alternera-pill alternera-pill-round alternera-pill-blue"
            >
              edited, not saved
            </span>
            <span
              :if={entry.not_default?}
              class="alternera-pill alternera-pill-round alternera-pill-gray"
            >
              not default
            </span>
            <span
              :if={entry.value}
              class="max-w-full truncate text-sm text-gray-700 sm:max-w-[24rem] dark:text-gray-200"
              title={entry.value}
            >
              {entry.value}
            </span>
          </button>
        </div>
      </section>
    </div>
    """
  end
end
