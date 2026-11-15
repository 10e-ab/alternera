defmodule AlterneraProxy.CamelHostRun do
  @moduledoc """
  How the Camel host tests run the host, from the environment:

    * by default on a JVM (`java` from the plugin_host's `.tool-versions`);
    * `PLUGIN_HOST_NATIVE=1`: the GraalVM native image `target/plugin-host`
      (`build_native.sh`; `build_native.sh --with-test-lib` for the
      database tests, which need H2 in the image);
    * `PLUGIN_HOST_RECORD=1`: on GraalVM's `java` under its tracing agent,
      each host process writing what it reached to
      `target/native-agent/<pid>`, which the runtime's
      `record_native_metadata.sh` merges into the runtime jar's metadata.

  `entry/1` puts the matching keys on a host entry.
  """
  use Boundary, top_level?: true, check: [in: false, out: false]

  @version_file Path.expand(
                  "../../packages/alternera_plugin_camel/plugin_host/.graalvm-version",
                  __DIR__
                )
  @external_resource @version_file
  @graal_default Path.expand("~/.asdf/installs/java/" <> String.trim(File.read!(@version_file)))

  @doc """
  A pool child (`PluginHosts.pool_child/3`) whose member cannot start: its
  program exits at once, and its Host gives up after the first failure, so
  a caller that waits for a member is told `:host_unavailable` at once. For
  a host that is the tenant's but does not run. Takes the pool's `min` and
  `max` from the entry (`min: 0` starts nothing until asked).
  """
  def unstartable({pool, opts}) do
    spec = %{
      executable: "/bin/false",
      args: [],
      log_path: Path.join(System.tmp_dir!(), "unstartable-host.log")
    }

    {pool, opts |> Keyword.put(:spec, spec) |> Keyword.put(:max_failures, 1)}
  end

  @doc """
  The key (`PluginHosts.key/2`) of this node's one pool of `kind`'s host
  `name`, whatever its tenant, or nil: for a test that started the pool
  and does not carry its tenant to where it waits for it.
  """
  def key(kind, name) do
    case Registry.select(AlterneraProxy.PluginHosts.registry(kind), [
           {{{:pool_sup, {:"$1", name}}, :_, :_}, [], [:"$1"]}
         ]) do
      [tenant_id] -> AlterneraProxy.PluginHosts.key(tenant_id, name)
      [] -> nil
    end
  end

  @doc "`PluginHosts.status/3` of this node's one pool of `kind`'s host `name` (`key/2`)."
  def status(kind, name) do
    case key(kind, name) do
      {tenant_id, name} -> AlterneraProxy.PluginHosts.status(kind, name, tenant_id)
      nil -> {:error, :not_found}
    end
  end

  @doc "Whether the tests run the native image."
  def native?, do: System.get_env("PLUGIN_HOST_NATIVE") == "1"

  @doc "Whether the tests record native-image metadata."
  def record?, do: System.get_env("PLUGIN_HOST_RECORD") == "1"

  @doc "Whether the native image is built under `root`."
  def native_built?(root), do: File.exists?(Path.join(root, "target/plugin-host"))

  @doc """
  The skip reason for a module whose host cannot run as asked, or nil.
  `test_lib: true` for a module whose host needs target/test-lib (H2): a
  native image has it only when built `--with-test-lib`.
  """
  def skip_reason(root, opts \\ []) do
    cond do
      native?() and not native_built?(root) ->
        "PLUGIN_HOST_NATIVE=1 but the native image is not built (build_native.sh)"

      native?() and opts[:test_lib] == true and
          not File.exists?(Path.join(root, "target/plugin-host.test-lib")) ->
        "PLUGIN_HOST_NATIVE=1 but the native image has no H2 (build_native.sh --with-test-lib)"

      record?() and not File.exists?(graal_java()) ->
        "PLUGIN_HOST_RECORD=1 but GraalVM's java is not at #{graal_java()} (GRAALVM_HOME)"

      true ->
        nil
    end
  end

  @doc "`entry` with the keys that run its host as the environment asks."
  def entry(entry) do
    cond do
      native?() ->
        Map.put(entry, :native, true)

      record?() ->
        out = Path.join(entry.root, "target/native-agent/{pid}")

        entry
        |> Map.put(:java, graal_java())
        |> Map.update(
          :jvm_args,
          ["-agentlib:native-image-agent=config-output-dir=#{out}"],
          &(&1 ++ ["-agentlib:native-image-agent=config-output-dir=#{out}"])
        )

      true ->
        entry
    end
  end

  defp graal_java,
    do: Path.join(System.get_env("GRAALVM_HOME") || @graal_default, "bin/java")
end
