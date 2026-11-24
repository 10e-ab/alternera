defmodule AlterneraProxy.Resources.Finance.Convert do
  @moduledoc """
  The units of measure's **Convert** action: an amount in one unit, in
  another of the same base unit. It reads the two units with the viewer's
  context and changes nothing.
  """

  use AlterneraProxy.Resource.UI, :handler

  require Logger

  alias AlterneraProxy.Resources.Finance.UnitOfMeasure

  @impl true
  def handle_action(:convert, :resource, %{amount: amount, from: from, to: to}, ctx) do
    with {:ok, from_unit} <- unit(ctx, from),
         {:ok, to_unit} <- unit(ctx, to),
         {:ok, result} <- convert(amount, from_unit, to_unit) do
      {:ok, "#{show(amount)} #{from_unit.code} = #{show(result)} #{to_unit.code}"}
    end
  end

  @doc """
  `amount` of `from` in `to`: `{:ok, decimal}`, or `{:error, message}` when
  the two have different base units or `to` has a factor of 0. The Unit
  converter in the Workbench uses it too.
  """
  @spec convert(Decimal.t(), struct(), struct()) :: {:ok, Decimal.t()} | {:error, String.t()}
  def convert(amount, from, to) do
    with :ok <- same_base(from, to),
         :ok <- not_zero(to) do
      {:ok, amount |> Decimal.mult(factor(from)) |> Decimal.div(factor(to))}
    end
  end

  @doc "A decimal as the converter shows it: no trailing zeros, no exponent."
  @spec show(Decimal.t()) :: String.t()
  def show(decimal), do: decimal |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp unit(ctx, code) do
    case Records.get(ctx, UnitOfMeasure, {:key, String.upcase(String.trim(code))}) do
      {:ok, unit} ->
        {:ok, unit}

      {:error, :not_found} ->
        {:error, "There is no unit #{code}"}

      {:error, error} ->
        Logger.warning("Convert: reading unit #{code} failed: #{inspect(error)}")
        {:error, "Unit #{code} could not be read"}
    end
  end

  # A factor of 0 is allowed (`min: 0`), but nothing converts into it.
  defp not_zero(unit) do
    if Decimal.eq?(factor(unit), 0),
      do: {:error, "#{unit.code} has a factor of 0; nothing converts into it"},
      else: :ok
  end

  defp same_base(a, b) do
    if base(a) == base(b),
      do: :ok,
      else: {:error, "#{a.code} and #{b.code} have different base units"}
  end

  defp base(unit), do: unit.base_unit_id || unit.id
  defp factor(%{factor: nil}), do: Decimal.new(1)
  defp factor(%{factor: factor}), do: factor
end
