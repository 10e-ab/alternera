defmodule Alternera.Pipelines.Store.Copies.WriteBack do
  @moduledoc """
  Stores in the database what was written to this node's copies of persistent
  stores while it was away (`Store.Copies`). Each key is claimed, so that it is
  stored once.

  Live traffic goes first: it waits for what the recordings on disk wait for
  (`RecordingSpool.Replayer.reason_to_wait/1`). An operation on a key that is
  still kept does not wait for that, and stores the key itself first
  (`settle/3`): what it then finds in the database has this node's writes in it.

  Of two writes the later wins, by the time they were made; increments are
  added to what is there (`Copies.Entry.settle/3`). A write that the
  database will never take, such as one of a deleted tenant, is dropped and
  logged. One that it refuses for another reason of its own is tried again
  later, after the others.
  """

  require Logger

  alias Alternera.Pipelines.Store.Copies
  alias Alternera.Pipelines.Store.Copies.Rows
  alias Alternera.Pipelines.Store.Copies.Table
  alias Alternera.Pipelines.Store.ReadCache
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Proxy.DatabaseHealth.Waiting
  alias Alternera.Proxy.RecordingSpool.Replayer
  alias Alternera.StepWait

  @batch 100
  @wait_ms 1_000
  @again_ms 10_000
  @soon_ms 2_000
  @busy_ms 20
  @busy_times 100

  @doc "Stores what is kept. `{:wait, ms}` when it had to leave some for later."
  @spec run((term() -> {atom() | nil, term()})) :: :ok | {:wait, pos_integer()}
  def run(reason_to_wait \\ &Replayer.reason_to_wait/1), do: run(nil, nil, {0, 0}, reason_to_wait)

  # `done` counts the stored, and the refused, which stay kept.
  defp run(previous, load, {stored, refused} = done, reason_to_wait) do
    case {Table.kept_keys(previous, @batch), reason_to_wait.(load)} do
      {[], _load} ->
        if stored > 0,
          do: Logger.info("Pipeline store: #{stored} writes made without the database are stored")

        cond do
          refused > 0 -> {:wait, @again_ms}
          Table.kept?() -> {:wait, @wait_ms}
          true -> :ok
        end

      {_keys, {reason, _load}} when reason != nil ->
        {:wait, @wait_ms}

      {keys, {nil, load}} ->
        case Enum.reduce_while(keys, done, &store_next/2) do
          :failed -> {:wait, @again_ms}
          done -> run(List.last(keys), load, done, reason_to_wait)
        end
    end
  end

  defp store_next(key, {stored, refused} = done) do
    case store(key, &Rows.store/3) do
      :ok -> {:cont, {stored + 1, refused}}
      :none -> {:cont, done}
      :busy -> {:cont, done}
      # The others can still be stored.
      :refused -> {:cont, {stored, refused + 1}}
      :error -> {:halt, :failed}
    end
  end

  @doc """
  Before an operation of the database's on `key`: has what is kept for it
  stored. An error when it could not be.
  """
  @spec settle(String.t(), String.t(), String.t()) :: :ok | :error
  def settle(store_key, name, key) do
    kept_key = {{Scope.config_tenant(store_key), name}, {store_key, key}}

    if Table.kept?() and Table.kept(kept_key) != nil,
      do: StepWait.run(fn -> settle_key(kept_key, @busy_times) end),
      else: :ok
  end

  defp settle_key(key, times) do
    case Table.kept(key) && store(key, &store_soon/3) do
      :busy when times > 0 ->
        Process.sleep(@busy_ms)
        settle_key(key, times - 1)

      result when result in [:busy, :refused, :error] ->
        :error

      _stored_or_none ->
        :ok
    end
  end

  # Somebody waits for it, for as long as for any other statement of a store.
  defp store_soon(store, key, write) do
    case Waiting.ask_patiently(fn -> Rows.store(store, key, write, @soon_ms) end) do
      {:answer, answer} -> answer
      {:failed, reason} -> {:error, reason}
    end
  end

  defp store({{_tenant_id, name} = store, {store_key, stored_key} = entry_key} = key, how) do
    with {:ok, write} <- Copies.claim(key) do
      {result, answer} = outcome(key, how.(store, entry_key, write))
      ReadCache.drop({store_key, name, stored_key})
      Copies.settled(key, result)
      answer
    end
  end

  defp outcome(_key, {:ok, %{} = entry}), do: {entry, :ok}
  defp outcome(_key, {:ok, :newer}), do: {:other, :ok}

  defp outcome(key, {:ok, :mismatch}) do
    dropped(key, "it adds to a value that is no number now")
    {:other, :ok}
  end

  # The tenant is gone, or the row is refused for what it is.
  defp outcome(key, {:error, %Postgrex.Error{postgres: %{code: code}}})
       when code in [
              :foreign_key_violation,
              :character_not_in_repertoire,
              :untranslatable_character,
              :program_limit_exceeded,
              :datetime_field_overflow
            ] do
    dropped(key, to_string(code))
    {:other, :ok}
  end

  defp outcome({{tenant_id, name}, _key}, {:error, error}) do
    Logger.error(
      "Pipeline store: a write to #{name} (tenant #{tenant_id}) made without the database " <>
        "could not be stored and is tried again: #{inspect(error, limit: 10)}"
    )

    {:again, if(about_the_row?(error), do: :refused, else: :error)}
  end

  # By the class of the error: data, integrity, a limit, or a lock on the row.
  # Anything else, such as a server that shuts down, would meet every key.
  defp about_the_row?(%Postgrex.Error{
         postgres: %{pg_code: <<class::binary-size(2), _::binary>>}
       }),
       do: class in ["22", "23", "54", "55"]

  defp about_the_row?(_error), do: false

  defp dropped({{tenant_id, name}, _key}, why) do
    Logger.error(
      "Pipeline store: a write to #{name} (tenant #{tenant_id}) made without the database " <>
        "was not stored: #{why}"
    )
  end
end
