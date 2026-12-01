defmodule AlterneraProxy.Resources.Finance.UI.ConverterItem do
  @moduledoc """
  The finance package's **Unit converter**, a Workbench item
  (`workbench_item :converter` in the domain's `alternera_ui`): an amount
  in one unit, shown in every other unit of the same base unit as the
  reader types. It stays open beside whatever page the reader is on.

  Opened on a unit's code (`arg`, from the units' By base unit view), it
  starts from that unit. What the reader picks is kept with
  `UI.put_params/2`, so the tab comes back as it was after a reload. The
  units are read once, when the tab opens (`load/2`); **Reload** reads
  them again.
  """

  use AlterneraProxy.Resource.UI, :surface

  require Logger

  alias AlterneraProxy.Resources.Finance.Convert
  alias AlterneraProxy.Resources.Finance.UnitOfMeasure

  @impl AlterneraProxy.Resource.UI.Surface
  def load(arg, ctx) do
    case Records.all(ctx, UnitOfMeasure, sort: [code: :asc]) do
      {:ok, %{records: units, truncated?: truncated?}} ->
        {:ok, %{units: units, truncated?: truncated?, opened_on: arg && String.upcase(arg)}}

      {:error, error} ->
        Logger.warning("Unit converter: reading the units failed: #{inspect(error)}")
        {:error, "the units could not be read"}
    end
  end

  @impl AlterneraProxy.Resource.UI.Surface
  def title(%{opened_on: nil}), do: "Unit converter"
  def title(%{opened_on: code}), do: "Convert · #{code}"

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    socket =
      if socket.assigns[:units],
        do: socket,
        else: assign(socket, units: socket.assigns.state.units)

    {:ok, compute(socket)}
  end

  # The reader's choice, from the params; the unit the tab opened on, or
  # the first unit, when there is none yet.
  defp compute(socket) do
    %{params: params, units: units, state: state} = socket.assigns
    from_code = params["from"] || state.opened_on || (List.first(units) && List.first(units).code)
    amount_text = params["amount"] || "1"
    from = Enum.find(units, &(&1.code == from_code))

    rows =
      case {from, Decimal.parse(amount_text)} do
        {nil, _} ->
          []

        {from, {amount, ""}} ->
          for to <- units,
              to.id != from.id,
              {:ok, result} <- [Convert.convert(amount, from, to)],
              do: %{code: to.code, name: to.name, result: Convert.show_result(result)}

        {_from, _not_a_number} ->
          :invalid
      end

    assign(socket, from: from, from_code: from_code, amount_text: amount_text, rows: rows)
  end

  @impl true
  def handle_event("change", %{"from" => from, "amount" => amount}, socket) do
    UI.put_params(socket.assigns.ctx, %{from: from, amount: amount})
    {:noreply, socket}
  end

  def handle_event("reload", _params, socket) do
    case load(nil, socket.assigns.ctx) do
      {:ok, %{units: units}} ->
        UI.notify(socket.assigns.ctx, :info, "Units read again: #{length(units)}")
        {:noreply, socket |> assign(:units, units) |> compute()}

      {:error, message} ->
        UI.notify(socket.assigns.ctx, :error, "The " <> message)
        {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="space-y-3">
      <.callout :if={@state.truncated?} kind={:info} size={:sm}>
        There are more units than the converter reads; some are not offered.
      </.callout>
      <%!-- phx-submit too: Enter in Amount (the form's one text input)
           would otherwise submit the form natively and reload the page. --%>
      <form
        id={@prefix <> "converter-form"}
        phx-change="change"
        phx-submit="change"
        phx-target={@myself}
        class="flex flex-wrap items-end gap-3"
      >
        <label class="text-sm">
          <span class="block text-gray-600 dark:text-gray-300">Amount</span>
          <input
            type="text"
            inputmode="decimal"
            id={@prefix <> "converter-amount"}
            name="amount"
            value={@amount_text}
            class={["alternera-input-sm w-32 font-mono", @rows == :invalid && "alternera-input-error"]}
          />
        </label>
        <label class="text-sm">
          <span class="block text-gray-600 dark:text-gray-300">Unit</span>
          <select id={@prefix <> "converter-from"} name="from" class="alternera-input-sm w-48">
            <option :for={unit <- @units} value={unit.code} selected={unit.code == @from_code}>
              {unit.code} · {unit.name}
            </option>
          </select>
        </label>
        <.button id={@prefix <> "converter-reload"} size="sm" phx-click="reload" phx-target={@myself}>
          <.icon name="hero-arrow-path" class="w-4 h-4" /> Reload
        </.button>
      </form>

      <.callout :if={@rows == :invalid} kind={:error} size={:sm}>
        {@amount_text} is not a number.
      </.callout>
      <.empty :if={@rows == [] and @from}>
        No other unit shares a base unit with {@from.code}.
      </.empty>
      <.empty :if={@units == []}>No units yet.</.empty>
      <table
        :if={is_list(@rows) and @rows != []}
        id={@prefix <> "converter-results"}
        class="alternera-table text-sm"
      >
        <thead>
          <tr>
            <th>Unit</th>
            <th class="text-right">{@amount_text} {@from && @from.code} makes</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} data-unit={row.code}>
            <td><span class="font-mono">{row.code}</span> · {row.name}</td>
            <td class="text-right font-mono">{row.result}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end
end
