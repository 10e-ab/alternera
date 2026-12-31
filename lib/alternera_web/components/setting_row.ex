defmodule AlterneraWeb.Components.SettingRow do
  @moduledoc """
  The pieces of an edit-in-place settings form: the tenant page's settings
  pages (`AlterneraWeb.TenantShow.SettingsTab`) and the personal
  Settings page. The bar that saves such a form is
  `AlterneraWeb.Components.SaveBar`.

  Every field is a `setting_row/1` (a labelled control), a `setting_check/1` (a
  checkbox with its label beside it) or a `chip_group/1` (toggle chips over
  real checkboxes, for a list of allowed values). Each is wrapped in an
  `alternera-setting` block that carries `data-changed` while its value
  differs from the stored one, which draws the blue left edge, and says
  "edited" beside the label. A field in `not_default` says "not default".

  Help is one short line under the control (`:help`). The longer
  explanation and any cost or warning callout go in `:more`, folded behind a
  **More** toggle that the browser opens and closes (`JS`), so a re-render
  keeps it as the user left it.

  A checkbox posts a hidden `"false"` before itself, and a chip group a
  hidden `""`, so the page's form always carries every field it shows: a
  box left unticked is a value, not a missing key.

  `changed` is whatever the form keeps of the fields that differ from what
  is stored (a `MapSet` or a list of field names); pass an empty one on a
  form that saves on change and has nothing pending.

  ## Example

      <.setting_row field="read_timeout_ms" changed={@changed} label="Read timeout (ms)"
                    for="read-timeout" default="30,000">
        <input type="number" id="read-timeout" name="form[read_timeout_ms]" class="alternera-input w-full" />
        <:help>Longest wait between two chunks of data.</:help>
        <:more>The longer explanation, or a `<.callout>` with a warning.</:more>
      </.setting_row>
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]

  alias Phoenix.LiveView.JS

  @doc "Whether any of `fields` (one name or a list) is in the page's changed set."
  @spec field_changed?(String.t() | [String.t()], MapSet.t() | [String.t()]) :: boolean()
  def field_changed?(fields, changed) when is_list(fields),
    do: Enum.any?(fields, &(&1 in changed))

  def field_changed?(field, changed), do: field in changed

  @doc """
  A labelled control: label (with the default beside it), the control, one
  short help line, and **More** for the rest. `field` is the form key (or keys) the control posts;
  `default` is shown beside the label ("default 64 KiB") when the code has one.
  """
  attr :field, :any, required: true, doc: "the form key, or a list of them"
  attr :changed, :any, required: true, doc: "the page's changed keys"

  attr :not_default, :any,
    default: [],
    doc: "the keys whose stored value is not the default, said beside the label"

  attr :id, :string, default: nil, doc: "the block's id"
  attr :label, :string, default: nil
  attr :for, :string, default: nil, doc: "the control's id, for the label"
  attr :default, :string, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true
  slot :help
  slot :more

  def setting_row(assigns) do
    assigns = assign(assigns, :more_id, more_id(assigns))

    ~H"""
    <div
      id={@id}
      class={["alternera-setting", !@label && "relative", @class]}
      data-setting={List.wrap(@field) |> Enum.join(" ")}
      data-changed={field_changed?(@field, @changed)}
      data-not-default={field_changed?(@field, @not_default)}
    >
      <div :if={@label} class="mb-1 flex flex-wrap items-baseline justify-between gap-x-2">
        <span class="flex flex-wrap items-baseline gap-x-2">
          <label for={@for} class="text-sm font-medium text-gray-700 dark:text-gray-300">
            {@label}
          </label>
          <.setting_mark field={@field} changed={@changed} not_default={@not_default} />
        </span>
        <span :if={@default} class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap">
          default {@default}
        </span>
      </div>
      <%!-- The control has its own label: the mark stands on its line, and
           takes no room when it appears. --%>
      <div :if={!@label} class="pointer-events-none absolute right-0 top-0">
        <.setting_mark field={@field} changed={@changed} not_default={@not_default} />
      </div>
      {render_slot(@inner_block)}
      <.help_line help={@help} more={@more} more_id={@more_id} label={@label} />
    </div>
    """
  end

  @doc """
  What a field is besides its value, in words: "edited" while it differs from
  what is stored, else "not default".
  """
  attr :field, :any, required: true
  attr :changed, :any, required: true
  attr :not_default, :any, default: []

  def setting_mark(assigns) do
    ~H"""
    <%= cond do %>
      <% field_changed?(@field, @changed) -> %>
        <span class="alternera-pill alternera-pill-round alternera-pill-blue -my-1">edited</span>
      <% field_changed?(@field, @not_default) -> %>
        <span class="alternera-pill alternera-pill-round alternera-pill-gray -my-1">not default</span>
      <% true -> %>
    <% end %>
    """
  end

  @doc """
  A checkbox with its label beside it. Posts `"true"` when ticked and a
  hidden `"false"` otherwise; a disabled box posts neither, so its stored
  value stays.
  """
  attr :field, :string, required: true
  attr :changed, :any, required: true

  attr :not_default, :any,
    default: [],
    doc: "the keys whose stored value is not the default, said beside the label"

  attr :form_data, :map, required: true
  attr :id, :string, default: nil, doc: "the checkbox's id"
  attr :label, :string, required: true
  attr :disabled, :boolean, default: false
  attr :checked, :boolean, default: nil, doc: "overrides the form value (a gated box)"
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(aria-describedby)
  slot :help
  slot :more

  def setting_check(assigns) do
    assigns =
      assigns
      |> assign(:more_id, more_id(assigns))
      |> assign_new(:is_checked, fn ->
        if is_nil(assigns.checked),
          do: assigns.form_data[assigns.field] == "true",
          else: assigns.checked
      end)

    ~H"""
    <div
      class={["alternera-setting", @class]}
      data-setting={@field}
      data-changed={field_changed?(@field, @changed)}
      data-not-default={field_changed?(@field, @not_default)}
    >
      <div class="flex flex-wrap items-baseline gap-x-2">
        <label class={[
          "flex items-start gap-2",
          if(@disabled, do: "opacity-60 cursor-not-allowed", else: "cursor-pointer")
        ]}>
          <input :if={not @disabled} type="hidden" name={"form[#{@field}]"} value="false" />
          <input
            type="checkbox"
            id={@id}
            name={"form[#{@field}]"}
            value="true"
            checked={@is_checked}
            disabled={@disabled}
            class="alternera-check mt-0.5"
            {@rest}
          />
          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}</span>
        </label>
        <.setting_mark field={@field} changed={@changed} not_default={@not_default} />
      </div>
      <div class="ml-6">
        <.help_line help={@help} more={@more} more_id={@more_id} label={@label} />
      </div>
    </div>
    """
  end

  @doc """
  Toggle chips over real checkboxes, for a list field
  (`<form>[<field>][]`, `form` by default). A hidden empty value goes first
  so that no chip on posts an empty list rather than nothing.
  """
  attr :field, :string, required: true
  attr :form, :string, default: "form", doc: "the form's name: the key its params post under"
  attr :changed, :any, required: true

  attr :not_default, :any,
    default: [],
    doc: "the keys whose stored value is not the default, said beside the label"

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true, doc: "`{value, label}` pairs"
  attr :selected, :list, default: []
  slot :help
  slot :more

  def chip_group(assigns) do
    assigns = assign(assigns, :more_id, assigns.id <> "-more")

    ~H"""
    <div
      id={@id}
      class="alternera-setting"
      data-setting={@field}
      data-changed={field_changed?(@field, @changed)}
      data-not-default={field_changed?(@field, @not_default)}
    >
      <div class="mb-1.5 flex flex-wrap items-baseline gap-x-2">
        <span
          id={@id <> "-label"}
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          {@label}
        </span>
        <.setting_mark field={@field} changed={@changed} not_default={@not_default} />
      </div>
      <div role="group" aria-labelledby={@id <> "-label"} class="flex flex-wrap gap-2">
        <input type="hidden" name={"#{@form}[#{@field}][]"} value="" />
        <label :for={{value, text} <- @options} class="alternera-chip">
          <input
            type="checkbox"
            name={"#{@form}[#{@field}][]"}
            value={value}
            checked={value in @selected}
            class="sr-only"
          />
          <span class="hero-check alternera-chip-mark" aria-hidden="true" />
          {text}
        </label>
      </div>
      <.help_line help={@help} more={@more} more_id={@more_id} label={@label} />
    </div>
    """
  end

  @doc """
  A section of a settings page: its heading (with help links), an optional
  one-line description, and its fields. `id` is the card id `?group=` and
  the assistant scroll to.
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :error, :string, default: nil, doc: "this section's last save error"
  attr :error_id, :string, default: nil
  attr :rest, :global
  slot :help_links
  slot :description
  slot :inner_block, required: true

  def settings_section(assigns) do
    ~H"""
    <section
      id={@id}
      data-palette-section={@title}
      class="alternera-card scroll-mt-4 px-4 py-5 sm:p-6"
      {@rest}
    >
      <h3 class="flex flex-wrap items-center gap-2 text-base font-semibold text-gray-900 dark:text-white">
        {@title} {render_slot(@help_links)}
      </h3>
      <p :if={@description != []} class="mt-1 text-sm text-gray-500 dark:text-gray-300">
        {render_slot(@description)}
      </p>
      <AlterneraWeb.Components.Callout.callout
        :if={@error}
        id={@error_id}
        kind={:error}
        size={:sm}
        class="mt-3"
      >
        {@error}
      </AlterneraWeb.Components.Callout.callout>
      <div class="mt-4 space-y-5">
        {render_slot(@inner_block)}
      </div>
    </section>
    """
  end

  @doc """
  Says, in a card's heading, that a choice made in it is saved as it is made:
  the card has no Save.
  """
  def applies_at_once(assigns) do
    ~H"""
    <span class="text-xs font-normal text-gray-600 dark:text-gray-300">Applies at once</span>
    """
  end

  attr :help, :list, required: true
  attr :more, :list, required: true
  attr :more_id, :string, required: true

  attr :label, :string,
    default: nil,
    doc: "the setting's label, naming More in the command palette"

  defp help_line(assigns) do
    ~H"""
    <p
      :if={@help != [] or @more != []}
      class="mt-1 text-xs text-gray-500 dark:text-gray-300"
    >
      {render_slot(@help)}
      <button
        :if={@more != []}
        type="button"
        id={@more_id <> "-toggle"}
        data-palette-label={@label && "More about " <> @label}
        aria-expanded="false"
        aria-controls={@more_id}
        phx-click={
          JS.toggle(to: "#" <> @more_id)
          |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          |> JS.toggle_attribute({"data-open", "true"}, to: "#" <> @more_id <> "-chevron")
        }
        class="ml-1 inline-flex items-center gap-0.5 font-medium text-blue-700 hover:underline dark:text-blue-400"
      >
        <.disclosure_chevron id={@more_id <> "-chevron"} open={false} spin={false} size={:sm} /> More
      </button>
    </p>
    <div
      :if={@more != []}
      id={@more_id}
      class="mt-2 hidden space-y-2 text-xs text-gray-600 dark:text-gray-300"
    >
      {render_slot(@more)}
    </div>
    """
  end

  defp more_id(%{id: id}) when is_binary(id), do: id <> "-more"

  defp more_id(%{field: field}),
    do: "setting-" <> (field |> List.wrap() |> hd() |> String.replace("_", "-")) <> "-more"
end
