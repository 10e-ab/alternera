defmodule ReactiveProxyWeb.ReactiveEmptyState do
  @moduledoc """
  Reusable empty state component for displaying "no data" messages.

  Provides consistent empty state messaging across tables, lists, and collections.

  ## Examples

      # Basic empty state
      <.reactive_empty_state message="No users found" />

      # With icon
      <.reactive_empty_state
        icon="hero-users"
        message="No users found"
      />

      # With description
      <.reactive_empty_state
        icon="hero-inbox"
        message="No messages"
        description="Your inbox is empty. New messages will appear here."
      />

      # With action button
      <.reactive_empty_state
        icon="hero-plus-circle"
        message="No tenants yet"
        description="Get started by creating your first tenant."
      >
        <:action>
          <button phx-click="create_tenant" class="...">
            Create Tenant
          </button>
        </:action>
      </.reactive_empty_state>

      # Compact variant (for inline use)
      <.reactive_empty_state
        message="No results found"
        variant="compact"
      />

      # Card variant: a bordered card standing in for a whole list (the
      # Pipelines and Tests trees and table, the Search tree)
      <.reactive_empty_state
        variant="card"
        icon="hero-tag"
        message="No labeled tests"
        description="Tests with labels will appear here grouped by label keys."
      />
  """
  use Phoenix.Component
  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]

  attr :message, :string, required: true, doc: "Primary empty state message"
  attr :description, :string, default: nil, doc: "Optional description text"
  attr :icon, :string, default: nil, doc: "Optional hero icon name"

  attr :variant, :string,
    default: "default",
    values: ~w(default compact card),
    doc: "Variant: default, compact or card"

  attr :class, :string, default: "", doc: "Additional CSS classes"
  attr :description_id, :string, default: nil, doc: "DOM id of the description line"
  slot :action, doc: "Optional action button/link"

  def reactive_empty_state(assigns) do
    ~H"""
    <%= cond do %>
      <% @variant == "card" -> %>
        <div class={[
          "bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-sm rounded-lg text-center py-12 px-4",
          @class
        ]}>
          <.icon :if={@icon} name={@icon} class="mx-auto h-12 w-12 text-gray-400" />
          <h3 class="mt-2 text-sm font-semibold text-gray-900 dark:text-white">
            {@message}
          </h3>
          <p
            :if={@description}
            id={@description_id}
            class="mt-1 text-sm text-gray-500 dark:text-gray-300"
          >
            {@description}
          </p>
          <div :if={@action != []} class="mt-6">
            {render_slot(@action)}
          </div>
        </div>
      <% @variant == "compact" -> %>
        <div class={[
          "text-center py-4",
          @class
        ]}>
          <p class="text-sm text-gray-500 dark:text-gray-300">
            {@message}
          </p>
          <%= if @description do %>
            <p class="text-xs text-gray-600 dark:text-gray-300 mt-1">
              {@description}
            </p>
          <% end %>
        </div>
      <% true -> %>
        <div class={[
          "text-center py-12 px-4",
          @class
        ]}>
          <%= if @icon do %>
            <div class="flex justify-center mb-4">
              <div class="rounded-full bg-gray-100 dark:bg-gray-800 p-3">
                <.icon name={@icon} class="w-8 h-8 text-gray-600 dark:text-gray-300" />
              </div>
            </div>
          <% end %>
          <h3 class="text-lg font-medium text-gray-900 dark:text-gray-100 mb-2">
            {@message}
          </h3>
          <%= if @description do %>
            <p class="text-sm text-gray-500 dark:text-gray-300 max-w-md mx-auto">
              {@description}
            </p>
          <% end %>
          <%= if @action != [] do %>
            <div class="mt-6">
              {render_slot(@action)}
            </div>
          <% end %>
        </div>
    <% end %>
    """
  end
end
