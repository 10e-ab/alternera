defmodule ReactiveProxyWeb.Filters.ReactiveFilterSelect do
  @moduledoc """
  Reusable select/dropdown component for filters.

  ## Examples

      # Basic select with options list
      <.reactive_filter_select
        label="Protocol"
        name="filters[protocol]"
        value={@filters["protocol"]}
        options={[
          {"All", ""},
          {"HTTP/1.x", "http1"},
          {"HTTP/2", "http2"}
        ]}
      />

      # With prompt option (All)
      <.reactive_filter_select
        label="Status"
        name="filters[status]"
        value={@filters["status"]}
        prompt="All Statuses"
        options={[
          {"Success (2xx)", "2xx"},
          {"Client Error (4xx)", "4xx"},
          {"Server Error (5xx)", "5xx"}
        ]}
      />

      # Custom class
      <.reactive_filter_select
        label="Category"
        name="filters[category]"
        value={@filters["category"]}
        options={@category_options}
        class="col-span-2"
      />
  """
  use Phoenix.Component

  attr :label, :string, required: true, doc: "Select label text"
  attr :name, :string, required: true, doc: "Select name attribute (e.g., 'filters[protocol]')"

  attr :id, :string,
    default: nil,
    doc:
      "DOM id for the select — derived from the name when omitted, so the label can point at it"

  attr :value, :string, default: "", doc: "Currently selected value"

  attr :options, :list,
    required: true,
    doc: "List of {label, value} tuples or keyword list"

  attr :prompt, :string, default: nil, doc: "Prompt option text (e.g., 'All', 'Select...')"
  attr :class, :string, default: "", doc: "Additional CSS classes for container"

  attr :default, :string,
    default: "",
    doc:
      "Default value — when @value differs, the label is highlighted to indicate an active filter"

  attr :rest, :global, doc: "Additional HTML attributes"

  def reactive_filter_select(assigns) do
    assigns =
      assigns
      |> assign(:active?, assigns.value not in [nil, "", assigns.default])
      |> assign(:select_id, assigns.id || id_from_name(assigns.name))

    ~H"""
    <div class={@class}>
      <label
        for={@select_id}
        class={[
          "block text-sm font-medium mb-2",
          if(@active?,
            do: "text-amber-700 dark:text-amber-400",
            else: "text-gray-700 dark:text-gray-300"
          )
        ]}
      >
        {@label}
      </label>
      <select
        id={@select_id}
        name={@name}
        class="w-full h-[38px] px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        {@rest}
      >
        <%= if @prompt do %>
          <option value="" selected={@value == ""}>{@prompt}</option>
        <% end %>
        <%= for option <- @options do %>
          <%= case option do %>
            <% {label, opt_value} -> %>
              <option value={opt_value} selected={@value == opt_value}>{label}</option>
            <% _ -> %>
              <option value={option} selected={@value == option}>{option}</option>
          <% end %>
        <% end %>
      </select>
    </div>
    """
  end

  # The label sits beside the select rather than wrapping it, so without an id to
  # tie the two together the select has no accessible name at all — a screen
  # reader announces "combo box" and nothing else. Callers that render the same
  # filter twice on one page pass their own id.
  defp id_from_name(name) do
    suffix = name |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.trim("-")
    "filter-" <> suffix
  end
end
