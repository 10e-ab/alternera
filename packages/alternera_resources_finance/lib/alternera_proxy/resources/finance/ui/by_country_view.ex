defmodule AlterneraProxy.Resources.Finance.UI.ByCountryView do
  @moduledoc """
  The VAT codes' **By country** view: a card per country, its codes inside
  from the highest rate down, each with its rate and whether it is offered.
  It shows the records the search matches (`records`), as every view does,
  and reads nothing of its own.
  """

  use AlterneraProxy.Resource.UI, :component

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    countries =
      socket.assigns.records
      |> Enum.group_by(& &1.country_code)
      |> Enum.sort_by(fn {country, _codes} -> country end)
      |> Enum.map(fn {country, codes} ->
        {country, Enum.sort_by(codes, & &1.rate, {:desc, Decimal})}
      end)

    {:ok, assign(socket, :countries, countries)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.empty :if={@countries == []}>No VAT codes match the search.</.empty>
      <div class="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-3 gap-4">
        <.card :for={{country, codes} <- @countries} id={@id <> "-" <> country}>
          <:title>{country}</:title>
          <:actions>
            <.badge color="gray" variant="small">
              {length(codes)} {if length(codes) == 1, do: "code", else: "codes"}
            </.badge>
          </:actions>
          <ul class="divide-y divide-gray-100 dark:divide-gray-700 text-sm">
            <li :for={code <- codes} class="flex items-center gap-2 py-1.5" data-code={code.code}>
              <span class="font-mono font-medium text-gray-900 dark:text-gray-100">{code.code}</span>
              <span class="truncate text-gray-500 dark:text-gray-400">{code.description}</span>
              <span class="ml-auto font-mono">{Decimal.to_string(code.rate, :normal)} %</span>
              <.badge color={if code.active, do: "sky", else: "orange"} variant="small">
                {if code.active, do: "Active", else: "Inactive"}
              </.badge>
            </li>
          </ul>
        </.card>
      </div>
    </div>
    """
  end
end
