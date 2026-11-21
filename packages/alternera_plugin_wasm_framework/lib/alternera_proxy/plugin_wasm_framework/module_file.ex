defmodule AlterneraProxy.PluginWasmFramework.ModuleFile do
  @moduledoc """
  Reads the outline of a WebAssembly core module from its bytes, without
  compiling it: its imports, exports, memories, whether it has a start
  function, and its custom sections. The runtime binding does not expose
  custom sections, and an uploaded module must be judged before anything
  of it runs, so the walk is ours: the module header, then each section's
  id and LEB128 length, reading only the sections it needs.

  `read/1` answers what it found or the first thing it cannot read, in a
  text of ours: a file that is no module, a component rather than a core
  module, a section that runs past the end. It checks nothing beyond the
  layout: what an uploaded module may contain is `UploadCheck`'s.
  """

  import Bitwise

  @magic <<0, "asm">>
  @core_version <<1, 0, 0, 0>>

  @custom 0
  @import 2
  @memory 5
  @export 7
  @start 8

  defstruct imports: [], exports: [], memories: [], start?: false, custom: []

  @typedoc """
  An import: its module and name and its kind (`:function`, `:table`,
  `:memory`, `:global`, `:tag`).
  """
  @type import :: %{module: String.t(), name: String.t(), kind: atom()}

  @typedoc """
  A memory a module defines: its minimum and maximum in 64 KiB pages,
  and whether it is shared or 64-bit.
  """
  @type memory :: %{
          min: non_neg_integer(),
          max: non_neg_integer() | nil,
          shared?: boolean(),
          memory64?: boolean()
        }

  @type t :: %__MODULE__{
          imports: [import()],
          exports: [%{name: String.t(), kind: atom()}],
          memories: [memory()],
          start?: boolean(),
          custom: [{String.t(), binary()}]
        }

  @page_bytes 65_536

  @doc "The size of a memory page, in bytes."
  @spec page_bytes() :: pos_integer()
  def page_bytes, do: @page_bytes

  @doc "Reads the outline of `wasm`."
  @spec read(binary()) :: {:ok, t()} | {:error, String.t()}
  def read(<<@magic, @core_version, rest::binary>>) do
    case sections(rest, %__MODULE__{}) do
      {:ok, file} ->
        {:ok,
         %{
           file
           | imports: Enum.reverse(file.imports),
             exports: Enum.reverse(file.exports),
             memories: Enum.reverse(file.memories),
             custom: Enum.reverse(file.custom)
         }}

      :error ->
        {:error, "the file is not a well-formed WebAssembly module"}
    end
  end

  def read(<<@magic, _version::binary-size(2), 1, 0, _rest::binary>>),
    do: {:error, "the file is a WebAssembly component; a core module is needed"}

  def read(<<@magic, _rest::binary>>),
    do: {:error, "the file is a WebAssembly module of a version this proxy does not read"}

  def read(_other), do: {:error, "the file is not a WebAssembly module"}

  @doc "The contents of the custom sections named `name`, in file order."
  @spec custom(t(), String.t()) :: [binary()]
  def custom(%__MODULE__{custom: custom}, name),
    do: for({^name, content} <- custom, do: content)

  defp sections(<<>>, file), do: {:ok, file}

  defp sections(<<id, rest::binary>>, file) do
    with {:ok, size, rest} <- uleb(rest),
         <<content::binary-size(^size), rest::binary>> <- rest,
         {:ok, file} <- section(id, content, file) do
      sections(rest, file)
    else
      _other -> :error
    end
  end

  defp section(@custom, content, file) do
    with {:ok, name, rest} <- name(content),
         do: {:ok, %{file | custom: [{name, rest} | file.custom]}}
  end

  defp section(@import, content, file) do
    with {:ok, imports, <<>>} <- vec(content, &import_entry/1),
         do: {:ok, %{file | imports: Enum.reverse(imports, file.imports)}}
  end

  defp section(@memory, content, file) do
    with {:ok, memories, <<>>} <- vec(content, &limits/1),
         do: {:ok, %{file | memories: Enum.reverse(memories, file.memories)}}
  end

  defp section(@export, content, file) do
    with {:ok, exports, <<>>} <- vec(content, &export_entry/1),
         do: {:ok, %{file | exports: Enum.reverse(exports, file.exports)}}
  end

  defp section(@start, _content, file), do: {:ok, %{file | start?: true}}
  defp section(_id, _content, file), do: {:ok, file}

  defp import_entry(bytes) do
    with {:ok, module, rest} <- name(bytes),
         {:ok, field, <<kind, rest::binary>>} <- name(rest),
         {:ok, kind, rest} <- import_desc(kind, rest) do
      {:ok, %{module: module, name: field, kind: kind}, rest}
    else
      _other -> :error
    end
  end

  defp import_desc(0, rest), do: tag(:function, uleb(rest))

  defp import_desc(1, <<_reftype, rest::binary>>),
    do: tag(:table, limits(rest))

  defp import_desc(2, rest), do: tag(:memory, limits(rest))
  defp import_desc(3, <<_valtype, _mutable, rest::binary>>), do: {:ok, :global, rest}
  defp import_desc(4, <<_attribute, rest::binary>>), do: tag(:tag, uleb(rest))
  defp import_desc(_kind, _rest), do: :error

  defp tag(kind, {:ok, _value, rest}), do: {:ok, kind, rest}
  defp tag(_kind, _error), do: :error

  defp export_entry(bytes) do
    with {:ok, name, <<kind, rest::binary>>} <- name(bytes),
         {:ok, _index, rest} <- uleb(rest) do
      {:ok, %{name: name, kind: export_kind(kind)}, rest}
    else
      _other -> :error
    end
  end

  defp export_kind(0), do: :function
  defp export_kind(1), do: :table
  defp export_kind(2), do: :memory
  defp export_kind(3), do: :global
  defp export_kind(4), do: :tag
  defp export_kind(_other), do: :unknown

  # Limits: a flags byte (bit 0 a maximum follows, bit 1 shared, bit 2
  # 64-bit), the minimum, and the maximum when there is one.
  defp limits(<<flags, rest::binary>>) when flags < 8 do
    with {:ok, min, rest} <- uleb(rest),
         {:ok, max, rest} <- maximum(flags &&& 1, rest) do
      {:ok, %{min: min, max: max, shared?: (flags &&& 2) != 0, memory64?: (flags &&& 4) != 0},
       rest}
    end
  end

  defp limits(_bytes), do: :error

  defp maximum(0, rest), do: {:ok, nil, rest}
  defp maximum(1, rest), do: uleb(rest)

  defp name(bytes) do
    with {:ok, size, rest} <- uleb(bytes),
         <<name::binary-size(^size), rest::binary>> <- rest,
         true <- String.valid?(name) do
      {:ok, name, rest}
    else
      _other -> :error
    end
  end

  defp vec(bytes, entry) do
    with {:ok, count, rest} <- uleb(bytes), do: entries(count, rest, entry, [])
  end

  defp entries(0, rest, _entry, acc), do: {:ok, Enum.reverse(acc), rest}

  defp entries(count, rest, entry, acc) do
    case entry.(rest) do
      {:ok, value, rest} -> entries(count - 1, rest, entry, [value | acc])
      _error -> :error
    end
  end

  # An unsigned LEB128 number of at most 64 bits.
  defp uleb(bytes), do: uleb(bytes, 0, 0)

  defp uleb(<<byte, rest::binary>>, shift, acc) when shift < 64 do
    acc = acc ||| (byte &&& 0x7F) <<< shift
    if (byte &&& 0x80) == 0, do: {:ok, acc, rest}, else: uleb(rest, shift + 7, acc)
  end

  defp uleb(_bytes, _shift, _acc), do: :error
end
