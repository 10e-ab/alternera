defmodule Mix.Tasks.Alternera.Plugin do
  @shortdoc "Adds, removes or lists the plugin packages this installation builds with"

  @moduledoc """
  Edits `config/plugins.exs`, the git-ignored list of this installation's
  own plugin packages, and says what is built in.

      mix alternera.plugin add <package> [--version REQ]
      mix alternera.plugin add <package> --git URL --tag TAG
      mix alternera.plugin add <package> --path DIR
      mix alternera.plugin add <package> ... --only Module,Other.Module
      mix alternera.plugin remove <package>
      mix alternera.plugin list

  `config/plugins.exs` is a plain data file, written by this task and
  editable by hand (its comments are not kept when the task writes it):

      %{
        deps: [{:acme_ledger, "~> 1.2.0"}],
        plugins: [Acme.Ledger.Plugin],
        resource_domains: []
      }

  `mix.exs` reads `deps`, and `config/config.exs` puts `plugins` and
  `resource_domains` into the `:alternera` application environment. With
  the file present the lock is `plugins.lock`, so a build with plugins
  changes no tracked file (docs/WRITING_PLUGINS.md).

  ## add

  1. Takes the requirement: `--version` (a bare version `1.2.3` reads as
     `~> 1.2.3`), else the newest release on Hex as `~> x.y.z`. A git
     source needs `--tag`; a branch is refused, so a build can be
     repeated. `--path` takes a directory, relative to the checkout's root
     or absolute.
  2. Adds the dep to `config/plugins.exs`, creating the file if needed.
  3. Runs `mix deps.get` and compiles the package.
  4. Finds the plugin modules in the package (modules that export
     `__plugin__/0`) and adds them to `plugins`, or only those `--only`
     names. A package with none is refused and the file restored.
  5. Runs `mix alternera.plugin_assets`, so the package's hooks and
     Tailwind classes are in the next asset build.
  6. Says what is left: restart the server or rebuild the image, and the
     installation settings the package declares
     (`Alternera.Plugin.Installation`), if any.

  A package that is built in already (a first-party package in
  `config/plugin_packages.exs`, an in-repository one under `packages/`) is
  refused: it is turned off in the UI, not added or removed.

  ## remove

  Takes the package's dep and its plugin modules out of
  `config/plugins.exs`, and deletes the file (and `plugins.lock` with its
  base) when nothing is left in it.

  First it reads this environment's database for the enabled steps of the
  package's plugins (`Pipelines.PluginUsage.unavailable_steps/2`): once
  the package is gone such a step cannot be prepared, so it fails the
  requests that reach it, or is skipped when its error policy is
  `continue`. When there are any, or the database cannot be read, it lists
  them and asks before removing; `--yes` removes without asking.

  ## list

  Every package built in, where it comes from (core, in repository,
  first-party, Hex, git, path), its version, its plugins' ids and the
  installation settings it declares.
  """

  use Mix.Task
  # Classified with the registry it reads.
  use Boundary, classify_to: Alternera.Plugins

  require Logger

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.PluginUsage
  alias Alternera.Plugin.Installation

  @plugins_file "config/plugins.exs"
  @plugins_lock "plugins.lock"
  @plugins_lock_base "plugins.lock.base"
  @packages_file "config/plugin_packages.exs"
  @package_name ~r/\A[a-z][a-z0-9_]*\z/

  @switches [version: :string, git: :string, tag: :string, path: :string, only: :string]

  @impl Mix.Task
  def run(["add" | args]), do: add(args)
  def run(["remove" | args]), do: remove(args)
  def run(["list" | args]), do: list(args)

  def run(_args) do
    Mix.raise("""
    Usage:
        mix alternera.plugin add <package> [--version REQ | --git URL --tag TAG | --path DIR] [--only Module,...]
        mix alternera.plugin remove <package> [--yes]
        mix alternera.plugin list\
    """)
  end

  ## add

  defp add(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)
    invalid == [] || Mix.raise("Unknown or invalid options: #{inspect(invalid)}")

    package =
      case rest do
        [package] -> package_name!(package)
        _other -> Mix.raise("mix alternera.plugin add takes one package name")
      end

    refuse_built_in!(package)

    if dep_for(read_list(), package),
      do: Mix.raise("#{package} is in #{@plugins_file} already: remove it first to change it")

    dep = dep_spec(package, opts)
    only = only_modules(opts)
    before = {File.read(@plugins_file), File.read(@plugins_lock)}

    with_restore(before, fn ->
      list = read_list()
      write_list(%{list | deps: list.deps ++ [dep]})
      Mix.shell().info("Added #{dep_text(dep)} to #{@plugins_file}")

      mix!(["deps.get"])
      mix!(["deps.compile", Atom.to_string(package)])

      modules = select_plugins!(package, plugin_modules(package), only)
      list = read_list()
      write_list(%{list | plugins: Enum.uniq(list.plugins ++ modules)})

      Mix.shell().info(
        "Built in #{Enum.map_join(modules, ", ", &inspect/1)} (#{Enum.map_join(modules, ", ", &plugin_id/1)})"
      )

      mix!(["alternera.plugin_assets"])
      next_steps(package, modules)
    end)
  end

  defp package_name!(name) do
    if Regex.match?(@package_name, name),
      do: String.to_atom(name),
      else: Mix.raise("#{inspect(name)} is not a package name (lower case, digits and _)")
  end

  defp dep_spec(package, opts) do
    case {opts[:git], opts[:tag], opts[:path], opts[:version]} do
      {nil, nil, nil, version} ->
        {package, requirement(package, version)}

      {git, tag, nil, nil} when is_binary(git) and is_binary(tag) ->
        {package, git: git, tag: tag}

      {git, nil, nil, nil} when is_binary(git) ->
        Mix.raise("--git needs --tag: a branch moves, so a build from it cannot be repeated")

      {nil, nil, path, nil} when is_binary(path) ->
        File.dir?(path) || Mix.raise("--path #{path} is no directory")
        {package, path: path}

      _other ->
        Mix.raise("Give one source: --version, --git with --tag, or --path")
    end
  end

  defp requirement(_package, version) when is_binary(version) do
    if Regex.match?(~r/\A\d+\.\d+(\.\d+)?(-[0-9A-Za-z.-]+)?\z/, version),
      do: "~> " <> version,
      else: version
  end

  defp requirement(package, nil) do
    case System.cmd("mix", ["hex.info", Atom.to_string(package)], stderr_to_stdout: true) do
      {output, 0} ->
        case newest_release(output) do
          nil -> Mix.raise("Hex lists no release of #{package}:\n#{output}")
          version -> "~> " <> version
        end

      {output, _status} ->
        Mix.raise("Could not look #{package} up on Hex:\n#{output}")
    end
  end

  # `mix hex.info <package>` lists `Releases: 1.2.3, 1.2.2, ...`, newest
  # first; a pre-release is passed over.
  @doc false
  def newest_release(output) do
    case Regex.run(~r/^Releases: (.+)$/m, output) do
      [_line, releases] ->
        releases
        |> String.split([",", " "], trim: true)
        |> Enum.find(&Regex.match?(~r/\A\d+\.\d+\.\d+\z/, &1))

      nil ->
        nil
    end
  end

  defp only_modules(opts) do
    case opts[:only] do
      nil ->
        nil

      names ->
        names
        |> String.split(",", trim: true)
        |> Enum.map(&Module.concat([String.trim(&1)]))
    end
  end

  # The package's modules that export `__plugin__/0`, from its build.
  defp plugin_modules(package) do
    ebin = Path.join([Mix.Project.build_path(), "lib", Atom.to_string(package), "ebin"])
    File.dir?(ebin) || Mix.raise("#{package} did not build: no #{ebin}")
    Code.prepend_path(ebin)

    ebin
    |> Path.join("*.beam")
    |> Path.wildcard()
    |> Enum.map(&(&1 |> Path.basename(".beam") |> String.to_atom()))
    |> Enum.filter(fn module ->
      Code.ensure_loaded?(module) and function_exported?(module, :__plugin__, 0)
    end)
    |> Enum.sort()
  end

  defp select_plugins!(package, [], _only),
    do: Mix.raise("#{package} holds no plugin: no module exports __plugin__/0")

  defp select_plugins!(_package, found, nil), do: found

  defp select_plugins!(package, found, only) do
    case only -- found do
      [] ->
        only

      missing ->
        Mix.raise(
          "#{package} holds no plugin #{Enum.map_join(missing, ", ", &inspect/1)}; " <>
            "its plugins are #{Enum.map_join(found, ", ", &inspect/1)}"
        )
    end
  end

  defp next_steps(package, modules) do
    settings =
      case Installation.schema_for_app(package, modules) do
        nil ->
          "It declares no installation settings."

        schema ->
          "It declares installation settings, under #{package}: in the file " <>
            "ALTERNERA_PLUGINS_CONFIG names:\n" <> schema_lines(schema, "  ")
      end

    Mix.shell().info("""

    Next: restart the server (mix phx.server), or rebuild the image with
    config/plugins.exs and plugins.lock beside the source.
    #{settings}\
    """)
  end

  ## remove

  defp remove(args) do
    {package, yes?} = remove_args!(args)
    refuse_built_in!(package)
    list = read_list()
    dep = dep_for(list, package) || Mix.raise("#{package} is not in #{@plugins_file}")

    Mix.Task.run("compile")
    ids = list.plugins |> Enum.filter(&belongs_to?(&1, package)) |> Enum.map(&plugin_id/1)

    unless yes? or removal_confirmed?(package, ids) do
      Mix.raise(
        "#{package} was not removed. Run it with --yes to remove it without asking " <>
          "(a script with no terminal to answer on needs it)"
      )
    end

    modules = Enum.filter(list.plugins, &belongs_to?(&1, package))

    write_without(
      %{list | deps: List.delete(list.deps, dep), plugins: list.plugins -- modules},
      package
    )

    Mix.shell().info("Next: restart the server, or rebuild the image.")
  end

  defp remove_args!(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: [yes: :boolean])
    invalid == [] || Mix.raise("Unknown or invalid options: #{inspect(invalid)}")

    case rest do
      [package] -> {package_name!(package), Keyword.get(opts, :yes, false)}
      _other -> Mix.raise("mix alternera.plugin remove takes one package name")
    end
  end

  # Writes the list without the package, or removes the files when nothing is left.
  defp write_without(list, package) do
    if list.deps == [] and list.plugins == [] and list.resource_domains == [] do
      File.rm!(@plugins_file)
      if File.exists?(@plugins_lock), do: File.rm!(@plugins_lock)
      if File.exists?(@plugins_lock_base), do: File.rm!(@plugins_lock_base)

      Mix.shell().info(
        "Removed #{package}; #{@plugins_file} is empty, so it and #{@plugins_lock} are gone"
      )
    else
      write_list(list)
      mix!(["deps.unlock", "--unused"])
      Mix.shell().info("Removed #{package} from #{@plugins_file}")
    end
  end

  defp belongs_to?(module, package) do
    Code.ensure_loaded?(module) and :application.get_application(module) == {:ok, package}
  end

  # Whether to go on: at once when no enabled step uses the package's
  # plugins, else after listing them and asking on `shell`.
  @doc false
  def removal_confirmed?(package, ids, shell \\ Mix.shell())

  def removal_confirmed?(_package, [], _shell), do: true

  def removal_confirmed?(package, ids, shell) do
    case with_repo(fn -> PluginUsage.unavailable_steps(ids) end) do
      {:ok, {:ok, []}} ->
        true

      {:ok, {:ok, affected}} ->
        %{failing: failing, skipped: skipped, caught: caught} = PluginUsage.counts(affected)

        shell.error(
          "Once #{package} is removed, these steps cannot run (#{failing} fail the requests " <>
            "that reach them, #{caught} fail into a catch that takes it, #{skipped} are " <>
            "skipped under their error policy continue):\n" <>
            Enum.map_join(affected, "\n", &affected_text/1)
        )

        shell.yes?("Remove #{package} anyway?")

      {:ok, {:error, reason}} ->
        shell.error("Could not check the stored pipelines: #{inspect(reason)}")
        shell.yes?("Remove #{package} without knowing which steps would fail?")

      {:error, reason} ->
        Logger.warning(
          "mix alternera.plugin: no database to check pipelines in: #{inspect(reason)}"
        )

        shell.error("Could not check the stored pipelines: #{inspect(reason)}")
        shell.yes?("Remove #{package} without knowing which steps would fail?")
    end
  end

  defp affected_text(pipeline) do
    steps =
      Enum.map_join(pipeline.steps, ", ", fn
        %{label: label, effect: :failing} -> "#{label} (fails)"
        %{label: label, effect: :caught} -> "#{label} (caught)"
        %{label: label, effect: :skipped} -> "#{label} (skipped)"
      end)

    callers =
      case pipeline.callers do
        [] -> ""
        callers -> "; called by " <> Enum.map_join(callers, ", ", & &1.name)
      end

    "  #{pipeline.tenant_slug || pipeline.tenant_id}: #{pipeline.name}: #{steps}#{callers}"
  end

  # The repo alone, not the application: the proxy's ports may be taken by
  # a running server. One already running (the task called from a running
  # node, or a test) is used as it is.
  defp with_repo(fun) do
    if Process.whereis(Alternera.Repo),
      do: {:ok, fun.()},
      else: start_repo(fun)
  end

  defp start_repo(fun) do
    Mix.Task.run("app.config")

    with {:ok, _apps} <- Application.ensure_all_started(:ecto_sql),
         {:ok, pid} <- Alternera.Repo.start_link(pool_size: 1, log: false) do
      try do
        {:ok, fun.()}
      after
        Supervisor.stop(pid)
      end
    end
  rescue
    error ->
      Logger.warning(
        "mix alternera.plugin: could not start the repo: #{Exception.message(error)}"
      )

      {:error, Exception.message(error)}
  end

  ## list

  defp list(_args) do
    Mix.Task.run("compile")
    own = read_list()
    first_party = read_packages()

    plugins_by_app = Enum.group_by(PluginRegistry.known(), &app_of/1)

    apps =
      Enum.uniq(
        [:alternera] ++
          in_repository_apps() ++
          Enum.map(first_party, &dep_app/1) ++ Enum.map(own.deps, &dep_app/1)
      )

    for app <- apps,
        modules = Map.get(plugins_by_app, app, []),
        schema = Installation.schema_for_app(app, modules),
        # A package of the repository's own that is no plugin is a tool.
        modules != [] or schema != nil or app not in in_repository_apps() do
      source = source(app, first_party, own.deps)

      Mix.shell().info(
        "#{app} #{version(app)} (#{source})" <>
          if(modules == [], do: "", else: ": " <> Enum.map_join(modules, ", ", &plugin_id/1))
      )

      if schema,
        do: Mix.shell().info("  installation settings:\n" <> schema_lines(schema, "    "))
    end

    :ok
  end

  defp app_of(module) do
    # `get_application/1` answers `:undefined` for a module not loaded yet.
    Code.ensure_loaded(module)

    case :application.get_application(module) do
      {:ok, app} -> app
      :undefined -> :alternera
    end
  end

  defp in_repository_apps do
    for {app, opts} <- deps_of_project(),
        is_list(opts),
        path = opts[:path],
        is_binary(path),
        String.starts_with?(path, "packages/"),
        do: app
  end

  defp deps_of_project do
    Mix.Project.config()
    |> Keyword.get(:deps, [])
    |> Enum.flat_map(fn
      {app, opts} when is_list(opts) -> [{app, opts}]
      {app, _req, opts} -> [{app, opts}]
      {app, _req} -> [{app, []}]
    end)
  end

  defp source(:alternera, _first_party, _own), do: "core"

  defp source(app, first_party, own) do
    cond do
      Enum.any?(first_party, &(dep_app(&1) == app)) -> "first-party"
      dep = Enum.find(own, &(dep_app(&1) == app)) -> dep_source(dep)
      true -> "in repository"
    end
  end

  defp dep_source({_app, req}) when is_binary(req), do: "Hex"
  defp dep_source({_app, _req, opts}), do: dep_source({nil, opts})

  defp dep_source({_app, opts}) when is_list(opts) do
    cond do
      opts[:git] -> "git #{opts[:git]} #{opts[:tag]}"
      opts[:path] -> "path #{opts[:path]}"
      true -> "Hex"
    end
  end

  defp version(app) do
    Application.load(app)

    case Application.spec(app, :vsn) do
      nil -> "?"
      vsn -> to_string(vsn)
    end
  end

  ## The files

  defp read_list do
    case read_data(@plugins_file) do
      nil -> %{deps: [], plugins: [], resource_domains: []}
      data -> normalized(data, @plugins_file)
    end
  end

  defp read_packages do
    case read_data(@packages_file) do
      nil -> []
      data -> normalized(data, @packages_file).deps
    end
  end

  defp read_data(path) do
    if File.exists?(path) do
      case Code.eval_file(path) do
        {%{} = data, _binding} -> data
        {other, _binding} -> Mix.raise("#{path} must hold a map, got: #{inspect(other)}")
      end
    end
  end

  defp normalized(data, path) do
    case Map.keys(data) -- [:deps, :plugins, :resource_domains] do
      [] -> :ok
      unknown -> Mix.raise("#{path} holds unknown keys: #{inspect(unknown)}")
    end

    %{
      deps: List.wrap(Map.get(data, :deps, [])),
      plugins: List.wrap(Map.get(data, :plugins, [])),
      resource_domains: List.wrap(Map.get(data, :resource_domains, []))
    }
  end

  defp write_list(list) do
    entries =
      [
        "deps: [" <> Enum.map_join(list.deps, ", ", &dep_text/1) <> "]",
        "plugins: " <> inspect(list.plugins, limit: :infinity)
      ] ++
        if list.resource_domains == [],
          do: [],
          else: ["resource_domains: " <> inspect(list.resource_domains, limit: :infinity)]

    source =
      ("%{" <> Enum.join(entries, ", ") <> "}")
      |> Code.format_string!(line_length: 98)
      |> IO.iodata_to_binary()

    File.write!(
      @plugins_file,
      "# The plugin packages this installation builds with (docs/WRITING_PLUGINS.md).\n" <>
        "# Written by `mix alternera.plugin`, editable by hand; the task does not keep\n" <>
        "# comments when it writes the file.\n" <> source <> "\n"
    )
  end

  # A dep as it is written in mix.exs: `{:app, "~> 1.0"}`, `{:app, path: "x"}`.
  @doc false
  def dep_text({app, requirement}) when is_binary(requirement),
    do: "{#{inspect(app)}, #{inspect(requirement)}}"

  def dep_text({app, opts}) when is_list(opts),
    do: "{#{inspect(app)}, #{keyword_text(opts)}}"

  def dep_text({app, requirement, opts}),
    do: "{#{inspect(app)}, #{inspect(requirement)}, #{keyword_text(opts)}}"

  defp keyword_text(opts) do
    opts |> inspect(limit: :infinity, printable_limit: :infinity) |> String.slice(1..-2//1)
  end

  defp dep_for(list, package), do: Enum.find(list.deps, &(dep_app(&1) == package))

  defp dep_app(dep) when is_tuple(dep), do: elem(dep, 0)

  defp refuse_built_in!(package) do
    cond do
      Enum.any?(read_packages(), &(dep_app(&1) == package)) ->
        Mix.raise(
          "#{package} is a first-party package (#{@packages_file}), built into every " <>
            "installation: turn its plugins off in the UI instead"
        )

      File.dir?(Path.join("packages", Atom.to_string(package))) ->
        Mix.raise("#{package} is built in from packages/: turn its plugins off in the UI instead")

      true ->
        :ok
    end
  end

  # The file and its lock as they were before `add` (`File.read/1`'s
  # answers), put back when a step fails or exits: `deps.get` writes the new
  # dependency and what it brings into the lock.
  defp with_restore(before, fun) do
    fun.()
  rescue
    error ->
      restore(before)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      restore(before)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp restore({{:error, :enoent}, _lock}) do
    File.rm(@plugins_file)
    if File.exists?(@plugins_lock), do: File.rm(@plugins_lock)
    if File.exists?(@plugins_lock_base), do: File.rm(@plugins_lock_base)
    Mix.shell().error("Removed #{@plugins_file} again")
  end

  defp restore({file, lock}) do
    put_back(@plugins_file, file)
    put_back(@plugins_lock, lock)
  end

  defp put_back(path, {:ok, content}) do
    File.write!(path, content)
    Mix.shell().error("Restored #{path}")
  end

  defp put_back(path, {:error, :enoent}) do
    if File.exists?(path), do: File.rm!(path)
  end

  defp put_back(path, {:error, reason}) do
    Logger.error("mix alternera.plugin: #{path} could not be restored: #{inspect(reason)}")
  end

  # In a new VM: this one loaded mix.exs before the file changed.
  defp mix!(args) do
    Mix.shell().info("* mix #{Enum.join(args, " ")}")

    case System.cmd("mix", args, into: IO.stream(:stdio, :line), stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {_output, status} -> Mix.raise("mix #{Enum.join(args, " ")} failed (exit #{status})")
    end
  end

  ## Words

  defp plugin_id(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__plugin__, 0),
      do: module.__plugin__().id,
      else: inspect(module)
  end

  defp schema_lines(schema, indent) do
    Enum.map_join(schema, "\n", fn field ->
      flags =
        [if(field[:required], do: "required"), if(field[:secret], do: "secret")]
        |> Enum.reject(&is_nil/1)

      extra = if flags == [], do: "", else: " (#{Enum.join(flags, ", ")})"
      "#{indent}#{field.key}#{extra}: #{field.description}"
    end)
  end
end
