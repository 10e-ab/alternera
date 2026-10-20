defmodule ReactiveProxy.Plugins.ScriptFailTest do
  @moduledoc """
  `fail(type, message, status)` in a script: it ends the script and fails
  the step with that error, as a Fail step does (`Plugins.Fail`), so a
  try's catch or On error matches it by its own type and can answer with
  its status, apart from `script_error`, which stays a fault in the
  script. Defaults, the rules on its arguments and `pcall` follow.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Plugins.Script

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "script",
    step: 2,
    phase: :response_body,
    content_type: "application/json"
  }

  @request %{headers: %{"x-dependency" => "down"}, query_string: "", url: "http://h/health"}

  defp run(source) do
    {:ok, opts} =
      Script.init(%{"direction" => "response", "language" => "lua", "source" => source})

    Script.run("{}", opts, @context, [])
  end

  describe "the step's error" do
    test "fail(type, message, status) fails the step with that type, message and status" do
      assert {:error, "dependency_down", "Google API is down", 503} =
               run(~s|fail("dependency_down", "Google API is down", 503)|)
    end

    test "without a status the error has none" do
      assert {:error, "dependency_down", "Google API is down"} =
               run(~s|fail("dependency_down", "Google API is down")|)
    end

    test "nil type and message take the Fail step's defaults" do
      assert {:error, "failed", "failed on purpose"} = run("fail()")
      assert {:error, "failed", "failed on purpose", 418} = run("fail(nil, nil, 418)")
    end

    test "the script stops where it fails" do
      assert {:error, "stopped", "here"} = run(~s|fail("stopped", "here") return "not reached"|)
    end

    test "a status Lua holds as a float with no fraction is taken" do
      assert {:error, "x", "y", 503} = run(~s|fail("x", "y", 503.0)|)
    end
  end

  describe "arguments it cannot take are a fault in the script" do
    test "a type that is not a slug" do
      assert {:error, :script_error, message} = run(~s|fail("Dependency Down")|)
      assert message =~ "fail: the type"
    end

    test "a type or message that is not text" do
      assert {:error, :script_error, message} = run("fail(42)")
      assert message =~ "fail: the type must be text"

      assert {:error, :script_error, message} = run(~s|fail("x", {})|)
      assert message =~ "fail: the message must be text"
    end

    test "a message over 2000 bytes" do
      assert {:error, :script_error, message} = run(~s|fail("x", string.rep("a", 2001))|)
      assert message =~ "fail: the message is over 2000 bytes"
    end

    test "a status outside 100..599" do
      for status <- ["99", "600", "503.5", ~s|"503"|] do
        assert {:error, :script_error, message} = run(~s|fail("x", "y", #{status})|)
        assert message =~ "fail: the status"
      end
    end
  end

  describe "in a pipeline" do
    defp pipeline(source) do
      Map.merge(
        %{id: "p", name: "health", tenant_id: nil},
        Runner.prepare(%{
          on_receive: [
            %{
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => source,
                "target" => %{"in" => "vars", "name" => "seen"}
              }
            }
          ]
        })
      )
    end

    test "the walk ends with the script's error, its type and status for On error" do
      p =
        pipeline(
          ~s|if req.headers["x-dependency"] == "down" then fail("dependency_down", "a dependency is down", 503) end return "up"|
        )

      capture_log(fn ->
        result = Runner.run_request(p, @request)
        assert result.status == :error
        assert result.error.type == "dependency_down"
        assert result.error.message == "a dependency is down"
        assert result.error.status == 503
      end)
    end

    test "pcall catches it, as it catches any error in the script" do
      p =
        pipeline(
          ~s|local ok = pcall(fail, "dependency_down") if ok then return "no" end return "caught"|
        )

      assert Runner.run_request(p, @request).message.pipeline_vars == %{"seen" => "caught"}
    end
  end
end
