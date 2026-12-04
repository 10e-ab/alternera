defmodule Alternera.Assistant.FakeAgentTest do
  use ExUnit.Case, async: true

  alias Alternera.FakeAgent

  defp run(fixture, args, opts \\ []) do
    stdin = Path.join(System.tmp_dir!(), "fake_agent_stdin_#{System.unique_integer([:positive])}")
    File.write!(stdin, ~s({"type":"user","message":{"role":"user","content":"hi"}}\n))
    on_exit(fn -> File.rm(stdin) end)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", ~s(exec "$0" "$@" < "#{stdin}" 2>/dev/null), FakeAgent.path() | args],
        env: FakeAgent.fixture_env(fixture, Keyword.put_new(opts, :delay_ms, 0))
      ])

    collect(port, "")
  end

  defp collect(port, acc) do
    receive do
      {^port, {:data, data}} -> collect(port, acc <> data)
      {^port, {:exit_status, status}} -> {String.split(acc, "\n", trim: true), status}
    after
      10_000 -> flunk("fake agent did not exit")
    end
  end

  test "--version answers like the real CLI" do
    {lines, 0} = run("simple_text", ["--version"])
    assert lines == ["fake-agent 0.0.1"]
  end

  test "simple_text replays every line and ends with the result, under the given session id" do
    {lines, 0} =
      run("simple_text", ["-p", "--session-id", "11111111-2222-4333-8444-555555555555"])

    assert length(lines) == length(FakeAgent.fixture_lines("simple_text"))
    result = lines |> List.last() |> Jason.decode!()
    assert result["type"] == "result"
    assert result["session_id"] == "11111111-2222-4333-8444-555555555555"
  end

  # The tests replay through the VM's server (`FakeAgent.Server`); the
  # escript is what runs without it, and must replay the same.
  test "the escript replays the same lines as the server" do
    args = ["-p", "--session-id", "11111111-2222-4333-8444-555555555555"]
    {served, 0} = run("simple_text", args)
    {escript, 0} = run("simple_text", args, replay: :escript)

    assert escript == served
  end

  test "the escript keeps the fixture's stderr out of stdout and its exit status" do
    assert {[line], 1} = run("unknown_session", ["-p", "--resume", "gone"], replay: :escript)
    assert %{"type" => "result", "is_error" => true} = Jason.decode!(line)
  end

  test "unknown_session exits non-zero" do
    {[line], 1} = run("unknown_session", ["-p", "--resume", "gone"])
    assert %{"type" => "result", "is_error" => true} = Jason.decode!(line)
  end

  test "no_result_exit_1 has no result line" do
    {lines, 1} = run("no_result_exit_1", ["-p", "--session-id", "x"])
    refute Enum.any?(lines, &(Jason.decode!(&1)["type"] == "result"))
  end

  test "records its argv and stdin when asked" do
    log = Path.join(System.tmp_dir!(), "fake_agent_argv_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(log) end)

    {_lines, 0} = run("simple_text", ["-p", "--tools", ""], argv_log: log)

    assert File.read!(log) =~ ~s(-p\n--tools\n\nSTDIN {"type":"user")
  end
end
