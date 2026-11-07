defmodule AlterneraProxy.Pipelines.RunnerPrepareSectionsTest do
  @moduledoc """
  One side's sections run as one list, so a step of the Implementation
  that reads what a Before body step wrote is placed in the body phase,
  after it, as a step of the same section would be.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner

  defp script(id, source) do
    %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [
          %{"output" => "outputs", "key" => "b", "to" => %{"in" => "vars", "name" => "b"}}
        ]
      }
    }
  end

  defp respond(body),
    do: %{
      "id" => "respond",
      "plugin" => "respond",
      "settings" => %{"status" => "200", "body" => body}
    }

  defp needs(steps), do: Map.new(steps, &{&1.id, &1.needs})

  test "a Respond of the Implementation waits for the Before body step it reads" do
    for body <- ["${var.b}", "${steps.peek.outputs.b}"] do
      prepared =
        Runner.prepare(%{
          "before" => [script("peek", "outputs.b = req.body")],
          "implementation" => [respond(body)]
        })

      assert %{"peek" => [:request_body], "respond" => [:request_body]} =
               needs(prepared.flow.request)

      assert %{"respond" => [:request_body]} = needs(prepared.flow.call.request)
    end
  end

  test "a Respond that reads a variable written on the head stays on the head" do
    prepared =
      Runner.prepare(%{
        "before" => [script("peek", "outputs.b = 'k'")],
        "implementation" => [respond("${var.b}")]
      })

    assert %{"peek" => [:request], "respond" => [:request]} = needs(prepared.flow.request)
  end
end
