defmodule AlterneraProxy.Plugins.ScriptStepsTest do
  @moduledoc """
  A script's `steps` (spec 056 S2, `contracts/step-outputs.md` "Lua",
  research R10): the current scope's step outputs, by step id, read only.
  `steps["id"].body` is the value kept (a string, or a table when the step
  left a JSON value), `.status`, `.headers[name]` and `.outputs[name]` the
  other outputs, and `steps[id]` is nil for a step that did not run.

  `Script.Reads` records each `steps.<id>.<output>` a script names, so the
  runner keeps only the outputs later steps read; a use it cannot follow
  makes the result `unknown`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Script.Reads

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  # The returned value goes to a variable (`kept` when the test reads none):
  # a Script with no target writes its own body.
  defp script(id, source, target \\ "kept") do
    %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => target}}]
      }
    }
  end

  defp run(flow) do
    pipeline =
      %{id: "p", name: "p", tenant_id: "t"}
      |> Map.merge(
        Runner.prepare(%{flow: flow ++ [%{"id" => "next", "plugin" => "continue"}]}, %{
          tenant_id: "t",
          pipeline_id: "p"
        })
      )

    {request, applied, _continue?} = Runner.cascade_step(pipeline, @request)
    {request, applied}
  end

  describe "the steps table" do
    test "a returned string, a returned table and named outputs" do
      {request, _applied} =
        run([
          script("text", ~s|return "plain"|),
          script("table", ~s|outputs.n = 2; return {a = {b = "c"}}|),
          script(
            "read",
            ~s|return steps.text.body .. "/" .. steps["table"].body.a.b .. "/" .. steps.table.outputs.n|,
            "got"
          )
        ])

      assert request.pipeline_vars["got"] == "plain/c/2"
    end

    test "a step that did not run is nil" do
      {request, _applied} =
        run([
          script(
            "read",
            ~s|return tostring(steps.ghost) .. "," .. tostring(steps["ghost"])|,
            "got"
          )
        ])

      assert request.pipeline_vars["got"] == "nil,nil"
    end

    test "a step's own entry is not there while it runs" do
      {request, _applied} = run([script("me", ~s|return tostring(steps.me)|, "got")])
      assert request.pipeline_vars["got"] == "nil"
    end

    test "writing to it raises an error, at the top and inside an entry" do
      for source <- [
            ~s|steps.text = {}; return "x"|,
            ~s|steps.text.body = "changed"; return "x"|
          ] do
        {_request, applied} =
          with_log(fn ->
            run([script("text", ~s|return "plain"|), script("write", source, "got")])
          end)
          |> elem(0)

        assert [%{id: "text", outcome: :applied}, %{id: "write", outcome: :failed} | _] =
                 applied.step_outcomes,
               source
      end
    end
  end

  describe "Reads" do
    test "records steps.<id>.<output> in both spellings" do
      assert %{fields: fields, unknown: false} =
               Reads.analyse(~s|return steps["item"].body .. steps.langs.status|)

      assert "steps.item.body" in fields
      assert "steps.langs.status" in fields
    end

    test "a key below an output is the output" do
      assert %{fields: fields, unknown: false} =
               Reads.analyse(~s|return steps.langs.headers["etag"] .. steps.langs.body.value[1]|)

      assert "steps.langs.headers" in fields
      assert "steps.langs.body" in fields
    end

    test "a script that does not name steps records none" do
      assert %{fields: fields} = Reads.analyse(~s|return vars.x|)
      refute Enum.any?(fields, &String.starts_with?(&1, "steps"))
    end

    test "steps reached by a computed id, or passed on whole, is steps_unknown, not unknown" do
      for source <- [
            ~s|local k = "langs"; return steps[k].body|,
            ~s|local s = steps; return s.langs.body|,
            ~s|return tostring(steps)|
          ] do
        assert %{steps_unknown: true, unknown: false} = Reads.analyse(source), source
      end

      # The indirect names may reach steps too.
      assert %{steps_unknown: true, unknown: true} = Reads.analyse(~s|return _G.steps.x.body|)
    end

    test "reading steps does not make the script read a body" do
      reads = Reads.analyse(~s|return steps.langs.body|)
      refute Reads.reads_body?(reads, "req")
      refute Reads.reads_body?(reads, "res")
    end
  end
end
