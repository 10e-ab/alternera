defmodule AlterneraProxy.Pipelines.Store.Ops do
  @moduledoc """
  The arithmetic of a store update (spec 062, FR-044), pure: what
  `Store.Writer` applies under its tenant's serialisation, and what a dry
  run computes from the value it read without writing
  (`Store.preview_update/5`).
  """

  @doc """
  The new value of an update, given the current value (`{:ok, value}`
  or `:none`): `{:ok, new_value, created?}` or `{:error, reason}`.
  """
  @spec apply({:ok, term()} | :none, AlterneraProxy.Pipelines.Store.update_mode(), map()) ::
          {:ok, term(), boolean()}
          | {:error, :store_key_not_found | :store_type_mismatch | :store_value_too_large}
  def apply(current, mode, opts) do
    with {:ok, base, created} <- base(current, mode, opts),
         {:ok, value} <- apply_mode(mode, base) do
      {:ok, value, created}
    end
  end

  defp base({:ok, value}, _mode, _opts), do: {:ok, value, false}
  defp base(:none, {:replace, _value}, _opts), do: {:error, :store_key_not_found}
  defp base(:none, _mode, %{create_if_missing: false}), do: {:error, :store_key_not_found}
  defp base(:none, {:increment, _by}, opts), do: {:ok, initial(opts, 0), true}
  defp base(:none, {:merge, _map}, opts), do: {:ok, initial(opts, %{}), true}

  # Only a missing initial takes the default: `false` is a value (and
  # fails the update's type check), not "none given".
  defp initial(opts, default) do
    case Map.get(opts, :initial) do
      nil -> default
      value -> value
    end
  end

  defp apply_mode({:replace, value}, _current), do: {:ok, value}

  # Two large floats overflow: the result cannot be held, and the
  # writer must answer rather than crash.
  defp apply_mode({:increment, by}, current) when is_number(current) and is_number(by) do
    {:ok, current + by}
  rescue
    ArithmeticError -> {:error, :store_value_too_large}
  end

  defp apply_mode({:merge, %{} = extra}, %Jason.OrderedObject{values: values}),
    do: {:ok, Map.merge(Map.new(values), extra)}

  defp apply_mode({:merge, %{} = extra}, %{} = current) when not is_struct(current),
    do: {:ok, Map.merge(current, extra)}

  defp apply_mode(_mode, _current), do: {:error, :store_type_mismatch}
end
