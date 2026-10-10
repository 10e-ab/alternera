defmodule ReactiveProxyWeb.Components.ExecutionModeBadge do
  @moduledoc """
  Which engine matched an execution: compiled or interpreted.

  Pipeline executions and test executions each had their own copy of this badge,
  and the copies had already drifted — same icons and wording, different
  dark-mode shades. They render side by side in the monitor's exchange detail,
  so drift is visible. One component, one look; the only thing that varies is
  whether the tooltip says "pipeline" or "test".

  Green = compiled, blue = interpreted, matching the monitor's Pipelines badge.
  """

  use Phoenix.Component

  @doc """
  Renders the badge, or a dash for executions recorded before the mode was
  captured — a real state, not missing data, so it is shown rather than
  guessed at.
  """
  attr :mode, :atom, default: nil
  attr :version, :integer, default: nil

  attr :subject, :string,
    default: "pipeline",
    doc: ~s(what was matched — "pipeline" or "test" — used in the tooltip)

  def execution_mode_badge(assigns) do
    ~H"""
    <span
      :if={@mode}
      class={[
        "inline-flex items-center gap-1 px-2 py-1 text-xs font-medium rounded-full",
        @mode == :compiled &&
          "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-300",
        @mode == :interpreted &&
          "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-300"
      ]}
      title={
        if @mode == :compiled,
          do: "Matched by the tenant's compiled #{@subject} module",
          else: "Matched by the interpreted matcher"
      }
    >
      <%!-- Two literal spans rather than one <.icon> with a computed name: the
           badge renders inside the executions tables' stream rows, where a
           static class is shared across the diff and a dynamic one is sent
           with every row. --%>
      <span :if={@mode == :compiled} class="hero-bolt w-3 h-3" />
      <span :if={@mode != :compiled} class="hero-cog-8-tooth w-3 h-3" />
      {@mode |> to_string() |> String.capitalize()}
      <span :if={@version} class="font-normal">
        &nbsp;v{@version}
      </span>
    </span>
    <span
      :if={!@mode}
      class="text-xs text-gray-500 dark:text-gray-300"
      title="Recorded before the mode was captured"
    >
      -
    </span>
    """
  end
end
