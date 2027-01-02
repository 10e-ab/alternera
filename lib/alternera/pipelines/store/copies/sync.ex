defmodule Alternera.Pipelines.Store.Copies.Sync do
  @moduledoc """
  Makes a node's copy of a persistent store (`Store.Copies`) the same as the
  store in the database, and the first time loads it. Runs in a process of its
  own, one store at a time.

  The size comes first: a store that is too large is not read. Then the sums of
  both sides (`Rows.summary/1`), which for a store nobody writes is all. When
  they differ, the keys with their versions, and the entries of those that
  differ. What the copy had is listed before the database is asked, so that a
  write that comes meanwhile is known to be later: it is left as it is.
  """

  require Logger

  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Store.Copies
  alias Alternera.Pipelines.Store.Copies.Rows
  alias Alternera.Pipelines.Store.Copies.Table

  @batch 500
  @looks 3

  @doc "Which persistent stores there are, and their settings."
  @spec stores() :: :ok | :error
  def stores do
    case Rows.stores() do
      {:ok, stores} ->
        Copies.reconcile(stores)

      {:error, error} ->
        Logger.error("Pipeline store: could not read the persistent stores: #{inspect(error)}")
        :error
    end
  end

  @doc "Compares the copy of `store` with the database, and reads what differs."
  @spec run(Rows.store()) :: :ok
  def run(store) do
    with %{} = before <- Table.copy(store),
         true <- Copies.needed?(before.settings) do
      {generation, result} =
        if Table.kept_count(store) > 0,
          do: {before.generation, :later},
          else: compare(store, before, @looks)

      tell(store, before.told, result)
      Copies.finished(store, generation, result)
    end

    :ok
  end

  # A store that is written all the time differs by what came between the two
  # looks, so it is looked at a few times before its keys are read.
  defp compare({tenant_id, _name} = store, copy, looks) do
    # Before the database is asked: what is missed from here on is in its number.
    generation = generation(store, copy)

    with {:ok, there} <- Rows.summary(store),
         :ok <- fits(store, there, Copies.limits(tenant_id)) do
      {table, _generation} = Copies.begin(store, copy.settings)
      held = held(table)

      cond do
        there == summary(held) -> {generation, :same}
        looks > 1 and map_size(held) > 0 -> compare(store, copy, looks - 1)
        true -> {generation, read(store, table, generation, held)}
      end
    else
      {:too_large, why} -> {generation, {:too_large, why}}
      {:error, error} -> {generation, failed(store, error)}
    end
  rescue
    # The copy was dropped meanwhile.
    ArgumentError -> {copy.generation, :failed}
  end

  defp generation(store, copy) do
    case Table.copy(store) do
      %{generation: generation} -> generation
      nil -> copy.generation
    end
  end

  defp fits(store, there, limits) do
    with {:error, why} <- Copies.too_large(store, there.entries, there.bytes, limits),
         do: {:too_large, why}
  end

  defp held(table) do
    for {key, version, written_ms, _expires, bytes} <-
          Table.outlines(table, System.os_time(:millisecond)),
        into: %{},
        do: {key, {version, written_ms, bytes}}
  end

  # A write made without the database is never the same as what is there.
  defp summary(held) do
    Enum.reduce(held, %{entries: 0, bytes: 0, versions: 0, times: 0}, fn
      {_key, {{number, time, _origin}, written_ms, bytes}}, sum ->
        %{
          entries: sum.entries + 1,
          bytes: sum.bytes + bytes,
          versions: sum.versions + number + time,
          times: sum.times + written_ms
        }
    end)
  end

  defp read(store, table, generation, held) do
    versions =
      Map.merge(
        Table.gone(table),
        Map.new(held, fn {key, {version, _written, _bytes}} -> {key, version} end)
      )

    case Rows.keys(store) do
      {:ok, there} ->
        gone =
          for {key, {version, _written, _bytes}} <- held,
              not is_map_key(there, key),
              do: {key, version}

        differing =
          for {key, {number, written_ms}} <- there,
              not match?({{^number, 0, _origin}, ^written_ms, _bytes}, held[key]),
              do: key

        Copies.take(store, generation, [], gone)
        fetch(store, generation, versions, Enum.chunk_every(differing, @batch))

      {:error, error} ->
        failed(store, error)
    end
  end

  defp fetch(_store, _generation, _versions, []), do: :same

  defp fetch(store, generation, versions, [keys | rest]) do
    with {:ok, entries} <- Rows.entries(store, keys),
         found = for({key, entry} <- entries, do: {key, entry, versions[key]}),
         :ok <- Copies.take(store, generation, found, []) do
      fetch(store, generation, versions, rest)
    else
      # `finished/3` has it compared again.
      :stop -> :same
      {:error, error} -> failed(store, error)
    end
  end

  defp failed({tenant_id, name}, error) do
    Logger.error(
      "Pipeline store: could not read #{name} (tenant #{tenant_id}) into memory: " <>
        inspect(error, limit: 10)
    )

    :failed
  end

  # -- the notice --------------------------------------------------------------

  defp tell({tenant_id, name} = store, told, {:too_large, why}) when told != :too_large do
    SystemNotifications.upsert(
      reference(store),
      :warning,
      "The store #{name} is too large to hold in memory",
      "Its reads go to the database, and while the database is away it refuses reads and " <>
        "writes: #{why}. That ends by itself when it fits again.",
      tenant_id: tenant_id,
      category: :system,
      link: "/pipelines?pipelines_tab=stores&tenant_id=#{tenant_id}",
      link_text: "Stores"
    )
  end

  # The first time too: an earlier run of this node may have said it.
  defp tell({tenant_id, _name} = store, told, :same) when told != :fits,
    do: SystemNotifications.resolve(reference(store), tenant_id: tenant_id, category: :system)

  defp tell(_store, _told, _result), do: :ok

  @doc "The store needs no copy any more, or is gone."
  @spec withdraw_notice(Rows.store()) :: :ok
  def withdraw_notice(store) do
    tell(store, nil, :same)
    :ok
  end

  defp reference({tenant_id, name}), do: "pipeline_store_too_large:#{tenant_id}:#{name}"
end
