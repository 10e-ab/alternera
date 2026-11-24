defmodule AlterneraProxy.Resources.Finance.UI.BaseUnitsView do
  @moduledoc """
  The units of measure's **By base unit** view: a column per base unit,
  its multiples below it with what one makes in the base unit. Each unit's
  **Convert** opens the package's Unit converter in the Workbench on that
  unit (`UI.open(ctx, {:workbench, :converter, code})`), where it stays
  open beside whatever page the reader goes to next.
  """

  use AlterneraProxy.Resource.UI, :component

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    records = socket.assigns.records
    by_id = Map.new(records, &{&1.id, &1})

    columns =
      records
      |> Enum.group_by(&(&1.base_unit_id || &1.id))
      |> Enum.map(fn {base_id, units} ->
        base = Map.get(by_id, base_id)
        multiples = units |> Enum.reject(&(&1.id == base_id)) |> Enum.sort_by(&factor/1, Decimal)
        %{id: base_id, base: base, multiples: multiples}
      end)
      |> Enum.sort_by(&if(&1.base, do: &1.base.code, else: "~"))

    {:ok, assign(socket, :columns, columns)}
  end

  @impl true
  def handle_event("convert", %{"code" => code}, socket) do
    UI.open(socket.assigns.ctx, {:workbench, :converter, code})
    {:noreply, socket}
  end

  defp factor(%{factor: nil}), do: Decimal.new(1)
  defp factor(%{factor: factor}), do: factor

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.empty :if={@columns == []}>No units match the search.</.empty>
      <div class="flex gap-4 overflow-x-auto pb-2">
        <section
          :for={column <- @columns}
          id={@id <> "-base-" <> to_string(column.id)}
          class="alternera-card w-64 shrink-0 p-3 space-y-2"
        >
          <header class="flex items-center gap-2">
            <h3 class="font-semibold text-gray-900 dark:text-gray-100">
              {if column.base, do: column.base.name, else: "Base not shown"}
            </h3>
            <.badge :if={column.base} color="indigo" variant="small">{column.base.code}</.badge>
            <.button
              :if={column.base}
              id={@id <> "-convert-" <> column.base.code}
              size="xs"
              class="ml-auto"
              phx-click="convert"
              phx-value-code={column.base.code}
              phx-target={@myself}
              title={"Open the Unit converter on #{column.base.code} in the Workbench"}
            >
              <.icon name="hero-arrows-right-left" class="w-3.5 h-3.5" /> Convert
            </.button>
          </header>
          <p :if={column.multiples == []} class="text-xs text-gray-500 dark:text-gray-400">
            No multiples.
          </p>
          <ul class="space-y-1 text-sm">
            <li
              :for={unit <- column.multiples}
              class="flex items-center gap-2 rounded px-2 py-1 bg-gray-50 dark:bg-gray-900/40"
              data-unit={unit.code}
            >
              <span class="font-mono font-medium">{unit.code}</span>
              <span class="truncate text-gray-500 dark:text-gray-400">
                = {Decimal.to_string(Decimal.normalize(factor(unit)), :normal)} {column.base &&
                  column.base.code}
              </span>
              <button
                type="button"
                id={@id <> "-convert-" <> unit.code}
                class="alternera-icon-btn ml-auto"
                phx-click="convert"
                phx-value-code={unit.code}
                phx-target={@myself}
                title={"Open the Unit converter on #{unit.code} in the Workbench"}
                aria-label={"Convert #{unit.code}"}
              >
                <.icon name="hero-arrows-right-left" class="w-3.5 h-3.5" />
              </button>
            </li>
          </ul>
        </section>
      </div>
    </div>
    """
  end
end
