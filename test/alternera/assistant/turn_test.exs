defmodule Alternera.Assistant.TurnTest do
  # async: false — spawns OS processes and signals them; a parallel run makes the stop timings flaky.
  use ExUnit.Case, async: false

  alias Alternera.Assistant.Agent.Claude
  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.ToolScope
  alias Alternera.Assistant.Turn
  alias Alternera.FakeAgent

  setup do
    dir = Path.join(System.tmp_dir!(), "assistant_turn_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp input(dir, overrides \\ %{}) do
    Map.merge(
      %{
        executable: FakeAgent.path(),
        session_id: "11111111-2222-4333-8444-555555555555",
        resume?: false,
        mcp_url: "http://127.0.0.1:1/mcp",
        key: "alternera_test_key",
        message: "hello",
        cwd: dir,
        stdin_path: Path.join(dir, "stdin.json"),
        stderr_path: Path.join(dir, "logs/conversation.stderr.log")
      },
      overrides
    )
  end

  defp start_turn(dir, fixture, opts \\ []) do
    {fake_opts, turn_opts} =
      Keyword.split(opts, [
        :sleep_before_result,
        :sleep_at_end,
        :argv_log,
        :input,
        :delay_ms,
        :int_no_result
      ])

    spec = Claude.spec(input(dir, Keyword.get(fake_opts, :input, %{})))

    spec = %{
      spec
      | env: spec.env ++ FakeAgent.fixture_env(fixture, Keyword.put_new(fake_opts, :delay_ms, 0))
    }

    {:ok, turn} = Turn.start(self(), spec, Keyword.put_new(turn_opts, :batch_ms, 20))
    turn
  end

  defp collect(turn, acc \\ []) do
    receive do
      {:turn_event, ^turn, event} -> collect(turn, [event | acc])
      {:turn_done, ^turn, info} -> {Enum.reverse(acc), {:done, info}}
      {:turn_error, ^turn, reason} -> {Enum.reverse(acc), {:error, reason}}
    after
      15_000 -> flunk("turn did not finish; got #{inspect(Enum.reverse(acc))}")
    end
  end

  test "simple_text: init, batched text, the assistant message, the result, then done", %{
    dir: dir
  } do
    turn = start_turn(dir, "simple_text")
    ref = Process.monitor(turn)
    {events, {:done, info}} = collect(turn)

    assert [{:init, %{session_id: "11111111-2222-4333-8444-555555555555"}} | _] = events
    texts = for {:text, chunk} <- events, do: chunk
    assert texts != []
    assert {:assistant, %{text: text}} = Enum.find(events, &match?({:assistant, _}, &1))
    assert Enum.join(texts) == text
    assert {:result, %{subtype: "success"}} = List.last(events)

    assert info.exit_status == 0
    refute info.stopped?
    assert_receive {:DOWN, ^ref, :process, ^turn, :normal}
    refute File.exists?(Path.join(dir, "stdin.json"))
  end

  # A subagent left working in the background: the agent's first result
  # line is not its last, and ending it 10 s after that line killed the
  # subagent. The quiet stretch (400 ms) is past the exit wait (200 ms).
  test "a background task keeps the turn alive past a result line; its end is an event", %{
    dir: dir
  } do
    turn = start_turn(dir, "background_task", exit_wait_ms: 200)
    {events, {:done, info}} = collect(turn)

    assert {:task_started,
            %{task_id: "task-1", backgrounded?: true, description: "Fix the checker"}} =
             Enum.find(events, &match?({:task_started, _}, &1))

    assert {:task_ended, %{task_id: "task-1", status: "failed", summary: summary}} =
             Enum.find(events, &match?({:task_ended, _}, &1))

    assert summary =~ "Two tests failed"

    assert {:assistant, %{text: "It failed: two tests."}} =
             Enum.find(events, &match?({:assistant, %{text: "It failed" <> _}}, &1))

    assert info.exit_status == 0
    assert info.result.num_turns == 3
  end

  # A resumed session first answers a task's notification left from before
  # (the CLI's own "No response requested.", model <synthetic>), then the
  # user's message after a model call that writes nothing for a while: the
  # notification's result line ended the turn, and the user's answer with it.
  test "the CLI's answer to a task notification is skipped, and the user's answer kept", %{
    dir: dir
  } do
    turn = start_turn(dir, "notification_then_message", exit_wait_ms: 200)
    {events, {:done, info}} = collect(turn)

    refute Enum.any?(events, &match?({:assistant, %{text: "No response requested."}}, &1))
    assert Enum.any?(events, &match?({:assistant, %{text: "Here is the real answer."}}, &1))
    assert info.exit_status == 0
    assert info.result.num_turns == 1
    assert info.result.text == "Here is the real answer."
  end

  # A leftover child holds stdout open: with no task running and nothing
  # written, the agent is still ended once the wait after its result is over.
  test "an agent that does not exit after its result is ended", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_at_end: 5, exit_wait_ms: 100, grace_ms: 200)
    started = System.monotonic_time(:millisecond)
    {_events, {:done, info}} = collect(turn)

    assert info.result.subtype == "success"
    assert info.exit_status != 0
    assert System.monotonic_time(:millisecond) - started < 4_000
  end

  # The same notification closed by a bare result line (no synthetic text,
  # nothing queued, 0 agent turns): the user's queued message after it was
  # lost when the model thought longer than the exit wait.
  test "a result with no agent turns does not end the turn", %{dir: dir} do
    turn = start_turn(dir, "bare_notification_result", exit_wait_ms: 200)
    {events, {:done, info}} = collect(turn)

    assert Enum.any?(events, &match?({:assistant, %{text: "Here is the real answer."}}, &1))
    assert info.exit_status == 0
    assert info.result.num_turns == 1
  end

  # A 0-turn result is not the end while the agent runs on, but it is still
  # the turn's result when the agent exits after it: a session the agent no
  # longer has is known from it alone, with nothing on stderr.
  test "an unknown session known from a 0-turn result alone", %{dir: dir} do
    turn = start_turn(dir, "unknown_session_quiet", input: %{resume?: true})
    assert {_events, {:error, :unknown_session}} = collect(turn)
  end

  # A background task reports only when it ends: the silence while it works
  # (400 ms) is past the ceiling (300 ms, well above the fake agent's
  # start-up), and the turn goes on.
  test "silence does not count against the ceiling while a background task runs", %{dir: dir} do
    turn = start_turn(dir, "background_task", exit_wait_ms: 200, ceiling_ms: 300)
    assert {_events, {:done, info}} = collect(turn)
    assert info.result.num_turns == 3
  end

  # A foreground task ends with its tool call, maybe without a notification:
  # it does not hold the exit wait after the agent's last result.
  test "a foreground task does not keep a hung agent alive", %{dir: dir} do
    turn = start_turn(dir, "foreground_task", sleep_at_end: 5, exit_wait_ms: 100, grace_ms: 200)
    started = System.monotonic_time(:millisecond)
    assert {_events, {:done, info}} = collect(turn)
    assert info.exit_status != 0
    assert System.monotonic_time(:millisecond) - started < 4_000
  end

  test "text is never sent after the event that follows it", %{dir: dir} do
    {events, _} = collect(start_turn(dir, "simple_text", batch_ms: 10_000))

    # With a batch window longer than the turn, the text still arrives,
    # flushed ahead of the assistant line.
    index_text = Enum.find_index(events, &match?({:text, _}, &1))
    index_assistant = Enum.find_index(events, &match?({:assistant, _}, &1))
    assert index_text < index_assistant
  end

  test "mcp_failed ends the turn with an error and kills the agent", %{dir: dir} do
    {_events, outcome} = collect(start_turn(dir, "mcp_failed", sleep_before_result: 30))
    assert outcome == {:error, {:mcp_failed, "alternera", "failed"}}
  end

  test "an agent that runs in a mode that does not ask is stopped at once", %{dir: dir} do
    {events, outcome} = collect(start_turn(dir, "auto_mode", sleep_before_result: 30))

    assert outcome == {:error, {:permission_mode, "auto"}}
    refute Enum.any?(events, &match?({:result, _}, &1))
  end

  test "an agent in the mode the conversation picked runs on", %{dir: dir} do
    turn = start_turn(dir, "auto_mode", input: %{permission_mode: "auto"})

    assert {events, {:done, _info}} = collect(turn)
    assert Enum.any?(events, &match?({:result, _}, &1))
  end

  test "an agent in another mode than the one picked is stopped", %{dir: dir} do
    turn =
      start_turn(dir, "auto_mode",
        input: %{permission_mode: "acceptEdits"},
        sleep_before_result: 30
      )

    assert {_events, {:error, {:permission_mode, "auto"}}} = collect(turn)
  end

  test "no result line: the exit status and the stderr tail", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "logs"))
    File.write!(Path.join(dir, "logs/conversation.stderr.log"), "an earlier turn's line\n")

    {_events, {:error, {:no_result, 1, tail}}} = collect(start_turn(dir, "no_result_exit_1"))

    assert tail =~ "stopped unexpectedly"
    refute tail =~ "an earlier turn"
  end

  test "an unknown session", %{dir: dir} do
    turn = start_turn(dir, "unknown_session", input: %{resume?: true})
    assert {_events, {:error, :unknown_session}} = collect(turn)
  end

  test "stop: SIGINT, the agent writes a stopped result and the turn is done", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_before_result: 30)
    assert_receive {:turn_event, ^turn, {:assistant, _}}, 5_000

    started = System.monotonic_time(:millisecond)
    Turn.stop(turn)
    {_events, {:done, info}} = collect(turn)

    assert info.stopped?
    assert info.result.terminal_reason == "aborted_streaming"
    assert System.monotonic_time(:millisecond) - started < 6_000
  end

  # A Stop while the agent is still starting: it exits 130 with no result
  # line. That is the user's Stop, not a failure with an exit status.
  test "stop before the agent wrote a result is a stopped turn, not a failure", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_before_result: 30, int_no_result: true)
    assert_receive {:turn_event, ^turn, {:assistant, _}}, 5_000

    Turn.stop(turn)
    {_events, {:done, info}} = collect(turn)

    assert info.stopped?
    assert info.exit_status == 130
    assert %{is_error: false, num_turns: 0, terminal_reason: "aborted_streaming"} = info.result
  end

  # The ceiling is silence, not age: an agent that keeps writing (a long
  # subagent in the foreground, a test run) is not cut off mid-work.
  test "an agent that keeps writing runs past the ceiling", %{dir: dir} do
    # Ten stream lines 50 ms apart run 500 ms, past the 400 ms ceiling,
    # while each gap stays an eighth of it, the ratio that held on a busy
    # CI runner (which once stretched a 60 ms gap past 300 ms).
    turn = start_turn(dir, "simple_text", delay_ms: 50, ceiling_ms: 400)
    assert {_events, {:done, info}} = collect(turn)
    refute info.stopped?
  end

  # ...up to the turn's hard limit, which stops even a busy agent.
  test "the hard limit stops an agent that keeps writing", %{dir: dir} do
    # The limit is checked when the ceiling's timer fires (150 ms): ten
    # lines 30 ms apart are still being written then, past the 100 ms limit.
    turn = start_turn(dir, "simple_text", delay_ms: 30, ceiling_ms: 150, max_ms: 100)
    assert {_events, {:error, :ceiling}} = collect(turn)
  end

  test "the ceiling stops a turn that runs too long", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_before_result: 30, ceiling_ms: 150)
    assert {_events, {:error, :ceiling}} = collect(turn)
  end

  # A `cd` into a folder that is not there would make the port program
  # exit and the VM with it: the turn fails before opening the port.
  test "a working folder that is gone fails the turn, and the VM stays up", %{dir: dir} do
    gone = Path.join(dir, "gone")

    {_events, {:error, reason}} =
      ExUnit.CaptureLog.with_log(fn ->
        collect(start_turn(dir, "simple_text", input: %{cwd: gone}))
      end)
      |> elem(0)

    assert reason == {:spawn_failed, {:no_working_dir, gone}}
  end

  test "the owner going away kills the agent", %{dir: dir} do
    test = self()

    owner =
      spawn(fn ->
        spec = Claude.spec(input(dir))

        spec = %{
          spec
          | env: spec.env ++ FakeAgent.fixture_env("simple_text", sleep_before_result: 30)
        }

        {:ok, turn} = Turn.start(self(), spec)
        send(test, {:turn, turn})

        # The agent is up once it has written its first line.
        receive do
          {:turn_event, ^turn, {:init, _}} -> send(test, :agent_running)
        end

        Process.sleep(:infinity)
      end)

    assert_receive {:turn, turn}, 5_000
    ref = Process.monitor(turn)
    assert_receive :agent_running, 5_000
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^turn, :normal}, 5_000
  end

  describe "Agent.Claude" do
    test "first turn: --session-id, no folder → no built-in tools", %{dir: dir} do
      argv = Claude.argv(input(dir))

      assert ["--session-id", "11111111-2222-4333-8444-555555555555"] ==
               Enum.slice(argv, Enum.find_index(argv, &(&1 == "--session-id")), 2)

      refute "--resume" in argv
      assert ["--tools", ""] == Enum.slice(argv, Enum.find_index(argv, &(&1 == "--tools")), 2)
      assert "manual" == Enum.at(argv, Enum.find_index(argv, &(&1 == "--permission-mode")) + 1)
      allowed = Enum.at(argv, Enum.find_index(argv, &(&1 == "--allowedTools")) + 1)
      tools = String.split(allowed, ",")
      assert "mcp__alternera__assistant_permission" in tools
      assert "mcp__alternera__list_pipelines" in tools
      # These ask through the card, so the CLI must not have them pre-allowed.
      refute "mcp__alternera__delete_pipeline" in tools
      refute "mcp__alternera__update_tenant_basic" in tools
      refute "mcp__alternera" in tools
      assert "mcp__alternera__assistant_permission" in argv
    end

    test "a picked mode reaches the CLI; one that is not offered runs as the default", %{
      dir: dir
    } do
      mode = fn picked ->
        argv = Claude.argv(input(dir, %{permission_mode: picked}))
        Enum.at(argv, Enum.find_index(argv, &(&1 == "--permission-mode")) + 1)
      end

      for {value, _label} <- Claude.modes(), do: assert(mode.(value) == value)
      assert mode.(nil) == "manual"
      assert mode.("bypassPermissions") == "manual"
    end

    # `auto` runs a tool that is merely left out of --allowedTools without
    # asking; only an `ask` rule keeps the card there.
    test "every tool that needs a card is an ask rule, in every mode", %{dir: dir} do
      for {mode, _label} <- Claude.modes() do
        argv = Claude.argv(input(dir, %{permission_mode: mode}))
        settings = Enum.at(argv, Enum.find_index(argv, &(&1 == "--settings")) + 1)
        %{"permissions" => %{"ask" => ask}} = Jason.decode!(settings)

        assert Enum.sort(ask) ==
                 Enum.sort(Enum.map(ToolScope.needs_card(), &"mcp__alternera__#{&1}"))
      end
    end

    test "later turns resume; a folder brings the built-in tools and the extra folders", %{
      dir: dir
    } do
      argv =
        Claude.argv(
          input(dir, %{
            resume?: true,
            working_dir: dir,
            extra_dirs: ["/a", "/b"],
            system_prompt: "ctx"
          })
        )

      refute "--session-id" in argv
      assert "--resume" in argv

      assert ["--tools", "default", "--add-dir", "/a", "--add-dir", "/b"] =
               Enum.slice(argv, Enum.find_index(argv, &(&1 == "--tools")), 6)

      assert ["--append-system-prompt", "ctx"] == Enum.take(argv, -2)
    end

    test "the key is passed in a file only the proxy's user can read, never in the argv", %{
      dir: dir
    } do
      input = input(dir, %{key: "alternera_secret_key"})
      argv = Claude.argv(input)

      refute Enum.any?(argv, &String.contains?(&1, "alternera_secret_key"))
      path = Enum.at(argv, Enum.find_index(argv, &(&1 == "--mcp-config")) + 1)
      assert path == Claude.mcp_config_path(input)

      log = Path.join(dir, "argv.log")
      hold = FakeAgent.hold()

      spec = Claude.spec(input)

      spec = %{
        spec
        | env:
            spec.env ++
              FakeAgent.fixture_env("simple_text",
                delay_ms: 0,
                hold: hold,
                argv_log: log
              )
      }

      {:ok, turn} = Turn.start(self(), spec, batch_ms: 20)

      # While the turn runs: the file exists, mode 0600, holding the key.
      assert_receive {:turn_event, ^turn, {:init, _}}, 5_000
      assert %{mode: mode} = File.stat!(path)
      assert Bitwise.band(mode, 0o777) == 0o600
      assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
      assert File.read!(path) =~ "alternera_secret_key"

      FakeAgent.release(hold)
      {_events, {:done, _}} = collect(turn)
      ref = Process.monitor(turn)
      assert_receive {:DOWN, ^ref, :process, ^turn, _}, 5_000
      refute File.exists?(path)
      refute File.read!(log) =~ "alternera_secret_key"
    end

    test "the MCP config names our server with the key and a long timeout" do
      config = Jason.decode!(Claude.mcp_config("http://127.0.0.1:4000/mcp", "alternera_k"))

      assert %{
               "type" => "http",
               "url" => "http://127.0.0.1:4000/mcp",
               "headers" => %{"Authorization" => "Bearer alternera_k"},
               "timeout" => timeout
             } = config["mcpServers"]["alternera"]

      assert timeout > 600_000
    end

    test "the environment keeps only the allowlist", %{dir: dir} do
      env =
        Claude.env(input(dir), %{
          "PATH" => "/bin",
          "HOME" => "/home/x",
          "LC_ALL" => "C",
          "ANTHROPIC_API_KEY" => "sk",
          "ANTHROPIC_AUTH_TOKEN" => "t",
          "CLAUDE_CODE_OAUTH_TOKEN" => "o",
          "SECRET_KEY_BASE" => "s",
          "RELEASE_COOKIE" => "c"
        })
        |> Map.new()

      for name <-
            ~w(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN SECRET_KEY_BASE RELEASE_COOKIE) do
        assert env[String.to_charlist(name)] == false, "#{name} must be unset"
      end

      for name <- ~w(PATH HOME LC_ALL), do: refute(Map.has_key?(env, String.to_charlist(name)))
      assert env[~c"TERM"] == ~c"dumb"

      assert env[~c"ASSISTANT_STDERR"] ==
               String.to_charlist(Path.join(dir, "logs/conversation.stderr.log"))
    end

    test "the stdin line carries the message as stream-json" do
      assert %{"type" => "user", "message" => %{"role" => "user", "content" => "hi \"there\""}} =
               Jason.decode!(Claude.stdin_line(~s(hi "there")))
    end

    test "the stdin line carries images and PDFs as blocks before the text" do
      {:ok, image} = Attachments.from_upload(<<0xFF, 0xD8, 0xFF, 0xE0>>, "a.jpg")

      assert %{"message" => %{"content" => [block, %{"type" => "text", "text" => "look"}]}} =
               Jason.decode!(Claude.stdin_line("look", [image]))

      assert %{"type" => "image", "source" => %{"media_type" => "image/jpeg"}} = block
    end

    test "the spawned agent gets the argv and the stdin line", %{dir: dir} do
      log = Path.join(dir, "argv.log")
      {_events, {:done, _}} = collect(start_turn(dir, "simple_text", argv_log: log))

      logged = File.read!(log)
      assert logged =~ "--input-format\nstream-json\n"
      assert logged =~ ~s(STDIN {"message":{"content":"hello","role":"user"},"type":"user"})
    end
  end
end
