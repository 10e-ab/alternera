defmodule AlterneraWeb.Components.VersionList do
  @moduledoc """
  The column of versions a History shows, newest first: a click on one
  draws it, its box ticks it for comparing. The pipeline flow's
  (`PipelinesLive.FlowHistoryPanel`) and the test editor's
  (`TestsLive.Editor.History`). Each holds its own state and handles the
  two events, which carry `revision`; a version without one (saved before
  revisions were kept) can be neither drawn nor ticked. A version may carry
  its own `title` and `detail` in place of its number, date and fields: the
  request's draft on top of the pipeline's versions, whose `revision` is
  `:draft`.
  """

  use AlterneraWeb, :html

  alias AlterneraWeb.PipelinesLive.LastMatch

  attr :id, :string, required: true, doc: "what the list's DOM ids start with"
  attr :versions, :list, required: true, doc: "maps of `id`, `revision`, `action`, `at`, `fields`"
  attr :drawn, :any, required: true, doc: "the revision shown"
  attr :current, :any, required: true, doc: "the revision saved now"
  attr :compare, :list, required: true, doc: "the revisions ticked"
  attr :pick_event, :string, required: true
  attr :compare_event, :string, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true, doc: "whose timezone the times are in"
  attr :label, :string, required: true, doc: "what a revision's number follows"
  attr :hint, :string, required: true
  slot :footer, doc: "under the list: its pager"
  slot :note, doc: "a line under a version's date, given the version (`:let`)"

  def list(assigns) do
    ~H"""
    <aside
      id={"#{@id}-history-list"}
      class="alternera-flow-history-list"
      aria-label="Versions"
      data-palette-section="Versions"
    >
      <div class="border-b border-gray-200 px-3 py-2 dark:border-gray-700">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Versions</h2>
        <p class="text-xs text-gray-500 dark:text-gray-400">{@hint}</p>
      </div>
      <p :if={@versions == []} class="px-3 py-2 text-xs text-gray-500 dark:text-gray-400">
        No versions kept.
      </p>
      <ol class="min-h-0 flex-1 overflow-y-auto py-1">
        <li
          :for={version <- @versions}
          id={"#{@id}-history-v-#{version.id}"}
          data-revision={version.revision}
          aria-current={to_string(version.revision != nil and version.revision == @drawn)}
          class="alternera-flow-history-row"
        >
          <input
            :if={version.revision}
            type="checkbox"
            id={"#{@id}-history-compare-#{version.revision}"}
            checked={version.revision in @compare}
            phx-click={@compare_event}
            phx-value-revision={version.revision}
            phx-target={@target}
            aria-label={"Compare #{title(version, @label)}"}
            class="alternera-check mt-0.5"
          />
          <button
            type="button"
            id={"#{@id}-history-pick-#{version.revision || version.id}"}
            phx-click={@pick_event}
            phx-value-revision={version.revision}
            phx-target={@target}
            disabled={is_nil(version.revision)}
            title={if is_nil(version.revision), do: "Saved before revisions were kept: not drawn"}
            class="min-w-0 flex-1 text-left"
          >
            <span class="flex items-center gap-1.5">
              <span class="text-sm font-semibold tabular-nums text-gray-900 dark:text-white">
                {title(version, @label)}
              </span>
              <.alternera_badge :if={version.action} color={action_colour(version.action)}>
                {version.action}
              </.alternera_badge>
              <.alternera_badge :if={version.revision == @current} color="sky">
                current
              </.alternera_badge>
            </span>
            <span class="block text-xs tabular-nums text-gray-500 dark:text-gray-400">
              {format_at(version.at, @current_user)} · {version[:detail] ||
                fields_text(version.fields)}
            </span>
            {render_slot(@note, version)}
          </button>
        </li>
      </ol>
      {render_slot(@footer)}
    </aside>
    """
  end

  defp title(%{title: title}, _label), do: title
  defp title(%{revision: nil}, _label), do: "—"
  defp title(%{revision: revision}, label), do: "#{label} #{revision}"

  defp action_colour(:create), do: "green"
  defp action_colour(:destroy), do: "red"
  defp action_colour(_update), do: "blue"

  defp fields_text([]), do: "no field changed"
  defp fields_text([_one]), do: "1 field"
  defp fields_text(fields), do: "#{length(fields)} fields"

  defp format_at(nil, _user), do: ""
  defp format_at(at, user), do: LastMatch.absolute_time(at, user)
end
