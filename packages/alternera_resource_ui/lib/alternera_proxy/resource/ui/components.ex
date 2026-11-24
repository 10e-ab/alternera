defmodule AlterneraProxy.Resource.UI.Components do
  @moduledoc """
  The building blocks a package's components draw with, beside the
  proxy's look in `AlterneraProxy.UIKit`: buttons, cards, a table of
  records, a resource's actions and a field's value as the generated page
  shows it. `use AlterneraProxy.Resource.UI` imports them.

  The proxy may draw a block its own way: `config :alternera_resource_ui,
  :components, Module` names a module whose function of the same name and
  arity 1, when it exports one, draws it instead (the proxy's are
  `AlterneraProxyWeb.ResourceUIComponents`). Without one, as in a package's
  own tests, the block draws itself here, with the same assigns.
  """

  use Phoenix.Component

  import AlterneraProxy.UIKit

  alias AlterneraProxy.Resource.UI.ActionRunner
  alias AlterneraProxy.Resource.UI.Actions
  alias AlterneraProxy.Resource.UI.Context

  @doc """
  A button in the proxy's look: `variant` is `primary`, `secondary`,
  `danger`, `success`, `warning`, `outline` or `danger-outline`; `size`
  `md`, `sm` or `xs`.
  """
  attr :variant, :string,
    default: "secondary",
    values: ~w(primary secondary danger success warning outline danger-outline)

  attr :size, :string, default: "md", values: ~w(md sm xs)
  attr :type, :string, default: "button"
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled form name value)
  slot :inner_block, required: true

  def button(assigns) do
    ~H"""
    <button
      type={@type}
      class={[
        "alternera-btn",
        "alternera-btn-#{@variant}",
        @size != "md" && "alternera-btn-#{@size}",
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  @doc "A card: the proxy's bordered box, with an optional `title` and `actions` in its header."
  attr :class, :any, default: nil
  attr :rest, :global
  slot :title
  slot :actions
  slot :inner_block, required: true

  def card(assigns) do
    ~H"""
    <section class={["alternera-card", @class]} {@rest}>
      <header
        :if={@title != [] or @actions != []}
        class="flex items-center justify-between gap-3 px-4 py-3 border-b border-gray-200 dark:border-gray-700"
      >
        <h3 class="text-sm font-semibold text-gray-900 dark:text-gray-100">{render_slot(@title)}</h3>
        <div :if={@actions != []} class="flex items-center gap-2">{render_slot(@actions)}</div>
      </header>
      <div class="p-4">{render_slot(@inner_block)}</div>
    </section>
    """
  end

  @doc """
  A table of records: `columns` are attribute names (by default the
  resource's list fields); `cell` overrides how a column draws
  (`<:cell :let={{field, record}}>`); `on_row` is a `phx-click` for a row
  (`phx-value-id` is the record's id, `AlterneraProxy.Resource.UI.record_id/1`). The host draws its cells, with the
  resource's declared cell components, where it has a table of its own.
  """
  attr :id, :string, required: true
  attr :records, :list, required: true
  attr :ctx, Context, required: true
  attr :resource, :atom, default: nil, doc: "the records' resource, by default the context's"
  attr :columns, :list, default: nil
  attr :on_row, :any, default: nil
  attr :target, :any, default: nil
  attr :empty, :string, default: "No records"
  slot :cell

  def record_table(assigns), do: host(:record_table, assigns, &default_record_table/1)

  defp default_record_table(assigns) do
    resource = assigns.resource || (assigns.ctx.resource && assigns.ctx.resource.module)

    assigns =
      assigns
      |> assign(:resource_module, resource)
      |> assign(:cols, assigns.columns || columns(resource))

    ~H"""
    <table id={@id} class="alternera-table alternera-table-compact text-sm">
      <thead>
        <tr>
          <th :for={col <- @cols}>{Actions.label(col)}</th>
        </tr>
      </thead>
      <tbody>
        <tr :if={@records == []}>
          <td colspan={length(@cols)} class="text-gray-500 dark:text-gray-400">{@empty}</td>
        </tr>
        <tr
          :for={record <- @records}
          id={"#{@id}-#{AlterneraProxy.Resource.UI.record_id(record)}"}
          phx-click={@on_row}
          phx-value-id={@on_row && AlterneraProxy.Resource.UI.record_id(record)}
          phx-target={@target}
          class={@on_row && "cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700/40"}
        >
          <td :for={col <- @cols}>
            <%= if @cell != [] do %>
              {render_slot(@cell, {col, record})}
            <% else %>
              <.value value={Map.get(record, col)} />
            <% end %>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp columns(resource) do
    case AlterneraProxy.Resource.Info.list_fields(resource) do
      [] ->
        for a <- Ash.Resource.Info.public_attributes(resource),
            a.name not in [:id, :tenant_id, :inserted_at, :updated_at],
            do: a.name

      fields ->
        fields
    end
  end

  @doc "A field's value as the generated page shows it: blank as an em dash, booleans as Yes/No."
  attr :value, :any, required: true

  def value(%{value: nil} = assigns),
    do: ~H|<span class="text-gray-400 dark:text-gray-500">—</span>|

  def value(%{value: true} = assigns), do: ~H"Yes"
  def value(%{value: false} = assigns), do: ~H"No"
  def value(%{value: %Decimal{}} = assigns), do: ~H"{Decimal.to_string(@value, :normal)}"
  def value(%{value: v} = assigns) when is_map(v) or is_list(v), do: ~H"{inspect(@value)}"
  def value(assigns), do: ~H"{to_string(@value)}"

  @doc """
  The resource's declared actions that act on `on` (`"resource"` or
  `"record"`, which takes the selection actions too, run on that record
  alone), as buttons the viewer may press. They run through the
  host's action runner, which asks for input and confirmation and reports
  the outcome; `record` is the record a record action acts on.
  """
  attr :ctx, Context, required: true
  attr :on, :string, default: "record", values: ~w(resource record)
  attr :record, :any, default: nil
  attr :size, :string, default: "sm"
  attr :class, :any, default: nil

  def actions(assigns), do: host(:actions, assigns, &default_actions/1)

  defp default_actions(assigns) do
    resource = assigns.ctx.resource && assigns.ctx.resource.module

    actions =
      if resource do
        # A record offers its selection actions too, on itself alone, as
        # the host's record menu does.
        kinds = if assigns.on == "record", do: [:record, :selection], else: [:resource]

        AlterneraProxy.Resource.Info.ui(resource).actions
        |> Enum.filter(&(&1.on in kinds and Actions.offered?(&1, assigns.record, assigns.ctx)))
      else
        []
      end

    assigns = assign(assigns, :list, actions)

    ~H"""
    <div :if={@list != []} class={["flex flex-wrap items-center gap-2", @class]}>
      <.action_button
        :for={action <- @list}
        ctx={@ctx}
        action={action.id}
        record={@record}
        size={@size}
      >
        <.icon :if={action.icon} name={action.icon} class="w-4 h-4" />
        {action.label}
      </.action_button>
    </div>
    """
  end

  @doc """
  A button that runs one declared action of the context's resource through
  the host's action runner: on `record` when given, else on the resource.
  """
  attr :ctx, Context, required: true
  attr :action, :atom, required: true
  attr :record, :any, default: nil
  attr :variant, :string, default: "secondary"
  attr :size, :string, default: "sm"
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def action_button(assigns) do
    ~H"""
    <.button
      variant={@variant}
      size={@size}
      class={@class}
      phx-click="run"
      phx-target={"#" <> ActionRunner.dom_id(@ctx)}
      phx-value-action={@action}
      phx-value-record={@record && AlterneraProxy.Resource.UI.record_id(@record)}
      {@rest}
    >
      {render_slot(@inner_block)}
    </.button>
    """
  end

  @doc "An empty state: a muted line, with an optional action below it."
  attr :class, :any, default: nil
  slot :inner_block, required: true
  slot :action

  def empty(assigns) do
    ~H"""
    <div class={["py-8 text-center text-sm text-gray-500 dark:text-gray-400", @class]}>
      <p>{render_slot(@inner_block)}</p>
      <div :if={@action != []} class="mt-3">{render_slot(@action)}</div>
    </div>
    """
  end

  # The proxy's own drawing of a block, when it configures one.
  defp host(name, assigns, default) do
    case Application.get_env(:alternera_resource_ui, :components) do
      nil ->
        default.(assigns)

      module ->
        if Code.ensure_loaded?(module) and function_exported?(module, name, 1),
          do: apply(module, name, [assigns]),
          else: default.(assigns)
    end
  end
end
