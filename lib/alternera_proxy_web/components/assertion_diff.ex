defmodule AlterneraProxyWeb.Components.AssertionDiff do
  @moduledoc """
  An assertion's expected value against the actual one, as lines of
  `DiffHelper.compute_diff/2`, and that diff with what settles it in a test's
  editor.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.CoreComponents, only: [icon: 1]

  alias AlterneraProxyWeb.DiffHelper

  attr :id, :string, default: nil
  attr :lines, :list, required: true, doc: "`DiffHelper.compute_diff/2`"
  attr :tall, :boolean, default: false, doc: "the page's subject, not a row's detail"

  def assertion_diff(assigns) do
    ~H"""
    <div id={@id} class="rounded-md border border-gray-200 dark:border-gray-600 overflow-hidden">
      <div class="px-3 py-1.5 bg-gray-100 dark:bg-gray-700 text-xs font-medium text-gray-600 dark:text-gray-300 flex items-center gap-1.5">
        <.icon name="hero-document-magnifying-glass" class="w-3.5 h-3.5" /> Diff
        <span class="text-red-500 ml-auto">− expected</span>
        <span class="text-blue-500 ml-1">+ actual</span>
      </div>
      <pre class={[
        "font-mono text-xs leading-5 overflow-y-auto",
        if(@tall, do: "max-h-[50vh]", else: "max-h-60")
      ]}><code><%= for {type, line} <- @lines do %><%= case type do %><% :removed -> %><span class="block bg-red-100 dark:bg-red-500/15 text-red-800 dark:text-red-300 px-3">- {line}</span><% :added -> %><span class="block bg-blue-100 dark:bg-blue-500/15 text-blue-800 dark:text-blue-300 px-3">+ {line}</span><% :equal -> %><span class="block text-gray-500 dark:text-gray-300 px-3">  {line}</span><% :separator -> %><span class="block bg-blue-50 dark:bg-blue-900/20 text-blue-400 dark:text-blue-500 px-3 text-center">{line}</span><% end %><% end %></code></pre>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :mismatch, :map, required: true, doc: "`AssertionSuggestions.mismatch/2`"
  attr :assertion_id, :string, required: true
  attr :read_only, :boolean, default: false
  attr :target, :any, required: true

  def assertion_mismatch(assigns) do
    ~H"""
    <div class="space-y-2">
      <.assertion_diff
        id={@id <> "-diff"}
        lines={DiffHelper.compute_diff(@mismatch.expected, @mismatch.actual)}
      />
      <div :if={not @read_only} class="flex flex-wrap gap-2">
        <button
          :for={{path, n} <- Enum.with_index(@mismatch.paths)}
          type="button"
          id={@id <> "-ignore-#{n}"}
          phx-click="ignore_run_field"
          phx-value-id={@assertion_id}
          phx-value-path={path}
          phx-target={@target}
          class="alternera-btn alternera-btn-outline alternera-btn-xs"
        >
          Ignore <span class="ml-1 font-mono">{path}</span>
        </button>
        <button
          type="button"
          id={@id <> "-accept"}
          phx-click="accept_run_value"
          phx-value-id={@assertion_id}
          phx-target={@target}
          class="alternera-btn alternera-btn-outline alternera-btn-xs"
        >
          Accept recorded value
        </button>
      </div>
    </div>
    """
  end
end
