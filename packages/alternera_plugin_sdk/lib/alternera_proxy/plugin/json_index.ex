defmodule AlterneraProxy.Plugin.JsonIndex do
  @moduledoc """
  A sparse index of a JSON text: where its large values start and end, so
  a reader can find a value without decoding the text
  (`Plugin.JsonDoc`).

  One pass over the text, which may come in pieces cut anywhere (a body
  read from its spool file), builds it and validates the text with `:json`
  in the same pass, keeping nothing of the values. The index records:

    * the root value's start and end, without the whitespace around it;
    * every value of at least `min_entry_bytes` (4,096 by default): an
      object, an array, a string, a number. A smaller value is found by
      scanning it, which costs less than storing it;
    * for each such object or array, its number of children (an object's
      members) and the offset of every `checkpoint_every`-th child (32 by
      default): child 0, 32, 64, … (a member's offset is its key's).

  On 10 MB of JSON records the index is a few kilobytes, and building it
  costs about as much as a quarter of a `:json` decode. A value under
  `min_entry_bytes` holds only values under it, so a reader that reads
  that many bytes from a value's start has the whole value.

  The index is one binary, shared between processes without a copy:

      <<"JIX1", min_entry::32, every::32, size::64, root_start::64,
        root_end::64, count::32, entries::binary-size(count * 32),
        checkpoints::binary>>

  with each entry `<<start::64, stop::64, children::64, at::32,
  checkpoints::32>>`, sorted by `start` (`stop` is the offset after the
  value), and `at` the position of its first checkpoint among the 64-bit
  offsets that follow the entries.
  """

  @magic "JIX1"
  @header_bytes 40
  @entry_bytes 32
  @min_entry_bytes 4_096
  @checkpoint_every 32

  @ws [?\s, ?\t, ?\n, ?\r]

  @typedoc "An index (`build/2`, `finish/1`)."
  @type t :: binary()

  defmodule Scanner do
    @moduledoc false
    # The scan between pieces. `stack` holds the open objects and arrays,
    # innermost first, each `{start, kind, children, checkpoints, key?}`
    # (`key?`: an object's next value is a member's key); `mode` is where
    # the last piece ended (between values, inside a string, inside a
    # number or literal); `json` is the validation's state.
    defstruct pos: 0,
              stack: [],
              mode: :between,
              entries: [],
              root: nil,
              min_entry: 4_096,
              every: 32,
              json: :start,
              validate: true,
              error: nil
  end

  @doc """
  A scanner before the first byte. Options: `:min_entry_bytes` and
  `:checkpoint_every` (tests use small ones to exercise the index on small
  texts).
  """
  @spec new(keyword()) :: Scanner.t()
  def new(opts \\ []) do
    %Scanner{
      min_entry: Keyword.get(opts, :min_entry_bytes, @min_entry_bytes),
      every: Keyword.get(opts, :checkpoint_every, @checkpoint_every)
    }
  end

  @doc "The next piece of the text."
  @spec feed(Scanner.t(), binary()) :: Scanner.t()
  def feed(%Scanner{error: nil} = st, piece) when is_binary(piece) do
    st = if st.validate, do: %{st | json: validate(st.json, piece)}, else: st
    base = st.pos
    st = %{scan(piece, base, st) | pos: base + byte_size(piece)}
    if st.json == :invalid, do: %{st | error: :not_json}, else: st
  end

  def feed(%Scanner{} = st, _piece), do: st

  @doc """
  After the last piece: `{:ok, index}`, or `{:error, :not_json}` for a
  text `:json` does not accept (an empty one included).
  """
  @spec finish(Scanner.t()) :: {:ok, t()} | {:error, :not_json}
  def finish(%Scanner{error: nil} = st) do
    st =
      case st.mode do
        {:scalar, start} -> value_done(st, start, st.pos)
        :between -> st
        {:string, _start, _escape} -> %{st | error: :not_json}
      end

    with %Scanner{error: nil, stack: [], root: {_, stop}} = st when is_integer(stop) <- st,
         :done <- validate_end(st.json) do
      {:ok, encode(st)}
    else
      _invalid -> {:error, :not_json}
    end
  end

  def finish(%Scanner{}), do: {:error, :not_json}

  @doc "The index of a whole text: `new/1`, one `feed/2`, `finish/1`."
  @spec build(binary(), keyword()) :: {:ok, t()} | {:error, :not_json}
  def build(text, opts \\ []) when is_binary(text) do
    opts |> new() |> feed(text) |> finish()
  end

  @doc """
  The entries of the values in `fragment`, text that holds whole values
  but need not be one JSON value (`,"key":{...}`, what an edit inserts,
  `Plugin.JsonDoc`), each `{start, stop, children, checkpoints}` with
  offsets from `at`, sorted by start. The text is not validated: the
  caller made it.
  """
  @spec entries_of(binary(), non_neg_integer(), keyword()) :: [entry()]
  def entries_of(fragment, at, opts \\ []) when is_binary(fragment) do
    st = %{new(opts) | validate: false}
    st = feed(st, "[" <> fragment <> "]")

    for {start, stop, children, cps} <- Enum.sort_by(st.entries, &elem(&1, 0)),
        start > 0,
        do: {start - 1 + at, stop - 1 + at, children, Enum.map(cps, &(&1 - 1 + at))}
  end

  @typedoc "An entry as `entries/1` lists it."
  @type entry ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), [non_neg_integer()]}

  @doc """
  The index's parts: `{min_entry_bytes, checkpoint_every, size, {root_start,
  root_stop}, entries}`, the entries sorted by start, each with its
  checkpoints' offsets; `assemble/1` builds an index from them.
  """
  @spec parts(t()) ::
          {pos_integer(), pos_integer(), non_neg_integer(),
           {non_neg_integer(), non_neg_integer()}, [entry()]}
  def parts(index) do
    <<@magic, min::32, every::32, size::64, root_start::64, root_stop::64, count::32,
      rest::binary>> = index

    rows_bytes = count * @entry_bytes
    <<rows::binary-size(^rows_bytes), cps::binary>> = rest

    entries =
      for <<start::64, stop::64, children::64, at::32, n::32 <- rows>> do
        skip = at * 8
        len = n * 8
        <<_::binary-size(^skip), offsets::binary-size(^len), _::binary>> = cps
        {start, stop, children, for(<<offset::64 <- offsets>>, do: offset)}
      end

    {min, every, size, {root_start, root_stop}, entries}
  end

  @doc "The index `parts/1` took apart (entries sorted by start)."
  @spec assemble(
          {pos_integer(), pos_integer(), non_neg_integer(),
           {non_neg_integer(), non_neg_integer()}, [entry()]}
        ) :: t()
  def assemble({min, every, size, {root_start, root_stop}, entries}) do
    encode(%Scanner{
      min_entry: min,
      every: every,
      pos: size,
      root: {root_start, root_stop},
      entries: entries
    })
  end

  ## Reading an index

  @doc "The text's size in bytes."
  @spec size(t()) :: non_neg_integer()
  def size(<<@magic, _::64, size::64, _::binary>>), do: size

  @doc "The root value's start and the offset after it."
  @spec root(t()) :: {non_neg_integer(), non_neg_integer()}
  def root(<<@magic, _::128, start::64, stop::64, _::binary>>), do: {start, stop}

  @doc "Values under this many bytes have no entry."
  @spec min_entry_bytes(t()) :: pos_integer()
  def min_entry_bytes(<<@magic, min::32, _::binary>>), do: min

  @doc "Every how many children a checkpoint is kept."
  @spec checkpoint_every(t()) :: pos_integer()
  def checkpoint_every(<<@magic, _::32, every::32, _::binary>>), do: every

  @doc "The number of entries."
  @spec count(t()) :: non_neg_integer()
  def count(<<@magic, _::256, count::32, _::binary>>), do: count

  @doc """
  The entry of the value that starts at `start`: `{stop, children, at,
  checkpoints}`, or nil for a value too small to have one.
  """
  @spec entry(t(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil
  def entry(index, start), do: search(index, start, 0, count(index) - 1)

  defp search(_index, _start, low, high) when low > high, do: nil

  defp search(index, start, low, high) do
    mid = div(low + high, 2)
    skip = @header_bytes + mid * @entry_bytes

    <<_::binary-size(^skip), at_start::64, stop::64, children::64, at::32, cps::32, _::binary>> =
      index

    cond do
      at_start == start -> {stop, children, at, cps}
      at_start < start -> search(index, start, mid + 1, high)
      true -> search(index, start, low, mid - 1)
    end
  end

  @doc "The offset of an entry's `n`-th checkpoint (`entry/2`'s `at`)."
  @spec checkpoint(t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def checkpoint(index, at, n) do
    skip = @header_bytes + count(index) * @entry_bytes + (at + n) * 8
    <<_::binary-size(^skip), offset::64, _::binary>> = index
    offset
  end

  ## The scan
  #
  # A piece is walked byte by byte as a binary match, its absolute offset
  # in `p`; the struct changes only where a value starts or ends.

  defp scan(bin, p, %Scanner{mode: :between} = st), do: between(bin, p, st)

  defp scan(bin, p, %Scanner{mode: {:string, start, true}} = st) do
    case bin do
      <<>> -> st
      <<_escaped, rest::binary>> -> string(rest, p + 1, start, %{st | mode: :between})
    end
  end

  defp scan(bin, p, %Scanner{mode: {:string, start, false}} = st),
    do: string(bin, p, start, %{st | mode: :between})

  defp scan(bin, p, %Scanner{mode: {:scalar, start}} = st),
    do: scalar(bin, p, start, %{st | mode: :between})

  defp between(<<c, rest::binary>>, p, st) when c in @ws or c == ?, or c == ?:,
    do: between(rest, p + 1, st)

  defp between(<<?", rest::binary>>, p, st), do: string(rest, p + 1, p, value_start(st, p))

  defp between(<<c, rest::binary>>, p, st) when c in [?{, ?[] do
    st = value_start(st, p)
    kind = if c == ?{, do: :object, else: :array
    between(rest, p + 1, %{st | stack: [{p, kind, 0, [], kind == :object} | st.stack]})
  end

  defp between(<<c, rest::binary>>, p, st) when c in [?}, ?]] do
    case st.stack do
      [{start, kind, children, cps, _key?} | stack]
      when (c == ?} and kind == :object) or (c == ?] and kind == :array) ->
        st = %{st | stack: stack}
        between(rest, p + 1, container_done(st, start, p + 1, children, cps))

      _mismatch ->
        %{st | error: :not_json}
    end
  end

  defp between(<<_c, rest::binary>>, p, st), do: scalar(rest, p + 1, p, value_start(st, p))
  defp between(<<>>, _p, st), do: %{st | mode: :between}

  defp string(<<?", rest::binary>>, p, start, st),
    do: between(rest, p + 1, value_done(st, start, p + 1))

  defp string(<<?\\, _escaped, rest::binary>>, p, start, st), do: string(rest, p + 2, start, st)
  defp string(<<?\\>>, _p, start, st), do: %{st | mode: {:string, start, true}}
  defp string(<<_c, rest::binary>>, p, start, st), do: string(rest, p + 1, start, st)
  defp string(<<>>, _p, start, st), do: %{st | mode: {:string, start, false}}

  defp scalar(<<c, _rest::binary>> = bin, p, start, st)
       when c in @ws or c in [?,, ?:, ?}, ?]] or c in [?", ?{, ?[],
       do: between(bin, p, value_done(st, start, p))

  defp scalar(<<_c, rest::binary>>, p, start, st), do: scalar(rest, p + 1, start, st)
  defp scalar(<<>>, _p, start, st), do: %{st | mode: {:scalar, start}}

  # A value begins at `p`: the root, an array's element, an object's key
  # (a member, counted) or a member's value (not counted).
  defp value_start(%Scanner{stack: []} = st, p) do
    case st.root do
      nil -> %{st | root: {p, nil}}
      _second -> %{st | error: :not_json}
    end
  end

  defp value_start(%Scanner{stack: [{start, :object, n, cps, false} | rest]} = st, _p),
    do: %{st | stack: [{start, :object, n, cps, true} | rest]}

  defp value_start(%Scanner{stack: [{start, kind, n, cps, _key?} | rest], every: every} = st, p) do
    cps = if rem(n, every) == 0, do: [p | cps], else: cps
    %{st | stack: [{start, kind, n + 1, cps, false} | rest]}
  end

  # A string, number or literal ends at `stop`.
  defp value_done(st, start, stop) do
    st = if stop - start >= st.min_entry, do: add_entry(st, start, stop, 0, []), else: st
    root_done(st, start, stop)
  end

  defp container_done(st, start, stop, children, cps) do
    st =
      if stop - start >= st.min_entry,
        do: add_entry(st, start, stop, children, cps),
        else: st

    root_done(st, start, stop)
  end

  defp add_entry(st, start, stop, children, cps),
    do: %{st | entries: [{start, stop, children, :lists.reverse(cps)} | st.entries]}

  defp root_done(%Scanner{stack: [], root: {start, nil}} = st, start, stop),
    do: %{st | root: {start, stop}}

  defp root_done(st, _start, _stop), do: st

  ## Validation: `:json` over the same pieces, keeping no value

  @decoders %{
    array_start: &__MODULE__.drop_start/1,
    array_push: &__MODULE__.drop_push/2,
    array_finish: &__MODULE__.drop_finish/2,
    object_start: &__MODULE__.drop_start/1,
    object_push: &__MODULE__.drop_push/3,
    object_finish: &__MODULE__.drop_finish/2
  }

  @doc false
  def drop_start(_parent), do: :ok
  @doc false
  def drop_push(_value, acc), do: acc
  @doc false
  def drop_push(_key, _value, acc), do: acc
  @doc false
  def drop_finish(_acc, parent), do: {nil, parent}

  defp validate(:invalid, _piece), do: :invalid
  defp validate(:done, piece), do: if(whitespace?(piece), do: :done, else: :invalid)

  defp validate(:start, piece), do: json_step(fn -> :json.decode_start(piece, :ok, @decoders) end)

  defp validate({:continue, state}, piece),
    do: json_step(fn -> :json.decode_continue(piece, state) end)

  defp validate_end({:continue, state}) do
    case json_step(fn -> :json.decode_continue(:end_of_input, state) end) do
      :done -> :done
      _other -> :invalid
    end
  end

  defp validate_end(state), do: state

  defp json_step(fun) do
    case fun.() do
      {:continue, state} -> {:continue, state}
      {_value, :ok, rest} -> if whitespace?(rest), do: :done, else: :invalid
    end
  rescue
    _not_json in [ErlangError, ArgumentError] -> :invalid
  end

  defp whitespace?(<<c, rest::binary>>) when c in @ws, do: whitespace?(rest)
  defp whitespace?(<<>>), do: true
  defp whitespace?(_other), do: false

  ## The index binary

  defp encode(%Scanner{entries: entries, root: {root_start, root_stop}} = st) do
    entries = Enum.sort_by(entries, &elem(&1, 0))

    {rows, cps, _at} =
      Enum.reduce(entries, {[], [], 0}, fn {start, stop, children, offsets}, {rows, cps, at} ->
        n = length(offsets)
        row = <<start::64, stop::64, children::64, at::32, n::32>>
        {[row | rows], [Enum.map(offsets, &<<&1::64>>) | cps], at + n}
      end)

    IO.iodata_to_binary([
      @magic,
      <<st.min_entry::32, st.every::32, st.pos::64, root_start::64, root_stop::64,
        length(entries)::32>>,
      :lists.reverse(rows),
      :lists.reverse(cps)
    ])
  end
end
