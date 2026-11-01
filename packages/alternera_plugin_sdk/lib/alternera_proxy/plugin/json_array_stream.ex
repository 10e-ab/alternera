defmodule AlterneraProxy.Plugin.JsonArrayStream do
  @moduledoc """
  Splits a top-level JSON array that arrives in pieces into its elements'
  text, so a step can work on a large array an element at a time: the Map
  plugin's `each` over the root and a Script's `each(record)` stream through
  it. Pieces may be cut anywhere, inside a string
  or an escape included.

  It tracks only what the array's shape needs: strings (with escapes), the
  nesting depth, and the commas and the closing bracket at the top level.
  Each element's text is handed back whole, without the whitespace around
  it, for the caller to decode (`Plugin.JsonPath.decode/1`), which judges
  it: `[1 2]` is one element, `1 2`, that does not decode. The scanner
  judges the array: an empty element (`[1,]`, `[,1]`), a `}` at the top
  level (`[1}`), anything but
  whitespace after the closing bracket, and a body that ends inside the
  array are errors.

  An array inside a larger document (`Plugins.Script.JsonPathSeek` found where
  it begins) is scanned with `opened: true`, from the byte after its `[`,
  and `trailing: :pass`: what follows its `]` is not judged but kept, for
  `take_tail/1`, as are the bytes of every later piece.

  A body whose first byte that is not whitespace is not `[` is no array:
  `feed/2` answers `{:not_array, bytes}` with every byte fed so far, for
  the caller to send on as it came. Memory is bounded by the largest
  element, which is held until it is complete, and an element (or the
  whitespace before the array) over `:max_element_bytes` (default
  #{16 * 1024 * 1024} bytes, the per-stream send-queue cap) is refused
  with `:element_too_large`: a streamed body passes no hold cap, and an
  element is decoded whole in memory.
  """

  defstruct phase: :start,
            seen: [],
            depth: 1,
            string?: false,
            escape?: false,
            current: [],
            current_bytes: 0,
            started?: false,
            after_comma?: false,
            trailing: :refuse,
            tail: [],
            max: 16 * 1024 * 1024

  @type t :: %__MODULE__{}

  @ws ~c" \t\n\r"

  @doc """
  A scanner before the first byte (`max_element_bytes:` to change the cap);
  `opened: true` for one that starts after the array's `[`, `trailing:
  :pass` to keep what follows the array rather than refuse it.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      max: Keyword.get(opts, :max_element_bytes, %__MODULE__{}.max),
      phase: if(Keyword.get(opts, :opened, false), do: :elements, else: :start),
      trailing: Keyword.get(opts, :trailing, :refuse)
    }
  end

  @doc """
  The next piece: `{:ok, elements, scanner}` with the elements it
  completed, `{:not_array, bytes}` for a body that is no array (every byte
  fed so far), or `{:error, reason}`.
  """
  @spec feed(t(), binary()) :: {:ok, [binary()], t()} | {:not_array, binary()} | {:error, atom()}
  def feed(%__MODULE__{phase: :start} = st, bytes) do
    case skip_ws(bytes) do
      <<>> ->
        seen_whitespace(st, bytes)

      <<"[", rest::binary>> ->
        scan(rest, %{st | phase: :elements, seen: [], current_bytes: 0}, nil, [])

      _other ->
        {:not_array, IO.iodata_to_binary([st.seen, bytes])}
    end
  end

  def feed(%__MODULE__{phase: :elements} = st, bytes) do
    seg = if st.started?, do: bytes
    scan(bytes, st, seg, [])
  end

  def feed(%__MODULE__{phase: :done, trailing: :pass} = st, bytes),
    do: {:ok, [], %{st | tail: [st.tail, bytes]}}

  def feed(%__MODULE__{phase: :done} = st, bytes) do
    if skip_ws(bytes) == <<>>, do: {:ok, [], st}, else: {:error, :text_after_array}
  end

  defp seen_whitespace(st, bytes) do
    st = %{st | seen: [st.seen, bytes], current_bytes: st.current_bytes + byte_size(bytes)}
    if st.current_bytes > st.max, do: {:error, :element_too_large}, else: {:ok, [], st}
  end

  @doc "Whether the array's closing bracket has been read."
  @spec closed?(t()) :: boolean()
  def closed?(%__MODULE__{phase: phase}), do: phase == :done

  @doc "With `trailing: :pass`, the bytes after the array kept so far, and the scanner without them."
  @spec take_tail(t()) :: {binary(), t()}
  def take_tail(%__MODULE__{tail: tail} = st), do: {IO.iodata_to_binary(tail), %{st | tail: []}}

  @doc "Whether the array's opening bracket has been read."
  @spec opened?(t()) :: boolean()
  def opened?(%__MODULE__{phase: phase}), do: phase != :start

  @doc "The whitespace read before the array began (nothing once it has)."
  @spec pending(t()) :: binary()
  def pending(%__MODULE__{phase: :start, seen: seen}), do: IO.iodata_to_binary(seen)
  def pending(%__MODULE__{}), do: <<>>

  @doc """
  After the last piece: `:ok` when the array was closed, `:not_array` for
  a body that was empty or only whitespace, `{:error, reason}` for one that
  ended inside the array.
  """
  @spec finish(t()) :: :ok | :not_array | {:error, atom()}
  def finish(%__MODULE__{phase: :done}), do: :ok
  def finish(%__MODULE__{phase: :start}), do: :not_array
  def finish(%__MODULE__{}), do: {:error, :array_not_closed}

  # `seg` is the rest of the piece where the current element's text in
  # this piece began (nil while between elements).
  defp scan(<<>>, st, nil, elements), do: {:ok, Enum.reverse(elements), st}

  defp scan(<<>>, st, seg, elements) do
    bytes = st.current_bytes + byte_size(seg)

    if bytes > st.max,
      do: {:error, :element_too_large},
      else:
        {:ok, Enum.reverse(elements), %{st | current: [st.current, seg], current_bytes: bytes}}
  end

  defp scan(rest, %{string?: true, escape?: true} = st, seg, elements) do
    <<_byte, rest::binary>> = rest
    scan(rest, %{st | escape?: false}, seg, elements)
  end

  defp scan(rest, %{string?: true} = st, seg, elements) do
    case :binary.match(rest, ["\"", "\\"]) do
      :nomatch ->
        scan(<<>>, st, seg, elements)

      {at, 1} ->
        <<_skipped::binary-size(^at), mark, after_mark::binary>> = rest

        case mark do
          ?" -> scan(after_mark, %{st | string?: false}, seg, elements)
          ?\\ -> scan(after_mark, %{st | escape?: true}, seg, elements)
        end
    end
  end

  defp scan(<<byte, after_byte::binary>> = rest, st, seg, elements) do
    cond do
      byte in @ws and not st.started? ->
        scan(after_byte, st, seg, elements)

      st.depth == 1 and byte in [?], ?}, ?,] ->
        top_level(byte, after_byte, rest, st, seg, elements)

      true ->
        scan(after_byte, element_byte(st, byte), seg || rest, elements)
    end
  end

  defp element_byte(st, byte),
    do: %{st | started?: true, depth: depth(st.depth, byte), string?: byte == ?"}

  # A byte that shapes the array itself: its closing bracket, a comma
  # between elements, or a `}` that closes nothing (without this the depth
  # would drop below the array and the rest of the body would be buffered).
  defp top_level(?], after_byte, rest, st, seg, elements),
    do: close(after_byte, st, slice(seg, rest), elements)

  defp top_level(?}, _after_byte, _rest, _st, _seg, _elements), do: {:error, :bad_nesting}

  defp top_level(?,, after_byte, rest, st, seg, elements) do
    with {:ok, elements} <- flush(st, slice(seg, rest), elements) do
      scan(
        after_byte,
        %{st | current: [], current_bytes: 0, started?: false, after_comma?: true},
        nil,
        elements
      )
    end
  end

  defp close(rest, st, text, elements) do
    result =
      if st.started? or st.after_comma?,
        do: flush(st, text, elements),
        else: {:ok, elements}

    with {:ok, elements} <- result do
      st = %{st | phase: :done, current: [], current_bytes: 0, started?: false}

      cond do
        st.trailing == :pass -> {:ok, Enum.reverse(elements), %{st | tail: [st.tail, rest]}}
        skip_ws(rest) == <<>> -> {:ok, Enum.reverse(elements), st}
        true -> {:error, :text_after_array}
      end
    end
  end

  defp flush(st, text, elements) do
    case [st.current, text] |> IO.iodata_to_binary() |> trim_trailing_ws() do
      "" -> {:error, :empty_element}
      element when byte_size(element) > st.max -> {:error, :element_too_large}
      element -> {:ok, [element | elements]}
    end
  end

  defp depth(depth, byte) when byte in [?[, ?{], do: depth + 1
  defp depth(depth, byte) when byte in [?], ?}], do: depth - 1
  defp depth(depth, _byte), do: depth

  # The element's text in this piece: from where it began to `rest`.
  defp slice(nil, _rest), do: <<>>
  defp slice(seg, rest), do: binary_part(seg, 0, byte_size(seg) - byte_size(rest))

  defp skip_ws(<<byte, rest::binary>>) when byte in @ws, do: skip_ws(rest)
  defp skip_ws(rest), do: rest

  defp trim_trailing_ws(<<>>), do: <<>>

  defp trim_trailing_ws(text) do
    if :binary.last(text) in @ws,
      do: trim_trailing_ws(binary_part(text, 0, byte_size(text) - 1)),
      else: text
  end
end
