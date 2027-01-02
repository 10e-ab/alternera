defmodule Alternera.Plugins.ScriptLoggingTest do
  @moduledoc """
  What the Script plugin logs when a limit or an error stops a script (the
  tenant, the pipeline and the step, never the body), and that a script
  does not outlive the request that started it.

  async: false — it raises the global log level the test build keeps at
  :none, and counts the processes running Luerl.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-0000000000aa",
    pipeline_id: "00000000-0000-0000-0000-0000000000bb",
    pipeline_name: "logging",
    step: 4,
    phase: :request_body
  }

  setup do
    previous_level = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous_level) end)
  end

  defp run(source, body, limits \\ []) do
    {:ok, opts} =
      ScriptStep.init(%{"direction" => "request", "language" => "lua", "source" => source})

    ScriptStep.run(body, opts, @context, limits)
  end

  test "an error is logged with tenant, pipeline, step and line, not the body" do
    log =
      capture_log(fn ->
        assert {:error, :script_error, "line 2: " <> _} =
                 run("local t = nil\nreturn t.x", ~s({"secret": "s3cr3t"}))
      end)

    assert log =~ "[warning]"
    assert log =~ ~s{Script step 4 of pipeline "logging" (00000000-0000-0000-0000-0000000000bb)}
    assert log =~ "tenant 00000000-0000-0000-0000-0000000000aa"
    assert log =~ "request_body"
    assert log =~ "line 2"
    refute log =~ "s3cr3t"
  end

  # The step's error keeps the script's text whole; the log line gets it
  # cut to 1024 bytes with its line breaks escaped, so it is one line.
  test "a failed script's own error text is logged as one short line" do
    source = ~s|error("boom\\n12:00:00.000 [warning] FORGED " .. string.rep("A", 8192), 0)|

    {result, log} = with_log(fn -> run(source, "{}") end)

    assert {:error, :script_error, message} = result
    assert message =~ "\n12:00:00.000 [warning] FORGED"
    assert byte_size(message) > 8192

    [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "the script failed"))
    assert line =~ "boom\\n12:00:00.000 [warning] FORGED"
    assert byte_size(line) < 1400
    refute log =~ ~r/^12:00:00.000 \[warning\] FORGED/m
  end

  test "a result that is not a string fails the step, logged without the body" do
    identity = %{
      tenant_id: @context.tenant_id,
      pipeline_id: @context.pipeline_id,
      pipeline_name: @context.pipeline_name
    }

    pipeline =
      Map.merge(
        # Its failures logged as errors (the default is debug).
        %{
          id: identity.pipeline_id,
          name: "logging",
          tenant_id: identity.tenant_id,
          failure_log_level: "error"
        },
        Runner.prepare(
          %{
            on_receive: [
              %{
                "plugin" => "script",
                "on_error" => "continue",
                "settings" => %{"source" => "return json.decode(req.body)"}
              }
            ]
          },
          identity
        )
      )

    body = ~s({"secret": "s3cr3t"})

    log =
      capture_log(fn ->
        result = Runner.run_body([pipeline], :request_body, body, "application/json")
        assert %{body: ^body, content_type: "application/json"} = result
        assert [[%{outcome: :failed, error: error}]] = result.outcomes

        assert error =~
                 "script must return a string (use json.encode(...) for JSON) or nil; got a table"
      end)

    assert log =~ "[error]"
    assert log =~ "got a table"
    refute log =~ "s3cr3t"
  end

  test "a timeout and a memory kill are logged" do
    log =
      capture_log(fn ->
        assert {:error, :timeout, _} =
                 run("while true do end", ~s({"secret": "s3cr3t"}), timeout_ms: 100)
      end)

    assert log =~ "ran past its 100 ms limit and was stopped"
    refute log =~ "s3cr3t"

    log =
      capture_log(fn ->
        assert {:error, :script_error, "the script went over its memory limit (Automatic, " <> _} =
                 run("local s = 'x' while true do s = s .. s end", "{}",
                   max_heap_words: 4 * 1024 * 1024,
                   timeout_ms: 30_000
                 )
      end)

    assert log =~ "went over its memory limit (32 MiB) and was stopped"
  end

  test "a script stops when the process that asked for it goes away" do
    before = luerl_processes()
    caller = spawn(fn -> run("while true do end", "{}", timeout_ms: 60_000) end)

    assert eventually(fn -> luerl_processes() -- before != [] end)
    Process.exit(caller, :kill)
    assert eventually(fn -> luerl_processes() -- before == [] end)
  end

  # Processes running Luerl code right now.
  defp luerl_processes do
    for pid <- Process.list(),
        {:current_stacktrace, stack} <- [Process.info(pid, :current_stacktrace)],
        Enum.any?(stack, fn {module, _f, _a, _loc} ->
          module |> Atom.to_string() |> String.starts_with?("luerl")
        end),
        do: pid
  end

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end
end
