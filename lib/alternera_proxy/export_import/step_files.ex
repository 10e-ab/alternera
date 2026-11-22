defmodule AlterneraProxy.ExportImport.StepFiles do
  @moduledoc """
  The stored files a pipeline's steps pin (`Plugin.Provisional.Files`, the
  WebAssembly module plugin's compiled modules), carried by an export
  next to the pipelines and taken back by an import (format version 16).

  ## In a file

  An archive carries each file as an entry of its own,
  `files/<plugin>/<digest>.<extension>` (the plugin's `file_extension/0`,
  `bin` without one). A single file (one pipeline, a release) has no
  room for entries, so it carries them in a top-level `files` list,
  base64-encoded as a single test's binary body is, written last
  (`yaml_section/1`) and read apart from the YAML (`split_yaml/1`), so
  the bytes do not count against the YAML size limit:

      files:
        - plugin: wasm_module
          digest: sha256:9f2c…
          bytes: AGFzbQEAAAAB…

  Never inside a pipeline's own document: the Text layout and the
  release compare's text diff read that, and show the digest and name
  the step's settings hold, not the bytes. A masking scope does not touch
  them: a module is configuration, not recorded traffic.

  ## On import

  Each carried file is checked against its digest; one that does not
  match, or does not decode, is an error of the file naming the digest.
  For every file a pipeline of the import pins (`pinned/1`):

    * the tenant stores it already: taken as it is, not handed over;
    * the file carries it: the preview runs the plugin's `check_file/1`
      (no compile, nothing stored) and lends the file to the save check
      when it passes (`lendable/2`); Apply runs its `accept_file/4`,
      which takes it as an upload into the step (the same checks, the
      compile, the quota, the rate and the switch) and stores it, just
      before it writes the first pipeline that pins it (`store/5`), so a
      pipeline the import skips stores none;
    * neither: an error of the preview naming the step and the digest,
      as the save would refuse it (`Pipelines.StoredFileRefs`).

  A carried file no imported pipeline pins is not stored.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Plugin.Provisional.Files

  # As much as an archive may unpack to (`Archive`).
  @max_section_bytes 100 * 1024 * 1024

  @typedoc "A file a step pins, with the plugin that keeps it."
  @type pinned :: %{
          plugin: module(),
          plugin_id: String.t(),
          digest: String.t(),
          name: String.t() | nil,
          step: String.t()
        }

  @typedoc "Carried files, by plugin id and digest."
  @type carried :: %{{String.t(), String.t()} => binary()}

  @doc """
  The files the steps of `pipelines` (stored records or a file's
  documents, with their sections) pin, the first step that pins each.
  """
  @spec pinned([map()]) :: [pinned()]
  def pinned(pipelines) do
    for pipeline <- List.wrap(pipelines),
        is_map(pipeline),
        %{node: node} = entry <- Walk.nodes(pipeline),
        Node.type(node) == :step,
        {:ok, module} <- [PluginRegistry.fetch(Walk.field(node, "plugin"))],
        Code.ensure_loaded?(module),
        function_exported?(module, :pinned_files, 1),
        settings = Walk.fetch_settings(node),
        %{digest: digest} = file <- module.pinned_files(settings) do
      %{
        plugin: module,
        plugin_id: module.__plugin__().id,
        digest: digest,
        name: file[:name],
        step: "#{pipeline_name(pipeline)}, step #{entry.label}"
      }
    end
    |> Enum.uniq_by(&{&1.plugin_id, &1.digest})
  end

  defp pipeline_name(pipeline), do: Map.get(pipeline, :name) || Map.get(pipeline, "name")

  ## Export

  @doc """
  The bytes of the files `pipelines` pin in `tenant_id`, as
  `[%{plugin_id:, digest:, extension:, bytes:}]`. A file that cannot be
  read is left out (logged): the import then names it as missing.
  """
  @spec read([map()], String.t()) :: [map()]
  def read(pipelines, tenant_id) do
    for file <- pinned(pipelines),
        {:ok, bytes} <- [bytes(tenant_id, file)] do
      %{
        plugin_id: file.plugin_id,
        digest: file.digest,
        extension: extension(file.plugin),
        bytes: bytes
      }
    end
  end

  defp bytes(tenant_id, file) do
    case Files.bytes(tenant_id, file.plugin_id, file.digest) do
      {:ok, bytes} ->
        {:ok, bytes}

      :not_found ->
        Logger.warning(
          "Export: #{file.step} pins sha256:#{file.digest}, which tenant #{tenant_id} does not store; left out"
        )

        :not_found

      {:error, message} ->
        Logger.error("Export: could not read sha256:#{file.digest} of #{file.step}: #{message}")
        {:error, message}
    end
  end

  defp extension(module) do
    if function_exported?(module, :file_extension, 0), do: module.file_extension(), else: "bin"
  end

  @doc "`doc` with the `files` list of the files `pipelines` pin, left out when there are none."
  @spec put_files(map(), [map()], String.t() | nil) :: map()
  def put_files(doc, _pipelines, nil), do: doc

  def put_files(doc, pipelines, tenant_id) do
    case read(pipelines, tenant_id) do
      [] ->
        doc

      files ->
        Map.put(
          doc,
          "files",
          Enum.map(files, fn file ->
            %{
              "plugin" => file.plugin_id,
              "digest" => "sha256:" <> file.digest,
              "bytes" => Base.encode64(file.bytes)
            }
          end)
        )
    end
  end

  @doc """
  A single file's `files` list as the YAML text that ends the file
  (`Exporter.to_yaml/1`), one entry of three lines per file, the bytes on
  one line:

      files:
        - plugin: wasm_module
          digest: sha256:9f2c…
          bytes: AGFzbQEAAAAB…

  Valid YAML, so any reader takes it; the importer reads it without the
  YAML parser (`split_yaml/1`).
  """
  @spec yaml_section([map()]) :: String.t()
  def yaml_section(files) do
    entries =
      for %{"plugin" => plugin, "digest" => digest, "bytes" => bytes} <- files,
          do: "  - plugin: #{plugin}\n    digest: #{digest}\n    bytes: #{bytes}\n"

    IO.iodata_to_binary(["files:\n" | entries])
  end

  @doc """
  The most bytes of a single file's `files` section `split_yaml/1` takes
  (the base64 text): as much as an archive may unpack to.
  """
  @spec max_section_bytes() :: pos_integer()
  def max_section_bytes, do: @max_section_bytes

  @doc """
  A single file split into the YAML before its `files` section and the
  entries of that section (`yaml_section/1`), read line by line: the
  module bytes never reach the YAML parser, whose memory grows some forty
  times a document's size, so they do not count against its size limit.
  `{yaml, files}`, `{yaml, nil}` when the text does not end with a
  section in exactly that shape (it is then parsed as YAML, whole), or
  `{:error, message}` for a section past `max_section_bytes/0`.
  """
  @spec split_yaml(binary()) :: {binary(), [map()] | nil} | {:error, String.t()}
  def split_yaml(text) when is_binary(text) do
    with [_ | _] = found <- :binary.matches(text, "\nfiles:\n"),
         {at, len} = List.last(found),
         start = at + len,
         section = binary_part(text, start, byte_size(text) - start),
         {:ok, files} <- section_entries(section) do
      if byte_size(section) > @max_section_bytes do
        Logger.warning(
          "Import: the files section holds #{byte_size(section)} bytes, past #{@max_section_bytes}"
        )

        {:error,
         "The file's modules are too large: at most #{div(@max_section_bytes, 1_048_576)} MB of them in one file."}
      else
        {binary_part(text, 0, at + 1), files}
      end
    else
      _other -> {text, nil}
    end
  end

  defp section_entries(section) do
    section
    |> String.split("\n")
    |> Enum.reject(&(&1 == ""))
    |> Enum.chunk_every(3)
    |> Enum.reduce_while({:ok, []}, fn
      ["  - plugin: " <> plugin, "    digest: " <> digest, "    bytes: " <> bytes], {:ok, acc} ->
        if section_value?(plugin) and section_value?(digest) and section_value?(bytes),
          do: {:cont, {:ok, [%{"plugin" => plugin, "digest" => digest, "bytes" => bytes} | acc]}},
          else: {:halt, :error}

      _other, _acc ->
        {:halt, :error}
    end)
    |> case do
      {:ok, [_ | _] = files} -> {:ok, Enum.reverse(files)}
      _other -> :error
    end
  end

  # A value the section writes bare: an id, `sha256:<hex>` or base64.
  defp section_value?(value),
    do: value != "" and not String.contains?(value, [" ", "#", "'", "\""])

  @doc "An archive's entries for the files `pipelines` pin: `[{name, bytes}]`."
  @spec archive_entries([map()], String.t() | nil) :: [{String.t(), binary()}]
  def archive_entries(_pipelines, nil), do: []

  def archive_entries(pipelines, tenant_id) do
    for file <- read(pipelines, tenant_id),
        do: {"files/#{file.plugin_id}/#{file.digest}.#{file.extension}", file.bytes}
  end

  @doc "The digests of the files `pipelines` pin, for an export that leaves the bytes out."
  @spec digests([map()]) :: [String.t()]
  def digests(pipelines), do: Enum.map(pinned(pipelines), &("sha256:" <> &1.digest))

  ## Import

  @doc "A single file's `files` list read back: `{carried, errors}`."
  @spec from_doc(term()) :: {carried(), [String.t()]}
  def from_doc(nil), do: {%{}, []}

  def from_doc(list) when is_list(list) do
    Enum.reduce(list, {%{}, []}, fn
      %{"plugin" => plugin, "digest" => "sha256:" <> hex, "bytes" => encoded}, {acc, errors}
      when is_binary(plugin) and is_binary(encoded) ->
        case Base.decode64(encoded, ignore: :whitespace) do
          {:ok, bytes} -> take(acc, errors, plugin, hex, bytes)
          :error -> {acc, errors ++ ["The file's sha256:#{hex} is not valid base64."]}
        end

      other, {acc, errors} ->
        Logger.warning("Import: an entry of files does not read: #{inspect(other, limit: 5)}")

        {acc,
         errors ++
           ["An entry of the file's files does not read: it needs plugin, digest and bytes."]}
    end)
  end

  def from_doc(_other), do: {%{}, ["The file's files is not a list."]}

  @doc "An archive's `files/` entries (`%{\"<plugin>/<digest>\" => bytes}`) read back: `{carried, errors}`."
  @spec from_entries(%{String.t() => binary()}) :: {carried(), [String.t()]}
  def from_entries(entries) do
    Enum.reduce(entries, {%{}, []}, fn {path, bytes}, {acc, errors} ->
      case String.split(path, "/") do
        [plugin, name] ->
          take(acc, errors, plugin, name |> Path.rootname() |> String.downcase(), bytes)

        _other ->
          {acc, errors ++ ["The archive entry files/#{path} is not files/<plugin>/<digest>."]}
      end
    end)
  end

  # A file whose bytes are not what its digest says is refused, whatever
  # name it carries.
  defp take(acc, errors, plugin, hex, bytes) do
    actual = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    if actual == String.downcase(hex) do
      {Map.put(acc, {plugin, actual}, bytes), errors}
    else
      Logger.warning("Import: a carried file named sha256:#{hex} hashes to sha256:#{actual}")

      {acc,
       errors ++
         ["The file's sha256:#{hex} does not match its bytes (they hash to sha256:#{actual})."]}
    end
  end

  @doc """
  The preview of the files `pipelines` pin in `tenant_id`: `{files,
  errors}`, each file as `%{plugin_id:, digest:, name:, size:, new?:}`
  (`new?` when the import stores it), the errors naming the step.
  """
  @spec preview([map()], carried(), String.t() | nil) :: {[map()], [String.t()]}
  def preview(_pipelines, _carried, nil), do: {[], []}

  def preview(pipelines, carried, tenant_id) do
    pipelines
    |> pinned()
    |> Enum.map(fn file -> {file, look(file, carried, tenant_id)} end)
    |> Enum.reduce({[], []}, fn
      {file, {:stored, size}}, {files, errors} ->
        {files ++ [row(file, size, false)], errors}

      {file, {:carried, bytes}}, {files, errors} ->
        case file.plugin.check_file(bytes) do
          :ok -> {files ++ [row(file, byte_size(bytes), true)], errors}
          {:error, message} -> {files, errors ++ [refusal(file, message)]}
        end

      {file, {:error, message}}, {files, errors} ->
        {files, errors ++ [refusal(file, message)]}
    end)
  end

  defp row(file, size, new?),
    do: %{plugin_id: file.plugin_id, digest: file.digest, name: file.name, size: size, new?: new?}

  defp refusal(file, message), do: "#{file.step}: the module sha256:#{file.digest}: #{message}"

  defp look(file, carried, tenant_id) do
    case Files.info(tenant_id, file.plugin_id, file.digest) do
      {:ok, info} ->
        {:stored, info.size}

      :not_found ->
        case Map.fetch(carried, {file.plugin_id, file.digest}) do
          {:ok, bytes} -> {:carried, bytes}
          :error -> {:error, "not stored for this tenant, and the file does not carry it"}
        end

      {:error, message} ->
        {:error, "could not be looked up (#{message})"}
    end
  end

  @doc "The import's counts of the files it stored, before the first pipeline is written."
  @spec empty_results() :: map()
  def empty_results, do: %{stored: 0, unchanged: 0, failed: 0, errors: []}

  @doc """
  Stores the carried files one pipeline (a file's document) pins that
  `tenant_id` lacks, each through the plugin's `accept_file/4` as
  `user_id`, just before the import writes that pipeline: a pipeline the
  import skips stores nothing. `results` counts `stored:`, `unchanged:`,
  `failed:` and `errors:` across the import; a file met before (another
  pipeline pins it) is not counted or tried again. A file refused here
  is not stored, so the save of the pipeline that pins it refuses it in
  turn, naming the digest (`Pipelines.StoredFileRefs`).
  """
  @spec store(map(), carried(), String.t(), String.t() | nil, map()) :: map()
  def store(pipeline, carried, tenant_id, user_id, results) do
    done = Map.get(results, :done, MapSet.new())

    [pipeline]
    |> pinned()
    |> Enum.reject(&MapSet.member?(done, {&1.plugin_id, &1.digest}))
    |> Enum.reduce(results, fn file, acc ->
      acc =
        Map.put(
          acc,
          :done,
          MapSet.put(Map.get(acc, :done, MapSet.new()), {file.plugin_id, file.digest})
        )

      case look(file, carried, tenant_id) do
        {:stored, _size} ->
          %{acc | unchanged: acc.unchanged + 1}

        {:carried, bytes} ->
          case file.plugin.accept_file(tenant_id, user_id, file.name, bytes) do
            {:ok, _accepted} ->
              %{acc | stored: acc.stored + 1}

            {:error, message} ->
              Logger.warning("Import: #{refusal(file, message)}")
              %{acc | failed: acc.failed + 1, errors: acc.errors ++ [refusal(file, message)]}
          end

        # The save names it as missing; counted as nothing here.
        {:error, _message} ->
          acc
      end
    end)
  end

  @doc "`results` of `store/5` without what it kept between pipelines."
  @spec finish(map()) :: map()
  def finish(results), do: Map.delete(results, :done)

  @doc """
  What an import's preview lends the save check (`ValidateSections.import_files_key/0`):
  `{plugin_id, digest}` of each carried file the plugin's `check_file/1`
  passes, so a step pinning one is not refused as unstored (Apply stores
  it before it writes the pipeline). One the check refuses is not lent:
  the preview names it (`preview/3`) and the save refuses it too.
  """
  @spec lendable([map()], carried()) :: MapSet.t()
  def lendable(pipelines, carried) do
    for file <- pinned(pipelines),
        {:ok, bytes} <- [Map.fetch(carried, {file.plugin_id, file.digest})],
        file.plugin.check_file(bytes) == :ok,
        into: MapSet.new(),
        do: {file.plugin_id, file.digest}
  end
end
