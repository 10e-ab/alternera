defmodule Alternera.Pipelines.RunnerBodyHandleTest do
  @moduledoc """
  A body step's `call/3` sees a `Plugin.Body` handle as well as a binary. A
  file-backed body reaches a step as a binary, read inside the step's own
  process (never the exchange's), under a heap limit sized from the
  handle; a body no step changed comes back as the same handle, unread; a
  body a step changed comes back inline. The request body a response step
  reads through its view is read the same way.

  async: false — the Call tests seed the callee into the node's shared
  `:pipelines_cache` table, which an async test that changes a plugin
  switch empties whole (`PluginSwitches.clear_prepared(nil)`); the callee
  then went missing and the call failed `not_found`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Settings

  # The test plugins below read the body the runner hands them off the
  # exchange's view (`exchange?: true` on their steps), as it reaches
  # `call/3`: bytes, or a handle for a step that takes handles.
  defmodule Burner do
    use Alternera.Plugin,
      id: "body_handle_burner",
      name: "Burner",
      description: "Spends a known amount of work on a body."

    def init(settings), do: {:ok, settings}

    def call(_inputs, _opts, _context) do
      Enum.each(1..200_000, fn _turn -> :ok end)
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "burner"
  end

  defmodule Probe do
    use Alternera.Plugin,
      id: "body_probe",
      name: "Body probe",
      description: "Tells the test where it ran and what it got."

    def init(settings), do: {:ok, settings}

    # It may write the body of the phase it runs in, either side's.
    def signature(_settings, derived) do
      bodies =
        for body <- [:request_body, :response_body],
            do: %{location: %{in: body, path: nil}, at: []}

      %{derived | writes: derived.writes ++ bodies}
    end

    def call(_inputs, %{test: pid} = opts, %{phase: phase} = context) do
      view = Map.get(context, :view, %{})
      body = Map.get(view, phase)

      send(
        pid,
        {:ran, self(), body,
         %{
           request_body: Map.get(view, :request_body),
           response_body: Map.get(view, :response_body)
         }}
      )

      case Map.get(opts, :append) do
        nil -> {:ok, []}
        suffix -> {:ok, [{%{in: phase, path: nil}, body <> suffix}]}
      end
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "body probe"
  end

  defmodule InputProbe do
    use Alternera.Plugin,
      id: "input_probe",
      name: "Input probe",
      description: "Tells the test the inputs its call passed."

    def init(settings), do: {:ok, settings}

    def call(_inputs, %{test: pid}, context) do
      send(pid, {:input, Map.get(Map.get(context, :view, %{}), :input)})
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "input probe"
  end

  defmodule Hog do
    use Alternera.Plugin,
      id: "body_handle_hog",
      name: "Hog",
      description: "Allocates far past any step's memory limit."

    def init(_settings), do: {:ok, %{}}

    def call(_inputs, _opts, _context) do
      list = Enum.to_list(1..40_000_000)
      {:ok, [], %{length: length(list)}}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "hog"
  end

  # A plugin of the model (`call/3`) that reads its own body through its
  # inputs: with `body_handles: true` it is handed the handle unread, without
  # it the bytes, read where the step runs.
  defmodule CallReader do
    use Alternera.Plugin,
      sdk: 1,
      id: "call_body_reader",
      name: "Call body reader",
      description: "Reads its own body through its inputs and tells the test.",
      body_handles: true

    @impl true
    def settings_schema, do: []
    @impl true
    def init(settings), do: {:ok, settings}
    @impl true
    def describe(_settings), do: "call body reader"
    @impl true
    def editor, do: __MODULE__

    @own_body %{in: :request_body, path: nil}

    @impl Alternera.Plugin
    def signature(_settings, derived),
      do: %{derived | reads: derived.reads ++ [%{location: @own_body, at: []}]}

    @impl true
    def call(inputs, %{test: pid}, _context) do
      send(pid, {:call_read, self(), Inputs.read(inputs, @own_body)})
      {:ok, []}
    end
  end

  defmodule CallBytes do
    use Alternera.Plugin,
      sdk: 1,
      id: "call_body_bytes",
      name: "Call body bytes",
      description: "Reads its own body through its inputs and tells the test."

    @impl true
    def settings_schema, do: []
    @impl true
    def init(settings), do: {:ok, settings}
    @impl true
    def describe(_settings), do: "call body bytes"
    @impl true
    def editor, do: __MODULE__

    @own_body %{in: :request_body, path: nil}

    @impl Alternera.Plugin
    def signature(_settings, derived),
      do: %{derived | reads: derived.reads ++ [%{location: @own_body, at: []}]}

    @impl true
    def call(inputs, %{test: pid}, _context) do
      send(pid, {:call_read, self(), Inputs.read(inputs, @own_body)})
      {:ok, []}
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "runner_body_handle_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp file_body(dir, bytes) do
    path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  defp pipeline(sections) do
    Map.merge(
      %{id: "00000000-0000-0000-0000-0000000000bb", name: "Handles", tenant_id: nil},
      sections
    )
  end

  defp probe(opts, extra \\ %{}) do
    Map.merge(
      %{
        plugin: "body_probe",
        id: "probe-1",
        path: "on_receive/0",
        module: Probe,
        opts: Map.put(opts, :test, self()),
        error: nil,
        needs: [:request_body, :response_body],
        exchange?: true
      },
      extra
    )
  end

  # A function, not a module attribute: an attribute is a literal compiled
  # into every test that names it, which made loading this file take seconds.
  defp large, do: :binary.copy("x", 70_000)

  describe "a file-backed body" do
    test "reaches the step as a binary, in a process of its own", %{dir: dir} do
      body = file_body(dir, large())
      Runner.run_body([pipeline(%{on_receive: [probe(%{})]})], :request_body, body)

      assert_received {:ran, pid, seen, _view}
      refute pid == self()
      assert seen == large()
    end

    test "comes back as the same handle when no step changed it", %{dir: dir} do
      body = file_body(dir, large())
      result = Runner.run_body([pipeline(%{on_receive: [probe(%{})]})], :request_body, body)
      assert result.status == :cont
      assert result.body == body
    end

    test "comes back inline when a step changed it", %{dir: dir} do
      body = file_body(dir, large())

      result =
        Runner.run_body(
          [pipeline(%{on_receive: [probe(%{append: "!"})]})],
          :request_body,
          body
        )

      assert result.body == {:inline, large() <> "!"}
    end

    # The step runs in a task, so the process measuring it spends almost nothing.
    test "counts the reductions the step spent in its own process", %{dir: dir} do
      body = file_body(dir, large())
      step = %{probe(%{}) | module: Burner, plugin: "body_handle_burner", needs: [:request_body]}

      result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, body)

      assert [[%{outcome: :applied, reductions: reductions}]] = result.outcomes
      assert reductions >= 200_000
    end

    test "is read under a heap limit sized from the handle", %{dir: dir} do
      body = file_body(dir, large())
      step = %{probe(%{}) | module: Hog, plugin: "body_handle_hog", needs: [:request_body]}

      capture_log(fn ->
        result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, body)
        assert result.status == :error
        assert result.error.type == "memory_limit"
        assert result.body == body
      end)
    end

    test "is kept as a handle for the response when a step keeps the request body", %{dir: dir} do
      body = file_body(dir, large())
      step = probe(%{}, %{keeps_request_body?: true})

      result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, body)
      assert result.exchange.request_body == body
    end

    test "a response step reads a file-backed request body through its view as a binary",
         %{dir: dir} do
      request_body = file_body(dir, large())
      exchange = %{Runner.exchange(nil) | request_body: request_body}
      step = probe(%{}, %{path: "on_send/0"})

      Runner.run_body(
        [pipeline(%{on_send: [step]})],
        :response_body,
        {:inline, "small"},
        nil,
        exchange
      )

      assert_received {:ran, pid, "small", %{request_body: seen}}
      assert seen == large()
      refute pid == self()
    end
  end

  # A plugin that says `body_handles?/1` (the Request step) gets the bodies
  # as the runner holds them: nothing is read for it.
  describe "a step that takes handles" do
    defp handles(opts \\ %{}, extra \\ %{}),
      do: probe(opts, Map.merge(%{body_handles?: true, run_in_task?: true}, extra))

    test "gets the file and its view's file as handles; the next step still gets bytes",
         %{dir: dir} do
      body = file_body(dir, large())
      plain = probe(%{}, %{id: "probe-2", path: "on_receive/1"})

      Runner.run_body([pipeline(%{on_receive: [handles(), plain]})], :request_body, body)

      assert_received {:ran, _pid, ^body, %{request_body: ^body}}
      large = large()
      assert_received {:ran, _pid, ^large, %{request_body: ^large}}
    end

    test "a response step gets the response and the kept request body as handles",
         %{dir: dir} do
      request_body = file_body(dir, large())
      response_body = file_body(dir, large())
      exchange = %{Runner.exchange(nil) | request_body: request_body}
      step = handles(%{}, %{path: "on_send/0", keeps_request_body?: true})

      Runner.run_body(
        [pipeline(%{on_send: [step]})],
        :response_body,
        response_body,
        nil,
        exchange
      )

      assert_received {:ran, _pid, ^response_body,
                       %{request_body: ^request_body, response_body: ^response_body}}
    end

    test "runs on a file it cannot read: nothing read it", %{dir: dir} do
      {:file, path, _size} = body = file_body(dir, large())
      File.chmod!(path, 0o000)

      if File.read(path) == {:error, :eacces} do
        result = Runner.run_body([pipeline(%{on_receive: [handles()]})], :request_body, body)
        assert result.status == :cont
        assert result.body == body
        assert_received {:ran, _pid, ^body, _view}
      end

      File.chmod!(path, 0o600)
    end

    test "the handle it hands back goes on, and the runner leaves the file", %{dir: dir} do
      {:file, path, _size} = body = file_body(dir, large())
      result = Runner.run_body([pipeline(%{on_receive: [handles()]})], :request_body, body)
      assert result.body == body
      assert File.exists?(path)
    end

    test "an inline body reaches it inline, given as a binary or as a handle" do
      Runner.run_body([pipeline(%{on_receive: [handles()]})], :request_body, {:inline, "small"})
      assert_received {:ran, _pid, {:inline, "small"}, %{request_body: {:inline, "small"}}}

      result = Runner.run_body([pipeline(%{on_receive: [handles()]})], :request_body, "small")
      assert_received {:ran, _pid, {:inline, "small"}, _view}
      assert result.body == "small"
    end
  end

  describe "an inline body" do
    test "under 64 KiB runs the step in the exchange's process" do
      Runner.run_body([pipeline(%{on_receive: [probe(%{})]})], :request_body, {:inline, "small"})
      assert_received {:ran, pid, "small", _view}
      assert pid == self()
    end

    test "comes back as a handle when given as one" do
      result =
        Runner.run_body(
          [pipeline(%{on_receive: [probe(%{append: "!"})]})],
          :request_body,
          {:inline, "small"}
        )

      assert result.body == {:inline, "small!"}
    end

    test "given as a binary comes back as a binary" do
      result =
        Runner.run_body(
          [pipeline(%{on_receive: [probe(%{append: "!"})]})],
          :request_body,
          "small"
        )

      assert result.body == "small!"
    end
  end

  # Spec 056 S4: a called pipeline whose last producing step leaves a
  # spooled body. The result stays a handle until a row needs its value,
  # and is read then only within the variable cap.
  describe "a spooled body as a call's result" do
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

      # The callee hands back the body it got, unread; as a step of a
      # called pipeline (the `call` list, `result?`) its body is the call's
      # result. Prepared already, so `CallTargets` takes it as it is.
      step = handles(%{}, %{path: "implementation/0", result?: true})

      callee = %{
        id: "callee",
        name: "callee",
        tenant_id: tenant,
        flow: %{request: [], pivot: nil, response: [], call: %{request: [step], response: []}},
        on_error: %{request: [], response: []}
      }

      :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})
      {:ok, tenant: tenant}
    end

    defp caller(tenant, to) do
      call = %{
        plugin: "call",
        id: "get",
        path: "on_receive/0",
        module: Alternera.Pipelines.Constructs.Call,
        opts: %{
          pipeline_id: "callee",
          inputs: [],
          targets: [%{output: "body", key: nil, kind: :body, to: to}]
        },
        error: nil,
        needs: [:request_body],
        construct: :call
      }

      pipeline(%{id: "caller", name: "caller", tenant_id: tenant, on_receive: [call]})
    end

    test "a whole-body row takes the handle, unread", %{dir: dir, tenant: t} do
      {:file, path, _size} = body = file_body(dir, large())

      result =
        Runner.run_body([caller(t, %{in: :request_body, path: nil})], :request_body, body)

      assert result.status == :cont
      assert result.body == body
      assert File.exists?(path)
    end

    test "a variable row reads a result within the cap", %{dir: dir, tenant: t} do
      body = file_body(dir, large())

      result = Runner.run_body([caller(t, %{in: :vars, name: "part"})], :request_body, body)

      assert result.status == :cont
      assert result.exchange.vars["part"] == large()
    end

    test "a variable row refuses a result over the cap, unread", %{dir: dir, tenant: t} do
      cap = max(Settings.get_body_inspect_max_bytes(t), Location.max_var_bytes())
      body = file_body(dir, :binary.copy("x", cap + 1))
      pipelines = [caller(t, %{in: :vars, name: "part"})]

      {result, _log} = with_log(fn -> Runner.run_body(pipelines, :request_body, body) end)

      assert result.status == :error
      assert result.error.type == "step_output_too_large"
    end
  end

  # A `from` input that reads a spooled body: measured by its length,
  # read only within the variable cap.
  describe "a spooled body as a call's input" do
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

      step = %{
        plugin: "input_probe",
        id: "probe",
        path: "implementation/0",
        module: InputProbe,
        opts: %{test: self()},
        error: nil,
        needs: [:request_body],
        exchange?: true
      }

      callee = %{
        id: "callee",
        name: "callee",
        tenant_id: tenant,
        flow: %{request: [], pivot: nil, response: [], call: %{request: [step], response: []}},
        on_error: %{request: [], response: []}
      }

      :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})
      {:ok, tenant: tenant}
    end

    defp body_caller(tenant) do
      {:ok, from} = Location.parse(%{"in" => "request_body"})

      call = %{
        plugin: "call",
        id: "get",
        path: "on_receive/0",
        module: Alternera.Pipelines.Constructs.Call,
        opts: %{pipeline_id: "callee", inputs: [%{name: "doc", from: from}], targets: []},
        error: nil,
        needs: [:request_body],
        construct: :call,
        exchange?: true
      }

      pipeline(%{id: "caller", name: "caller", tenant_id: tenant, on_receive: [call]})
    end

    test "within the cap the callee reads the body's bytes", %{dir: dir, tenant: t} do
      body = file_body(dir, large())
      result = Runner.run_body([body_caller(t)], :request_body, body)

      assert result.status == :cont
      large = large()
      assert_received {:input, %{"doc" => ^large}}
    end

    test "over the cap the Call step fails with input_error, nothing read", %{dir: dir, tenant: t} do
      cap = max(Settings.get_body_inspect_max_bytes(t), Location.max_var_bytes())
      body = file_body(dir, :binary.copy("x", cap + 1))

      {result, _log} = with_log(fn -> Runner.run_body([body_caller(t)], :request_body, body) end)

      assert result.status == :error
      assert result.error.type == "input_error"
      refute_received {:input, _}
    end
  end

  # A Return whose `from` is a spooled body hands the call its handle,
  # unread, as a producing step does.
  describe "a Return of a spooled body" do
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
      {:ok, from} = Location.parse(%{"in" => "request_body"})

      step = %{
        plugin: "return",
        id: "return",
        path: "implementation/0",
        module: Alternera.Plugins.Return,
        opts: %{from: from, value: nil, direction: :request},
        adapter:
          CallAdapter.extras(Alternera.Plugins.Return, %{
            "from" => %{"in" => "request_body"},
            "direction" => "request"
          }),
        error: nil,
        needs: [:request_body],
        any_phase?: true,
        exchange?: true,
        body_handles?: true,
        result?: true
      }

      callee = %{
        id: "callee",
        name: "callee",
        tenant_id: tenant,
        flow: %{request: [], pivot: nil, response: [], call: %{request: [step], response: []}},
        on_error: %{request: [], response: []}
      }

      :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})
      {:ok, tenant: tenant}
    end

    test "a whole-body row takes the handle, unread", %{dir: dir, tenant: t} do
      {:file, path, _size} = body = file_body(dir, large())

      call = %{
        plugin: "call",
        id: "get",
        path: "on_receive/0",
        module: Alternera.Pipelines.Constructs.Call,
        opts: %{
          pipeline_id: "callee",
          inputs: [],
          targets: [%{output: "body", key: nil, kind: :body, to: %{in: :request_body, path: nil}}]
        },
        error: nil,
        needs: [:request_body],
        construct: :call
      }

      caller = pipeline(%{id: "caller", name: "caller", tenant_id: t, on_receive: [call]})
      result = Runner.run_body([caller], :request_body, body)

      assert result.status == :cont
      assert result.body == body
      assert File.exists?(path)
    end
  end

  describe "a call/3 step reading its own body" do
    defp call_step(module) do
      step =
        Runner.prepare_with(module, %{}, "on_receive/0", %{pipeline_name: "Handles"})

      %{step | opts: Map.put(step.opts, :test, self())}
    end

    test "with body_handles: true gets the handle, unread, in its own process", %{dir: dir} do
      body = file_body(dir, large())
      step = call_step(CallReader)
      assert %{body_handles?: true, needs: [:request_body]} = step

      result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, body)

      assert_received {:call_read, pid, {:ok, ^body}}
      refute pid == self()
      assert result.status == :cont
      assert result.body == body
    end

    test "without it gets the bytes", %{dir: dir} do
      body = file_body(dir, large())
      step = call_step(CallBytes)
      refute step.body_handles?

      result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, body)

      large = large()
      assert_received {:call_read, _pid, {:ok, ^large}}
      assert result.body == body
    end
  end
end
