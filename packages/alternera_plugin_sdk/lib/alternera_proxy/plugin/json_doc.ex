defmodule AlterneraProxy.Plugin.JsonDoc do
  @moduledoc """
  A JSON text read through its index (`Plugin.JsonIndex`) instead of
  decoded whole: a body in memory, or a body spooled to a file
  (`Plugin.Body`), which is then read by position and never loaded.

  `open/2` scans and validates the text once. `fetch/2` then finds the
  value at a path, walking the text from the root (an object's members
  in order, an array's elements from the nearest checkpoint, a large
  value jumped over through its entry) and decodes only that value, as
  `JsonPath.decode/1` would: the result is the same as
  `JsonPath.fetch(JsonPath.decode!(text), segments)`, the first of a
  repeated key included.

  A file is read through one 64 KiB block at a time, in the process that
  calls `fetch/2` or `locate/2`: a raw file descriptor serves only the
  process that opened it, so each call opens the file and closes it
  before it returns. A file that cannot be read raises `File.Error`, as
  `Plugin.Body.read/1` does.
  """

  require Logger

  alias AlterneraProxy.Plugin.JsonIndex
  alias AlterneraProxy.Plugin.JsonPath

  @enforce_keys [:source, :index]
  defstruct [:source, :index]

  @type source :: {:inline, binary()} | {:file, Path.t(), non_neg_integer()}
  @type t :: %__MODULE__{source: source(), index: JsonIndex.t()}

  @typedoc """
  What a scan found for a body: its document, or that it is not JSON
  (`not_json/1`), kept so that a later read of the same body does not
  scan it again to find that out.
  """
  @type verdict :: t() | {:not_json, source()}

  @block_bytes 65_536
  @ws [?\s, ?\t, ?\n, ?\r]

  @doc """
  The document of a text or a body: `{:ok, doc}`, `{:error, :not_json}`
  for a text `:json` does not accept. A file is read once, a block at a
  time. Options as `JsonIndex.new/1`.
  """
  @spec open(binary() | source(), keyword()) :: {:ok, t()} | {:error, :not_json}
  def open(source, opts \\ [])

  def open(text, opts) when is_binary(text), do: open({:inline, text}, opts)

  def open({:inline, text} = source, opts) when is_binary(text) do
    with {:ok, index} <- JsonIndex.build(text, opts),
         do: {:ok, %__MODULE__{source: source, index: index}}
  end

  def open({:file, path, _size} = source, opts) do
    scanner =
      File.open!(path, [:read, :binary, :raw], fn fd ->
        scan_file(fd, path, JsonIndex.new(opts))
      end)

    with {:ok, index} <- JsonIndex.finish(scanner),
         do: {:ok, %__MODULE__{source: source, index: index}}
  end

  defp scan_file(fd, path, scanner) do
    case :file.read(fd, @block_bytes) do
      {:ok, piece} -> scan_file(fd, path, JsonIndex.feed(scanner, piece))
      :eof -> scanner
      {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
    end
  end

  @doc """
  Whether `doc` indexes exactly `body` (a binary or a `Plugin.Body`
  handle): the same file, or the same bytes in memory. A document is used
  for a body only when this holds, so one left over from a body a step
  has since replaced is never read for the new one. Equal binaries that
  are not the same one are compared byte for byte, which is a small cost
  beside the scan it saves.
  """
  @spec reads?(verdict(), binary() | source() | nil) :: boolean()
  def reads?(doc, body) when is_binary(body), do: source(doc) == {:inline, body}
  def reads?(doc, {:inline, _text} = body), do: source(doc) == body
  def reads?(doc, {:file, _path, _size} = body), do: source(doc) == body
  def reads?(_doc, _body), do: false

  defp source(%__MODULE__{source: source}), do: source
  defp source({:not_json, source}), do: source
  defp source(_other), do: nil

  @doc """
  The verdict that `body` (a binary or a `Plugin.Body` handle) is not
  JSON, kept in place of a document (`verdict/0`): `reads?/2`,
  `in_memory/2` and `on_handle/2` take it as they take a document.
  """
  @spec not_json(binary() | source()) :: {:not_json, source()}
  def not_json(body) when is_binary(body), do: {:not_json, {:inline, body}}
  def not_json({:inline, text} = source) when is_binary(text), do: {:not_json, source}
  def not_json({:file, _path, _size} = source), do: {:not_json, source}

  @doc """
  `doc` over `text`, the bytes of the file it was built over read into
  memory, so that it reads them there instead of from the file. Answers
  `doc` unchanged when `text` is not that file's size.
  """
  @spec in_memory(verdict(), binary()) :: verdict()
  def in_memory(%__MODULE__{source: {:file, _path, size}} = doc, text)
      when byte_size(text) == size,
      do: %{doc | source: {:inline, text}}

  def in_memory({:not_json, {:file, _path, size}}, text) when byte_size(text) == size,
    do: {:not_json, {:inline, text}}

  def in_memory(doc, _text), do: doc

  @doc """
  `doc` over the handle its text was read from: of `pairs`, `{text,
  handle}` with `handle` a body handle and `text` its bytes, the one whose
  text `doc` was built over. Answers `doc` unchanged when none is.
  """
  @spec on_handle(verdict(), [{binary(), source()}]) :: verdict()
  def on_handle(%__MODULE__{source: {:inline, built}} = doc, pairs) do
    case Enum.find(pairs, fn {text, _handle} -> text == built end) do
      {_text, handle} -> %{doc | source: handle}
      nil -> doc
    end
  end

  def on_handle({:not_json, {:inline, built}} = verdict, pairs) do
    case Enum.find(pairs, fn {text, _handle} -> text == built end) do
      {_text, handle} -> {:not_json, handle}
      nil -> verdict
    end
  end

  def on_handle(doc, _pairs), do: doc

  ## Documents built during a step

  @noted_key {__MODULE__, :built}

  @doc """
  Notes a document built in this process for the body `kind`
  (`:request_body` or `:response_body`), for the host to take after the
  step (`take_built/0`) and keep with the body, so that later steps read
  through it instead of building it again. The latest for a kind wins. A
  scan that found the body is not JSON notes its verdict (`not_json/1`)
  instead, so that no later step scans it again.
  """
  @spec note_built(atom(), verdict()) :: :ok
  def note_built(kind, doc)
      when is_struct(doc, __MODULE__) or (is_tuple(doc) and elem(doc, 0) == :not_json) do
    Process.put(@noted_key, Map.put(Process.get(@noted_key, %{}), kind, doc))
    :ok
  end

  @doc "The documents noted in this process (`note_built/2`), forgotten here."
  @spec take_built() :: %{optional(atom()) => verdict()}
  def take_built, do: Process.delete(@noted_key) || %{}

  @doc "The bytes the document's index takes."
  @spec index_bytes(t()) :: non_neg_integer()
  def index_bytes(%__MODULE__{index: index}), do: byte_size(index)

  @doc """
  The value at `segments` (`JsonPath.segments/1`), decoded: `{:ok, value}`,
  or `:error` when a key or an index along the path is not there, as
  `JsonPath.fetch/2` answers.
  """
  @spec fetch(t(), JsonPath.segments()) :: {:ok, term()} | :error
  def fetch(%__MODULE__{} = doc, segments) do
    with_reader(doc, fn reader ->
      case walk(doc, reader, root_start(doc), segments) do
        {:ok, start, stop, reader} ->
          {text, _reader} = read(reader, start, stop - start)
          decode(text)

        :error ->
          :error
      end
    end)
  end

  @doc """
  Where the value at `segments` is in the text: `{:ok, {start, length}}`,
  or `:error` as `fetch/2`.
  """
  @spec locate(t(), JsonPath.segments()) :: {:ok, {non_neg_integer(), non_neg_integer()}} | :error
  def locate(%__MODULE__{} = doc, segments) do
    with_reader(doc, fn reader ->
      case walk(doc, reader, root_start(doc), segments) do
        {:ok, start, stop, _reader} -> {:ok, {start, stop - start}}
        :error -> :error
      end
    end)
  end

  @doc "The text's bytes from `start`, `length` of them."
  @spec bytes(t(), non_neg_integer(), non_neg_integer()) :: binary()
  def bytes(%__MODULE__{} = doc, start, length) do
    with_reader(doc, fn reader -> reader |> read(start, length) |> elem(0) end)
  end

  defp root_start(%__MODULE__{index: index}), do: index |> JsonIndex.root() |> elem(0)

  # The text was validated, so the value decodes; a failure here is a bug
  # in the walk, said out loud.
  defp decode(text) do
    case JsonPath.decode(text) do
      {:ok, value} ->
        {:ok, value}

      {:error, error} ->
        Logger.error("JsonDoc could not decode a value it located: #{inspect(error)}")
        :error
    end
  end

  ## The walk

  defp walk(doc, reader, pos, []) do
    {stop, reader} = value_stop(doc, reader, pos)
    {:ok, pos, stop, reader}
  end

  defp walk(doc, reader, pos, [segment | rest]) do
    case next(reader, pos) do
      {?{, _pos, reader} -> member(doc, reader, pos + 1, segment, rest)
      {?[, _pos, reader} -> element(doc, reader, pos, segment, rest)
      {_scalar, _pos, _reader} -> :error
    end
  end

  # The members of an object from `pos` (after its `{` or a comma), looked
  # through in order for the first key `segment`.
  defp member(doc, reader, pos, segment, rest) do
    case next(reader, pos) do
      {?", key_pos, reader} ->
        {key_stop, reader} = value_stop(doc, reader, key_pos)
        {raw, reader} = read(reader, key_pos, key_stop - key_pos)
        {?:, colon, reader} = next(reader, key_stop)
        {_first, value_pos, reader} = next(reader, colon + 1)

        if key(raw) == segment do
          walk(doc, reader, value_pos, rest)
        else
          {value_stop, reader} = value_stop(doc, reader, value_pos)

          case next(reader, value_stop) do
            {?,, comma, reader} -> member(doc, reader, comma + 1, segment, rest)
            {?}, _close, _reader} -> :error
          end
        end

      {?}, _close, _reader} ->
        :error
    end
  end

  defp key(<<?", _rest::binary>> = raw) do
    inner = binary_part(raw, 1, byte_size(raw) - 2)

    case :binary.match(inner, "\\") do
      :nomatch -> inner
      _escaped -> Jason.decode!(raw)
    end
  end

  # The element `segment` names (`JsonPath.index/2`'s reading of it) of the
  # array at `pos`: from the checkpoint before it when the array has an
  # entry, else from its first element.
  defp element(doc, reader, pos, segment, rest) do
    with {i, ""} when i >= 0 <- Integer.parse(segment),
         {:ok, at, skip, reader} <- element_start(doc, reader, pos, i),
         {:ok, element, reader} <- skip_elements(doc, reader, at, skip) do
      walk(doc, reader, element, rest)
    else
      _missing -> :error
    end
  end

  defp element_start(%__MODULE__{index: index}, reader, pos, i) do
    case JsonIndex.entry(index, pos) do
      {_stop, children, _at, _count} when i >= children ->
        :error

      {_stop, _children, at, _count} ->
        every = JsonIndex.checkpoint_every(index)
        {:ok, JsonIndex.checkpoint(index, at, div(i, every)), rem(i, every), reader}

      nil ->
        case next(reader, pos + 1) do
          {?], _close, _reader} -> :error
          {_first, first, reader} -> {:ok, first, i, reader}
        end
    end
  end

  defp skip_elements(_doc, reader, pos, 0), do: {:ok, pos, reader}

  defp skip_elements(doc, reader, pos, n) do
    {stop, reader} = value_stop(doc, reader, pos)

    case next(reader, stop) do
      {?,, comma, reader} ->
        {_first, element, reader} = next(reader, comma + 1)
        skip_elements(doc, reader, element, n - 1)

      {?], _close, _reader} ->
        :error
    end
  end

  # The offset after the value that starts at `pos`: its entry's, or, for
  # a value too small to have one, found by scanning it: it lies whole
  # within the next `min_entry_bytes` bytes.
  defp value_stop(%__MODULE__{index: index}, reader, pos) do
    case JsonIndex.entry(index, pos) do
      {stop, _children, _at, _count} ->
        {stop, reader}

      nil ->
        {window, reader} = read(reader, pos, JsonIndex.min_entry_bytes(index))
        {pos + value_length(window), reader}
    end
  end

  # The first byte that is not whitespace from `pos`, with its offset.
  defp next(reader, pos) do
    {window, reader} = read(reader, pos, 64)

    case skip_ws(window, 0) do
      {:found, n} -> {:binary.at(window, n), pos + n, reader}
      :none when byte_size(window) == 0 -> {nil, pos, reader}
      :none -> next(reader, pos + byte_size(window))
    end
  end

  defp skip_ws(<<c, rest::binary>>, n) when c in @ws, do: skip_ws(rest, n + 1)
  defp skip_ws(<<_c, _rest::binary>>, n), do: {:found, n}
  defp skip_ws(<<>>, _n), do: :none

  ## A value's length in a window that holds it whole

  defp value_length(<<?", rest::binary>>), do: string_length(rest, 1)
  defp value_length(<<c, rest::binary>>) when c in [?{, ?[], do: container_length(rest, 1, 1)
  defp value_length(text), do: scalar_length(text, 0)

  defp string_length(<<?", _rest::binary>>, n), do: n + 1
  defp string_length(<<?\\, _escaped, rest::binary>>, n), do: string_length(rest, n + 2)
  defp string_length(<<_c, rest::binary>>, n), do: string_length(rest, n + 1)

  defp container_length(<<?", rest::binary>>, depth, n) do
    length = string_length(rest, 1)
    <<_string::binary-size(^length - 1), rest::binary>> = rest
    container_length(rest, depth, n + length)
  end

  defp container_length(<<c, rest::binary>>, depth, n) when c in [?{, ?[],
    do: container_length(rest, depth + 1, n + 1)

  defp container_length(<<c, _rest::binary>>, 1, n) when c in [?}, ?]], do: n + 1

  defp container_length(<<c, rest::binary>>, depth, n) when c in [?}, ?]],
    do: container_length(rest, depth - 1, n + 1)

  defp container_length(<<_c, rest::binary>>, depth, n), do: container_length(rest, depth, n + 1)

  defp scalar_length(<<c, rest::binary>>, n) when c not in [?,, ?}, ?] | @ws],
    do: scalar_length(rest, n + 1)

  defp scalar_length(_text, n), do: n

  ## Reading the text

  defp with_reader(%__MODULE__{source: {:inline, text}}, fun), do: fun.({:inline, text})

  defp with_reader(%__MODULE__{source: {:file, path, size}}, fun) do
    File.open!(path, [:read, :binary, :raw], fn fd -> fun.({:file, fd, path, size, 0, <<>>}) end)
  end

  # `length` bytes from `pos`, fewer at the text's end.
  defp read({:inline, text} = reader, pos, length) do
    available = max(byte_size(text) - pos, 0)
    {binary_part(text, min(pos, byte_size(text)), min(length, available)), reader}
  end

  defp read({:file, fd, path, size, block_at, block} = reader, pos, length) do
    wanted = min(length, max(size - pos, 0))

    cond do
      wanted == 0 ->
        {<<>>, reader}

      pos >= block_at and pos + wanted <= block_at + byte_size(block) ->
        {binary_part(block, pos - block_at, wanted), reader}

      wanted > @block_bytes ->
        {pread(fd, path, pos, wanted), reader}

      true ->
        block = pread(fd, path, pos, @block_bytes)

        {binary_part(block, 0, min(wanted, byte_size(block))),
         {:file, fd, path, size, pos, block}}
    end
  end

  defp pread(fd, path, pos, length) do
    case :file.pread(fd, pos, length) do
      {:ok, bytes} -> bytes
      :eof -> <<>>
      {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
    end
  end
end
