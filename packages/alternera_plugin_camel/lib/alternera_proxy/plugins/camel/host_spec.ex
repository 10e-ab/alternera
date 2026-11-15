defmodule AlterneraProxy.Plugins.Camel.HostSpec do
  @moduledoc """
  The `t:AlterneraProxy.PluginHosts.Host.spec/0` of a Camel plugin host: a
  Maven project that depends on the host runtime (`host_runtime`,
  `alterneraproxy:alternera-camel-host`) and lists its own components,
  built with `mvn package`. This package's `plugin_host` is one, and the
  default.
  """

  @main "alterneraproxy.pluginhost.PluginHost"

  # The package's own Camel host, as the source tree holds it: the default
  # for a checkout. An installation names its `root`.
  @default_root Path.expand("../../../../plugin_host", __DIR__)

  # Where `mvn package` puts the runtime and every dependency (the
  # starter's maven-dependency-plugin execution).
  @default_classpath ["target/lib/*"]

  @doc """
  Options: `:root` (the built project, default this package's
  `plugin_host`),
  `:routes` (Camel routes include patterns), `:properties` (a Camel
  properties location), `:debug_ops`, `:watch` (reload the routes when
  their files change), `:classpath` (the host's whole classpath, each entry
  a jar or a directory of jars as `dir/*`, relative to `:root`, default
  `["target/lib/*"]`, where the project's build copies the runtime and its
  dependencies; a JVM only), `:java` (default the `java` on the
  path, resolved in `:root`, whose `.tool-versions` asks for JDK 21),
  `:jvm_args`, `:env` and `:log_path`, and `:written_routes`, the rules
  for routes the proxy writes (a map of `components`, `languages`, `beans`
  and `calls`, lists of names, and `max_definitions` and `max_bytes`,
  integers; for the beans a document defines, `bean_types`, class names,
  `jdbc_urls`, patterns with `*`, and `max_pool_size` and
  `bean_idle_seconds`, integers), passed as `--written-routes <json>`. `native: true` runs the GraalVM
  native image `target/plugin-host` instead of a JVM (`:java`,
  `:jvm_args` and `:classpath` then do not apply: the image holds what
  its build had).
  """
  def spec(opts \\ []) do
    root = Path.expand(Keyword.get(opts, :root, @default_root))

    classpath =
      opts
      |> Keyword.get(:classpath, @default_classpath)
      |> Enum.map_join(":", &Path.expand(&1, root))

    program_args =
      Enum.flat_map(Keyword.get(opts, :routes, []), &["--routes", &1]) ++
        if(opts[:properties], do: ["--properties", opts[:properties]], else: []) ++
        if(opts[:debug_ops], do: ["--debug-ops"], else: []) ++
        if(opts[:watch], do: ["--watch"], else: []) ++
        written_routes(opts[:written_routes])

    {executable, args} =
      if opts[:native] do
        {Path.join(root, "target/plugin-host"), program_args}
      else
        java = Keyword.get_lazy(opts, :java, fn -> System.find_executable("java") end)
        {java, Keyword.get(opts, :jvm_args, []) ++ ["-cp", classpath, @main] ++ program_args}
      end

    %{
      executable: executable,
      args: args,
      cd: root,
      env: Keyword.get(opts, :env, []),
      log_path: Keyword.get(opts, :log_path, Path.join(root, "logs/host.log"))
    }
  end

  defp written_routes(nil), do: []

  defp written_routes(rules) when is_map(rules),
    do: ["--written-routes", JSON.encode!(Map.new(rules, fn {k, v} -> {to_string(k), v} end))]

  @doc "The project a host entry runs when it names no `root`: this package's `plugin_host`."
  def default_root, do: @default_root

  @doc "The classpath of an entry that names none, relative to its `root`."
  def default_classpath, do: @default_classpath

  @doc """
  Whether the project at `root` has been built: whether the `classpath` its
  entry runs on (default `["target/lib/*"]`, relative to `root`) holds the
  runtime jar.
  """
  def built?(root \\ @default_root, classpath \\ @default_classpath) do
    root = Path.expand(root)

    Enum.any?(classpath, fn entry ->
      path = Path.expand(entry, root)

      if String.ends_with?(path, "/*"),
        do: Path.wildcard(Path.join(Path.dirname(path), "alternera-camel-host-*.jar")) != [],
        else:
          String.starts_with?(Path.basename(path), "alternera-camel-host-") and File.exists?(path)
    end)
  end
end
