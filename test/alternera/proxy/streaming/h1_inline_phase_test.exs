defmodule Alternera.Proxy.Streaming.H1InlinePhaseTest do
  @moduledoc """
  Where the HTTP/1.1 forwarder runs a pipeline phase: in the connection's own
  process when every step of it promises to return in time
  (`Pipelines.PhasePlace`), in the phase process otherwise; and a step that
  promised nothing is stopped at its timeout even when a phase that runs
  inline reaches it.
  """
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Runner
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.Streaming.PhaseTask
  alias Alternera.StepWait
  alias Alternera.Testing.VariableSubstitutor

  @hang_ms 2_000

  # Both tell the test which process ran them, then do as told.
  defmodule Promises do
    use Alternera.Plugin,
      id: "h1_inline_promises",
      name: "Promises",
      description: "Says which process ran it.",
      directional: true,
      inline: true

    def init(settings), do: {:ok, settings}

    def call(_inputs, opts, context),
      do: opts["act"].(opts, context)

    def editor, do: __MODULE__
    def describe(_settings), do: "promises"
  end

  defmodule Silent do
    use Alternera.Plugin,
      id: "h1_inline_silent",
      name: "Silent",
      description: "Says which process ran it, and promises nothing.",
      directional: true

    def init(settings), do: {:ok, settings}

    def call(_inputs, opts, context),
      do: opts["act"].(opts, context)

    def editor, do: __MODULE__
    def describe(_settings), do: "silent"
  end

  defmodule Reader do
    use Alternera.Plugin,
      id: "h1_inline_reader",
      name: "Reader",
      description: "Says which process ran it, and reads the exchange.",
      directional: true,
      exchange: true,
      inline: true

    def init(settings), do: {:ok, settings}

    def call(_inputs, opts, context) do
      send(opts["test"], {:ran, context.phase, self()})
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "reader"
  end

  defmodule Decides do
    use Alternera.Plugin,
      id: "h1_inline_decides",
      name: "Decides",
      description: "Says which process ran it, and promises by its pace.",
      directional: true,
      inline: true

    def init(settings), do: {:ok, settings}
    def inline?(opts), do: opts["pace"] != "slow"

    def call(_inputs, opts, context) do
      send(opts["test"], {:ran, opts["pace"], self()})
      {:ok, [], %{}, %{directives: directives(opts, context)}}
    end

    defp directives(%{"fills" => pace}, _context),
      do: %{plugin_settings: %{"h1_inline_decides" => %{"pace" => pace}}}

    defp directives(_opts, _context), do: %{}

    def settings_schema,
      do: [%{key: "pace", type: :string, required: false, description: "How fast."}]

    def editor, do: __MODULE__
    def describe(_settings), do: "decides"
  end

  def act(opts, context) do
    send(opts["test"], {:ran, context.phase, self()})

    case opts["do"] do
      :hang -> Process.sleep(opts["hang_ms"])
      :raise -> raise "no"
      :wait -> StepWait.run(fn -> Process.sleep(opts["hang_ms"]) end)
      _nothing -> :ok
    end

    {:ok, []}
  end

  setup do
    tenant = create_tenant()

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "inline",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: [],
        request_transformations: [%{"type" => "headers", "add" => %{"x-set" => "yes"}}]
      })

    Pipelines.Cache.clear(tenant.id)
    {:ok, _pipelines} = Pipelines.Engine.read_tenant_pipelines(tenant.id)
    {:ok, tenant: tenant, pipeline: pipeline}
  end

  # The cached pipeline with a step of `module` on both sides. `learn?`
  # works out again which hosts decide inline, as a request does after a
  # save; without it the answer stands from before, as when a save comes
  # between the question and the run.
  defp put_step(ctx, module, opts, step_opts \\ [], learn? \\ true) do
    identity = %{tenant_id: ctx.tenant.id, pipeline_id: ctx.pipeline.id, pipeline_name: "inline"}
    settings = Map.merge(%{"test" => self(), "act" => &act/2, "hang_ms" => @hang_ms}, opts)
    sides = Map.get(opts, "sides", [:request, :response])

    cached =
      Enum.map(Pipelines.Engine.cached_pipelines(ctx.tenant.id), fn %{flow: flow} = entry ->
        flow =
          Enum.reduce(sides, flow, fn side, flow ->
            steps = Enum.reject(Map.get(flow, side), &(Map.get(&1, :id) == "step"))
            settings = Map.put(settings, "direction", to_string(side))
            path = "flow/#{length(steps)}"
            step = Runner.prepare_with(module, settings, path, identity, "step", step_opts)
            Map.put(flow, side, steps ++ [step])
          end)

        %{entry | flow: flow}
      end)

    :ets.insert(:pipelines_cache, {{ctx.tenant.id, :pipelines}, cached})

    if learn? do
      Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
      Pipelines.PhasePlace.learn(ctx.tenant.id)
    end
  end

  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          {:ok, head} = :gen_tcp.recv(sock, 0, 2_000)
          send(parent, {:upstream_request, head})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nupstream"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  # A GET through the forwarder, which serves one connection in a task of
  # this test's: the response's status line, the connection's process, and
  # how long the answer took.
  defp get(tenant, path) do
    upstream_port = start_upstream()

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    started = System.monotonic_time(:millisecond)

    :ok =
      :gen_tcp.send(
        client,
        "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    took_ms = System.monotonic_time(:millisecond) - started
    assert Task.await(task, 3_000) == :ok

    [head, _body] = :binary.split(response, "\r\n\r\n")
    [status_line | _] = String.split(head, "\r\n")
    {status_line, task.pid, took_ms}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  test "steps that promise to return in time run in the connection's process", ctx do
    put_step(ctx, Promises, %{})
    assert {"HTTP/1.1 200 OK", connection, _took} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, ^connection}
    assert_receive {:ran, :response, ^connection}
    assert_receive {:upstream_request, head}, 2_000
    assert head =~ "x-set: yes"
  end

  test "the first decision after a change runs outside it, and the next ones inside", ctx do
    put_step(ctx, Promises, %{})
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)

    assert {"HTTP/1.1 200 OK", first, _took} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, ran_in}
    assert ran_in != first

    # A task of the request's works out where the next ones decide.
    eventually(fn -> place(ctx, "127.0.0.1") == :inline end)

    assert {"HTTP/1.1 200 OK", second, _took} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, ^second}
  end

  test "steps that promise nothing run outside the connection's process", ctx do
    put_step(ctx, Silent, %{})
    assert {"HTTP/1.1 200 OK", connection, _took} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, decided_in}
    assert_receive {:ran, :response, answered_in}
    assert decided_in != connection
    assert answered_in != connection
  end

  test "each phase is judged on its own", ctx do
    put_step(ctx, Promises, %{"sides" => [:request]})
    put_step(ctx, Silent, %{"sides" => [:response]})
    assert {"HTTP/1.1 200 OK", connection, _took} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, ^connection}
    assert_receive {:ran, :response, answered_in}
    assert answered_in != connection
  end

  test "a raise of an inline step fails the step, and the connection answers", ctx do
    put_step(ctx, Promises, %{"do" => :raise, "sides" => [:request]}, policy: :fail)
    {status_line, connection, _took} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, ^connection}
    assert status_line =~ ~r/ 5\d\d /
    refute_receive {:upstream_request, _head}, 100
  end

  test "an inline phase that reaches a step without the promise still stops it", ctx do
    put_step(ctx, Promises, %{"sides" => [:request]})

    put_step(
      ctx,
      Silent,
      %{"do" => :hang, "sides" => [:request]},
      [policy: :fail, timeout_ms: 50],
      false
    )

    {status_line, connection, took_ms} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, ran_in}
    assert ran_in != connection
    assert status_line =~ "504"
    assert took_ms < @hang_ms
  end

  test "a step is judged again on the settings a step before it filled in", ctx do
    for {filled, same?} <- [{"fast", true}, {"slow", false}] do
      put_step(ctx, Decides, %{"sides" => [:request], "pace" => "first", "fills" => filled})
      add_step(ctx, Decides, %{"test" => self(), "direction" => "request"})

      {_status, connection, _took} = get(ctx.tenant, "/")
      assert_receive {:ran, "first", ^connection}
      assert_receive {:ran, ^filled, ran_in}
      assert ran_in == connection == same?
    end
  end

  # One more step after the request side's others.
  defp add_step(ctx, module, settings) do
    identity = %{tenant_id: ctx.tenant.id, pipeline_id: ctx.pipeline.id, pipeline_name: "inline"}

    cached =
      for entry <- Pipelines.Engine.cached_pipelines(ctx.tenant.id) do
        steps = Enum.reject(entry.flow.request, &(Map.get(&1, :id) == "more"))
        step = Runner.prepare_with(module, settings, "flow/9", identity, "more", [])
        put_in(entry.flow.request, steps ++ [step])
      end

    :ets.insert(:pipelines_cache, {{ctx.tenant.id, :pipelines}, cached})
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.PhasePlace.learn(ctx.tenant.id)
  end

  @tag :capture_log
  test "a promised step's wait in the connection's process ends with its time", ctx do
    put_step(ctx, Promises, %{"do" => :wait, "sides" => [:request]},
      policy: :fail,
      timeout_ms: 50
    )

    {status_line, connection, took_ms} = get(ctx.tenant, "/")
    assert_receive {:ran, :request, ^connection}
    assert status_line =~ "504"
    assert took_ms < @hang_ms
    refute_receive {:upstream_request, _head}, 100
  end

  @tag :capture_log
  test "a read of the tenant's variables ends with the step's time", ctx do
    put_step(ctx, Promises, %{"sides" => [:request]}, policy: :fail, timeout_ms: 50)

    cached =
      for entry <- Pipelines.Engine.cached_pipelines(ctx.tenant.id) do
        steps = Enum.map(entry.flow.request, &Map.put(&1, :tenant_vars?, &1[:id] == "step"))
        put_in(entry.flow.request, steps)
      end

    :ets.insert(:pipelines_cache, {{ctx.tenant.id, :pipelines}, cached})

    # What else a request reads is in memory after the first that is answered,
    # which on a busy machine may be the second: 50 ms is short for cold reads.
    assert_eventually(fn ->
      assert {"HTTP/1.1 200 OK", connection, _took} = get(ctx.tenant, "/")
      assert_receive {:ran, :request, ^connection}
    end)

    drain_runs()
    VariableSubstitutor.invalidate_cache(ctx.tenant.id)
    test = self()

    # Holds the sandbox's one connection, so the read waits for it.
    holder =
      Task.async(fn ->
        Alternera.Repo.transaction(fn ->
          send(test, :held)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :held, 1_000
    timer = Process.send_after(holder.pid, :release, @hang_ms)
    {status_line, _connection, took_ms} = get(ctx.tenant, "/")
    Process.cancel_timer(timer)
    send(holder.pid, :release)
    Task.await(holder)

    assert status_line =~ "504"
    assert took_ms < @hang_ms
    refute_received {:ran, :request, _pid}
  end

  defp drain_runs do
    receive do
      {:ran, :request, _pid} -> drain_runs()
    after
      0 -> :ok
    end
  end

  # The tenant's live list as the engine would hold it, with `pipelines` added.
  defp add_pipelines(ctx, pipelines) do
    cached = Pipelines.Engine.cached_pipelines(ctx.tenant.id)
    :ets.insert(:pipelines_cache, {{ctx.tenant.id, :pipelines}, cached ++ pipelines})
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.PhasePlace.learn(ctx.tenant.id)
  end

  defp place(ctx, host),
    do: Pipelines.PhasePlace.decision(%{host: host}, ctx.tenant.id, [])

  defp prepared(ctx, id, host, sections) do
    Map.merge(
      %{id: id, name: id, tenant_id: ctx.tenant.id, host_pattern: host, revision: 1},
      Runner.prepare(
        Map.merge(%{before: [], implementation: [], after: []}, sections),
        %{tenant_id: ctx.tenant.id, pipeline_id: id}
      )
    )
  end

  defp eventually(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("it never became true")
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end

  test "a pipeline that may send the request on to another host is judged by its pipelines",
       ctx do
    rewrite = %{
      "id" => "rewrite",
      "plugin" => "rewrite",
      "settings" => %{"host" => "inner.example"}
    }

    goes_on = %{before: [rewrite], implementation: [%{"id" => "on", "type" => "continue"}]}
    outer = prepared(ctx, "outer", "front.example", goes_on)
    for step <- Runner.steps(outer), do: assert(step.error == nil, inspect(step.error))

    add_pipelines(ctx, [outer])
    assert place(ctx, "front.example") == :inline

    store = %{
      "id" => "store",
      "plugin" => "store",
      "settings" => %{"operation" => "list", "store" => "s"}
    }

    upstream = [%{"id" => "up", "type" => "upstream"}]

    inner =
      prepared(ctx, "inner", "inner.example", %{before: [store], implementation: upstream})

    add_pipelines(ctx, [inner])
    assert place(ctx, "inner.example") == :process
    assert place(ctx, "front.example") == :process
  end

  defmodule Compiled do
    def pipelines_metadata, do: [%{"id" => "one", "revision" => 1, "enabled" => true}]
  end

  test "a compiled tenant is judged by the saved list only while it is what was compiled", ctx do
    list = fn revision ->
      one = %{prepared(ctx, "one", "one.example", %{}) | revision: revision}
      :ets.insert(:pipelines_cache, {{ctx.tenant.id, :pipelines}, [one]})
      Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
      Pipelines.PhasePlace.learn(ctx.tenant.id)
    end

    compiled = fn version ->
      entry = {{:compiled, Compiled, version}, System.monotonic_time(:millisecond)}
      :ets.insert(:pipelines_cache, {{ctx.tenant.id, :eval_mode}, entry})
    end

    compiled.(1)
    list.(1)
    assert place(ctx, "one.example") == :inline

    # Saved since the compile: the module runs what the list no longer holds.
    list.(2)
    assert place(ctx, "one.example") == :process

    # Another version goes live: what was worked out is for the one before.
    list.(1)
    compiled.(2)
    assert place(ctx, "one.example") == :unknown
    Pipelines.PhasePlace.learn(ctx.tenant.id)
    assert place(ctx, "one.example") == :inline
  end

  test "a module the compiler built is matched with the list by revision", ctx do
    # The list a compile of the tenant takes in, compiled and stored.
    {:ok, rows} = Pipelines.Releases.live_pipelines(ctx.tenant.id)

    {:ok, version} =
      Pipelines.CompilationSupervisor.compile_set(ctx.tenant.id, rows,
        schemas: %{},
        api_versions: %{}
      )

    assert {:compiled, module, ^version} =
             Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id, version)

    assert [%{"revision" => revision}] = module.pipelines_metadata()
    assert is_integer(revision)

    :ets.insert(
      :pipelines_cache,
      {{ctx.tenant.id, :eval_mode},
       {{:compiled, module, version}, System.monotonic_time(:millisecond)}}
    )

    {:ok, [cached]} = Pipelines.Engine.read_tenant_pipelines(ctx.tenant.id)
    Pipelines.PhasePlace.learn(ctx.tenant.id)
    assert place(ctx, "127.0.0.1") == :inline

    saved = %{cached | revision: revision + 1}
    :ets.insert(:pipelines_cache, {{ctx.tenant.id, :pipelines}, [saved]})
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.PhasePlace.learn(ctx.tenant.id)
    assert place(ctx, "127.0.0.1") == :process
  end

  test "an index that cannot be kept is not built again by the next request", ctx do
    Pipelines.Cache.clear(ctx.tenant.id)
    key = {ctx.tenant.id, :host_has_pipelines, :process_index}
    later = System.monotonic_time(:millisecond) + 60_000
    :ets.insert(:pipelines_cache, {key, {:retry_at, later}})
    assert place(ctx, "127.0.0.1") == :process
    Pipelines.PhasePlace.learn(ctx.tenant.id)
    assert [{^key, {:retry_at, ^later}}] = :ets.lookup(:pipelines_cache, key)

    :ets.insert(:pipelines_cache, {key, {:retry_at, later - 120_000}})
    assert place(ctx, "127.0.0.1") == :unknown
  end

  test "a promised step with large values to read runs in a task", ctx do
    # Each under the cap of one variable, together over the inline threshold.
    values =
      for i <- 1..5 do
        %{
          "to" => %{"in" => "vars", "name" => "large#{i}"},
          "value" => String.duplicate("a", 30_000)
        }
      end

    remember = %{"id" => "remember", "plugin" => "set", "settings" => %{"values" => values}}

    # `exchange: true`: the step gets the variables.
    for {steps, inline?} <- [{[], true}, {[remember], false}] do
      before = prepared(ctx, "p", "p.example", %{before: steps})
      for step <- Runner.steps(before), do: assert(step.error == nil, inspect(step.error))

      step =
        Runner.prepare_with(
          Reader,
          %{"test" => self(), "direction" => "request"},
          "flow/#{length(steps)}",
          %{tenant_id: ctx.tenant.id, pipeline_id: "p", pipeline_name: "p"},
          "step",
          []
        )

      pipeline = update_in(before.flow.request, &(&1 ++ [step]))
      request = %{method: "GET", url: "http://p.example/", headers: %{}, tenant_id: ctx.tenant.id}

      PhaseTask.inline(fn -> Runner.run_request(pipeline, request) end)
      assert_receive {:ran, :request, pid}
      assert pid == self() == inline?
    end
  end

  test "a save takes the answer with it", ctx do
    put_step(ctx, Promises, %{})
    request = %{host: "127.0.0.1", tenant_id: ctx.tenant.id}
    assert Pipelines.PhasePlace.decision(request, ctx.tenant.id, []) == :inline
    Pipelines.Cache.clear(ctx.tenant.id)
    assert Pipelines.PhasePlace.decision(request, ctx.tenant.id, []) == :unknown
  end

  test "only the hosts of a pipeline that needs the process decide in it", ctx do
    put_step(ctx, Silent, %{})
    place = &Pipelines.PhasePlace.decision(%{host: &1}, ctx.tenant.id, [])
    assert place.("127.0.0.1") == :process
    assert place.("other.example") == :inline

    assert Pipelines.PhasePlace.decision(%{host: "other.example"}, ctx.tenant.id,
             candidate_pipelines: []
           ) == :process
  end
end
