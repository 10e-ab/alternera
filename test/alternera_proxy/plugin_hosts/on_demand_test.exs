defmodule AlterneraProxy.PluginHosts.OnDemandTest do
  @moduledoc """
  A Camel host of `pool: %{min: 0}` through `PluginHosts`: the catalogue,
  check and vocabulary start a member when none runs, the catalogue then
  answers the last one without starting another, and a reload with none
  running starts none (`Pool.Manager`, "Start on demand"). Against the
  Camel package's plugin_host (built with `mvn package`; skipped when it is
  not).

  async: false — the hosts are configured through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Pool
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"
  @name "camel-on-demand"

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  if reason = CamelHostRun.skip_reason(@root), do: @moduletag(skip: reason)

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    entry = %{
      name: @name,
      pool: %{min: 0, max: 1},
      root: @root,
      routes: [@routes],
      log_path: Path.join(tmp_dir, "host.log"),
      reload: true,
      tenant: "tenant-1",
      written_routes: %{components: ["log"], calls: ["greet"]}
    }

    Application.put_env(:alternera_plugin_camel, :hosts, [entry])
    # Idle in 300 ms rather than the entry's minutes.
    {pool, opts} = PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), "tenant-1")
    start_supervised!({pool, Keyword.put(opts, :idle_ms, 300)})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    :ok
  end

  defp running, do: elem(PluginHosts.pool_status(Camel, @name, "tenant-1"), 1).running

  defp wait_until(fun, timeout \\ 10_000), do: wait_until(fun, now() + timeout, :deadline)

  defp wait_until(fun, deadline, :deadline) do
    cond do
      fun.() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline, :deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  test "nothing runs until the catalogue is read; after an idle stop it answers the last one" do
    assert running() == 0
    assert {:ok, []} = PluginHosts.status(Camel, @name, "tenant-1")
    assert {:error, :not_running} = PluginHosts.reload(Camel, @name, "tenant-1")
    assert running() == 0

    assert {:ok, ops} = PluginHosts.catalogue(Camel, @name, "tenant-1")
    assert "greet" in Enum.map(ops, & &1["name"])
    assert running() == 1

    assert wait_until(fn -> running() == 0 end)
    assert {:ok, ^ops} = PluginHosts.catalogue(Camel, @name, "tenant-1")
    assert running() == 0
    assert {:error, :not_running} = PluginHosts.reload(Camel, @name, "tenant-1")
  end

  test "a check and a vocabulary start a member within their deadline" do
    text = """
    - route:
        from:
          uri: direct:main
          steps:
            - log: "hello"
    """

    assert {:ok, %{"diagnostics" => _}} =
             PluginHosts.check(Camel, @name, "tenant-1", text, "main", deadline_ms: 30_000)

    assert running() == 1
    assert wait_until(fn -> running() == 0 end)

    assert {:ok, %{"types" => _}} =
             PluginHosts.vocabulary(Camel, @name, "tenant-1", deadline_ms: 30_000)

    assert running() == 1
  end

  # A call that waits for a member to start says how long it waited, so a
  # step leaves the start out of the host's work (`PluginHosts.Step`).
  test "a call notes the wait for a member to start, and a call to a running one none" do
    _ = Pool.take_waited_us()

    assert {:ok, _greeting} =
             PluginHosts.call(Camel, @name, "greet", %{"name" => "Ada"},
               deadline_ms: 30_000,
               tenant_id: "tenant-1"
             )

    assert Pool.take_waited_us() > 0

    assert {:ok, _greeting} =
             PluginHosts.call(Camel, @name, "greet", %{"name" => "Ada"},
               deadline_ms: 30_000,
               tenant_id: "tenant-1"
             )

    assert Pool.take_waited_us() == 0
  end

  test "a check whose deadline is shorter than a start is not ready, and the start goes on" do
    assert {:error, :not_ready} =
             PluginHosts.check(Camel, @name, "tenant-1", "- route: {}", nil, deadline_ms: 50)

    [{pool, _value}] =
      Registry.lookup(PluginHosts.registry(Camel), {:pool_sup, {"tenant-1", @name}})

    assert wait_until(fn -> match?([%{status: :ready}], Pool.status(pool)) end, 30_000)
  end
end
