defmodule AlterneraProxy.PluginHosts.HostTest do
  # async: false — starts real JVMs (plugin_host, built with
  # `mvn package`); skipped when the host is not built.
  use ExUnit.Case, async: false

  alias AlterneraProxy.PluginHosts.Host
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  # PLUGIN_HOST_NATIVE=1 runs the same tests against the GraalVM native
  # image (target/plugin-host) instead of a JVM.
  @native System.get_env("PLUGIN_HOST_NATIVE") == "1"

  if not HostSpec.built?(@root) do
    @moduletag skip: "plugin_host is not built (mvn package)"
  end

  @fast [
    boot_timeout_ms: 30_000,
    ping_interval_ms: 200,
    ping_timeout_ms: 500,
    backoff_min_ms: 100,
    backoff_max_ms: 400,
    max_failures: 3,
    stable_after_ms: 60_000,
    stop_grace_ms: 2_000
  ]

  @moduletag :tmp_dir

  defp start_host(tmp_dir, opts \\ []) do
    {spec_opts, host_opts} = Keyword.split(opts, [:java, :jvm_args, :routes, :watch])

    spec =
      HostSpec.spec(
        Keyword.merge(
          [
            native: @native,
            root: @root,
            routes: [@routes],
            debug_ops: true,
            log_path: Path.join(tmp_dir, "host.log")
          ],
          spec_opts
        )
      )

    pid = start_supervised!({Host, [name: "test", spec: spec] ++ @fast ++ host_opts})
    pid
  end

  defp wait_until(fun, timeout \\ 30_000),
    do: wait_until(fun, System.monotonic_time(:millisecond) + timeout, :deadline)

  defp wait_until(fun, deadline, :deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline, :deadline)
    end
  end

  defp ready(host) do
    assert wait_until(fn -> Host.status(host).status == :ready end), "host never became ready"
    Host.status(host)
  end

  defp alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true))

  test "answers hello with the catalogue and serves a Camel route", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    status = ready(host)

    assert "greet" in Enum.map(status.catalogue, & &1["name"])
    assert {:ok, %{"body" => "Hello Ada"}} = Host.call(host, "greet", %{"name" => "Ada"})
  end

  test "the catalogue lists the inputs each route's expressions read", %{tmp_dir: tmp_dir} do
    fixtures = "file:" <> Path.expand("fixtures/routes", __DIR__) <> "/*.yaml"
    host = start_host(tmp_dir, routes: [@routes, fixtures])
    status = ready(host)
    ops = Map.new(status.catalogue, &{&1["name"], &1})

    # In the order first read; a header the route set first is not an
    # input, nor a method of the body, a Camel name or one the step could
    # not send; a called route's inputs are the caller's too.
    assert ops["reads"]["inputs"] == [
             %{"name" => "id", "as" => "field"},
             %{"name" => "tenant", "as" => "header"},
             %{"name" => "mode", "as" => "property"},
             %{"name" => "detail", "as" => "field"},
             %{"name" => "summary", "as" => "header"},
             %{"name" => "limit", "as" => "field"},
             %{"name" => "trace", "as" => "property"}
           ]

    assert ops["reads"]["inputs_from"] == "expressions"
    assert ops["helper"]["inputs"] == [%{"name" => "trace", "as" => "property"}]

    assert ops["tag"]["inputs"] == [
             %{"name" => "name", "as" => "field"},
             %{"name" => "who", "as" => "header"},
             %{"name" => "role", "as" => "property"}
           ]

    assert ops["shout"]["inputs"] == [%{"name" => "label", "as" => "header"}]
    # Debug operations are not routes: no list.
    refute Map.has_key?(ops["debug.echo"], "inputs")
  end

  test "the built-in components load: jsonpath, log and file", %{tmp_dir: tmp_dir} do
    fixtures = "file:" <> Path.expand("fixtures/routes", __DIR__) <> "/components.yaml"
    out = Path.join(tmp_dir, "out")
    host = start_host(tmp_dir, routes: [fixtures])
    ready(host)

    input = %{"items" => [%{"name" => "first"}, %{"name" => "second"}]}

    assert {:ok, %{"body" => "first"}} =
             Host.call(host, "first-item", input, extras: %{"headers" => %{"out" => out}})

    assert File.read!(Path.join(out, "first.txt")) == "first"
  end

  test "a JVM host's classpath is the entry's, relative to its root; a native one has none" do
    default = HostSpec.spec(root: @root, java: "java")
    assert classpath(default) == Path.join(@root, "target/lib/*")

    spec = HostSpec.spec(root: @root, classpath: ["target/lib/*", "/opt/camel-extra/*"], java: "java")
    assert classpath(spec) == Path.join(@root, "target/lib/*") <> ":/opt/camel-extra/*"

    native =
      HostSpec.spec(root: @root, classpath: ["/opt/camel-extra/*"], native: true, watch: true)

    refute Enum.any?(native.args, &String.contains?(&1, "camel-extra"))
    assert "--watch" in native.args
  end

  test "built? looks for the runtime jar on the classpath the entry runs on" do
    assert HostSpec.built?(@root)
    [jar] = Path.wildcard(Path.join(@root, "target/lib/alternera-camel-host-*.jar"))
    assert HostSpec.built?(@root, ["/nowhere/*", jar])
    refute HostSpec.built?(@root, ["/nowhere/*"])
    refute HostSpec.built?(@root, [Path.join(@root, "target/lib/camel-main-*.jar")])
  end

  test "an entry whose classpath leaves out the runtime is warned about by name" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        AlterneraProxy.Plugins.Camel.host_spec(%{name: "erp", tenant: "t", root: @root, classpath: ["/opt/x/*"]})
      end)

    assert log =~ ~s(Camel host "erp": no alternera-camel-host jar on its classpath)

    assert ExUnit.CaptureLog.capture_log(fn ->
             AlterneraProxy.Plugins.Camel.host_spec(%{name: "erp", tenant: "t", root: @root})
           end) == ""
  end

  test "an entry's log_path is the host's log file; with none, the default under logs/" do
    spec =
      AlterneraProxy.Plugins.Camel.host_spec(%{
        name: "erp",
        tenant: "t",
        root: @root,
        log_path: "/var/log/alternera/camel-erp.log"
      })

    assert spec.log_path == "/var/log/alternera/camel-erp.log"

    assert AlterneraProxy.Plugins.Camel.host_spec(%{name: "erp", tenant: "t", root: @root}).log_path ==
             "logs/plugin-host-camel-t-erp.log"
  end

  defp classpath(spec) do
    [classpath] = for {"-cp", cp} <- Enum.zip(spec.args, tl(spec.args)), do: cp
    classpath
  end

  test "an answer carries the route's trace; a failure, where it failed and why",
       %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    ready(host)

    assert {:ok, %{"body" => 1234, "trace" => [text, parse]}} =
             Host.call(host, "number", %{"text" => "1234"})

    assert %{"route" => "number", "step" => "text", "ms" => ms} = text
    assert is_integer(ms)
    assert %{"route" => "number", "step" => "parse", "label" => "bean[java.lang.Integer]"} = parse

    # An exception: its class, the step that threw, the trace up to it.
    assert {:error, {:op_failed, "NumberFormatException", message, details}} =
             Host.call(host, "number", %{"text" => "twelve"})

    assert message =~ "twelve"
    assert details["exception"] == "java.lang.NumberFormatException"
    assert details["at"] == "route number, step parse (bean[java.lang.Integer])"
    assert Enum.map(details["trace"], & &1["step"]) == ["text", "parse"]
    refute Map.has_key?(details, "on_purpose")

    # On purpose: the route's type, message and status.
    assert {:error, {:op_failed, "not_found", "no one called Cy", details}} =
             Host.call(host, "find", %{"name" => "Cy"})

    assert details["on_purpose"] == true
    assert details["status"] == 404
    refute Map.has_key?(details, "exception")
    assert {:ok, %{"body" => "found Ada"}} = Host.call(host, "find", %{"name" => "Ada"})

    # The host's error properties are its own: a call may not set them.
    assert {:error, {:op_failed, "invalid_input", _, _}} =
             Host.call(host, "find", %{"name" => "Ada"},
               extras: %{"properties" => %{"AlterneraErrorType" => "x"}}
             )
  end

  test "headers and properties beside the input reach the exchange; Camel's own names do not",
       %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    ready(host)

    extras = %{"headers" => %{"who" => "Bea"}, "properties" => %{"role" => "admin"}}

    assert {:ok, %{"body" => "Ada by Bea as admin", "headers" => headers}} =
             Host.call(host, "tag", %{"name" => "Ada"}, extras: extras)

    # The route's own header, and the one the call set; none of Camel's.
    assert %{"Tagged-By" => "tag", "who" => "Bea"} = headers
    refute Enum.any?(Map.keys(headers), &String.starts_with?(String.downcase(&1), "camel"))

    for extras <- [
          %{"headers" => %{"CamelSqlQuery" => "DELETE FROM accounts"}},
          %{"properties" => %{"camelFailureHandled" => true}}
        ] do
      assert {:error, {:op_failed, "invalid_input", message, _details}} =
               Host.call(host, "tag", %{"name" => "Ada"}, extras: extras)

      assert message =~ "Camel's or the host's own"
    end

    assert Host.status(host).status == :ready
  end

  describe "reload" do
    defp route_file(dir, name, body) do
      File.write!(Path.join(dir, name <> ".yaml"), """
      - route:
          id: #{name}
          description: #{body}
          from:
            uri: direct:#{name}
            steps:
              - setBody:
                  constant: #{body}
      """)
    end

    defp names(ops),
      do:
        ops
        |> Enum.map(& &1["name"])
        |> Enum.reject(&String.starts_with?(&1, "debug."))
        |> Enum.sort()

    test "reads the route files again in place and keeps the old routes when one does not parse",
         %{tmp_dir: tmp_dir} do
      routes = Path.join(tmp_dir, "routes")
      File.mkdir_p!(routes)
      route_file(routes, "one", "first")
      host = start_host(tmp_dir, routes: ["file:" <> routes <> "/*.yaml"])
      %{os_pid: os_pid, catalogue: ops} = ready(host)
      assert names(ops) == ["one"]

      route_file(routes, "one", "second")
      route_file(routes, "two", "added")
      assert {:ok, ops} = Host.reload(host)
      assert names(ops) == ["one", "two"]
      assert names(Host.status(host).catalogue) == ["one", "two"]
      assert {:ok, %{"body" => "second"}} = Host.call(host, "one", nil)
      assert {:ok, %{"body" => "added"}} = Host.call(host, "two", nil)

      File.write!(Path.join(routes, "two.yaml"), "- route: [not: {a route")
      assert {:error, {:reload_failed, message}} = Host.reload(host)
      assert message =~ "the routes are as they were"
      assert names(Host.status(host).catalogue) == ["one", "two"]
      assert {:ok, %{"body" => "added"}} = Host.call(host, "two", nil)

      File.rm!(Path.join(routes, "two.yaml"))
      assert {:ok, ops} = Host.reload(host)
      assert names(ops) == ["one"]
      assert {:error, {:op_failed, "unknown_op", _, _}} = Host.call(host, "two", nil)

      # In place: the same process.
      assert Host.status(host).os_pid == os_pid
    end

    # No comma in the name: the tmp_dir holds it, and Camel splits route
    # patterns at commas.
    test "refuses a step id two route files share as a start would and keeps the old routes",
         %{tmp_dir: tmp_dir} do
      routes = Path.join(tmp_dir, "routes")
      File.mkdir_p!(routes)
      route_file(routes, "one", "first")
      host = start_host(tmp_dir, routes: ["file:" <> routes <> "/*.yaml"])
      ready(host)

      # Each file is fine on its own; together they name the step `shared` twice.
      for name <- ["one", "two"] do
        File.write!(Path.join(routes, name <> ".yaml"), """
        - route:
            id: #{name}
            from:
              uri: direct:#{name}
              steps:
                - setBody:
                    id: shared
                    constant: #{name}
        """)
      end

      assert {:error, {:reload_failed, message}} = Host.reload(host)
      assert message =~ "the routes are as they were"
      assert message =~ "Duplicate id detected: shared"
      assert names(Host.status(host).catalogue) == ["one"]
      assert {:ok, %{"body" => "first"}} = Host.call(host, "one", nil)
    end

    test "with --watch a changed file reloads the routes and the catalogue follows",
         %{tmp_dir: tmp_dir} do
      routes = Path.join(tmp_dir, "routes")
      File.mkdir_p!(routes)
      route_file(routes, "one", "first")
      host = start_host(tmp_dir, routes: ["file:" <> routes <> "/*.yaml"], watch: true)
      ready(host)

      route_file(routes, "watched", "seen")

      # macOS's WatchService polls, every few seconds.
      assert wait_until(fn -> "watched" in names(Host.status(host).catalogue) end, 30_000)
      assert {:ok, %{"body" => "seen"}} = Host.call(host, "watched", nil)
    end

    test "a host started with no route files refuses a reload", %{tmp_dir: tmp_dir} do
      host = start_host(tmp_dir, routes: [])
      ready(host)

      assert {:error, {:reload_failed, "the host was started with no route files"}} =
               Host.reload(host)
    end
  end

  test "an unknown operation is an error of the operation, not of the host", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    ready(host)

    assert {:error, {:op_failed, "unknown_op", _, _}} = Host.call(host, "nope", %{})
    assert Host.status(host).status == :ready
  end

  test "calls run concurrently", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    ready(host)

    {us, results} =
      :timer.tc(fn ->
        1..50
        |> Task.async_stream(fn _ -> Host.call(host, "debug.sleep", %{"ms" => 300}) end,
          max_concurrency: 50,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)
      end)

    assert Enum.all?(results, &match?({:ok, %{"body" => "slept"}}, &1))
    # 50 calls of 300 ms each, in well under the 15 s they would take in turn.
    assert us < 3_000_000
  end

  test "a call past its deadline times out and the host goes on", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    ready(host)

    assert {:error, :timeout} = Host.call(host, "debug.sleep", %{"ms" => 5_000}, deadline_ms: 200)
    assert Host.status(host).in_flight == 0
    assert {:ok, _} = Host.call(host, "greet", %{"name" => "again"})
  end

  test "past the in-flight cap a call is refused at once", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir, max_in_flight: 2)
    ready(host)

    tasks =
      for _ <- 1..2, do: Task.async(fn -> Host.call(host, "debug.sleep", %{"ms" => 1_000}) end)

    assert wait_until(fn -> Host.status(host).in_flight == 2 end)
    assert {:error, :host_busy} = Host.call(host, "greet", %{"name" => "x"})
    assert Enum.all?(Task.await_many(tasks), &match?({:ok, _}, &1))
  end

  test "a caller that dies has its call cancelled", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    ready(host)

    caller =
      spawn(fn -> Host.call(host, "debug.sleep", %{"ms" => 10_000}, deadline_ms: 20_000) end)

    assert wait_until(fn -> Host.status(host).in_flight == 1 end)
    Process.exit(caller, :kill)
    assert wait_until(fn -> Host.status(host).in_flight == 0 end, 2_000)
  end

  test "a host that exits fails its calls in flight and is started again", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    %{os_pid: first_pid} = ready(host)

    sleeper =
      Task.async(fn -> Host.call(host, "debug.sleep", %{"ms" => 10_000}, deadline_ms: 20_000) end)

    assert wait_until(fn -> Host.status(host).in_flight == 1 end)

    assert {:error, :host_down} = Host.call(host, "debug.exit", %{"code" => 3})
    assert {:error, :host_down} = Task.await(sleeper)

    %{os_pid: second_pid, failures: 1} = ready(host)
    assert second_pid != first_pid
    refute alive?(first_pid)
    assert {:ok, _} = Host.call(host, "greet", %{"name" => "back"})
  end

  test "a host that stops answering pings is killed and started again", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    %{os_pid: stuck} = ready(host)

    # SIGSTOP: the process is there but answers nothing, as a hung JVM would.
    {_, 0} = System.cmd("kill", ["-STOP", "#{stuck}"])

    %{os_pid: fresh} = wait_for_new_pid(host, stuck)
    assert fresh != stuck
    assert wait_until(fn -> not alive?(stuck) end, 5_000)
  end

  test "bytes that are not a frame end the host, not the proxy", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    %{os_pid: first} = ready(host)

    assert {:error, :host_down} = Host.call(host, "debug.garbage", %{})
    assert %{os_pid: second} = wait_for_new_pid(host, first)
    assert second != first
  end

  test "a frame announced over the limit is refused at its header", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir, max_frame_bytes: 1024 * 1024)
    %{os_pid: first} = ready(host)

    memory_before = :erlang.memory(:binary)
    assert {:error, :host_down} = Host.call(host, "debug.oversize", %{"bytes" => 2_000_000_000})
    assert wait_for_new_pid(host, first)
    # Nothing near the announced 2 GB was buffered.
    assert :erlang.memory(:binary) - memory_before < 50 * 1024 * 1024
  end

  test "writing to stdout does not touch the channel", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    %{os_pid: pid} = ready(host)

    assert {:ok, %{"body" => "written"}} = Host.call(host, "debug.stdout", %{})
    assert %{status: :ready, os_pid: ^pid} = Host.status(host)
    assert File.read!(Path.join(tmp_dir, "host.log")) =~ "plain text on fd 1"
  end

  test "a host that cannot start becomes unavailable", %{tmp_dir: tmp_dir} do
    # The JVM starts, finds no such class and exits 1, every time.
    spec = %{
      executable: System.find_executable("java"),
      args: ["NoSuchMainClass"],
      cd: @root,
      log_path: Path.join(tmp_dir, "host.log")
    }

    host = start_supervised!({Host, [name: "broken", spec: spec] ++ @fast})

    assert wait_until(fn -> Host.status(host).status == :unavailable end)
    assert {:error, :host_unavailable} = Host.call(host, "greet", %{})
  end

  test "stopping the Host stops the OS process", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    %{os_pid: os_pid} = ready(host)

    stop_supervised!({Host, "test"})
    assert wait_until(fn -> not alive?(os_pid) end, 5_000)
  end

  test "a host whose BEAM is killed exits on its own", %{tmp_dir: tmp_dir} do
    # A separate BEAM starts the host, prints its OS pid, and is then killed
    # with SIGKILL: no terminate/2 runs, only the pipes close.
    # The code paths of the modules the script runs, wherever this suite is
    # built (the package alone or the proxy).
    paths =
      for module <- [AlterneraProxy.PluginHosts.Host, Jason, Msgpax],
          do: module |> :code.which() |> to_string() |> Path.dirname()

    spec =
      HostSpec.spec(
        native: @native,
        root: @root,
        routes: [@routes],
        log_path: Path.join(tmp_dir, "host.log")
      )

    script = """
    {:ok, h} = AlterneraProxy.PluginHosts.Host.start_link(name: "orphan", spec: #{inspect(spec)})
    wait = fn wait -> if AlterneraProxy.PluginHosts.Host.status(h).status == :ready, do: :ok, else: (Process.sleep(50); wait.(wait)) end
    wait.(wait)
    IO.puts("OS_PID=" <> Integer.to_string(AlterneraProxy.PluginHosts.Host.status(h).os_pid))
    Process.sleep(:infinity)
    """

    beam =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]
      ])

    {:os_pid, beam_pid} = Port.info(beam, :os_pid)
    host_pid = receive_os_pid(beam, "")
    assert alive?(host_pid)

    {_, 0} = System.cmd("kill", ["-KILL", "#{beam_pid}"])
    assert wait_until(fn -> not alive?(host_pid) end, 10_000), "the host outlived its BEAM"
  end

  defp receive_os_pid(port, acc) do
    receive do
      {^port, {:data, data}} ->
        acc = acc <> data

        case Regex.run(~r/OS_PID=(\d+)/, acc) do
          [_, pid] -> String.to_integer(pid)
          nil -> receive_os_pid(port, acc)
        end

      {^port, {:exit_status, status}} ->
        flunk("the BEAM exited (#{status}) before the host was ready: #{acc}")
    after
      60_000 -> flunk("no host OS pid from the BEAM: #{acc}")
    end
  end

  defp wait_for_new_pid(host, old_pid) do
    assert wait_until(fn ->
             status = Host.status(host)
             status.status == :ready and status.os_pid != old_pid
           end),
           "host was not started again"

    Host.status(host)
  end

  test "a drain waits for a call over HTTP, and a killed caller ends it", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir, drain_timeout_ms: 30_000)
    %{os_pid: os_pid} = ready(host)
    test = self()

    caller =
      spawn(fn ->
        send(test, {:began, Host.begin_http(host)})
        Process.sleep(:infinity)
      end)

    assert_receive {:began, {:ok, _ref}}, 5_000
    assert Host.status(host).in_flight == 1

    assert :ok = Host.restart(host)
    Process.sleep(200)
    assert %{status: :draining, os_pid: ^os_pid, in_flight: 1} = Host.status(host)
    assert {:error, :host_restarting} = Host.begin_http(host)

    Process.exit(caller, :kill)
    assert %{os_pid: new_pid} = ready(host)
    assert new_pid != os_pid
    assert Host.status(host).in_flight == 0
  end

  test "a call over HTTP ends with end_http/2", %{tmp_dir: tmp_dir} do
    host = start_host(tmp_dir)
    ready(host)

    {:ok, ref} = Host.begin_http(host)
    assert Host.status(host).in_flight == 1
    Host.end_http(host, ref)
    assert Host.status(host).in_flight == 0
  end
end
