defmodule AlterneraProxy.Resources.Finance.UI.RatesView do
  @moduledoc """
  The VAT codes' **Rates** view: a bar per code, its length the rate
  against the highest rate shown, highest first. Plain HTML: a chart needs
  no script when it is a list of bars, and every bar says its rate in
  words beside it.
  """

  use AlterneraProxy.Resource.UI, :component

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    codes = Enum.sort_by(socket.assigns.records, & &1.rate, {:desc, Decimal})

    top =
      codes
      |> Enum.map(& &1.rate)
      |> Enum.max(Decimal, fn -> Decimal.new(0) end)

    bars =
      for code <- codes do
        width =
          if Decimal.eq?(top, 0),
            do: 0,
            else:
              code.rate
              |> Decimal.div(top)
              |> Decimal.mult(100)
              |> Decimal.round(1)
              |> Decimal.to_float()

        %{
          code: code.code,
          country: code.country_code,
          rate: code.rate,
          active: code.active,
          width: width
        }
      end

    {:ok, assign(socket, :bars, bars)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="alternera-card p-4">
      <.empty :if={@bars == []}>No VAT codes match the search.</.empty>
      <ul :if={@bars != []} class="space-y-1.5 text-sm" aria-label="VAT rates">
        <li :for={bar <- @bars} class="flex items-center gap-3" data-code={bar.code}>
          <span class="w-24 shrink-0 font-mono">{bar.code}</span>
          <span class="w-8 shrink-0 text-xs text-gray-500 dark:text-gray-400">{bar.country}</span>
          <span class="relative h-4 flex-1 rounded bg-gray-100 dark:bg-gray-700">
            <span
              class={[
                "absolute inset-y-0 left-0 rounded",
                if(bar.active, do: "bg-sky-500", else: "bg-gray-400 dark:bg-gray-500")
              ]}
              style={"width: #{bar.width}%"}
            />
          </span>
          <span class="w-16 shrink-0 text-right font-mono">{Decimal.to_string(bar.rate, :normal)} %</span>
          <span :if={!bar.active} class="w-16 shrink-0 text-xs text-gray-500 dark:text-gray-400">inactive</span>
          <span :if={bar.active} class="w-16 shrink-0" />
        </li>
      </ul>
    </div>
    """
  end
end
