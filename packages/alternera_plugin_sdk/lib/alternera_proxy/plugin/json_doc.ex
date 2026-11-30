defmodule AlterneraProxy.Plugin.JsonDoc do
  @moduledoc """
  A JSON text read through its index (`Plugin.JsonIndex`) instead of
  decoded whole: a body in memory, or a body spooled to a file
  (`Plugin.Body`), which is then read by position and never loaded.

  `open/2` scans and validates the text once. `fetch/2` then finds the
  value at a path, walking the text from the root (an object's members
  in order, an array's elements from the nearest checkpoint, a large
  value jumped over through its entry) and decodes only that value, as
  `JsonPath.decode/1` would: the result is the same as `JsonPath.fetch/2`
  on what `JsonPath.decode(text)` returns, the first of a repeated key
  included.

  A file is read through one 64 KiB block at a time, in the process that
  calls `fetch/2` or `locate/2`: a raw file descriptor serves only the
  process that opened it, so each call opens the file and closes it
  before it returns (a call inside another reuses the one open). A file
  that cannot be read raises `File.Error`, as `Plugin.Body.read/1` does.

  An edit (`put/3`, `remove/2`, `rename/3`, `merge/2`) of a document over
  a file does not read the file into memory: the document's source
  becomes a piece table over it (`{:pieces, file, chunks, size}`), the
  file's ranges the edit kept and the bytes it inserted, in chunks of at
  most 128 pieces each, and its index is the edited text's. Reads and
  further edits go through the pieces; an edit rebuilds only the chunks
  it touches and moves the starts of those after them. Such
  a document lives only within a step: the host writes its text to a file
  of its own when the step ends (`stream/1`), and puts the document on
  that file (`written/2`). `body/1` is what a view holds for it.
  """

  require Logger

  alias AlterneraProxy.Plugin.JsonIndex
  alias AlterneraProxy.Plugin.JsonPath

  @enforce_keys [:source, :index]
  defstruct [:source, :index]

  @type file :: {:file, Path.t(), non_neg_integer()}
  @type piece ::
          {non_neg_integer(), :base, non_neg_integer(), pos_integer()}
          | {non_neg_integer(), :bytes, binary()}
  @type source ::
          {:inline, binary()}
          | file()
          | {:pieces, file(), chunks(), non_neg_integer()}
  @typedoc """
  A piece table's chunks in order, each its start in the text and its
  pieces, their starts relative to the chunk's.
  """
  @type chunks :: tuple()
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
  @spec reads?(verdict(), binary() | source() | t() | nil) :: boolean()
  def reads?(doc, %__MODULE__{} = body), do: doc == body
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

  @doc """
  The document over the file its edited text was written to (`stream/1`):
  `handle`, a body handle of the text's size, becomes its source, and the
  index, already the text's, stays. A handle of another size is not that
  text: `{:error, :size}`, logged, and the document must not be kept.
  """
  @spec written(t(), file()) :: {:ok, t()} | {:error, :size}
  def written(%__MODULE__{} = doc, {:file, path, size} = handle) do
    if size(doc) == size do
      {:ok, %{doc | source: handle}}
    else
      Logger.error(
        "The edited JSON document's text is #{size(doc)} bytes, but #{path} " <>
          "is #{size}: the document is not put on it"
      )

      {:error, :size}
    end
  end

  @doc "The size of the document's text in bytes."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{source: {:inline, text}}), do: byte_size(text)
  def size(%__MODULE__{source: {:file, _path, size}}), do: size
  def size(%__MODULE__{source: {:pieces, _base, _pieces, size}}), do: size

  @doc """
  What a view holds for the document's body: its text when in memory, the
  file when it is one, and the document itself for an edited file (a
  piece table), which the host writes out when the step ends.
  """
  @spec body(t()) :: binary() | file() | t()
  def body(%__MODULE__{source: {:inline, text}}), do: text
  def body(%__MODULE__{source: {:file, _path, _size} = file}), do: file
  def body(%__MODULE__{source: {:pieces, _base, _pieces, _size}} = doc), do: doc

  @doc "Whether `term` is an edited file's document, which only lives within a step (`body/1`)."
  @spec pieces?(term()) :: boolean()
  def pieces?(%__MODULE__{source: {:pieces, _base, _pieces, _size}}), do: true
  def pieces?(_other), do: false

  @doc """
  The document's text as a stream of binaries: the text itself in memory,
  or the file's ranges (read in 64 KiB blocks, the file opened by the
  process that runs the stream) and the inserted bytes, in order. A file
  that cannot be read, or is shorter than its ranges, raises `File.Error`.
  """
  @spec stream(t()) :: Enumerable.t()
  def stream(%__MODULE__{source: {:inline, text}}), do: [text]

  def stream(%__MODULE__{source: {:file, _path, size} = base}),
    do: stream_pieces(base, if(size == 0, do: [], else: [{0, :base, 0, size}]))

  def stream(%__MODULE__{source: {:pieces, base, chunks, _size}}),
    do: stream_pieces(base, all_pieces(chunks))

  defp stream_pieces({:file, path, _size}, pieces) do
    Stream.resource(
      fn -> {File.open!(path, [:read, :binary, :raw]), pieces} end,
      fn
        {fd, []} ->
          {:halt, {fd, []}}

        {fd, [{_start, :bytes, bytes} | rest]} ->
          {[bytes], {fd, rest}}

        {fd, [{start, :base, offset, length} | rest]} ->
          take = min(length, @block_bytes)
          chunk = pread(fd, path, offset, take)

          if byte_size(chunk) != take,
            do: raise(File.Error, reason: :eof, action: "read file", path: path)

          rest =
            if take == length,
              do: rest,
              else: [{start + take, :base, offset + take, length - take} | rest]

          {[chunk], {fd, rest}}
      end,
      fn {fd, _rest} -> File.close(fd) end
    )
  end

  @doc "The document's text in memory: `text/1`, or `stream/1` read whole."
  @spec to_binary(t()) :: binary()
  def to_binary(%__MODULE__{source: {:inline, text}}), do: text

  def to_binary(%__MODULE__{} = doc),
    do: doc |> stream() |> Enum.to_list() |> IO.iodata_to_binary()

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

  ## Edits

  @doc """
  The document's text, once it is in memory (an `{:inline, text}` source,
  or `in_memory/2` of a file's).
  """
  @spec text(t()) :: binary()
  def text(%__MODULE__{source: {:inline, text}}), do: text

  @doc """
  Sets the value at `segments` to `value`, as `JsonPath.put/3` sets it in
  the decoded text: a key that is there is replaced where it stands (the
  first of a repeated one), a new one is appended to its object, a missing
  or null key on the way gets an object, and a scalar in the way, an array
  index that is not there or the root (`[]`) is an error with
  `JsonPath.put/3`'s reason. Only the value's bytes change: the rest of the
  text keeps its own, whitespace and number spellings included, and the
  new value is written compact. A document over a file is edited over it
  (the moduledoc): the file is read a block at a time, never whole.
  """
  @spec put(t(), JsonPath.segments(), term()) :: {:ok, t()} | {:error, String.t()}
  def put(_doc, [], _value), do: {:error, "no field"}

  def put(%__MODULE__{} = doc, segments, value) do
    with {:ok, raw} <- encode_json(value),
         do: editing(doc, fn -> put_raw_at(doc, segments, raw) end)
  end

  @doc """
  `put/3` of JSON text the caller made and vouches for (`raw`, iodata),
  written as it is, unchecked: a value encoded once by its maker, such as
  an array built element by element, need not be decoded to be put.
  """
  @spec put_raw(t(), JsonPath.segments(), iodata()) :: {:ok, t()} | {:error, String.t()}
  def put_raw(_doc, [], _raw), do: {:error, "no field"}

  def put_raw(%__MODULE__{} = doc, segments, raw),
    do: editing(doc, fn -> put_raw_at(doc, segments, raw) end)

  @doc """
  `fun` over the elements of the array at `segments` in order, each as its
  text (`fun.(bytes, acc)`), one at a time: a document over a file reads
  them from it a block at a time, never the array whole. `{:ok, acc}`,
  `:error` where nothing is at `segments`, `{:error, :not_array}` where the
  value there is not an array.
  """
  @spec reduce_array(t(), JsonPath.segments(), acc, (binary(), acc -> acc)) ::
          {:ok, acc} | :error | {:error, :not_array}
        when acc: term()
  def reduce_array(%__MODULE__{} = doc, segments, acc, fun) do
    with_reader(doc, fn reader ->
      with {:ok, at, _chain} <- walk_chain(doc, reader, root_start(doc), segments, []) do
        case next(reader, at) do
          {?[, pos, _reader} -> {:ok, reduce_elements(doc, reader, pos + 1, acc, fun)}
          _other -> {:error, :not_array}
        end
      end
    end)
  end

  defp reduce_elements(doc, reader, from, acc, fun) do
    case next(reader, from) do
      {?], _pos, _reader} ->
        acc

      {_c, start, _reader} ->
        {stop, _reader} = value_stop(doc, reader, start)
        {bytes, _reader} = read(reader, start, stop - start)
        acc = fun.(bytes, acc)

        case next(reader, stop) do
          {?,, comma, _reader} -> reduce_elements(doc, reader, comma + 1, acc, fun)
          {?], _pos, _reader} -> acc
        end
    end
  end

  ## Walks by position

  @doc """
  Runs `fun` (no arguments) with the document's file open, so that the
  reads inside it (`kind/2`, `fold_members/4`, `fold_elements/4`,
  `bytes/3`) share one descriptor instead of each opening the file.
  """
  @spec reading(t(), (-> result)) :: result when result: term()
  def reading(%__MODULE__{} = doc, fun), do: with_reader(doc, fn _reader -> fun.() end)

  @doc """
  What the value that starts at `start` (a value's offset, as `locate/2`
  gives it) is: `:object`, `:array` or `:scalar`.
  """
  @spec kind(t(), non_neg_integer()) :: :object | :array | :scalar
  def kind(%__MODULE__{} = doc, start) do
    with_reader(doc, fn reader ->
      case next(reader, start) do
        {?{, _pos, _reader} -> :object
        {?[, _pos, _reader} -> :array
        _other -> :scalar
      end
    end)
  end

  @doc """
  `fun` over the members of the object that starts at `start`, in order,
  each as its key (decoded) and its value's `{start, length}`:
  `fun.(key, span, acc)`. A repeated key comes once per occurrence. Only
  the keys are read; a value is jumped over.
  """
  @spec fold_members(t(), non_neg_integer(), acc, (binary(), span, acc -> acc)) :: acc
        when acc: term(), span: {non_neg_integer(), non_neg_integer()}
  def fold_members(%__MODULE__{} = doc, start, acc, fun) do
    with_reader(doc, fn reader ->
      {?{, object, _reader} = next(reader, start)
      fold_members_from(doc, reader, object + 1, acc, fun)
    end)
  end

  defp fold_members_from(doc, reader, from, acc, fun) do
    case member_at(doc, reader, from, nil) do
      {:member, m} ->
        acc = fun.(m.key, {m.vpos, m.vstop - m.vpos}, acc)

        case after_member(reader, m.vstop) do
          {:more, from} -> fold_members_from(doc, reader, from, acc, fun)
          :close -> acc
        end

      :close ->
        acc
    end
  end

  @doc """
  `fun` over the elements of the array that starts at `start`, in order,
  each as its `{start, length}`: `fun.(span, acc)`. Nothing is read but
  the separators; an element is jumped over.
  """
  @spec fold_elements(t(), non_neg_integer(), acc, (span, acc -> acc)) :: acc
        when acc: term(), span: {non_neg_integer(), non_neg_integer()}
  def fold_elements(%__MODULE__{} = doc, start, acc, fun) do
    with_reader(doc, fn reader ->
      {?[, array, _reader} = next(reader, start)
      fold_elements_from(doc, reader, array + 1, acc, fun)
    end)
  end

  @doc """
  The number of elements of the array, or members of the object, that
  starts at `start`, as its index entry records them; nil for a value
  too small to have an entry (under `JsonIndex`'s `min_entry_bytes`),
  whose children a reader counts by walking it.
  """
  @spec children(t(), non_neg_integer()) :: non_neg_integer() | nil
  def children(%__MODULE__{index: index}, start) do
    case JsonIndex.entry(index, start) do
      {_stop, children, _at, _checkpoints} -> children
      nil -> nil
    end
  end

  @doc """
  The `{start, length}` of element `i` (from 0) of the array that starts
  at `start`, found from the nearest checkpoint, or `:error` past its
  last element.
  """
  @spec element(t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | :error
  def element(%__MODULE__{} = doc, start, i) when is_integer(i) and i >= 0 do
    with_reader(doc, fn reader ->
      {?[, array, reader} = next(reader, start)

      case element_at(doc, reader, array, Integer.to_string(i)) do
        {:ok, first, stop} -> {:ok, {first, stop - first}}
        :error -> :error
      end
    end)
  end

  defp fold_elements_from(doc, reader, from, acc, fun) do
    case next(reader, from) do
      {?], _pos, _reader} ->
        acc

      {_c, start, _reader} ->
        {stop, _reader} = value_stop(doc, reader, start)
        acc = fun.({start, stop - start}, acc)

        case next(reader, stop) do
          {?,, comma, _reader} -> fold_elements_from(doc, reader, comma + 1, acc, fun)
          {?], _pos, _reader} -> acc
        end
    end
  end

  @doc """
  Removes the value at `segments`: every member of its object with the
  last key, or the one array element the last index names. A path that is
  not there, or the root, leaves the document as it is.
  """
  @spec remove(t(), JsonPath.segments()) :: {:ok, t()}
  def remove(%__MODULE__{} = doc, []), do: {:ok, doc}

  def remove(%__MODULE__{} = doc, segments), do: editing(doc, fn -> remove_at(doc, segments) end)

  defp remove_at(doc, segments) do
    {parent, [last]} = Enum.split(segments, -1)
    reader = reader(doc)

    case walk_chain(doc, reader, root_start(doc), parent, []) do
      {:ok, at, chain} ->
        case next(reader, at) do
          {?{, _pos, _reader} -> {:ok, remove_members(doc, at, chain, last)}
          {?[, _pos, _reader} -> {:ok, remove_element(doc, at, chain, last)}
          _scalar -> {:ok, doc}
        end

      :error ->
        {:ok, doc}
    end
  end

  @doc """
  Moves the value at `from` to `to`. Within one object the key is renamed
  where it stands, and a member already named as the new key is removed;
  anywhere else the value is removed (`remove/2`) and its bytes set at `to`
  (`put/3`'s rules). `{:error, :not_found}` when `from` is not there, and
  `{:error, "no field"}` for the root as either path.
  """
  @spec rename(t(), JsonPath.segments(), JsonPath.segments()) ::
          {:ok, t()} | {:error, :not_found | String.t()}
  def rename(_doc, from, to) when from == [] or to == [], do: {:error, "no field"}

  def rename(%__MODULE__{} = doc, from, to) do
    editing(doc, fn ->
      reader = reader(doc)

      case walk_chain(doc, reader, root_start(doc), from, []) do
        :error -> {:error, :not_found}
        {:ok, _at, _chain} when from == to -> {:ok, doc}
        {:ok, at, _chain} -> move(doc, reader, at, from, to)
      end
    end)
  end

  defp move(doc, reader, at, from, to) do
    {parent, [old]} = Enum.split(from, -1)
    {:ok, parent_at, chain} = walk_chain(doc, reader, root_start(doc), parent, [])

    case {Enum.split(to, -1), next(reader, parent_at)} do
      {{^parent, [new]}, {?{, _pos, _reader}} ->
        doc = remove_members(doc, parent_at, chain, new)
        {:ok, member} = first_member(doc, reader(doc), parent_at, old)
        {:ok, splice(doc, member.kpos, member.kstop, encode_key(new), [parent_at | chain], 0)}

      _elsewhere ->
        {stop, _reader} = value_stop(doc, reader, at)
        {raw, _reader} = read(reader, at, stop - at)
        {:ok, doc} = remove_at(doc, from)
        put_raw_at(doc, to, raw)
    end
  end

  @doc """
  Merges `patch` into the root object, as `Transform` merges: a key whose
  value is an object on both sides is merged into, recursively; any other
  is set (`put/3`). The root must be an object.
  """
  @spec merge(t(), Jason.OrderedObject.t()) :: {:ok, t()} | {:error, String.t()}
  def merge(%__MODULE__{} = doc, %Jason.OrderedObject{values: patch}),
    do: editing(doc, fn -> merge_at(doc, [], patch) end)

  @doc "Whether the root value is an object."
  @spec object?(t()) :: boolean()
  def object?(%__MODULE__{} = doc) do
    with_reader(doc, fn reader -> match?({?{, _pos, _reader}, next(reader, root_start(doc))) end)
  end

  # One splice per object merged into: the values it replaces and the
  # members it adds go in at once (`splice_many/4`), then the objects on
  # both sides are merged into, each with its own. A patch that names a
  # key twice goes key by key (`merge_each/3`), so the later one wins as
  # `put/3` would have it.
  defp merge_at(doc, path, patch) do
    keys = Enum.map(patch, &elem(&1, 0))

    if length(Enum.uniq(keys)) == length(keys),
      do: merge_object(doc, path, patch),
      else: merge_each(doc, path, patch)
  end

  defp merge_object(doc, path, patch) do
    reader = reader(doc)
    {:ok, object, chain} = walk_chain(doc, reader, root_start(doc), path, [])
    {members, last} = members(doc, reader, object)
    first = members |> Enum.reverse() |> Map.new(&{&1.key, &1})

    with {:ok, edits, added, nested} <- merge_plan(reader, first, patch) do
      edits = if added == [], do: edits, else: [added_members(object, last, added) | edits]

      doc =
        if edits == [], do: doc, else: splice_many(doc, edits, [object | chain], length(added))

      Enum.reduce_while(nested, {:ok, doc}, fn {key, value}, {:ok, doc} ->
        case merge_at(doc, path ++ [key], value.values) do
          {:ok, doc} -> {:cont, {:ok, doc}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    end
  end

  # The patch against the object's members (each key's first): the values
  # to replace, the members to add (in the patch's order) and the objects
  # to merge into.
  defp merge_plan(reader, first, patch) do
    patch
    |> Enum.reduce_while({:ok, [], [], []}, fn {key, value}, {:ok, edits, added, nested} ->
      case Map.fetch(first, key) do
        {:ok, m} ->
          if match?(%Jason.OrderedObject{}, value) and object?(reader, m.vpos),
            do: {:cont, {:ok, edits, added, [{key, value} | nested]}},
            else: replace_member(m, value, edits, added, nested)

        :error ->
          case encode_json(value) do
            {:ok, raw} -> {:cont, {:ok, edits, [{key, raw} | added], nested}}
            {:error, _reason} = error -> {:halt, error}
          end
      end
    end)
    |> case do
      {:ok, edits, added, nested} ->
        {:ok, edits, Enum.reverse(added), Enum.reverse(nested)}

      {:error, _reason} = error ->
        error
    end
  end

  defp object?(reader, pos), do: match?({?{, _pos, _reader}, next(reader, pos))

  defp replace_member(m, value, edits, added, nested) do
    case encode_json(value) do
      {:ok, raw} -> {:cont, {:ok, [{m.vpos, m.vstop, raw} | edits], added, nested}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  # The members a merge adds, after the object's last one or inside an
  # empty one, as one edit.
  defp added_members(object, last, added) do
    at = last || object + 1

    text =
      added
      |> Enum.with_index()
      |> Enum.map(fn {{key, raw}, i} ->
        [if(i == 0 and is_nil(last), do: "", else: ","), encode_key(key), ":", raw]
      end)

    {at, at, text}
  end

  defp merge_each(doc, path, patch) do
    Enum.reduce_while(patch, {:ok, doc}, fn {key, value}, {:ok, doc} ->
      at = path ++ [key]

      result =
        if match?(%Jason.OrderedObject{}, value) and object_at?(doc, at),
          do: merge_at(doc, at, value.values),
          else: put(doc, at, value)

      case result do
        {:ok, doc} -> {:cont, {:ok, doc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp object_at?(doc, at) do
    reader = reader(doc)

    case walk_chain(doc, reader, root_start(doc), at, []) do
      {:ok, pos, _chain} -> match?({?{, _pos, _reader}, next(reader, pos))
      :error -> false
    end
  end

  defp put_raw_at(_doc, [], _raw), do: {:error, "no field"}

  defp put_raw_at(doc, segments, raw) do
    case find(doc, reader(doc), root_start(doc), segments, []) do
      {:found, start, stop, chain} ->
        {:ok, splice(doc, start, stop, raw, chain, 0)}

      {:null, start, stop, rest, chain} ->
        {:ok, splice(doc, start, stop, nest(rest, raw), chain, 0)}

      {:missing, at, empty?, key, rest, chain} ->
        text = [if(empty?, do: "", else: ","), encode_key(key), ":", nest(rest, raw)]
        {:ok, splice(doc, at, at, text, chain, 1)}

      {:error, _reason} = error ->
        error
    end
  end

  # Where `segments` lands for a write, with the containers walked through,
  # innermost first: the value there, a null member to replace with
  # objects, or the place a missing member goes (after its object's last
  # member, or inside an empty one).
  defp find(doc, reader, pos, [segment | rest], chain) do
    case next(reader, pos) do
      {?{, _pos, _reader} ->
        case each_member(doc, reader, pos, fn m -> m.key == segment end) do
          {:found, m} -> found_value(doc, reader, m.vpos, m.vstop, rest, [pos | chain], true)
          {:done, nil} -> {:missing, pos + 1, true, segment, rest, [pos | chain]}
          {:done, last} -> {:missing, last, false, segment, rest, [pos | chain]}
        end

      {?[, _pos, _reader} ->
        case element_at(doc, reader, pos, segment) do
          {:ok, start, stop} -> found_value(doc, reader, start, stop, rest, [pos | chain], false)
          :error -> {:error, "no array element #{segment}"}
        end

      _scalar ->
        {:error, "#{segment} is not inside an object or array"}
    end
  end

  defp found_value(_doc, _reader, start, stop, [], chain, _member?),
    do: {:found, start, stop, chain}

  defp found_value(doc, reader, start, stop, rest, chain, true) do
    if null?(reader, start, stop),
      do: {:null, start, stop, rest, chain},
      else: find(doc, reader, start, rest, chain)
  end

  defp found_value(doc, reader, start, _stop, rest, chain, false),
    do: find(doc, reader, start, rest, chain)

  defp null?(reader, start, stop),
    do: stop - start == 4 and elem(read(reader, start, 4), 0) == "null"

  # The value at `segments` through first occurrences, with the containers
  # walked through, innermost first.
  defp walk_chain(_doc, _reader, pos, [], chain), do: {:ok, pos, chain}

  defp walk_chain(doc, reader, pos, [segment | rest], chain) do
    case next(reader, pos) do
      {?{, _pos, _reader} ->
        case first_member(doc, reader, pos, segment) do
          {:ok, m} -> walk_chain(doc, reader, m.vpos, rest, [pos | chain])
          :error -> :error
        end

      {?[, _pos, _reader} ->
        case element_at(doc, reader, pos, segment) do
          {:ok, start, _stop} -> walk_chain(doc, reader, start, rest, [pos | chain])
          :error -> :error
        end

      _scalar ->
        :error
    end
  end

  defp first_member(doc, reader, object, key) do
    case each_member(doc, reader, object, fn m -> m.key == key end) do
      {:found, m} -> {:ok, m}
      {:done, _last} -> :error
    end
  end

  # The members of the object at `object` in order, until `wanted?` holds
  # for one: `{:found, member}`, or `{:done, last}` with the offset after
  # the last member's value (nil for an empty object). A member is its
  # key's text and offsets, its value's, and `prev`, the offset after the
  # value before it (nil for the first).
  defp each_member(doc, reader, object, wanted?),
    do: members_from(doc, reader, object + 1, nil, wanted?)

  defp members_from(doc, reader, from, prev, wanted?) do
    case member_at(doc, reader, from, prev) do
      {:member, m} ->
        cond do
          wanted?.(m) ->
            {:found, m}

          after_member(reader, m.vstop) == :close ->
            {:done, m.vstop}

          true ->
            members_from(doc, reader, elem(after_member(reader, m.vstop), 1), m.vstop, wanted?)
        end

      :close ->
        {:done, prev}
    end
  end

  # Every member of the object at `object`, in order, and the offset after
  # the last one's value (nil for an empty object).
  defp members(doc, reader, object), do: collect_members(doc, reader, object + 1, nil, [])

  defp collect_members(doc, reader, from, prev, acc) do
    case member_at(doc, reader, from, prev) do
      {:member, m} ->
        case after_member(reader, m.vstop) do
          {:more, from} -> collect_members(doc, reader, from, m.vstop, [m | acc])
          :close -> {Enum.reverse([m | acc]), m.vstop}
        end

      :close ->
        {Enum.reverse(acc), prev}
    end
  end

  # The member that starts at or after `from` (after a `{` or a comma), or
  # `:close` at the object's end.
  defp member_at(doc, reader, from, prev) do
    case next(reader, from) do
      {?", kpos, _reader} ->
        {kstop, _reader} = value_stop(doc, reader, kpos)
        {raw, _reader} = read(reader, kpos, kstop - kpos)
        {?:, colon, _reader} = next(reader, kstop)
        {_first, vpos, _reader} = next(reader, colon + 1)
        {vstop, _reader} = value_stop(doc, reader, vpos)

        {:member,
         %{key: key(raw), kpos: kpos, kstop: kstop, vpos: vpos, vstop: vstop, prev: prev}}

      {?}, _close, _reader} ->
        :close
    end
  end

  defp after_member(reader, vstop) do
    case next(reader, vstop) do
      {?,, comma, _reader} -> {:more, comma + 1}
      {?}, _close, _reader} -> :close
    end
  end

  defp element_at(doc, reader, array, segment) do
    with {i, ""} when i >= 0 <- Integer.parse(segment),
         {:ok, at, skip, _reader} <- element_start(doc, reader, array, i),
         {:ok, start, _reader} <- skip_elements(doc, reader, at, skip) do
      {stop, _reader} = value_stop(doc, reader, start)
      {:ok, start, stop}
    else
      _missing -> :error
    end
  end

  # Every member named `key`, one at a time: with the comma before it, or
  # after it for the first.
  defp remove_members(doc, object, chain, key) do
    reader = reader(doc)

    case first_member(doc, reader, object, key) do
      {:ok, m} ->
        {start, stop} = span(reader, m.prev, m.kpos, m.vstop)

        doc
        |> splice(start, stop, "", [object | chain], -1)
        |> remove_members(object, chain, key)

      :error ->
        doc
    end
  end

  defp remove_element(doc, array, chain, segment) do
    reader = reader(doc)

    case element_at(doc, reader, array, segment) do
      {:ok, start, stop} ->
        {i, ""} = Integer.parse(segment)

        prev =
          if i > 0 do
            {:ok, _start, prev} = element_at(doc, reader, array, Integer.to_string(i - 1))
            prev
          end

        {from, to} = span(reader, prev, start, stop)
        splice(doc, from, to, "", [array | chain], -1)

      :error ->
        doc
    end
  end

  # What removing a child takes: from the end of the one before it, or for
  # the first, up to the start of the one after it, or the child alone.
  defp span(_reader, prev, _start, stop) when is_integer(prev), do: {prev, stop}

  defp span(reader, nil, start, stop) do
    case next(reader, stop) do
      {?,, comma, _reader} ->
        {_first, following, _reader} = next(reader, comma + 1)
        {start, following}

      _close ->
        {start, stop}
    end
  end

  defp encode_json(value) do
    case Jason.encode(value) do
      {:ok, text} -> {:ok, text}
      {:error, error} -> {:error, "the value is not JSON (#{Exception.message(error)})"}
    end
  end

  defp encode_key(key), do: Jason.encode!(key)

  # `raw` under objects for the keys `segments` names.
  defp nest([], raw), do: raw
  defp nest([segment | rest], raw), do: ["{", encode_key(segment), ":", nest(rest, raw), "}"]

  # The reader of the document's text: its source, read within
  # `with_reader/2` (or `editing/2`) for a file's.
  defp reader(%__MODULE__{source: source}), do: source

  # `fun` with the document's file open for its edits: the documents the
  # edits make read the same file (`splice_source/2`), so their readers
  # use the one descriptor.
  defp editing(%__MODULE__{} = doc, fun), do: with_reader(doc, fn _reader -> fun.() end)

  # The bytes from `start` to `stop` replaced with `insert`, and the index
  # brought to the new text without a scan (`reindex/6`). `chain` is the
  # containers around the edit, innermost first; `children` how many
  # children the innermost one gained (1) or lost (-1).
  defp splice(doc, start, stop, insert, chain, children),
    do: splice_many(doc, [{start, stop, insert}], chain, children)

  # Several edits that do not overlap, all inside the innermost container
  # of `chain`, made in one copy of the text: `children` is what that
  # container gained or lost by all of them.
  defp splice_many(%__MODULE__{source: source} = doc, edits, chain, children) do
    reader = reader(doc)
    stops = Enum.map(chain, fn at -> {at, elem(value_stop(doc, reader, at), 0)} end)

    edits =
      edits
      |> Enum.map(fn {start, stop, insert} -> {start, stop, IO.iodata_to_binary(insert)} end)
      |> Enum.sort_by(&elem(&1, 0))

    delta =
      Enum.reduce(edits, 0, fn {start, stop, insert}, d ->
        d + byte_size(insert) - (stop - start)
      end)

    source = splice_source(source, edits)
    index = reindex(doc.index, source, edits, delta, stops, children)
    %{doc | source: source, index: index}
  end

  # The text after the edits: in memory, one copy of it; over a file, the
  # piece table split at each edit and its bytes put in.
  defp splice_source({:inline, text}, edits) do
    {parts, from} =
      Enum.reduce(edits, {[], 0}, fn {start, stop, insert}, {parts, from} ->
        {[insert, binary_part(text, from, start - from) | parts], stop}
      end)

    {:inline,
     IO.iodata_to_binary(Enum.reverse([binary_part(text, from, byte_size(text) - from) | parts]))}
  end

  defp splice_source({:file, _path, size} = base, edits) do
    chunks = if size == 0, do: {}, else: chunked([{0, :base, 0, size}])
    splice_source({:pieces, base, chunks, size}, edits)
  end

  # Only the chunks the edits fall in are taken apart (`local`, their
  # pieces with starts in the text), split and put back together; the
  # chunks before them stay as they are, and those after move by what the
  # edits added or took away.
  defp splice_source({:pieces, base, chunks, size}, [{first, _, _} | _] = edits) do
    last = edits |> Enum.map(&elem(&1, 1)) |> Enum.max()
    count = tuple_size(chunks)

    {c0, c1} =
      if count == 0,
        do: {0, -1},
        else: {chunk_index(chunks, first), chunk_index(chunks, last)}

    from = if c0 <= c1, do: elem(elem(chunks, c0), 0), else: 0
    to = if c1 + 1 < count, do: elem(elem(chunks, c1 + 1), 0), else: size

    local =
      List.to_tuple(
        for i <- c0..c1//1,
            {start, pieces} = elem(chunks, i),
            piece <- Tuple.to_list(pieces),
            do: moved(piece, start)
      )

    {kept, at} =
      Enum.reduce(edits, {[], from}, fn {start, stop, insert}, {kept, at} ->
        {[[{:bytes, insert}], slice(local, at, start) | kept], stop}
      end)

    {pieces, stop} =
      [slice(local, at, to) | kept]
      |> Enum.reverse()
      |> Enum.concat()
      |> number(from)

    delta = stop - to

    chunks =
      List.to_tuple(
        for(i <- 0..(c0 - 1)//1, do: elem(chunks, i)) ++
          Tuple.to_list(chunked(pieces)) ++
          for(i <- (c1 + 1)..(count - 1)//1, do: chunks |> elem(i) |> move_chunk(delta))
      )

    {:pieces, base, chunks, size + delta}
  end

  @chunk_pieces 128

  # Pieces (starts in the text) as chunks of at most `@chunk_pieces`, of
  # even size, so a rebuilt range leaves no small remainder behind.
  defp chunked([]), do: {}

  defp chunked(pieces) do
    count = length(pieces)

    per =
      div(
        count + div(count + @chunk_pieces - 1, @chunk_pieces) - 1,
        div(count + @chunk_pieces - 1, @chunk_pieces)
      )

    pieces
    |> Enum.chunk_every(per)
    |> Enum.map(fn [first | _] = run ->
      start = elem(first, 0)
      {start, run |> Enum.map(&moved(&1, -start)) |> List.to_tuple()}
    end)
    |> List.to_tuple()
  end

  defp move_chunk({start, pieces}, delta), do: {start + delta, pieces}

  defp moved({start, :base, offset, length}, by), do: {start + by, :base, offset, length}
  defp moved({start, :bytes, bytes}, by), do: {start + by, :bytes, bytes}

  defp all_pieces(chunks) do
    for {start, pieces} <- Tuple.to_list(chunks),
        piece <- Tuple.to_list(pieces),
        do: moved(piece, start)
  end

  # The chunk that holds `pos`.
  defp chunk_index(chunks, pos), do: bisect(chunks, pos, 0, tuple_size(chunks) - 1)

  # The spans of the text from `from` to `to`, as file ranges and bytes.
  defp slice(_pieces, from, to) when from >= to, do: []
  defp slice(pieces, from, to), do: slice_from(piece_at(pieces, from), pieces, from, to, [])

  defp slice_from(i, pieces, from, to, acc) when from < to and i < tuple_size(pieces) do
    {span, n} =
      case elem(pieces, i) do
        {start, :base, offset, length} ->
          n = min(length - (from - start), to - from)
          {{:base, offset + from - start, n}, n}

        {start, :bytes, bytes} ->
          n = min(byte_size(bytes) - (from - start), to - from)
          {{:bytes, binary_part(bytes, from - start, n)}, n}
      end

    slice_from(i + 1, pieces, from + n, to, [span | acc])
  end

  defp slice_from(_i, _pieces, _from, _to, acc), do: Enum.reverse(acc)

  # The spans numbered from `from`, empty ones dropped and neighbours
  # joined: a file range that goes on where the one before it ends, or
  # bytes after bytes. With the position after the last.
  defp number(spans, from) do
    {pieces, size} =
      spans
      |> Enum.reject(&(&1 in [{:bytes, <<>>}] or match?({:base, _offset, 0}, &1)))
      |> Enum.reduce({[], from}, fn
        {:base, offset, n}, {[{at, :base, o, l} | rest], size} when o + l == offset ->
          {[{at, :base, o, l + n} | rest], size + n}

        {:bytes, b}, {[{at, :bytes, a} | rest], size} ->
          {[{at, :bytes, a <> b} | rest], size + byte_size(b)}

        {:base, offset, n}, {acc, size} ->
          {[{size, :base, offset, n} | acc], size + n}

        {:bytes, b}, {acc, size} ->
          {[{size, :bytes, b} | acc], size + byte_size(b)}
      end)

    {Enum.reverse(pieces), size}
  end

  # The piece that holds `pos`.
  defp piece_at(pieces, pos), do: bisect(pieces, pos, 0, tuple_size(pieces) - 1)

  # The last element of `tuple` whose start (its first field) is at or
  # before `pos`, by bisection.
  defp bisect(_tuple, _pos, lo, hi) when lo >= hi, do: max(lo, 0)

  defp bisect(tuple, pos, lo, hi) do
    mid = div(lo + hi + 1, 2)

    if elem(elem(tuple, mid), 0) <= pos,
      do: bisect(tuple, pos, mid, hi),
      else: bisect(tuple, pos, lo, mid - 1)
  end

  # The index of the text after the edits, as `JsonIndex.build/2` would
  # make it: entries before an edit kept, those inside it dropped, those
  # after it moved, those around it stretched (the edits taken from the
  # last to the first, so that each one's offsets are still the old
  # text's); the inserted values' entries found in the inserted text
  # alone; and each container around the edits given an entry when it
  # grows to `min_entry_bytes`, losing it when it shrinks below, and its
  # children counted again when it gained or lost some or newly has an
  # entry.
  defp reindex(index, reader, edits, delta, stops, children) do
    {min, every, size, {root_start, root_stop}, entries} = JsonIndex.parts(index)

    entries =
      edits
      |> Enum.reverse()
      |> Enum.reduce(entries, fn {start, stop, insert}, entries ->
        moved = byte_size(insert) - (stop - start)

        Enum.flat_map(entries, &carry(&1, start, stop, moved)) ++
          JsonIndex.entries_of(insert, start, min_entry_bytes: min, checkpoint_every: every)
      end)

    by_start = Map.new(entries, fn {s, e, n, cps} -> {s, {e, n, cps}} end)

    by_start =
      stops
      |> Enum.with_index()
      |> Enum.reduce(by_start, fn {{at, old_stop}, i}, by_start ->
        recount? = i == 0 and children != 0
        fit_container(reader, by_start, {min, every}, at, old_stop + delta, recount?)
      end)

    entries =
      by_start
      |> Enum.map(fn {s, {e, n, cps}} -> {s, e, n, cps} end)
      |> Enum.sort_by(&elem(&1, 0))

    JsonIndex.assemble({min, every, size + delta, {root_start, root_stop + delta}, entries})
  end

  # An entry before the edit as it was, one after it moved, one inside it
  # gone, one around it stretched (its checkpoints inside the edit dropped:
  # its children are counted again, `fit_container/6`).
  defp carry({s, e, n, cps} = entry, start, stop, delta) do
    cond do
      e <= start ->
        [entry]

      s >= stop ->
        [{s + delta, e + delta, n, Enum.map(cps, &(&1 + delta))}]

      s >= start ->
        []

      true ->
        cps =
          for cp <- cps, cp <= start or cp >= stop, do: if(cp >= stop, do: cp + delta, else: cp)

        [{s, e + delta, n, cps}]
    end
  end

  # A container around the edit, now ending at `stop`: no entry below
  # `min_entry_bytes`, its children counted again when it gained or lost
  # one (`recount?`) or newly has an entry, its stretched entry otherwise.
  defp fit_container(reader, by_start, {min, every}, at, stop, recount?) do
    cond do
      stop - at < min ->
        Map.delete(by_start, at)

      recount? or not Map.has_key?(by_start, at) ->
        {n, cps} = count_children(reader, by_start, min, every, at)
        Map.put(by_start, at, {stop, n, cps})

      true ->
        by_start
    end
  end

  # The children of the container at `at` and the offset of every
  # `every`-th (an object's member at its key), as the scan counts them,
  # with the entries in `by_start` for the large values among them.
  defp count_children(reader, by_start, min, every, at) do
    {first, _pos, _reader} = next(reader, at)
    children_from(reader, by_start, min, every, first == ?{, at + 1, 0, [])
  end

  defp children_from(reader, by_start, min, every, object?, from, n, cps) do
    case next(reader, from) do
      {close, _pos, _reader} when close in [?}, ?]] ->
        {n, Enum.reverse(cps)}

      {_first, child, _reader} ->
        cps = if rem(n, every) == 0, do: [child | cps], else: cps
        stop = child_stop(reader, by_start, min, object?, child)

        case next(reader, stop) do
          {?,, comma, _reader} ->
            children_from(reader, by_start, min, every, object?, comma + 1, n + 1, cps)

          {_close, _pos, _reader} ->
            {n + 1, Enum.reverse(cps)}
        end
    end
  end

  defp child_stop(reader, by_start, min, true, key) do
    {?:, colon, _reader} = next(reader, stop_at(reader, by_start, min, key))
    {_first, value, _reader} = next(reader, colon + 1)
    stop_at(reader, by_start, min, value)
  end

  defp child_stop(reader, by_start, min, false, element),
    do: stop_at(reader, by_start, min, element)

  defp stop_at(reader, by_start, min, pos) do
    case by_start do
      %{^pos => {stop, _children, _cps}} ->
        stop

      _small ->
        {window, _reader} = read(reader, pos, min)
        pos + value_length(window)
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

  # A string's length up to its closing quote, `n` counted before `rest`.
  # The first `@string_walk` bytes are walked one by one, which is the
  # cheapest for a short string; a longer one is skipped to its next quote
  # or backslash by `:binary.match/2`: a record of long strings that a
  # level is read through (`value_stop/3`) is mostly string bytes, and
  # walking them cost a reduction a byte.
  @string_walk 32

  defp string_length(rest, n), do: string_walk(rest, n, @string_walk)

  defp string_walk(<<?", _rest::binary>>, n, _left), do: n + 1

  defp string_walk(<<?\\, _escaped, rest::binary>>, n, left),
    do: string_walk(rest, n + 2, left - 2)

  defp string_walk(rest, n, left) when left <= 0, do: string_skip(rest, n)
  defp string_walk(<<_c, rest::binary>>, n, left), do: string_walk(rest, n + 1, left - 1)

  defp string_skip(rest, n) do
    {at, 1} = :binary.match(rest, string_stops())

    case :binary.at(rest, at) do
      ?" ->
        n + at + 1

      ?\\ ->
        skip = at + 2
        <<_skipped::binary-size(^skip), rest::binary>> = rest
        string_skip(rest, n + skip)
    end
  end

  # The quote and the backslash as one pattern, compiled once per node.
  defp string_stops do
    case :persistent_term.get({__MODULE__, :string_stops}, nil) do
      nil ->
        pattern = :binary.compile_pattern([<<?">>, <<?\\>>])
        :persistent_term.put({__MODULE__, :string_stops}, pattern)
        pattern

      pattern ->
        pattern
    end
  end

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

  # A reader is the document's source: its text in memory, or its file
  # (with the pieces over it), read through the descriptor and the one
  # block this process keeps for the file while `with_reader/2` has it
  # open. A call inside another uses the one opened first.
  @open_key {__MODULE__, :open}

  defp with_reader(%__MODULE__{source: {:inline, _text} = source}, fun), do: fun.(source)

  defp with_reader(%__MODULE__{source: source}, fun) do
    {:file, path, _size} = base(source)
    open = Process.get(@open_key, %{})

    if Map.has_key?(open, path) do
      fun.(source)
    else
      File.open!(path, [:read, :binary, :raw], fn fd ->
        Process.put(@open_key, Map.put(open, path, {fd, 0, <<>>}))

        try do
          fun.(source)
        after
          left = Map.delete(Process.get(@open_key, %{}), path)
          if left == %{}, do: Process.delete(@open_key), else: Process.put(@open_key, left)
        end
      end)
    end
  end

  defp base({:file, _path, _size} = file), do: file
  defp base({:pieces, file, _pieces, _size}), do: file

  # `length` bytes from `pos`, fewer at the text's end.
  defp read({:inline, text} = reader, pos, length) do
    available = max(byte_size(text) - pos, 0)
    {binary_part(text, min(pos, byte_size(text)), min(length, available)), reader}
  end

  defp read({:file, path, size} = reader, pos, length),
    do: {file_bytes(path, pos, min(length, max(size - pos, 0))), reader}

  defp read({:pieces, {:file, path, _base_size}, chunks, size} = reader, pos, length) do
    case min(length, max(size - pos, 0)) do
      0 ->
        {<<>>, reader}

      wanted ->
        c = chunk_index(chunks, pos)
        {start, pieces} = elem(chunks, c)
        at = {c, piece_at(pieces, pos - start)}
        {read_pieces(at, chunks, path, pos, wanted, []), reader}
    end
  end

  defp read_pieces(_at, _chunks, _path, _pos, 0, acc),
    do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp read_pieces({c, i}, chunks, path, pos, wanted, acc) do
    {chunk_start, pieces} = elem(chunks, c)

    {bytes, n} =
      case moved(elem(pieces, i), chunk_start) do
        {start, :base, offset, length} ->
          n = min(length - (pos - start), wanted)
          {file_bytes(path, offset + pos - start, n), n}

        {start, :bytes, bytes} ->
          n = min(byte_size(bytes) - (pos - start), wanted)
          {binary_part(bytes, pos - start, n), n}
      end

    next = if i + 1 < tuple_size(pieces), do: {c, i + 1}, else: {c + 1, 0}
    read_pieces(next, chunks, path, pos + n, wanted - n, [bytes | acc])
  end

  # `wanted` bytes of the open file from `pos`: out of the block this
  # process keeps for it, else read (a block at a time, a longer range at
  # once).
  defp file_bytes(_path, _pos, 0), do: <<>>

  defp file_bytes(path, pos, wanted) do
    open = Process.get(@open_key, %{})

    {fd, block_at, block} =
      case open do
        %{^path => kept} -> kept
        _closed -> raise ArgumentError, "a JsonDoc read #{path} outside with_reader/2"
      end

    cond do
      pos >= block_at and pos + wanted <= block_at + byte_size(block) ->
        binary_part(block, pos - block_at, wanted)

      wanted > @block_bytes ->
        pread(fd, path, pos, wanted)

      true ->
        block = pread(fd, path, pos, @block_bytes)
        Process.put(@open_key, Map.put(open, path, {fd, pos, block}))
        binary_part(block, 0, min(wanted, byte_size(block)))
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
