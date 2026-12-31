defmodule AlterneraWeb.Components.SaveBar do
  @moduledoc """
  The bar at the foot of an edit-in-place settings form: how many changes
  are unsaved, **Review**, **Discard** and **Save**. With nothing unsaved
  there is no bar.

  **Review** (with `changes`) opens a list of each changed field, its stored
  value and the new one, in the browser. The bar sticks to the bottom of the viewport and
  the browser asks before the page is reloaded or left for another screen
  (the `UnsavedGuard` hook). Leaving for another part of the same page (a
  side navigation entry) is the page's to catch: it sets `leave_to` to the
  name of where the user asked to go, and the bar asks **Discard your
  unsaved changes and open …?** with **Keep editing** and **Discard and
  leave**, which send `keep_editing` and `discard_and_leave` to the page.

  The bar goes inside the `<form>`: **Save** is its submit button. Fields
  mark themselves changed with `AlterneraWeb.Components.SettingRow`.

  ## Example

      <.save_bar
        prefix="tenant-settings"
        changed={MapSet.size(@changed)}
        errors={["Connection pools"]}
        leave_to={@leave_to}
        discard="discard"
        target={@myself}
      />

  Element ids hang off `prefix`: `<prefix>-bar`, `-unsaved`, `-discard`,
  `-save`, `-review`, `-review-toggle`, `-bar-errors`, `-leave`, `-leave-question`, `-keep-editing`,
  `-discard-leave` and `-unsaved-guard`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS

  attr :prefix, :string, required: true, doc: "the ids' prefix"
  attr :changed, :integer, required: true, doc: "how many fields differ from what is stored"

  attr :changes, :list,
    default: [],
    doc: "the changed fields for Review: maps of `label`, `from` and `to`, in words"

  attr :errors, :list, default: [], doc: "the names of the parts the last save could not save"
  attr :leave_to, :string, default: nil, doc: "where the user asked to go, while that waits"
  attr :discard, :string, required: true, doc: "the event Discard sends"
  attr :target, :any, default: nil, doc: "where Discard goes (a component's `@myself`)"

  attr :guard_message, :string,
    default: "This page has unsaved changes. Leave anyway?",
    doc: "what the browser asks before leaving the page"

  def save_bar(assigns) do
    ~H"""
    <div
      :if={@changed > 0}
      id={@prefix <> "-unsaved-guard"}
      phx-hook="UnsavedGuard"
      data-message={@guard_message}
      class="hidden"
    >
    </div>
    <div
      :if={@changed > 0}
      id={@prefix <> "-bar"}
      class="alternera-save-bar alternera-card sticky bottom-2 z-20 flex flex-wrap items-center justify-end gap-3 px-4 py-3 shadow-lg"
    >
      <div
        :if={@changes != [] and is_nil(@leave_to)}
        id={@prefix <> "-review"}
        class="hidden max-h-[50dvh] basis-full overflow-y-auto"
      >
        <table class="alternera-table alternera-table-compact text-sm">
          <thead>
            <tr>
              <th>Setting</th>
              <th>Saved</th>
              <th>New</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={change <- @changes}>
              <td class="font-medium">{change.label}</td>
              <td class="break-words">{change.from}</td>
              <td class="break-words">{change.to}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <%= if @leave_to do %>
        <div id={@prefix <> "-leave"} role="alertdialog" class="flex flex-wrap items-center gap-2">
          <span
            id={@prefix <> "-leave-question"}
            class="text-sm text-gray-700 dark:text-gray-300"
          >
            Discard your unsaved changes and open {@leave_to}?
          </span>
          <button
            type="button"
            id={@prefix <> "-keep-editing"}
            phx-click="keep_editing"
            phx-mounted={JS.focus()}
            class="alternera-btn alternera-btn-secondary"
          >
            Keep editing
          </button>
          <button
            type="button"
            id={@prefix <> "-discard-leave"}
            phx-click="discard_and_leave"
            class="alternera-btn alternera-btn-danger"
          >
            Discard and leave
          </button>
        </div>
      <% else %>
        <span
          :if={@errors != []}
          id={@prefix <> "-bar-errors"}
          class="mr-auto flex items-center gap-1 text-sm font-medium text-red-700 dark:text-red-300"
        >
          <.icon name="hero-exclamation-triangle" class="h-4 w-4" />
          Not saved: {Enum.join(@errors, ", ")}
        </span>
        <span id={@prefix <> "-unsaved"} class="text-sm text-gray-600 dark:text-gray-300">
          {unsaved_label(@changed)}
        </span>
        <button
          :if={@changes != []}
          type="button"
          id={@prefix <> "-review-toggle"}
          aria-expanded="false"
          aria-controls={@prefix <> "-review"}
          phx-click={
            JS.toggle_class("hidden", to: "#" <> @prefix <> "-review")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class="alternera-btn alternera-btn-secondary"
        >
          Review
        </button>
        <button
          type="button"
          id={@prefix <> "-discard"}
          phx-click={@discard}
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary"
        >
          Discard
        </button>
        <button
          type="submit"
          id={@prefix <> "-save"}
          phx-disable-with="Saving…"
          class="alternera-btn alternera-btn-primary"
        >
          Save
        </button>
      <% end %>
    </div>
    """
  end

  @doc ~s(The bar's count: "1 unsaved change", "3 unsaved changes".)
  @spec unsaved_label(pos_integer()) :: String.t()
  def unsaved_label(1), do: "1 unsaved change"
  def unsaved_label(n), do: "#{n} unsaved changes"
end
