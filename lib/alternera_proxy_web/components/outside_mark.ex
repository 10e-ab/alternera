defmodule AlterneraProxyWeb.Components.OutsideMark do
  @moduledoc """
  The `!` beside a reduction count that leaves work out: part of the steps'
  work ran outside the BEAM's schedulers (a WebAssembly guest, a plugin
  host's call: `Plugin.Provisional.Reductions.add_outside/2`), which the
  BEAM's reduction counter does not see. The mark says the figure is
  incomplete; its title says how much ran outside and in what.

  `<.outside_mark title={…} />` renders it; `title/3` writes the title for
  a step, an execution or an exchange, and a load run's comes from the
  Observatory. Its class is a literal, so it can go in a
  LiveView stream row as it is (step rows are one).

  The look is `alternera-outside-mark` (`assets/css/app.css`): the glyph
  carries the meaning and its amber only adds to it, so it reads the same
  with red-green colour blindness.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Duration, only: [format_us: 1]

  attr :title, :string, required: true
  attr :id, :string, default: nil
  attr :rest, :global

  @doc "The `!` after a reduction count that leaves work outside the BEAM out."
  def outside_mark(assigns) do
    ~H"""
    <span id={@id} class="alternera-outside-mark" title={@title} data-outside-mark {@rest}>
      !<span class="sr-only"> (count incomplete)</span>
    </span>
    """
  end

  @doc """
  The mark's title: `scope` is `:step` (one step's count) or `:steps` (an
  execution's or an exchange's, the sum of its steps'), `us` the wall-clock
  microseconds that ran outside and `kinds` the names of what ran it.
  """
  @spec title(:step | :steps, integer() | nil, [String.t()] | nil) :: String.t()
  def title(:step, us, kinds) do
    "Not all of this step's work is in this count: #{format_us(us || 0)} of it ran " <>
      "outside the BEAM#{in_kinds(kinds)}, which reductions do not see."
  end

  def title(:steps, us, kinds) do
    "Incomplete: the steps spent #{format_us(us || 0)} outside the BEAM#{in_kinds(kinds)}, " <>
      "which reductions do not count. Compare such steps on time, not reductions."
  end

  @doc """
  The mark's title for a load run's reductions per request: `us`, the
  steps' wall-clock µs per request outside the BEAM, and `cpu_us`, the CPU
  µs per request of the node's child processes, when it was read.
  """
  @spec load_title(number(), number() | nil) :: String.t()
  def load_title(us, cpu_us) do
    "Incomplete: #{format_us(us)} per request ran outside the BEAM (WebAssembly steps, " <>
      "plugin hosts), which reductions do not count." <>
      if(is_number(cpu_us),
        do: " The node's child processes spent #{format_us(cpu_us)} of CPU per request.",
        else: ""
      )
  end

  defp in_kinds([_ | _] = kinds), do: " (#{Enum.join(kinds, ", ")})"
  defp in_kinds(_none), do: ""
end
