defmodule Alternera.ExportImport.ReleaseDirectory do
  @moduledoc """
  A release file (`Exporter.export_release/2`) as a directory of files, the
  form git carries between machines (environments, step 5): the same
  release always gives the same bytes, so a commit's diff shows what the
  release changed and nothing else.

      release.yaml                   name, version, note, source, requires,
                                     API versions
      pipelines/<name>.yaml          one per pipeline, its frozen tests and
                                     triggers with it
      schemas/<name>.yaml            the registry schemas it carries
      api_definitions/<name>.yaml    the API definitions it carries
      files/<plugin>/<digest>        the step files it pins, as raw bytes

  Against the single file it leaves out what changes from one export to
  the next or from one machine to another: `exported_at`, the release's
  `number` (each installation counts its own), the values `requires`
  suggests for its variables (the exporting tenant's, read at export) and
  the database ids. A
  pipeline goes by its name; a Call, For each or Async step names the
  pipeline it calls (`pipeline_name`) and a step or trigger the client
  it acts as (`as_client_name`), and the ids beside them are dropped; an
  access block lists its clients by name (`access_clients_by_name`).
  A frozen test's stub of a call to another pipeline of the release names
  it by the id its name reads as (`name_id/2`). An id with no name beside
  it (a callee deleted before the release, or one outside it) stays.

  `read/1` puts the single file's shape back, ids included: each name gets
  a UUID made from it (`name_id/2`), which no record of any tenant has, so
  the importer finds every pipeline and client by name, as it does for
  a single file from another tenant, and a call between two pipelines of
  the directory still meets its callee.

  `source` records where the release was written: the installation
  (`installation/0`, `:installation_name` in the config), the release's
  version and, when known, the environment and who promoted it. The
  importer keeps it in the release's `imported_from`.
  """

  require Logger

  alias Alternera.ExportImport.Archive
  alias Alternera.ExportImport.Exporter
  alias Alternera.Testing.StubStaleness
  alias Alternera.YamlValues

  @release_file "release.yaml"
  @flow_keys ~w(before implementation after on_error)

  @typedoc "A path in the directory, relative to its root, and the file's bytes."
  @type file :: {String.t(), binary()}

  @doc """
  The installation's name, as `source` records it: `:installation_name`
  in the config (`INSTALLATION_NAME`), else the machine's host name.
  """
  @spec installation() :: String.t()
  def installation do
    case Application.get_env(:alternera, :installation_name) do
      name when is_binary(name) and name != "" ->
        name

      _unset ->
        {:ok, host} = :inet.gethostname()
        to_string(host)
    end
  end

  @doc """
  The files of `release`, a map `Exporter.export_release/2` made, sorted
  by path. `source` adds to the release's `source`: `"environment"` and
  `"promoted_by"` when the caller knows them.
  """
  @spec files(map(), map()) :: [file()]
  def files(%{"resource_type" => "pipeline_release"} = release, source \\ %{}) do
    {pipelines, release} = Map.pop(release, "pipelines", [])
    {schemas, release} = Map.pop(release, "schemas", [])
    {definitions, release} = Map.pop(release, "api_definitions", [])
    {carried, release} = Map.pop(release, "files", [])

    header =
      release
      |> Map.drop(["exported_at", "number"])
      |> Map.update("requires", nil, &without_values/1)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put("source", source(release, source))

    ids = name_ids(pipelines)

    [{@release_file, Exporter.to_yaml(header)}]
    |> Kernel.++(
      named_files("pipelines", Enum.map(pipelines, &without_ids(&1, ids)), &pipeline_yaml/1)
    )
    |> Kernel.++(named_files("schemas", schemas, &Exporter.to_yaml/1))
    |> Kernel.++(named_files("api_definitions", definitions, &Exporter.to_yaml/1))
    |> Kernel.++(Enum.flat_map(carried, &step_file/1))
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp source(release, given) do
    %{"installation" => installation(), "release" => release["version"]}
    |> Map.merge(Map.take(given, ["environment", "promoted_by"]))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # `requires` names the variables the release needs, without the values
  # the exporting tenant holds today: those change apart from the release
  # (its bytes would too) and belong to that environment, not the next.
  defp without_values(%{"variables" => variables} = requires) when is_list(variables),
    do: %{requires | "variables" => Enum.map(variables, &drop_value/1)}

  defp without_values(requires), do: requires

  defp drop_value(%{} = variable), do: Map.delete(variable, "value")
  defp drop_value(variable), do: variable

  # A pipeline's file carries no header of its own: `release.yaml` holds
  # the format version, `read/1` puts it back.
  defp pipeline_yaml(pipeline),
    do: pipeline |> Map.drop(["format_version", "resource_type"]) |> Exporter.pipeline_yaml()

  # One file per document under `dir`, named after the document's name.
  # Two names that make the same file name (`a b` and `a-b`, or `A` and
  # `a` on a file system that ignores case) take `-2`, `-3`, … in name
  # order, so the same documents always get the same names.
  defp named_files(dir, documents, encode) do
    documents
    |> Enum.sort_by(&to_string(&1["name"]))
    |> Enum.map_reduce(MapSet.new(), fn doc, used ->
      name = unused(file_name(doc["name"]), used, 1)
      {{"#{dir}/#{name}.yaml", encode.(doc)}, MapSet.put(used, String.downcase(name))}
    end)
    |> elem(0)
  end

  defp file_name(name) do
    case name |> to_string() |> String.replace(~r/[^A-Za-z0-9._-]+/, "-") |> String.trim("-") do
      "" -> "unnamed"
      "." <> _ = dotted -> "_" <> dotted
      safe -> safe
    end
  end

  defp unused(base, used, n) do
    name = if n == 1, do: base, else: "#{base}-#{n}"
    if MapSet.member?(used, String.downcase(name)), do: unused(base, used, n + 1), else: name
  end

  defp step_file(%{"plugin" => plugin, "digest" => "sha256:" <> hex, "bytes" => encoded}) do
    case Base.decode64(encoded, ignore: :whitespace) do
      {:ok, bytes} ->
        [{"files/#{plugin}/#{hex}", bytes}]

      :error ->
        Logger.error("A release's step file sha256:#{hex} of #{plugin} is not valid base64")
        []
    end
  end

  ## Ids out, names in

  # Each pipeline's id => the id its name reads as (`name_id/2`).
  defp name_ids(pipelines),
    do: Map.new(pipelines, &{to_string(&1["id"]), name_id("pipeline", to_string(&1["name"]))})

  defp without_ids(pipeline, name_ids) do
    pipeline
    |> Map.delete("id")
    |> access_by_name()
    |> Map.new(fn
      {key, nodes} when key in @flow_keys -> {key, walk(nodes, &named_only/1)}
      {"triggers", triggers} -> {"triggers", Enum.map(List.wrap(triggers), &named_only/1)}
      {"tests", tests} when is_list(tests) -> {"tests", Enum.map(tests, &test_ids(&1, name_ids))}
      other -> other
    end)
  end

  # A frozen test's stubs and staleness keys name a pipeline by id, with
  # no name beside it: one of the release's pipelines is written as the id
  # its name reads as (`name_id/2`), the id the importer meets its callee
  # by, so the bytes stay the same across machines. The test's own
  # pipeline is `owner` already; an id outside the release stays.
  defp test_ids(%{} = test, name_ids) do
    rename = &Map.get(name_ids, &1, &1)

    test
    |> Map.update("stubs", [], fn stubs ->
      Enum.map(List.wrap(stubs), fn
        %{"pipeline_id" => id} = stub when is_binary(id) -> %{stub | "pipeline_id" => rename.(id)}
        stub -> stub
      end)
    end)
    |> then(fn
      %{"staleness" => setting} = test ->
        %{test | "staleness" => StubStaleness.map_pipeline_ids(setting, rename)}

      test ->
        test
    end)
  end

  defp test_ids(test, _name_ids), do: test

  # Every map of a flow, at any depth: steps hold steps (a branch, a try).
  defp walk(list, fun) when is_list(list), do: Enum.map(list, &walk(&1, fun))

  defp walk(%{} = map, fun),
    do: map |> fun.() |> Map.new(fn {key, value} -> {key, walk(value, fun)} end)

  defp walk(other, _fun), do: other

  # A step's configuration (or a trigger) naming what an id points at
  # drops the id.
  defp named_only(%{"configuration" => %{} = config} = step),
    do: %{step | "configuration" => named_only(config)}

  defp named_only(%{} = map) do
    map
    |> drop_named("pipeline_id", "pipeline_name")
    |> drop_named("as_client_id", "as_client_name")
  end

  defp drop_named(map, id_key, name_key) do
    case map do
      %{^name_key => name} when is_binary(name) and name != "" -> Map.delete(map, id_key)
      _ -> map
    end
  end

  # The access block's ids that have a name become the list of names; an
  # id without one stays in `access_clients`.
  defp access_by_name(%{"access_clients" => [_ | _] = ids} = pipeline) do
    names = Map.get(pipeline, "access_client_names") || %{}
    {named, bare} = Enum.split_with(ids, &is_binary(Map.get(names, &1)))

    pipeline
    |> Map.delete("access_client_names")
    |> Map.put("access_clients", bare)
    |> Map.put(
      "access_clients_by_name",
      named |> Enum.map(&Map.fetch!(names, &1)) |> Enum.sort()
    )
  end

  defp access_by_name(pipeline), do: Map.delete(pipeline, "access_client_names")

  @doc """
  `files` as a ZIP whose entries sit in the folder `folder`, for a
  download: unpacked, it is the directory, and an import reads it as one.
  `{:ok, zip}` or `{:error, reason}` (logged).
  """
  @spec zip([file()], String.t()) :: {:ok, binary()} | {:error, term()}
  def zip(files, folder) do
    entries = for {path, bytes} <- files, do: {String.to_charlist("#{folder}/#{path}"), bytes}

    case :zip.create(~c"release.zip", entries, [:memory]) do
      {:ok, {_name, zip}} ->
        {:ok, zip}

      {:error, reason} = failed ->
        Logger.error("Could not zip a release directory: #{inspect(reason)}")
        failed
    end
  end

  ## Reading

  @doc """
  Whether `files` (paths and bytes, as an archive holds them) are a
  release directory: they hold `release.yaml` at the root or in a single
  top folder.
  """
  @spec release?([file()]) :: boolean()
  def release?(files), do: root(files) != :none

  @doc """
  The single file's map back from a directory's `files`: `{:ok, map}` for
  the importer to read as it reads a single file, or `{:error, messages}`
  (logged) when a file is not YAML or is not a map.
  """
  @spec read([file()]) :: {:ok, map()} | {:error, [String.t()]}
  def read(files) do
    prefix =
      case root(files) do
        :none -> ""
        prefix -> prefix
      end

    # A file or folder whose name starts with a dot (`.DS_Store`,
    # `.git`) and `__MACOSX/` are the system's, not the release's: never
    # read, never refused. The export never names a file so (`file_name/1`).
    {inside, outside} =
      files
      |> Enum.reject(fn {path, _bytes} -> system_path?(path) end)
      |> Enum.split_with(fn {path, _bytes} -> String.starts_with?(path, prefix) end)

    entries = for {path, bytes} <- inside, do: {String.replace_prefix(path, prefix, ""), bytes}

    with :ok <- check_paths(entries, Enum.map(outside, &elem(&1, 0)), prefix),
         {:ok, header} <- yaml(entries, @release_file),
         :ok <- check_type(header),
         {:ok, pipelines} <- documents(entries, "pipelines/"),
         {:ok, schemas} <- documents(entries, "schemas/"),
         {:ok, definitions} <- documents(entries, "api_definitions/") do
      version = header["format_version"]

      pipelines =
        Enum.map(pipelines, fn pipeline ->
          pipeline
          |> with_ids()
          |> Map.merge(%{"format_version" => version, "resource_type" => "pipeline"})
        end)

      {:ok,
       header
       |> Map.put("pipelines", pipelines)
       |> put_list("schemas", schemas)
       |> put_list("api_definitions", definitions)
       |> put_list("files", carried(entries))}
    end
  end

  defp root(files) do
    paths = Enum.map(files, &elem(&1, 0))

    if @release_file in paths, do: "", else: folder_root(paths)
  end

  # `release.yaml` in exactly one top folder: that folder is the root.
  defp folder_root(paths) do
    case Enum.filter(paths, &(Path.basename(&1) == @release_file)) do
      [path] ->
        case Path.split(path) do
          [dir, @release_file] -> dir <> "/"
          _deeper -> :none
        end

      _none_or_many ->
        :none
    end
  end

  defp system_path?(path) do
    String.starts_with?(path, "__MACOSX/") or
      path |> String.split("/") |> Enum.any?(&String.starts_with?(&1, "."))
  end

  @release_dirs ~w(pipelines/ schemas/ api_definitions/ files/)

  # A file in one of the release's own folders that `read/1` would not
  # read (`pipelines/a.yml`, `pipelines/old/a.yaml`, `files/a`) is refused
  # by name: skipped, it would drop a pipeline without a word. So is one
  # of those folders beside the folder that holds `release.yaml`
  # (`outside`, the ZIP's other paths) rather than in it. Anything else (a
  # README) is not the release's and is left alone, logged.
  defp check_paths(entries, outside, prefix) do
    {stray, other} =
      entries
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&(&1 == @release_file or known_path?(&1)))
      |> Enum.split_with(&String.starts_with?(&1, @release_dirs))

    {misplaced, elsewhere} = Enum.split_with(outside, &misplaced?/1)

    if other ++ elsewhere != [],
      do: Logger.info("Import: a release directory's #{inspect(other ++ elsewhere)} left alone")

    case Enum.map(stray, &stray_message/1) ++ Enum.map(misplaced, &misplaced_message(&1, prefix)) do
      [] ->
        :ok

      messages ->
        Logger.warning(
          "Import: a release directory holds files it cannot read: #{inspect(stray ++ misplaced)}"
        )

        {:error, messages}
    end
  end

  # A release folder at the top, or in another top folder than the root's.
  defp misplaced?(path) do
    [_top | below] = String.split(path, "/", parts: 2)
    Enum.any?([path | below], &String.starts_with?(&1, @release_dirs))
  end

  defp stray_message(path),
    do:
      "#{path} is not a file of a release directory: a pipeline, schema or API " <>
        "definition is <folder>/<name>.yaml, a step file files/<plugin>/<digest>."

  defp misplaced_message(path, prefix),
    do:
      "#{path} lies outside #{String.trim_trailing(prefix, "/")}/, the folder that holds release.yaml."

  defp known_path?(path) do
    case String.split(path, "/") do
      [dir, name] when dir in ~w(pipelines schemas api_definitions) ->
        String.ends_with?(name, ".yaml")

      ["files", _plugin, _hex] ->
        true

      _other ->
        false
    end
  end

  # `release.yaml` is read as a release and nothing else: the importer
  # picks what a document writes by its `resource_type`, and a branch the
  # system actor imports (`Hooks.import_release_files/4`) must not turn
  # its header into a settings, test or records document that writes at
  # once, past the release's activation. `files/2` always writes the type.
  defp check_type(%{"resource_type" => "pipeline_release"}), do: :ok

  defp check_type(header) do
    type = header["resource_type"]

    Logger.warning(
      "Import: a release directory's #{@release_file} has resource_type #{inspect(type)}"
    )

    {:error,
     [
       "#{@release_file} must have resource_type pipeline_release, not #{inspect(type)}."
     ]}
  end

  defp yaml(entries, path) do
    case List.keyfind(entries, path, 0) do
      {^path, bytes} ->
        parse(path, bytes)

      nil ->
        Logger.warning("Import: a release directory has no #{path}")
        {:error, ["The release directory has no #{path}."]}
    end
  end

  defp documents(entries, dir) do
    entries
    |> Enum.filter(fn {path, _bytes} ->
      String.starts_with?(path, dir) and String.ends_with?(path, ".yaml") and
        not String.contains?(String.replace_prefix(path, dir, ""), "/")
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn {path, bytes}, {:ok, acc} ->
      case parse(path, bytes) do
        {:ok, doc} -> {:cont, {:ok, [doc | acc]}}
        {:error, _} = failed -> {:halt, failed}
      end
    end)
    |> case do
      {:ok, docs} -> {:ok, Enum.reverse(docs)}
      failed -> failed
    end
  end

  # The archive's limit on one YAML entry (`Archive.max_yaml_entry_size/0`)
  # holds here too: a branch read by the git poll (`release_header/1`)
  # reaches this without going through an archive.
  defp parse(path, bytes) do
    max = Archive.max_yaml_entry_size()

    if byte_size(bytes) > max do
      Logger.warning(
        "Import: #{path} of a release directory is #{byte_size(bytes)} bytes (max #{max})"
      )

      {:error, ["#{path} is too large: a YAML file may be at most #{div(max, 1024 * 1024)} MB."]}
    else
      parse_yaml(path, bytes)
    end
  end

  defp parse_yaml(path, bytes) do
    case YamlValues.parse(bytes) do
      {:ok, %{} = doc} ->
        {:ok, doc}

      {:ok, other} ->
        Logger.warning(
          "Import: #{path} of a release directory is not a map: #{inspect(other, limit: 5)}"
        )

        {:error, ["#{path} does not hold a map."]}

      {:error, reason} ->
        Logger.warning(
          "Import: #{path} of a release directory does not parse: #{inspect(reason)}"
        )

        {:error, ["#{path} is not valid YAML."]}
    end
  end

  defp carried(entries) do
    for {"files/" <> rest, bytes} <- entries, [plugin, hex] <- [String.split(rest, "/")] do
      %{"plugin" => plugin, "digest" => "sha256:" <> hex, "bytes" => Base.encode64(bytes)}
    end
  end

  defp put_list(map, _key, []), do: map
  defp put_list(map, key, list), do: Map.put(map, key, list)

  defp with_ids(pipeline) do
    pipeline
    |> Map.put_new("id", name_id("pipeline", pipeline["name"]))
    |> access_ids()
    |> Map.new(fn
      {key, nodes} when key in @flow_keys -> {key, walk(nodes, &named_ids/1)}
      {"triggers", triggers} -> {"triggers", Enum.map(List.wrap(triggers), &named_ids/1)}
      other -> other
    end)
  end

  defp named_ids(%{"configuration" => %{} = config} = step),
    do: %{step | "configuration" => named_ids(config)}

  defp named_ids(%{} = map) do
    map
    |> id_for("pipeline_id", "pipeline_name", "pipeline")
    |> id_for("as_client_id", "as_client_name", "client")
  end

  defp id_for(map, id_key, name_key, kind) do
    case map do
      %{^id_key => _} -> map
      %{^name_key => name} when is_binary(name) -> Map.put(map, id_key, name_id(kind, name))
      _ -> map
    end
  end

  defp access_ids(%{"access_clients_by_name" => names} = pipeline) when is_list(names) do
    named = Map.new(names, &{name_id("client", &1), &1})

    pipeline
    |> Map.delete("access_clients_by_name")
    |> Map.put(
      "access_clients",
      List.wrap(pipeline["access_clients"]) ++ Enum.map(names, &name_id("client", &1))
    )
    |> Map.put("access_client_names", named)
  end

  defp access_ids(pipeline), do: pipeline

  @doc """
  The id a release directory's `name` of `kind` reads as: a UUID (version
  5 layout) made from a hash of both, the same on every machine, which no
  record has, so the importer goes by the name.
  """
  @spec name_id(String.t(), String.t()) :: String.t()
  def name_id(kind, name) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, "alternera-release:#{kind}:#{name}")

    Ecto.UUID.load!(<<a::48, 5::4, b::12, 2::2, c::62>>)
  end
end
