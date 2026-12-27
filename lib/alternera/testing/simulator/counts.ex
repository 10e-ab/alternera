defmodule Alternera.Testing.Simulator.Counts do
  @moduledoc """
  What happens in a run, counted where it happens.

  Every node counts in its own ETS table, by the second of the run, and the
  run's process takes the counts of all nodes each second (`take/1`) and adds
  them up (`Simulator.Results`). A count is a number that can be added to
  another node's, a response time too: it is counted in the bucket it falls
  in, and buckets are added.

  A bucket is a quarter of a doubling wide, so a percentile read from them is
  at most a fifth too high.
  """

  @table :simulator_counts

  @type key :: {non_neg_integer(), atom(), term(), term()}

  @doc "Creates the table; its owner is `Simulator.Registry`."
  @spec create_table() :: :ok
  def create_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :public, write_concurrency: :auto])
    end

    :ok
  end

  @doc "Adds `fields` (`{field, amount}`) to `kind` and `key` in second `second` of the run."
  @spec add(String.t(), non_neg_integer(), atom(), term(), [{term(), non_neg_integer()}]) :: :ok
  def add(run_id, second, kind, key, fields) do
    Enum.each(fields, fn {field, amount} ->
      row = {run_id, second, kind, key, field}
      :ets.update_counter(@table, row, {2, amount}, {row, 0})
    end)
  rescue
    # The table went with the registry, which ends every run it knew.
    ArgumentError -> :ok
  end

  @doc "This node's counts of the run since the last call, taken out of the table."
  @spec take(String.t()) :: [{key(), non_neg_integer()}]
  def take(run_id) do
    @table
    |> :ets.select([
      {{{run_id, :"$1", :"$2", :"$3", :"$4"}, :_}, [{:is_integer, :"$1"}],
       [{{:"$1", :"$2", :"$3", :"$4"}}]}
    ])
    |> Enum.flat_map(fn {second, kind, key, field} ->
      case :ets.take(@table, {run_id, second, kind, key, field}) do
        [{_row, amount}] -> [{{second, kind, key, field}, amount}]
        [] -> []
      end
    end)
  end

  @doc """
  Whether `key` is among the first `max` keys of the run's calls on this node,
  taking a free place when there is one.
  """
  @spec known?(String.t(), term(), pos_integer()) :: boolean()
  def known?(run_id, key, max) do
    row = {run_id, :known, :call, key, :place}

    :ets.member(@table, row) or
      (:ets.update_counter(
         @table,
         {run_id, :known, :places},
         {2, 1},
         {{run_id, :known, :places}, 0}
       ) <=
         max and
         :ets.insert(@table, {row, 1}))
  rescue
    ArgumentError -> false
  end

  @doc "Drops what is left of the run on this node."
  @spec drop(String.t()) :: :ok
  def drop(run_id) do
    :ets.match_delete(@table, {{run_id, :_, :_, :_, :_}, :_})
    :ets.delete(@table, {run_id, :known, :places})
    :ok
  end

  @doc "The bucket a time of `us` microseconds falls in."
  @spec bucket(number()) :: non_neg_integer()
  def bucket(us) when us < 1, do: 0
  def bucket(us), do: us |> :math.log2() |> Kernel.*(4) |> ceil()

  @doc "The longest time in `bucket`, in milliseconds."
  @spec bucket_ms(non_neg_integer()) :: float()
  def bucket_ms(bucket), do: :math.pow(2, bucket / 4) / 1000

  @doc "The time `share` (0.0 to 1.0) of the counted times were within, in ms, or nil."
  @spec percentile(%{non_neg_integer() => pos_integer()}, float()) :: float() | nil
  def percentile(buckets, _share) when map_size(buckets) == 0, do: nil

  def percentile(buckets, share) do
    wanted = ceil(Enum.sum(Map.values(buckets)) * share)

    buckets
    |> Enum.sort()
    |> Enum.reduce_while(0, fn {bucket, amount}, seen ->
      if seen + amount >= wanted,
        do: {:halt, {:at, bucket}},
        else: {:cont, seen + amount}
    end)
    |> then(fn {:at, bucket} -> bucket_ms(bucket) end)
  end
end
