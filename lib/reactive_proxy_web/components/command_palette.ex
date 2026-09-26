defmodule ReactiveProxyWeb.Components.CommandPalette do
  @moduledoc """
  Command palette (Cmd+K).

  Renders a client-side-only panel for fuzzy-searching and jumping to any
  interactive element on the current page. Items are grouped by page region
  via data-palette-section attributes on ancestor elements.
  """
  use Phoenix.Component
  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  def command_palette(assigns) do
    ~H"""
    <div
      id="command-palette"
      phx-hook="CommandPalette"
      x-data="commandPalette"
      x-on:keydown.window="handleKey($event)"
    >
      <%!-- Backdrop --%>
      <div
        phx-update="ignore"
        id="palette-backdrop"
        x-show="open"
        x-transition:enter="transition ease-out duration-200"
        x-transition:enter-start="opacity-0"
        x-transition:enter-end="opacity-100"
        x-transition:leave="transition ease-in duration-150"
        x-transition:leave-start="opacity-100"
        x-transition:leave-end="opacity-0"
        x-on:click="close()"
        style="display: none"
        class="fixed inset-0 bg-black/40 z-40"
      />

      <%!-- Panel — phx-update="ignore" so LiveView never resets Alpine's x-show style.
           The panel is fully static; no server-rendered dynamic parts live inside it. --%>
      <div
        id="palette-panel"
        phx-update="ignore"
        role="dialog"
        aria-modal="true"
        aria-label="Command palette"
        x-show="open"
        x-transition:enter="transition ease-out duration-200"
        x-transition:enter-start="opacity-0 scale-95 -translate-y-2"
        x-transition:enter-end="opacity-100 scale-100 translate-y-0"
        x-transition:leave="transition ease-in duration-150"
        x-transition:leave-start="opacity-100 scale-100 translate-y-0"
        x-transition:leave-end="opacity-0 scale-95 -translate-y-2"
        style="display: none; transform-origin: top center"
        class="fixed inset-x-0 top-24 z-50 mx-auto max-w-xl px-4"
      >
        <div class="bg-white dark:bg-gray-900 rounded-xl shadow-2xl ring-1 ring-black/10 dark:ring-white/10 overflow-hidden">
          <%!-- Search header — phx-update="ignore" so LiveView never resets Alpine's x-bind --%>
          <div
            id="palette-search-bar"
            phx-update="ignore"
            class="flex items-center gap-3 px-4 py-3 border-b border-gray-200 dark:border-gray-700"
          >
            <span class="flex-shrink-0">
              <.icon name="hero-magnifying-glass" class="w-5 h-5 text-gray-400" />
            </span>
            <span
              x-show="navFilterActive()"
              class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-blue-100 dark:bg-blue-900/40 text-blue-700 dark:text-blue-300 flex-shrink-0"
            >
              Navigation
            </span>
            <span
              x-show="actionsFilterActive()"
              class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-violet-100 dark:bg-violet-900/40 text-violet-700 dark:text-violet-300 flex-shrink-0"
            >
              Actions
            </span>
            <span
              x-show="filtersFilterActive()"
              class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-amber-100 dark:bg-amber-900/40 text-amber-700 dark:text-amber-300 flex-shrink-0"
            >
              Filters
            </span>
            <span
              x-show="rowsFilterActive()"
              class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-emerald-100 dark:bg-emerald-900/40 text-emerald-700 dark:text-emerald-300 flex-shrink-0"
            >
              Table
            </span>
            <input
              x-ref="search"
              x-model="query"
              x-on:keydown.enter.prevent.stop="executeActive()"
              x-on:keydown.arrow-up.prevent.stop="moveUp()"
              x-on:keydown.arrow-down.prevent.stop="moveDown()"
              x-on:keydown.escape.prevent.stop="close()"
              type="text"
              placeholder="Search commands..."
              autocomplete="off"
              class="flex-1 bg-transparent text-gray-900 dark:text-white placeholder-gray-400 text-sm outline-none"
            />
            <kbd class="hidden sm:inline-flex items-center px-1.5 py-0.5 text-xs font-mono bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-700">
              esc
            </kbd>
          </div>

          <%!-- Items list — entirely client-side --%>
          <div id="palette-commands-list" class="max-h-96 overflow-y-auto py-2">
            <p
              x-show="visibleCount() === 0"
              class="px-4 py-8 text-center text-sm text-gray-600 dark:text-gray-300"
            >
              No matching items
            </p>

            <template x-for="group in getSections()">
              <div>
                <div
                  x-show="group.name"
                  class="flex items-center justify-between px-4 pt-3 pb-1"
                >
                  <span
                    x-text="group.name"
                    class="text-xs font-semibold text-gray-600 dark:text-gray-300 uppercase tracking-wider"
                  ></span>
                  <kbd
                    x-show="group.shortcut"
                    x-text="group.shortcut"
                    class="hidden sm:inline-flex items-center px-1.5 py-0.5 text-[10px] font-mono bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-700 whitespace-nowrap"
                  ></kbd>
                </div>
                <template x-for="item in group.items">
                  <div
                    data-cmd
                    x-bind:data-label="item.label.toLowerCase()"
                    x-bind:class="isActive(item) ? 'bg-blue-50 dark:bg-blue-900/30' : ''"
                    class="group relative mx-2 rounded-lg"
                  >
                    <button
                      type="button"
                      x-on:click.stop="selectItem(item)"
                      class="flex items-center gap-3 px-3 py-2 text-sm text-gray-700 dark:text-gray-200 w-full rounded-lg text-left hover:bg-gray-50 dark:hover:bg-gray-800/50"
                    >
                      <%!-- Icon extracted from element (links/buttons with hero icons) --%>
                      <span
                        x-show="item.iconClass"
                        x-bind:class="(item.iconClass || '') + ' w-4 h-4 flex-shrink-0'"
                        aria-hidden="true"
                      ></span>
                      <%!-- Pencil icon for input fields --%>
                      <svg
                        x-show="!item.iconClass && item.kind === 'field'"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke-width="1.5"
                        stroke="currentColor"
                        class="w-4 h-4 text-gray-400 flex-shrink-0"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          d="M16.862 4.487l1.687-1.688a1.875 1.875 0 112.652 2.652L10.582 16.07a4.5 4.5 0 01-1.897 1.13L6 18l.8-2.685a4.5 4.5 0 011.13-1.897l8.932-8.931zm0 0L19.5 7.125M18 14v4.75A2.25 2.25 0 0115.75 21H5.25A2.25 2.25 0 013 18.75V8.25A2.25 2.25 0 015.25 6H10"
                        />
                      </svg>
                      <%!-- Cursor icon for buttons --%>
                      <svg
                        x-show="!item.iconClass && item.kind === 'button'"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke-width="1.5"
                        stroke="currentColor"
                        class="w-4 h-4 text-gray-400 flex-shrink-0"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          d="M15.042 21.672 13.684 16.6m0 0-2.51 2.225.569-9.47 5.227 7.917-3.286-.672zm-7.518-.267A8.25 8.25 0 1 1 20.25 10.5M8.288 14.212A5.25 5.25 0 1 1 17.25 10.5"
                        />
                      </svg>
                      <%!-- Checkbox icon --%>
                      <svg
                        x-show="item.kind === 'checkbox'"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke-width="1.5"
                        stroke="currentColor"
                        class="w-4 h-4 text-gray-400 flex-shrink-0"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          d="M9 12.75 11.25 15 15 9.75M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0z"
                        />
                      </svg>
                      <%!-- Link icon --%>
                      <svg
                        x-show="!item.iconClass && item.kind === 'link'"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke-width="1.5"
                        stroke="currentColor"
                        class="w-4 h-4 text-gray-400 flex-shrink-0"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          d="M13.19 8.688a4.5 4.5 0 0 1 1.242 7.244l-4.5 4.5a4.5 4.5 0 0 1-6.364-6.364l1.757-1.757m13.35-.622 1.757-1.757a4.5 4.5 0 0 0-6.364-6.364l-4.5 4.5a4.5 4.5 0 0 0 1.242 7.244"
                        />
                      </svg>
                      <%!-- Expand icon, a right arrow: a closed row or disclosure --%>
                      <svg
                        x-show="item.kind === 'expand'"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke-width="1.5"
                        stroke="currentColor"
                        class="w-4 h-4 text-gray-400 flex-shrink-0"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          d="M8.25 4.5l7.5 7.5-7.5 7.5"
                        />
                      </svg>
                      <%!-- Collapse icon, a down arrow: an open row or disclosure --%>
                      <svg
                        x-show="item.kind === 'collapse'"
                        xmlns="http://www.w3.org/2000/svg"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke-width="1.5"
                        stroke="currentColor"
                        class="w-4 h-4 text-gray-400 flex-shrink-0"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          d="M19.5 8.25l-7.5 7.5-7.5-7.5"
                        />
                      </svg>
                      <span x-text="item.label" class="flex-1 truncate"></span>
                      <kbd
                        x-show="item.shortcut"
                        x-text="item.shortcut"
                        class="hidden sm:inline-flex items-center px-1.5 py-0.5 text-[10px] font-mono bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-700 whitespace-nowrap flex-shrink-0"
                      ></kbd>
                      <span
                        x-show="!item.shortcut"
                        x-text="item.inputType"
                        class="text-xs text-gray-600 dark:text-gray-300 font-mono flex-shrink-0"
                      ></span>
                    </button>
                  </div>
                </template>
              </div>
            </template>
          </div>

          <%!-- Footer --%>
          <div class="flex flex-nowrap items-center gap-2 px-4 py-2 border-t border-gray-200 dark:border-gray-700 text-xs text-gray-600 dark:text-gray-300 overflow-hidden">
            <span class="flex items-center gap-1 shrink-0">
              <kbd class="inline-flex px-1 py-0.5 font-mono bg-white dark:bg-gray-700 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-600 text-[10px]">
                ↑↓
              </kbd>
              <span class="hidden sm:inline">navigate</span>
            </span>
            <span class="flex items-center gap-1 shrink-0">
              <kbd class="inline-flex px-1 py-0.5 font-mono bg-white dark:bg-gray-700 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-600 text-[10px]">
                ↵
              </kbd>
              <span class="hidden sm:inline">select</span>
            </span>
            <span class="flex items-center gap-1 shrink-0">
              <kbd class="inline-flex px-1 py-0.5 font-mono bg-white dark:bg-gray-700 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-600 text-[10px]">
                /
              </kbd>
              <span class="hidden sm:inline">go to</span>
            </span>
            <span class="flex items-center gap-1 shrink-0">
              <kbd class="inline-flex px-1 py-0.5 font-mono bg-white dark:bg-gray-700 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-600 text-[10px]">
                tab
              </kbd>
              <span class="hidden sm:inline">actions</span>
            </span>
            <span class="flex items-center gap-1 shrink-0">
              <kbd class="inline-flex px-1 py-0.5 font-mono bg-white dark:bg-gray-700 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-600 text-[10px]">
                ,
              </kbd>
              <span class="hidden sm:inline">filters</span>
            </span>
            <span class="flex items-center gap-1 shrink-0">
              <kbd class="inline-flex px-1 py-0.5 font-mono bg-white dark:bg-gray-700 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-600 text-[10px]">
                .
              </kbd>
              <span class="hidden sm:inline">table</span>
            </span>
            <span class="ml-auto hidden sm:flex items-center gap-1 text-gray-600 dark:text-gray-300 shrink-0">
              <kbd class="inline-flex px-1 py-0.5 font-mono bg-white dark:bg-gray-700 text-gray-600 dark:text-gray-300 rounded border border-gray-200 dark:border-gray-600 text-[10px]">
                <span x-text="isMac ? '⌘ K' : 'Ctrl K'">⌘ K</span>
              </kbd>
              toggle
            </span>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
