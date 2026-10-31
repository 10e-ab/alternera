defmodule AlterneraProxyWeb.Components.FilterActions do
  @moduledoc """
  The Pause/Resume, Refresh and Clear buttons at the end of a filter panel's
  action row (the monitor tabs, the pipeline and test execution lists, the
  passthrough hosts table, Search), full size or, with `compact`, as the
  icon-only buttons of a collapsed panel's header.

  Full size they are `alternera-btn alternera-filter-btn` plus a colour: Pause and Clear
  `alternera-btn-neutral`, Resume `alternera-btn-paused`, Refresh `alternera-btn-primary`; a
  disabled one turns gray. The label hides below `sm`, so each button also
  carries an `aria-label`. Compact they are `alternera-icon-btn alternera-filter-icon-btn`.
  Being paused never rests on the amber alone: the icon (play/pause) and the
  name (Resume/Pause) change with it.

  Put `id`, `phx-click`, `phx-target` and `:if` on them as on a button.

  ## Examples

      <.pause_button paused={@paused} phx-click="toggle_pause" phx-target={@myself} />
      <.refresh_button
        disabled={map_size(@filter_errors) > 0}
        loading={@loading}
        phx-click="refresh"
        phx-target={@myself}
      />
      <.clear_filters_button
        :if={@filters_collapsed}
        compact
        disabled={@active_filter_count == 0}
        phx-click="clear_filters"
        phx-target={@myself}
      />
  """
  use Phoenix.Component
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  @doc """
  Pause, or Resume while `paused`. Full size, the icon gives way to a
  spinner while the click waits on the server.
  """
  attr :paused, :boolean, required: true
  attr :compact, :boolean, default: false, doc: "icon only, for a collapsed panel header"
  attr :class, :any, default: nil
  attr :rest, :global

  def pause_button(assigns) do
    assigns = assign(assigns, :label, if(assigns.paused, do: "Resume", else: "Pause"))

    ~H"""
    <button
      type="button"
      class={[
        if(@compact,
          do: ["alternera-icon-btn alternera-filter-icon-btn", @paused && "alternera-icon-btn-paused"],
          else: [
            "alternera-btn alternera-filter-btn",
            if(@paused, do: "alternera-btn-paused", else: "alternera-btn-neutral")
          ]
        ),
        @class
      ]}
      title={@label}
      aria-label={@label}
      {@rest}
    >
      <%= if @compact do %>
        <.icon name={if(@paused, do: "hero-play", else: "hero-pause")} class="w-4 h-4" />
      <% else %>
        <svg
          class="hidden phx-click-loading:block animate-spin h-4 w-4 sm:mr-1"
          xmlns="http://www.w3.org/2000/svg"
          fill="none"
          viewBox="0 0 24 24"
          aria-hidden="true"
        >
          <circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="4" />
          <path
            class="opacity-75"
            fill="currentColor"
            d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z"
          />
        </svg>
        <.icon
          name={if(@paused, do: "hero-play", else: "hero-pause")}
          class="w-4 h-4 sm:mr-1 phx-click-loading:hidden"
        />
        <span class="hidden sm:inline">{@label}</span>
      <% end %>
    </button>
    """
  end

  @doc """
  Refresh. `disabled` while the filters do not validate (the title says
  so); the arrows spin while `loading` and while the click is in flight.
  Carries `data-run-shortcut`, so Cmd/Ctrl+Enter clicks it.
  """
  attr :disabled, :boolean, default: false
  attr :loading, :boolean, default: false
  attr :compact, :boolean, default: false, doc: "icon only, for a collapsed panel header"
  attr :class, :any, default: nil
  attr :rest, :global

  def refresh_button(assigns) do
    ~H"""
    <button
      type="button"
      disabled={@disabled}
      class={[
        if(@compact,
          do: "alternera-icon-btn alternera-filter-icon-btn alternera-icon-btn-primary",
          else: "alternera-btn alternera-filter-btn alternera-btn-primary"
        ),
        @class
      ]}
      title={if(@disabled, do: "Fix validation errors first", else: "Refresh (⌘/Ctrl+Enter)")}
      aria-label="Refresh"
      data-run-shortcut
      {@rest}
    >
      <.icon
        name="hero-arrow-path"
        class={[
          "w-4 h-4 phx-click-loading:animate-spin",
          !@compact && "sm:mr-1",
          @loading && "animate-spin"
        ]}
      />
      <span :if={!@compact} class="hidden sm:inline">Refresh</span>
    </button>
    """
  end

  @doc """
  Clear, `disabled` while no filter is active. `title` names what it clears.
  """
  attr :disabled, :boolean, default: false
  attr :title, :string, default: "Clear all filters"
  attr :compact, :boolean, default: false, doc: "icon only, for a collapsed panel header"
  attr :class, :any, default: nil
  attr :rest, :global

  def clear_filters_button(assigns) do
    ~H"""
    <button
      type="button"
      disabled={@disabled}
      class={[
        if(@compact,
          do: "alternera-icon-btn alternera-filter-icon-btn",
          else: "alternera-btn alternera-filter-btn alternera-btn-neutral"
        ),
        @class
      ]}
      title={@title}
      aria-label="Clear Filters"
      {@rest}
    >
      <.icon name="hero-x-mark" class={["w-4 h-4", !@compact && "sm:mr-1"]} />
      <span :if={!@compact} class="hidden sm:inline">Clear</span>
    </button>
    """
  end
end
