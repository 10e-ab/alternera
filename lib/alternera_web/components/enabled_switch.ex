defmodule AlterneraWeb.Components.EnabledSwitch do
  @moduledoc """
  The Enabled switch an editor shows in its heading, beside the title: in
  view, and no row of its own in the fields below.

  It posts a checkbox field the way `<.input type="checkbox">` does, a
  hidden `"false"` and a checkbox `"true"`, so an unchecked switch still
  posts the field. The track, knob and word follow the checkbox in CSS
  (`:checked ~`, the `alternera-switch` classes), so a click shows at once; off,
  the word is an amber badge saying what that means.

  `switch_button/1` is the same switch as a button: a click is an
  immediate action, an event, not a form field.

  A heading usually sits outside the fieldset that disables an editor for
  a reader, so the switch takes `read_only` itself; one outside the form
  joins it through `form`.

  `heading_class/0` gives the row it sits in an amber bottom edge while the
  switch is off, from the checkbox's state in CSS (`has-[…]`).
  """
  use Phoenix.Component
  import AlterneraWeb.Components.Icon, only: [icon: 1]

  @doc """
  An Enabled switch.

  ## Examples

      <.enabled_switch id="pipeline_enabled" name="pipeline[enabled]" checked={true} />

  A switch for another on/off field takes its label as the inner block,
  shown in place of the Enabled word and the Disabled badge:

      <.enabled_switch id="test_answer_over_pipeline" name="test[answer_over_pipeline]" checked={false}>
        Also answer requests a pipeline answers itself
      </.enabled_switch>
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :read_only, :boolean, default: false
  attr :form, :string, default: nil, doc: "the form's id, for a switch outside it"
  attr :off_note, :string, default: "matches no traffic", doc: "what being off means"
  attr :rest, :global

  slot :inner_block,
    doc:
      "a label of its own, shown on and off, in place of the Enabled word and the Disabled badge"

  def enabled_switch(assigns) do
    ~H"""
    <label
      for={@id}
      class={[
        "relative inline-flex flex-shrink-0 items-center gap-1.5 text-xs font-medium",
        if(@read_only, do: "cursor-default", else: "cursor-pointer")
      ]}
      {@rest}
    >
      <input type="hidden" name={@name} value="false" form={@form} disabled={@read_only} />
      <input
        type="checkbox"
        role="switch"
        id={@id}
        name={@name}
        value="true"
        checked={@checked}
        form={@form}
        disabled={@read_only}
        data-palette-label={@inner_block == [] && "Enabled"}
        class="peer sr-only"
      />
      <%!-- The knob is the track's sibling, not its child: `.alternera-switch` and
           `.alternera-switch-knob` follow the checkbox with `:checked ~`, which
           reaches only its siblings. It sits over the track's left end
           because the sr-only checkbox takes no room. --%>
      <span class="alternera-switch" />
      <span class="alternera-switch-knob" />
      <span :if={@inner_block != []} class="text-gray-700 dark:text-gray-300">
        {render_slot(@inner_block)}
      </span>
      <span
        :if={@inner_block == []}
        class="hidden text-gray-700 peer-checked:inline dark:text-gray-300"
      >
        Enabled
      </span>
      <span
        :if={@inner_block == []}
        id={"#{@id}-off"}
        class="alternera-pill alternera-pill-round alternera-pill-amber gap-1 peer-checked:hidden"
      >
        <.icon name="hero-exclamation-triangle" class="h-3.5 w-3.5" /> Disabled · {@off_note}
      </span>
    </label>
    """
  end

  @doc """
  A switch that is a button with the switch role, not a checkbox: a click
  sends `phx-click` (with its `phx-value-*` and `phx-target` through
  `rest`) and the server's answer flips `checked`. For a switch inside a
  form whose change event a checkbox would also fire. Give it an
  `aria-label` saying what it switches.

  ## Examples

      <.switch_button id="step-enabled" checked={@enabled?} aria-label="Step enabled"
        phx-click="toggle_step_enabled" />
  """
  attr :id, :string, required: true
  attr :checked, :boolean, required: true
  attr :class, :any, default: nil

  attr :palette_label, :string,
    default: nil,
    doc:
      "what the command palette offers it as: the action a click takes (\"Disable pipeline: X\"), where `aria-label` names the setting"

  attr :rest, :global, include: ~w(disabled)

  # Without a `class` the class list is a template static: a switch in a
  # LiveView stream row (the pipelines and tests tables) is then not
  # re-sent its classes for every row, as the `<.icon>` carve-out in
  # CLAUDE.md explains. A disabled switch is dimmed and keeps the arrow.
  def switch_button(%{class: nil} = assigns) do
    ~H"""
    <button
      type="button"
      role="switch"
      id={@id}
      aria-checked={to_string(@checked)}
      data-palette-label={@palette_label}
      class="relative inline-flex items-center rounded-full focus:outline-none disabled:opacity-60 disabled:cursor-default"
      {@rest}
    >
      <span class="alternera-switch" />
      <span class="alternera-switch-knob" />
    </button>
    """
  end

  def switch_button(assigns) do
    ~H"""
    <button
      type="button"
      role="switch"
      id={@id}
      aria-checked={to_string(@checked)}
      data-palette-label={@palette_label}
      class={[
        "relative inline-flex items-center rounded-full focus:outline-none disabled:opacity-60 disabled:cursor-default",
        @class
      ]}
      {@rest}
    >
      <span class="alternera-switch" />
      <span class="alternera-switch-knob" />
    </button>
    """
  end

  @doc """
  Classes for the row holding the switch: a bottom edge that turns amber
  while it is off. The selector names the switch by role, so the row must
  hold no other input switch; Tailwind reads `_` in an arbitrary value as a
  space, so it cannot name the switch by an id like `pipeline_enabled`.
  """
  def heading_class,
    do: "border-b-2 border-transparent has-[input[role=switch]:not(:checked)]:border-amber-500"
end
