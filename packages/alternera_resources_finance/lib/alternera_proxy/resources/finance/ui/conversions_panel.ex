defmodule AlterneraProxy.Resources.Finance.UI.ConversionsPanel do
  @moduledoc """
  A unit of measure's **Conversions** panel: what one of the unit makes in
  every other unit of the same base unit, read with the viewer's context.
  """

  use AlterneraProxy.Resource.UI, :component

  require Logger

  alias AlterneraProxy.Resources.Finance.UnitOfMeasure

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {rows, truncated?} = rows(socket.assigns.record, socket.assigns.ctx)
    {:ok, assign(socket, rows: rows, truncated?: truncated?)}
  end

  # Every unit, a page at a time up to Records.all/3's cap; the panel says
  # so when there are more than it read.
  defp rows(unit, ctx) do
    base = unit.base_unit_id || unit.id

    case Records.all(ctx, UnitOfMeasure) do
      {:ok, %{records: units, truncated?: truncated?}} ->
        # A unit with a factor of 0 (allowed by `min: 0`) has no
        # conversion into it, so it is left out rather than divided by.
        rows =
          for other <- units,
              other.id != unit.id,
              (other.base_unit_id || other.id) == base,
              not Decimal.eq?(factor(other), 0),
              do: {other.code, Decimal.div(factor(unit), factor(other))}

        {rows, truncated?}

      {:error, error} ->
        Logger.warning("Conversions panel for #{unit.code}: #{inspect(error)}")
        {:error, false}
    end
  end

  defp factor(%{factor: nil}), do: Decimal.new(1)
  defp factor(%{factor: factor}), do: factor

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="text-sm">
      <.callout :if={@rows == :error} kind={:error} size={:sm}>
        The other units could not be read.
      </.callout>
      <.callout :if={@truncated?} kind={:info} size={:sm} class="mb-2">
        There are more units than the panel reads; some conversions may be missing.
      </.callout>
      <p :if={@rows == []} class="text-gray-500 dark:text-gray-400">
        No other unit shares a base unit with {@record.code}.
      </p>
      <ul :if={is_list(@rows) and @rows != []} class="space-y-0.5 font-mono">
        <li :for={{code, amount} <- @rows}>
          1 {@record.code} = {amount |> Decimal.normalize() |> Decimal.to_string(:normal)} {code}
        </li>
      </ul>
    </div>
    """
  end
end
