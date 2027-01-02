defmodule Alternera.Plugins.Script.StartingHeap do
  @moduledoc """
  A Script step's "Starting heap" setting, `starting_heap_kib`: the KiB of
  heap each call's process starts with, in place of what `Script.Sandbox`
  picks for it (256 KiB, or one sized to the body when the script builds
  the whole body as Lua values up front).

  A process that starts small collects garbage each time it outgrows its
  heap; one that starts at what the script comes to use does not. It is
  memory the call takes at once and keeps, used or not, so:

    * it is at most 1/32 of the call's memory limit (`words/2`), 4 MiB at
      the default 128. A garbage collection copies the heap and the VM
      counts the copies against the limit, and a heap grows in larger steps
      from a larger start, so a script that holds a lot reached its limit
      sooner: from 1/8 it held up to 31 % fewer table rows and a record
      worker was stopped at limits the automatic start got through; from
      1/32 none was at limits of 5 MiB and up (under that some bodies stop
      it from either start), and at 8 MiB and up a script held at least
      92 % of the rows;
    * one over 1 MiB is reserved from the application's memory before the
      call (`reserved_bytes/2`). Below that it is near what a call starts
      with by itself, which is not reserved either.

  The VM rounds a heap up to its next size: measured, at most 62 % more
  under 8 MiB (4 MiB becomes 6.4) and 20 % above. The reservation is of the
  number set, an estimate as every step's is.
  """

  @kib 1_024
  @min_kib 32
  @max_kib 262_144
  @unreserved_bytes 1_048_576

  @typedoc "A checked setting; nil is Automatic."
  @type t :: pos_integer() | nil

  @doc "The least and the most it takes, in KiB."
  @spec range() :: {pos_integer(), pos_integer()}
  def range, do: {@min_kib, @max_kib}

  @doc "The setting's field in `Plugins.Script.settings_schema/0`."
  @spec schema_field() :: Alternera.Plugin.schema_field()
  def schema_field do
    %{
      key: "starting_heap_kib",
      configurable: false,
      type: :integer,
      required: false,
      range: range(),
      description:
        "The KiB of heap a call starts with, at most 1/32 of its memory limit. Absent: automatic."
    }
  end

  @doc "The heap to start with under `kib`, in words, for a call held to `max_heap` words."
  @spec words(pos_integer(), pos_integer()) :: pos_integer()
  def words(kib, max_heap),
    do: min(div(kib * @kib, :erlang.system_info(:wordsize)), div(max_heap, 32))

  @doc """
  The most the automatic start may be for a call held to `max_heap` words,
  in words: an eighth. Calls that started at a half, a quarter or a sixth
  of their limit were killed at a collection however little they held.
  """
  @spec most_words(pos_integer()) :: pos_integer()
  def most_words(max_heap), do: div(max_heap, 8)

  @doc "What of it is reserved before the call, in bytes: all of it, or 0 up to 1 MiB."
  @spec reserved_bytes(t(), pos_integer()) :: non_neg_integer()
  def reserved_bytes(nil, _max_heap), do: 0

  def reserved_bytes(kib, max_heap) do
    bytes = words(kib, max_heap) * :erlang.system_info(:wordsize)
    if bytes > @unreserved_bytes, do: bytes, else: 0
  end
end
