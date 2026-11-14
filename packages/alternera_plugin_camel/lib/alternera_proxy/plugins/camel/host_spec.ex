defmodule AlterneraProxy.Plugins.Camel.HostSpec do
  @moduledoc """
  The `t:AlterneraProxy.PluginHosts.Host.spec/0` of a Camel plugin host:
  this package's `plugin_host` (built with `mvn package` there).
  """

  @main "alterneraproxy.pluginhost.PluginHost"

  # The package's own Camel host, as the source tree holds it: the default
  # for a checkout. An installation names its `root`.
  @default_root Path.expand("../../../../plugin_host", __DIR__)

  @doc """
  Options: `:root` (the built project, default this package's
  `plugin_host`),
  `:routes` (Camel routes include patterns), `:properties` (a Camel
  properties location), `:debug_ops`, `:watch` (reload the routes when
  their files change), `:classpath` (more entries after the host's own:
  a jar, or a directory of jars as `dir/*`, for components the build does
  not bundle; a JVM only), `:java` (default the `java` on the
  path, resolved in `:root`, whose `.tool-versions` asks for JDK 21),
  `:jvm_args`, `:env` and `:log_path`, and `:written_routes`, the rules
  for routes the proxy writes (a map of `components`, `languages`, `beans`
  and `calls`, lists of names, and `max_definitions` and `max_bytes`,
  integers; for the beans a document defines, `bean_types`, class names,
  `jdbc_urls`, patterns with `*`, and `max_pool_size` and
  `bean_idle_seconds`, integers), passed as `--written-routes <json>`. `native: true` runs the GraalVM
  native image `target/plugin-host` instead of a JVM (`:java`,
  `:jvm_args` and `:classpath` then do not apply: the image holds what
  its build had, see the README's build profiles).
  """
  def spec(opts \\ []) do
    root = Path.expand(Keyword.get(opts, :root, @default_root))

    classpath =
      Enum.join(
        [Path.join(root, "target/plugin-host.jar"), Path.join(root, "target/lib/*")] ++
          Enum.map(Keyword.get(opts, :classpath, []), &Path.expand/1),
        ":"
      )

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

  @doc "Whether the host has been built."
  def built?(root \\ @default_root),
    do: File.exists?(Path.join(Path.expand(root), "target/plugin-host.jar"))
end
