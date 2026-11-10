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
        resume(rest, %{st | phase: :elements, seen: [], current_bytes: 0})

      _other ->
        {:not_array, IO.iodata_to_binary([st.seen, bytes])}
    end
  end

  def feed(%__MODULE__{phase: :elements} = st, bytes), do: resume(bytes, st)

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

  ## The scan
  #
  # One piece is walked as a binary match, its state in the arguments: the
  # rest of the piece, the depth (1 inside the array, more inside an
  # element), the piece itself and `from`, where the current element's text
  # began in it (the text of earlier pieces is in `current`). The struct
  # is written only
  # where a piece ends or an element completes: `started?` (an element's
  # text has begun), `depth`, `string?` and `escape?` carry the scan into
  # the next piece.

  defp resume(bin, %{started?: false} = st), do: seek(bin, bin, st, [])

  defp resume(<<>>, %{escape?: true} = st), do: {:ok, [], st}

  defp resume(<<_escaped, rest::binary>> = bin, %{escape?: true} = st),
    do: in_string(rest, st.depth, bin, 0, %{st | escape?: false, string?: false}, [])

  defp resume(bin, %{string?: true} = st),
    do: in_string(bin, st.depth, bin, 0, %{st | string?: false}, [])

  defp resume(bin, st), do: in_element(bin, st.depth, bin, 0, st, [])

  # Between elements: whitespace, then an element's first byte.
  defp seek(<<byte, rest::binary>>, bin, st, elements) when byte in @ws,
    do: seek(rest, bin, st, elements)

  defp seek(<<>>, _bin, st, elements), do: {:ok, Enum.reverse(elements), st}

  defp seek(<<?], _rest::binary>>, _bin, %{after_comma?: true}, _elements),
    do: {:error, :empty_element}

  defp seek(<<?], rest::binary>>, _bin, st, elements),
    do: close(rest, %{st | current: [], current_bytes: 0}, elements)

  defp seek(<<?,, _rest::binary>>, _bin, _st, _elements), do: {:error, :empty_element}
  defp seek(<<?}, _rest::binary>>, _bin, _st, _elements), do: {:error, :bad_nesting}

  defp seek(rest, bin, st, elements),
    do: in_element(rest, 1, bin, at(bin, rest), %{st | started?: true}, elements)

  # Inside an element, outside a string.
  defp in_element(<<>>, depth, bin, from, st, elements),
    do: carry(bin, from, %{st | depth: depth}, elements)

  defp in_element(<<?", rest::binary>>, depth, bin, from, st, elements),
    do: in_string(rest, depth, bin, from, st, elements)

  defp in_element(<<open, rest::binary>>, depth, bin, from, st, elements)
       when open in [?[, ?{],
       do: in_element(rest, depth + 1, bin, from, st, elements)

  defp in_element(<<?,, rest::binary>> = here, 1, bin, from, st, elements) do
    with {:ok, elements} <- flush(st, part(bin, from, at(bin, here)), elements) do
      st = %{st | current: [], current_bytes: 0, started?: false, after_comma?: true}
      seek(rest, bin, st, elements)
    end
  end

  defp in_element(<<?], rest::binary>> = here, 1, bin, from, st, elements) do
    with {:ok, elements} <- flush(st, part(bin, from, at(bin, here)), elements) do
      close(rest, %{st | current: [], current_bytes: 0}, elements)
    end
  end

  defp in_element(<<?}, _rest::binary>>, 1, _bin, _from, _st, _elements),
    do: {:error, :bad_nesting}

  defp in_element(<<close, rest::binary>>, depth, bin, from, st, elements)
       when close in [?], ?}],
       do: in_element(rest, depth - 1, bin, from, st, elements)

  defp in_element(<<_byte, rest::binary>>, depth, bin, from, st, elements),
    do: in_element(rest, depth, bin, from, st, elements)

  # Inside a string: only its closing quote and an escape matter.
  defp in_string(<<?", rest::binary>>, depth, bin, from, st, elements),
    do: in_element(rest, depth, bin, from, st, elements)

  defp in_string(<<?\\, _escaped, rest::binary>>, depth, bin, from, st, elements),
    do: in_string(rest, depth, bin, from, st, elements)

  defp in_string(<<?\\>>, depth, bin, from, st, elements),
    do: carry(bin, from, %{st | depth: depth, string?: true, escape?: true}, elements)

  defp in_string(<<_byte, rest::binary>>, depth, bin, from, st, elements),
    do: in_string(rest, depth, bin, from, st, elements)

  defp in_string(<<>>, depth, bin, from, st, elements),
    do: carry(bin, from, %{st | depth: depth, string?: true}, elements)

  # Where `rest` begins in `bin`, the piece it is the end of.
  defp at(bin, rest), do: byte_size(bin) - byte_size(rest)

  # The piece ended inside an element: its text so far is kept.
  defp carry(bin, from, st, elements) do
    seg = part(bin, from, byte_size(bin))
    bytes = st.current_bytes + byte_size(seg)

    if bytes > st.max,
      do: {:error, :element_too_large},
      else:
        {:ok, Enum.reverse(elements), %{st | current: [st.current, seg], current_bytes: bytes}}
  end

  defp close(rest, st, elements) do
    st = %{st | phase: :done, started?: false, string?: false, escape?: false}

    cond do
      st.trailing == :pass -> {:ok, Enum.reverse(elements), %{st | tail: [st.tail, rest]}}
      skip_ws(rest) == <<>> -> {:ok, Enum.reverse(elements), st}
      true -> {:error, :text_after_array}
    end
  end

  defp flush(st, text, elements) do
    element =
      case st.current do
        [] -> text
        current -> IO.iodata_to_binary([current, text])
      end

    case trim_trailing_ws(element) do
      "" -> {:error, :empty_element}
      element when byte_size(element) > st.max -> {:error, :element_too_large}
      element -> {:ok, [element | elements]}
    end
  end

  defp part(bin, from, to), do: binary_part(bin, from, to - from)

  defp skip_ws(<<byte, rest::binary>>) when byte in @ws, do: skip_ws(rest)
  defp skip_ws(rest), do: rest

  defp trim_trailing_ws(<<>>), do: <<>>

  defp trim_trailing_ws(text) do
    if :binary.last(text) in @ws,
      do: trim_trailing_ws(binary_part(text, 0, byte_size(text) - 1)),
      else: text
  end
end
