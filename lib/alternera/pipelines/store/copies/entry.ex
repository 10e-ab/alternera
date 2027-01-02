defmodule Alternera.Pipelines.Store.Copies.Entry do
  @moduledoc """
  One entry of a persistent store in a node's copy of it (`Store.Copies`), and
  what a write makes of it while the database is away. Pure.

  ## Which write is the newer

  `version` is `{number, time, origin}`. A write the database took has the
  number it gave (`pipeline_store_entry_versions`) and time 0. One made in an
  outage keeps the number of the entry that it changed and has its own time in
  microseconds, so it is above that entry, and below the next write the
  database takes. `origin` says what an outage write was: `:set` for a value
  that replaces what was there, `:add` for increments on top of what the
  database has.

  ## A kept write

  What the node still has to store when the database is back
  (`Copies.WriteBack`), one for each key however often it was written:

    * `{:set, entry}`, the value as it is now;
    * `{:delete, time_ms}`;
    * `{:add, %{by, initial, entry}}`, the sum of this node's increments. They
      are added to the database's value, so that the increments of several nodes
      all count. `entry` is for a key that the database does not have.
  """

  alias Alternera.Pipelines.Store.Ops

  @type version :: {non_neg_integer(), non_neg_integer(), :set | :add | nil}

  @type t :: %{
          version: version(),
          readable: String.t(),
          value: term(),
          bytes: non_neg_integer(),
          written_ms: integer(),
          expires_ms: integer() | nil
        }

  @type kept ::
          {:set, t()}
          | {:delete, integer()}
          | {:add, %{by: number(), initial: number(), entry: t(), expires: :keep | :set}}

  @type operation ::
          {:put, String.t(), term(), map()}
          | {:update, String.t(), term(), map()}
          | :delete

  # Ended for certain, whatever the database's clock says, and told from an
  # entry that ended by its own lifetime.
  @long_ago_days 36_500
  @long_ago_ms @long_ago_days * 86_400_000

  # No JSON value, so nothing a pipeline can store.
  @unreadable :"$unreadable"

  @doc "The value of an entry whose own could not be read: the database's answer for it is an error."
  @spec unreadable() :: atom()
  def unreadable, do: @unreadable

  @doc "How long before it was stored the entry of a delete ended, in days."
  @spec long_ago_days() :: pos_integer()
  def long_ago_days, do: @long_ago_days

  @doc "The version of an entry with the number the database gave its write."
  @spec version(non_neg_integer()) :: version()
  def version(number), do: {number, 0, nil}

  @doc "The live entry at `now_ms`, or nil."
  @spec live(t() | nil, integer()) :: t() | nil
  def live(%{expires_ms: expires} = entry, now_ms) when expires == nil or expires > now_ms,
    do: entry

  def live(_none_or_expired, _now_ms), do: nil

  @doc """
  What `operation` on `key` makes of `current` (the live entry, or nil) in an
  outage, at `now_us`: the answer for the caller, the new entry (`:deleted`, or
  `:same` when nothing changed) and the write to keep. `above` is the version
  the new one has to be above.
  """
  @spec write(operation(), String.t(), t() | nil, version(), map(), pos_integer()) ::
          {:ok, term(), t() | {:deleted, version()} | :same, kept() | nil} | {:error, atom()}
  def write({:put, readable, value, opts}, key, current, above, limits, now_us) do
    if opts.if_absent and current != nil do
      {:error, :store_key_exists}
    else
      age_ms = Map.get(opts, :age_ms, 0)
      now_ms = div(now_us, 1000) - age_ms

      with {:ok, bytes} <- fits(value, key, limits) do
        entry = %{
          version: next(above, now_us, :set),
          readable: readable,
          value: value,
          bytes: bytes,
          written_ms: now_ms,
          expires_ms: expires(opts.ttl_ms, now_ms, limits)
        }

        {:ok, :ok, entry, {:set, entry}}
      end
    end
  end

  def write({:update, readable, mode, opts}, key, current, above, limits, now_us) do
    now_ms = div(now_us, 1000)
    held = if current, do: {:ok, current.value}, else: :none

    with {:ok, value, created} <- Ops.apply(held, mode, opts),
         {:ok, bytes} <- fits(value, key, limits) do
      origin = if adds?(mode, above), do: :add, else: :set

      expires_ms =
        if opts.ttl_ms == nil and not created,
          do: current.expires_ms,
          else: expires(opts.ttl_ms, now_ms, limits)

      entry = %{
        version: next(above, now_us, origin),
        readable: readable,
        value: value,
        bytes: bytes,
        written_ms: now_ms,
        expires_ms: expires_ms
      }

      {:ok, {:ok, value, %{created: created}}, entry, kept(origin, mode, opts, entry)}
    end
  end

  def write(:delete, _key, nil, _above, _limits, _now_us), do: {:ok, {:ok, false}, :same, nil}

  def write(:delete, _key, _current, above, _limits, now_us) do
    {:ok, {:ok, true}, {:deleted, next(above, now_us, :set)}, {:delete, div(now_us, 1000)}}
  end

  # An increment on a value that an outage write has replaced or removed goes on
  # from there, not from the database's.
  defp adds?({:increment, _by}, {_number, _time, :set}), do: false
  defp adds?({:increment, _by}, _above), do: true
  defp adds?(_mode, _above), do: false

  defp kept(:add, {:increment, by}, opts, entry) do
    {:add,
     %{
       by: by,
       initial: opts.initial || 0,
       entry: entry,
       expires: if(opts.ttl_ms == nil, do: :keep, else: :set)
     }}
  end

  defp kept(:set, _mode, _opts, entry), do: {:set, entry}

  @doc "One kept write for a key that had `earlier` kept and is written again."
  @spec keep(kept() | nil, kept()) :: kept()
  def keep({:add, earlier}, {:add, later}) do
    {:add,
     %{
       later
       | by: earlier.by + later.by,
         initial: earlier.initial,
         expires: if(:set in [earlier.expires, later.expires], do: :set, else: :keep)
     }}
  end

  def keep({kind, _}, {:add, later}) when kind in [:set, :delete], do: {:set, later.entry}
  def keep(_earlier, later), do: later

  @doc "When the write that is kept was made, in ms."
  @spec kept_ms(kept()) :: integer()
  def kept_ms({:set, entry}), do: entry.written_ms
  def kept_ms({:delete, ms}), do: ms
  def kept_ms({:add, %{entry: entry}}), do: entry.written_ms

  @doc """
  What `kept` makes of the database's entry, `%{value, written_ms,
  expires_ms}` and whether it is live, or nil: `:newer` when the database's was
  written later, `:mismatch` when an increment meets something that is no
  number, or the value, when it was written, and when it ends. A delete is an
  entry that ended long ago (`long_ago_days/0`), so that an older write of another
  node, stored after it, finds something newer there; the sweeper removes it an
  hour later.
  """
  @spec settle(kept(), map() | nil, integer()) ::
          :newer | :mismatch | {:store, term(), integer(), integer() | nil}
  def settle({:add, add}, %{live?: true} = row, _now_ms) do
    cond do
      not is_number(row.value) ->
        :mismatch

      add.expires == :set ->
        {:store, row.value + add.by, max(row.written_ms, add.entry.written_ms),
         add.entry.expires_ms}

      true ->
        {:store, row.value + add.by, max(row.written_ms, add.entry.written_ms), row.expires_ms}
    end
  rescue
    ArithmeticError -> :mismatch
  end

  def settle({:add, add}, _none_or_ended, _now_ms),
    do: {:store, add.initial + add.by, add.entry.written_ms, add.entry.expires_ms}

  def settle(kept, %{written_ms: written_ms}, now_ms) do
    if written_ms > kept_ms(kept), do: :newer, else: settle(kept, nil, now_ms)
  end

  def settle({:set, entry}, nil, _now_ms),
    do: {:store, entry.value, entry.written_ms, entry.expires_ms}

  def settle({:delete, ms}, nil, now_ms), do: {:store, nil, ms, now_ms - @long_ago_ms}

  # -- helpers -----------------------------------------------------------------

  # The clock can stand still or go back between two writes of one key.
  defp next({number, time, _origin}, now_us, origin), do: {number, max(now_us, time + 1), origin}

  defp fits(value, key, limits) do
    bytes = :erlang.external_size(value) + byte_size(key)

    if bytes > limits.max_value_bytes or bytes > limits.max_bytes,
      do: {:error, :store_value_too_large},
      else: {:ok, bytes}
  end

  defp expires(0, _from, _limits), do: nil
  defp expires(nil, _from, %{ttl_ms: :infinity}), do: nil
  defp expires(nil, from, %{ttl_ms: ms}), do: from + ms
  defp expires(ms, from, _limits), do: from + ms
end
