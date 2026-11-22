defmodule AlterneraProxy.PluginWasmFramework.ClaimingHost do
  @moduledoc """
  A `Plugin.Host` for the port runtime's claim tests: the SDK's test
  host, except that held-bytes claims count against a budget a test sets
  (`set_budget/1`) and are recorded, so a test can see growth claimed,
  refused and given back. Everything else is the SDK's test host's.
  """

  @table __MODULE__
  @own [claim_held_bytes: 2, release_held_bytes: 1]

  for {name, arity} <- AlterneraProxy.Plugin.Test.Host.__info__(:functions),
      {name, arity} not in @own do
    args = Macro.generate_arguments(arity, __MODULE__)
    defdelegate unquote(name)(unquote_splicing(args)), to: AlterneraProxy.Plugin.Test.Host
  end

  @doc "Starts counting with `bytes` of room."
  def set_budget(bytes) do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set])

    :ets.insert(@table, [{:budget, bytes}, {:held, 0}, {:claims, []}])
    :ok
  end

  @doc "The bytes claimed and not given back."
  def held, do: :ets.lookup_element(@table, :held, 2)

  @doc "Every claim made, oldest first."
  def claims, do: @table |> :ets.lookup_element(:claims, 2) |> Enum.reverse()

  def claim_held_bytes(bytes, _factor) do
    [{:budget, budget}] = :ets.lookup(@table, :budget)
    held = held()
    :ets.insert(@table, {:claims, [bytes | :ets.lookup_element(@table, :claims, 2)]})

    if held + bytes > budget do
      {:error, :busy, "no room for #{bytes} bytes"}
    else
      :ets.insert(@table, {:held, held + bytes})
      {:ok, {:claim, bytes}}
    end
  end

  def release_held_bytes({:claim, bytes}) do
    :ets.insert(@table, {:held, held() - bytes})
    :ok
  end

  def release_held_bytes(_other), do: :ok
end
