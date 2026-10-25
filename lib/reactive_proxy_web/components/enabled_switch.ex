defmodule ReactiveProxyWeb.Components.EnabledSwitch do
  @moduledoc """
  The Enabled switch an editor shows in its heading, beside the title: in
  view, and no row of its own in the fields below.

  It posts a checkbox field the way `<.input type="checkbox">` does, a
  hidden `"false"` and a checkbox `"true"`, so an unchecked switch still
  posts the field. The track, knob and word follow the checkbox in CSS
  (`:checked ~`, the `rp-switch` classes), so a click shows at once; off,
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
  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  @doc """
  An Enabled switch.

  ## Examples

      <.enabled_switch id="pipeline_enabled" name="pipeline[enabled]" checked={true} />
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :read_only, :boolean, default: false
  attr :form, :string, default: nil, doc: "the form's id, for a switch outside it"
  attr :rest, :global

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
        class="peer sr-only"
      />
      <%!-- The knob is the track's sibling, not its child: `.rp-switch` and
           `.rp-switch-knob` follow the checkbox with `:checked ~`, which
           reaches only its siblings. It sits over the track's left end
           because the sr-only checkbox takes no room. --%>
      <span class="rp-switch" />
      <span class="rp-switch-knob" />
      <span class="hidden text-gray-700 peer-checked:inline dark:text-gray-300">Enabled</span>
      <span
        id={"#{@id}-off"}
        class="inline-flex items-center gap-1 rounded-full bg-amber-100 px-2 py-0.5 font-medium text-amber-800 peer-checked:hidden dark:bg-amber-900/40 dark:text-amber-300"
      >
        <.icon name="hero-exclamation-triangle" class="h-3.5 w-3.5" /> Disabled · matches no traffic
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
  attr :rest, :global, include: ~w(disabled)

  def switch_button(assigns) do
    ~H"""
    <button
      type="button"
      role="switch"
      id={@id}
      aria-checked={to_string(@checked)}
      class={["relative inline-flex items-center rounded-full focus:outline-none", @class]}
      {@rest}
    >
      <span class="rp-switch" />
      <span class="rp-switch-knob" />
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
