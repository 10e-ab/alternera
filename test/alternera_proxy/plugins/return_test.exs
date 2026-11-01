defmodule AlterneraProxy.Plugins.ReturnTest do
  @moduledoc """
  The Return step (spec 056 S4, `contracts/call-inputs-return.md` cases 4
  and 10): settings `from` (a location) or `value` (a template), one of
  the two; in a called pipeline it names the result and ends the callee's
  flow; in a pipeline that is not called it ends the flow's current side,
  as falling off its end does.

  The callee comes from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Runner

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp return_plugin do
    assert {:ok, plugin} = PluginRegistry.fetch("return")
    plugin
  end

  defp init(settings), do: return_plugin().init(settings)

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp pipeline(tenant, id, sections) do
    %{id: id, name: id, tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: id}))
  end

  defp set(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp return_value(template),
    do: %{"id" => "return", "plugin" => "return", "settings" => %{"value" => template}}

  describe "settings" do
    test "the plugin is shipped, with id return" do
      assert return_plugin().__plugin__().id == "return"
    end

    test "from a location" do
      assert {:ok, _opts} = init(%{"from" => %{"in" => "steps", "id" => "s", "output" => "body"}})
      assert {:ok, _opts} = init(%{"from" => %{"in" => "vars", "name" => "part"}})
    end

    test "or a value template" do
      assert {:ok, _opts} = init(%{"value" => "${input.id}"})
    end

    test "one of the two, not both and not neither" do
      assert {:error, [_ | _]} = init(%{})

      assert {:error, [_ | _]} =
               init(%{"value" => "x", "from" => %{"in" => "vars", "name" => "part"}})
    end

    test "an unknown setting or a bad location is refused" do
      assert {:error, [_ | _]} = init(%{"value" => "x", "status" => 200})
      assert {:error, [_ | _]} = init(%{"from" => %{"in" => "nowhere"}})
      assert {:error, [_ | _]} = init(%{"value" => 12})
    end
  end

  describe "case 4: in a called pipeline" do
    test "the Return value is the Call step's body; the steps after it do not run", %{
      tenant: t
    } do
      cache(t, [
        %{
          id: "part",
          name: "part",
          tenant_id: t,
          before: [],
          implementation: [return_value("the part"), set("after", "X-After", "ran")],
          after: [],
          on_error: []
        }
      ])

      read = %{
        "id" => "read",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "steps", "id" => "get", "output" => "body"},
          "target" => %{"in" => "request_headers", "name" => "X-Got"}
        }
      }

      call = %{
        "id" => "get",
        "plugin" => "call",
        "settings" => %{"pipeline_id" => "part", "inputs" => [], "targets" => []}
      }

      result = Runner.run_request(pipeline(t, "caller", %{before: [call, read]}), @request)

      assert result.message.headers["X-Got"] == "the part"
      assert result.message.headers["X-After"] == nil
    end
  end

  describe "case 10: in a pipeline that is not called" do
    test "Return in Before ends Before; the pivot still forwards", %{tenant: t} do
      p =
        pipeline(t, "top", %{
          before: [
            set("first", "X-First", "1"),
            return_value("ignored"),
            set("then", "X-Then", "1")
          ],
          implementation: [%{"id" => "next", "plugin" => "continue"}]
        })

      result = Runner.run_request(p, @request)

      assert result.status == :cont
      assert result.message.headers["X-First"] == "1"
      assert result.message.headers["X-Then"] == nil
    end

    # D8: in a pivotless Implementation Return only stops the walk; the
    # response is what the steps before it wrote.
    test "Return in a pivotless Implementation: the response is what was written", %{tenant: t} do
      p =
        pipeline(t, "top", %{
          implementation: [
            produce("made", "made"),
            return_value("ignored"),
            produce("later", "later")
          ]
        })

      {request, _applied} = cascade(p)

      assert %{status: :respond, answer: %{status: 200, body: "made"}} = request.pipeline_result
    end

    test "Return first in a pivotless Implementation: no_response", %{tenant: t} do
      p =
        pipeline(t, "top", %{implementation: [return_value("ignored"), produce("later", "later")]})

      {{request, _applied}, _log} = ExUnit.CaptureLog.with_log(fn -> cascade(p) end)

      assert %{status: :error, error: %{type: "no_response"}} = request.pipeline_result
    end
  end

  # One pipeline's request side and the end of the cascade, as the door
  # runs them: the response being made travels in the request.
  defp cascade(pipeline) do
    {request, applied, _continue?} = Runner.cascade_step(pipeline, @request)
    Runner.finish_cascade(request, [applied])
  end

  # A Script with no target: in an Implementation of own steps it writes
  # the response it makes.
  defp produce(id, value),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => ~s|return "#{value}"|}
    }
end
