defmodule AlterneraProxy.Plugins.CommandRunTest do
  @moduledoc """
  Command steps run by the pipeline runner against a real command host: the
  Camel package's `plugin_host` JVM (built with `mvn package`; skipped when
  it is not), started as a plain program from its `executable` and `args`
  under the Command kind, over MessagePack frames. Nothing of Camel's kind
  is involved: the host is the Command plugin's, by its own name.

  async: false — the hosts are configured through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.{Error, Result}
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec
  alias AlterneraProxy.Plugins.Command

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:alternera_plugin_command, :hosts)
    java = HostSpec.spec(root: @root, routes: [@routes])

    entry = %{
      name: "command-test",
      pool: %{min: 1, max: 1},
      executable: java.executable,
      args: java.args,
      cd: @root,
      protocol: :msgpack,
      log_path: Path.join(tmp_dir, "host.log"),
      tenant: "tenant-1"
    }

    Application.put_env(:alternera_plugin_command, :hosts, [entry])
    start_supervised!(PluginHosts.pool_child(Command, entry, "tenant-1"))

    assert wait_until(fn ->
             match?({:ok, [_ | _]}, PluginHosts.catalogue(Command, "command-test", "tenant-1"))
           end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_command, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_command, :hosts)
    end)

    :ok
  end

  defp wait_until(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 30_000

    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline)
    end
  end

  defp run(settings, tenant \\ "tenant-1") do
    step = %{"plugin" => "command", "id" => "cmd", "settings" => settings}

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: tenant},
        Runner.prepare(%{on_receive: [step]}, %{tenant_id: tenant})
      )

    Runner.run_request(pipeline, %{
      id: "exchange-1",
      method: "GET",
      url: "http://h/",
      path: "/",
      headers: %{},
      pipeline_vars: %{"who" => "Ada"},
      tenant_id: tenant
    })
  end

  defp settings(overrides) do
    Map.merge(
      %{
        "host" => "command-test",
        "operation" => "greet",
        "inputs" => [%{"name" => "name", "value" => "${var.who}"}],
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
      },
      overrides
    )
  end

  test "calls an operation of a command host over MessagePack and writes its answer" do
    assert PluginHosts.protocol(Command, "command-test", "tenant-1") == :msgpack
    result = run(settings(%{}))

    assert result.status == :cont
    assert result.exchange.vars["answer"] == "Hello Ada"

    %{summary: summary} = Enum.find(result.outcomes, &(&1.plugin == "command"))
    assert summary.call == %{host: "command-test", operation: "greet"}
  end

  test "a command host is not a Camel host, and a tenant it does not list cannot call it" do
    assert PluginHosts.host(Camel, "command-test", "tenant-1") == nil

    assert %Result{status: :error, error: %Error{type: "unavailable"}} =
             run(settings(%{}), "tenant-2")
  end
end
