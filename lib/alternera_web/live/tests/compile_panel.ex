defmodule AlterneraWeb.Tests.CompilePanel do
  @moduledoc """
  The compiled mock and spy versions on the Tests page: `summary/1`, what is
  active in one line on the toolbar's button, and `panel/1`, the controls
  that button opens in place.

  They are drawn in the Tests list's toolbar, a LiveComponent's, but belong
  to `AlterneraWeb.TestsLive`: their events carry no `phx-target`, so they go
  to it, and `compile` is the map of its assigns they read.
  """
  use AlterneraWeb, :html

  alias Alternera.Matching
  alias Alternera.Pipelines.Calculations.NeedsRecompile
  alias AlterneraWeb.TestsLive

  attr :compile, :map, required: true

  def summary(assigns) do
    ~H"""
    <.icon name="hero-cpu-chip" class="h-3.5 w-3.5" />
    <span>
      Mocks <b class="font-semibold">{version(@compile.active_versions.mock)}</b>
      · Spies <b class="font-semibold">{version(@compile.active_versions.spy)}</b>
    </span>
    <span
      :if={note = note(@compile)}
      id="tests-compile-note"
      class={["alternera-pill alternera-pill-round", elem(note, 0)]}
    >
      {elem(note, 1)}
    </span>
    """
  end

  defp version(nil), do: "interpreted"
  defp version(number), do: "version #{number}"

  # The one thing about the versions that must not wait for the panel.
  defp note(%{compiling: true}), do: {"alternera-pill-yellow", "Compiling"}
  defp note(%{licensed: false}), do: {"alternera-pill-amber", "Not licensed"}
  defp note(%{status: %{status: "failed"}}), do: {"alternera-pill-orange", "Last compile failed"}

  defp note(%{status: status}),
    do: if(need_recompile?(status), do: {"alternera-pill-orange", "Recompile needed"})

  attr :compile, :map, required: true

  def panel(assigns) do
    ~H"""
    <div
      id="tests-compile-panel"
      data-palette-section="Actions"
      data-licensed={to_string(@compile.licensed)}
      class="hidden py-3"
    >
      <div class="flex flex-col gap-2">
        <p
          :if={!@compile.licensed}
          id="compiled-tests-lapsed-notice"
          class="text-sm text-amber-800 dark:text-amber-200"
        >
          <.icon name="hero-exclamation-triangle" class="h-4 w-4 mr-1 inline" />
          Licensing no longer covers compiled mocks and spies. An active version keeps serving until you switch it to None (Interpreted).
        </p>
        <%!-- One row per test type: Compile button + version selector + controls --%>
        <%!-- Without the licence a row shows only while its type has an active
              version, the one thing left to switch off. --%>
        <.compile_type_row
          :if={@compile.licensed or @compile.active_versions.mock}
          type={:mock}
          compiling={@compile.compiling}
          available_versions={@compile.available_versions.mock}
          active_version={@compile.active_versions.mock}
          selected_version={@compile.selected_versions.mock}
          version_names={@compile.version_names.mock}
          licensed={@compile.licensed}
          writable={@compile.writable}
          source_download={@compile.source_download}
        />
        <.compile_type_row
          :if={@compile.licensed or @compile.active_versions.spy}
          type={:spy}
          compiling={@compile.compiling}
          available_versions={@compile.available_versions.spy}
          active_version={@compile.active_versions.spy}
          selected_version={@compile.selected_versions.spy}
          version_names={@compile.version_names.spy}
          licensed={@compile.licensed}
          writable={@compile.writable}
          source_download={@compile.source_download}
        />

        <%!-- Shared status line --%>
        <div
          :if={
            @compile.compiling or
              (@compile.status &&
                 (@compile.status.status == "failed" || @compile.status.compiled_at ||
                    need_recompile?(@compile.status)))
          }
          class="flex flex-wrap items-center gap-2"
        >
          <%= if @compile.compiling do %>
            <span class="alternera-pill alternera-pill-round alternera-pill-yellow">
              <svg
                class="animate-pulse -ml-0.5 mr-1 h-2 w-2"
                fill="currentColor"
                viewBox="0 0 8 8"
              >
                <circle cx="4" cy="4" r="3" />
              </svg>
              Compiling
            </span>
          <% end %>
          <%= if @compile.status && @compile.status.status == "failed" do %>
            <span class="alternera-pill alternera-pill-round alternera-pill-red">
              <svg class="-ml-0.5 mr-1 h-2 w-2" fill="currentColor" viewBox="0 0 8 8">
                <circle cx="4" cy="4" r="3" />
              </svg>
              Last compile failed
            </span>
          <% end %>
          <%!-- An active mock or spy version compiled under other matching
                semantics: TestsRuntime refuses it and matches interpreted. --%>
          <%= if !@compile.compiling && need_recompile?(@compile.status) do %>
            <span
              id="tests-recompile-needed"
              class="alternera-pill alternera-pill-round alternera-pill-orange"
              title={
                "Compiled under matching semantics v#{@compile.status.semantics_version || "?"}; " <>
                  "the proxy now runs v#{Matching.semantics_version()}. Interpreted until recompiled."
              }
            >
              <.icon name="hero-arrow-path" class="h-3 w-3 mr-1" /> Recompile needed
            </span>
          <% end %>
          <%= if @compile.status && @compile.status.compiled_at do %>
            <span class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap">
              Last compiled: {TestsLive.format_relative_time(@compile.status.compiled_at)}
            </span>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  # The status line's "Recompile needed": an active mock or spy version was
  # compiled under other matching semantics (see NeedsRecompile).
  defp need_recompile?(nil), do: false

  defp need_recompile?(status),
    do: NeedsRecompile.needs_recompile?(status.active_versions, status.semantics_version)

  defp version_option_label(version, version_names, active_version) do
    info = Map.get(version_names, version) || %{}

    label =
      case Map.get(info, :name) do
        nil -> "Version #{version}"
        name -> "Version #{version} — #{name}"
      end

    label = if Map.get(info, :static?), do: label <> " (static)", else: label

    if active_version == version, do: label <> " ✓", else: label
  end

  # One compile-panel row: Compile button + version selector + per-version
  # controls for a single test type. The panel renders one row for :mock and
  # one for :spy; fixed widths on the button and label keep the two rows'
  # dropdowns vertically aligned.
  attr :type, :atom, required: true, values: [:mock, :spy]
  attr :compiling, :boolean, required: true
  attr :available_versions, :list, required: true
  attr :active_version, :any, required: true
  attr :selected_version, :any, required: true
  attr :version_names, :map, required: true

  attr :licensed, :boolean,
    default: true,
    doc: """
    false renders the lapsed mode: no Compile, Source or Delete button, and
    only None (Interpreted) can be applied.
    """

  attr :writable, :boolean,
    default: false,
    doc: """
    whether the viewer holds a test-writing role; without it the row shows
    the versions and nothing that changes them
    """

  attr :source_download, :boolean,
    default: false,
    doc: """
    whether the viewer may download a version's source, which holds the
    stored values of the tests compiled into it
    """

  defp compile_type_row(assigns) do
    {label, compile_event, button_id} =
      case assigns.type do
        :mock -> {"Mocks", "compile_mocks", "compile-mocks-button"}
        :spy -> {"Spies", "compile_spies", "compile-spies-button"}
      end

    assigns =
      assigns
      |> assign(:type_str, to_string(assigns.type))
      |> assign(:label, label)
      |> assign(:compile_event, compile_event)
      |> assign(:button_id, button_id)

    ~H"""
    <div id={"compile-row-#{@type_str}"} class="flex flex-wrap items-center gap-3">
      <button
        :if={@licensed and @writable}
        id={@button_id}
        phx-click={@compile_event}
        data-palette-action
        disabled={@compiling}
        class={[
          "inline-flex items-center justify-center gap-2 w-40 px-3 py-2 text-sm font-medium rounded-md shadow-sm transition-colors shrink-0",
          if(@compiling,
            do: "bg-gray-300 dark:bg-gray-600 text-gray-500 dark:text-gray-300 cursor-wait",
            else: "bg-green-700 hover:bg-green-800 text-white"
          )
        ]}
      >
        <%= if @compiling do %>
          <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" /> Compiling...
        <% else %>
          <.icon name="hero-cpu-chip" class="w-4 h-4" /> Compile {@label}
        <% end %>
      </button>

      <form
        phx-change="select_version"
        id={"version-selector-form-#{@type_str}"}
        class="flex flex-wrap items-center gap-2"
      >
        <input type="hidden" name="type" value={@type_str} />
        <label
          for={"version-select-#{@type_str}"}
          class="w-24 text-sm text-gray-600 dark:text-gray-300"
        >
          {if @type == :spy, do: "Spy version", else: "Mock version"}
        </label>
        <select
          name="version"
          id={"version-select-#{@type_str}"}
          aria-label={"Select #{@type_str} version"}
          disabled={@compiling}
          class="alternera-input block w-48 text-sm"
        >
          <option value="" selected={@selected_version == nil}>None (Interpreted)</option>
          <%= for version <- @available_versions do %>
            <option value={to_string(version)} selected={@selected_version == version}>
              {version_option_label(version, @version_names, @active_version)}
            </option>
          <% end %>
        </select>

        <%!-- Activate Button (when selected differs from active). Without the
              licence only None can be applied. --%>
        <%= if @writable and @selected_version != @active_version and
              (@licensed or is_nil(@selected_version)) do %>
          <button
            type="button"
            id={"activate-version-#{@type_str}"}
            phx-click="set_active_version"
            data-palette-action
            phx-value-version={if @selected_version, do: to_string(@selected_version), else: ""}
            phx-value-type={@type_str}
            class="inline-flex items-center px-3 py-2 border border-green-300 dark:border-green-600 text-sm leading-4 font-medium rounded-md text-green-700 dark:text-green-300 bg-white dark:bg-gray-700 hover:bg-green-50 dark:hover:bg-green-900/20 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-green-500"
            title={
              if @selected_version,
                do: "Activate #{@type_str} Version #{@selected_version}",
                else: "Switch #{@type_str}s to Interpreted Mode"
            }
          >
            <.icon name="hero-check" class="h-4 w-4 mr-1" /> Activate
          </button>
        <% end %>

        <%!-- Download Source Button --%>
        <%= if @licensed && @selected_version && @source_download do %>
          <button
            type="button"
            id={"download-source-#{@type_str}"}
            phx-click="download_source"
            phx-value-version={@selected_version}
            phx-value-type={@type_str}
            class="alternera-btn alternera-btn-secondary"
            title={"Download source code for #{@type_str} Version #{@selected_version}"}
          >
            <.icon name="hero-arrow-down-tray" class="h-4 w-4 mr-1" /> Source
          </button>
        <% end %>

        <%!-- Delete Version Button --%>
        <%= if @writable && @licensed && @selected_version do %>
          <button
            type="button"
            id={"delete-version-#{@type_str}"}
            phx-click="delete_version"
            phx-value-version={@selected_version}
            phx-value-type={@type_str}
            data-confirm={"Are you sure you want to delete #{@type_str} Version #{@selected_version}? This cannot be undone."}
            class="alternera-btn alternera-btn-danger-outline px-2"
            title={"Delete #{@type_str} Version #{@selected_version}"}
          >
            <.icon name="hero-trash" class="h-4 w-4" />
          </button>
        <% end %>
      </form>

      <%!-- Per-type status --%>
      <%= cond do %>
        <% @selected_version && @selected_version == @active_version -> %>
          <span
            class="alternera-pill alternera-pill-round alternera-pill-green"
            title={"This #{@type_str} version is currently active"}
          >
            <.icon name="hero-check-circle" class="h-3 w-3 mr-1" /> Active
          </span>
        <% @active_version -> %>
          <span class="text-xs text-gray-600 dark:text-gray-400">v{@active_version} active</span>
        <% true -> %>
          <span class="text-xs text-gray-600 dark:text-gray-400">Not compiled</span>
      <% end %>
    </div>
    """
  end
end
