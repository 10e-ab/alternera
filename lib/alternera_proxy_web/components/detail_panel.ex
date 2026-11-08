defmodule AlterneraProxyWeb.Components.DetailPanel do
  @moduledoc """
  Pieces of an expanded list row's detail panel, shared by /pipelines and
  /tests.

    * `detail_actions/1` — the row's actions twice: buttons where the panel
      has room, an Actions menu where it has not. The switch is a container
      query (`@4xl`), so the panel's root must carry `@container`; an open
      side pane narrows the panel and counts.
    * `hourly_bars/1` — a day of counts as one bar per hour, the failed part
      in orange on top of sky, with a legend in words.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]
  import AlterneraProxyWeb.Components.ActionsMenu, only: [actions_menu: 1]
  import AlterneraProxyWeb.AlterneraButton, only: [alternera_button: 1]

  @doc """
  The actions as a bar of buttons (`hidden @4xl:flex`) and as an Actions
  menu (`@4xl:hidden`). Each action is a map:

    * `key` — names its DOM ids: `<prefix>-details-<key>-<item_id>` as a
      button, `<prefix>-menu-<key>-<item_id>` in the menu
    * `label`, `icon`
    * `tone` — `:primary`, `:secondary` or `:danger` (an outline button, a
      red menu row)
    * `navigate` — a path makes it a link; `nil` a button
    * `attrs` — its event, target, confirm or Workbench attributes
  """
  attr :id, :string, required: true, doc: "the Actions menu's id"
  attr :prefix, :string, required: true
  attr :item_id, :any, required: true
  attr :palette_scope, :string, default: nil
  attr :actions, :list, required: true

  def detail_actions(assigns) do
    ~H"""
    <div :if={@actions != []} class="hidden @4xl:flex flex-wrap items-center justify-end gap-2">
      <.detail_action :for={action <- @actions} action={action} prefix={@prefix} item_id={@item_id} />
    </div>
    <.actions_menu
      :if={@actions != []}
      id={@id}
      palette_scope={@palette_scope}
      class="relative ml-auto @4xl:hidden"
    >
      <:group>
        <.detail_action
          :for={action <- @actions}
          action={action}
          prefix={@prefix}
          item_id={@item_id}
          menu_item
        />
      </:group>
    </.actions_menu>
    """
  end

  attr :action, :map, required: true
  attr :prefix, :string, required: true
  attr :item_id, :any, required: true
  attr :menu_item, :boolean, default: false

  defp detail_action(%{menu_item: true} = assigns) do
    ~H"""
    <.link
      :if={@action.navigate}
      id={"#{@prefix}-menu-#{@action.key}-#{@item_id}"}
      navigate={@action.navigate}
      data-no-expand
      class={["alternera-menu-item", @action.tone == :danger && "alternera-menu-item-danger"]}
      {@action.attrs}
    >
      <.icon name={@action.icon} class="w-4 h-4 mr-2" />
      <span>{@action.label}</span>
    </.link>
    <button
      :if={!@action.navigate}
      id={"#{@prefix}-menu-#{@action.key}-#{@item_id}"}
      type="button"
      data-no-expand
      class={["alternera-menu-item", @action.tone == :danger && "alternera-menu-item-danger"]}
      {@action.attrs}
    >
      <.icon name={@action.icon} class="w-4 h-4 mr-2" />
      <span>{@action.label}</span>
    </button>
    """
  end

  defp detail_action(assigns) do
    ~H"""
    <%!-- `<.alternera_button>` renders a button only: a link keeps its classes. --%>
    <.link
      :if={@action.navigate}
      id={"#{@prefix}-details-#{@action.key}-#{@item_id}"}
      navigate={@action.navigate}
      data-no-expand
      class={["alternera-btn alternera-btn-sm", "alternera-btn-#{button_variant(@action.tone)}"]}
      {@action.attrs}
    >
      <.icon name={@action.icon} class="w-3.5 h-3.5 mr-1" /> {@action.label}
    </.link>
    <.alternera_button
      :if={!@action.navigate}
      id={"#{@prefix}-details-#{@action.key}-#{@item_id}"}
      variant={button_variant(@action.tone)}
      size="sm"
      data-no-expand
      {@action.attrs}
    >
      <.icon name={@action.icon} class="w-3.5 h-3.5 mr-1" /> {@action.label}
    </.alternera_button>
    """
  end

  defp button_variant(:primary), do: "primary"
  defp button_variant(:secondary), do: "secondary"
  defp button_variant(:danger), do: "danger-outline"

  @doc """
  One bar per hour, its height the hour's total against the busiest hour's
  (at least 4% for a non-empty hour); inside it the failed share on top in
  orange, the rest sky. Each bucket is `%{total, failed, title}`, the title
  the hour's counts in words. Nothing renders for a day without a count:
  the figures beside it say 0.
  """
  attr :id, :string, required: true
  attr :buckets, :list, required: true
  attr :label, :string, required: true, doc: "the chart's accessible name, before the peak"
  attr :total_word, :string, default: "matched"
  attr :failed_word, :string, default: "failed"
  attr :class, :any, default: "mt-2 max-w-xl"

  def hourly_bars(assigns) do
    assigns =
      assign(assigns, :peak, assigns.buckets |> Enum.map(& &1.total) |> Enum.max(fn -> 0 end))

    ~H"""
    <div :if={@peak > 0} class={@class}>
      <div
        id={@id}
        role="img"
        aria-label={"#{@label}, the busiest hour #{@peak}"}
        class="flex items-end gap-px h-12 border-b border-gray-200 dark:border-gray-700"
      >
        <div
          :for={bucket <- @buckets}
          class="flex-1 h-full flex flex-col justify-end"
          title={bucket.title}
        >
          <div
            :if={bucket.total > 0}
            class="flex flex-col"
            style={"height: #{bar_height(bucket.total, @peak)}%"}
          >
            <div
              :if={bucket.failed > 0}
              class="bg-orange-500 dark:bg-orange-400"
              style={"height: #{share(bucket.failed, bucket.total)}%"}
            />
            <div class="flex-1 bg-sky-500/70 dark:bg-sky-400/70" />
          </div>
        </div>
      </div>
      <div class="flex justify-between text-[11px] text-gray-500 dark:text-gray-400 mt-0.5">
        <span>24 h ago</span>
        <span class="inline-flex items-center gap-3">
          <span class="inline-flex items-center gap-1">
            <span class="inline-block w-2 h-2 bg-sky-500/70 dark:bg-sky-400/70" /> {@total_word}
          </span>
          <span class="inline-flex items-center gap-1">
            <span class="inline-block w-2 h-2 bg-orange-500 dark:bg-orange-400" /> {@failed_word}
          </span>
        </span>
        <span>now</span>
      </div>
    </div>
    """
  end

  @doc """
  One figure of a day as a small tile: the number large, its label under
  it, and a coloured left stripe saying what kind of figure it is — sky for
  what passed, orange for what failed (only when there is any), none for a
  plain count. `note` is a short aside after the label, such as a rate.
  """
  attr :id, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :note, :string, default: nil
  attr :tone, :atom, values: [:neutral, :pass, :fail], default: :neutral
  attr :mono, :boolean, default: false

  def stat_tile(assigns) do
    ~H"""
    <div
      id={@id}
      class={[
        "min-w-[5.5rem] rounded-md border border-gray-200 dark:border-gray-700 px-3 py-1.5",
        @tone == :pass && "border-l-4 border-l-sky-500",
        @tone == :fail && "border-l-4 border-l-orange-500"
      ]}
    >
      <div class={[
        "text-lg font-semibold leading-tight tabular-nums",
        @mono && "font-mono text-base",
        if(@tone == :fail,
          do: "text-orange-700 dark:text-orange-400",
          else: "text-gray-900 dark:text-gray-100"
        )
      ]}>
        {@value}
      </div>
      <div class="text-[11px] text-gray-600 dark:text-gray-300 whitespace-nowrap">
        {@label}<span :if={@note} class="text-gray-500 dark:text-gray-400"> · {@note}</span>
      </div>
    </div>
    """
  end

  defp bar_height(_value, 0), do: 0
  defp bar_height(value, peak), do: max(Float.round(value * 100 / peak, 1), 4)

  # The failed part of a bar, at most all of it.
  defp share(part, whole), do: min(Float.round(part * 100 / whole, 1), 100)
end
