defmodule AlterneraProxy.Pipelines.ForEachInlineTest do
  @moduledoc """
  A For each that holds its own steps: an anonymous pipeline stored in the
  step. It sees only its inputs, runs as a called pipeline does, and saves,
  exports and walks with the pipeline around it.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "type" => "continue"}
  @list %{"in" => "vars", "name" => "list"}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp input(name), do: %{"in" => "input", "name" => name}

  defp write_var(id, source, name),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{"source" => source, "target" => %{"in" => "vars", "name" => name}}
    }

  defp returns(value \\ "${input.item}"),
    do: %{"id" => "done", "plugin" => "return", "settings" => %{"value" => value}}

  defp loop(steps, extra \\ %{}),
    do: %{
      "id" => "loop",
      "type" => "for_each",
      "steps" => steps,
      "settings" =>
        Map.merge(
          %{
            "each" => @list,
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
          },
          extra
        )
    }

  defp save(t, step) do
    Validation.validate(
      %{
        name: "example · loop",
        host_pattern: "api.example.com",
        before: [
          write_var("list", input("seed"), "list"),
          write_var("own", input("seed"), "own"),
          step
        ],
        implementation: [@continue]
      },
      tenant_id: t
    )
  end

  defp messages(result), do: Enum.map(result.errors, & &1.message)

  test "an inline loop saves, with ids on its steps", %{tenant_id: t} do
    result = save(t, loop([returns()]))

    assert messages(result) == []
    assert [_, _, %{"steps" => [%{"id" => "done"}]}] = result.before
  end

  test "a Return inside is the loop's, not a Return of the pipeline", %{tenant_id: t} do
    result = save(t, loop([returns()]))

    refute Enum.any?(result.warnings, &(&1 =~ "Return ends"))
  end

  test "Node walks into it and without_inline leaves it out" do
    nodes = [loop([returns()])]

    assert ["loop", "done"] = Node.ids(nodes)
    assert ["loop"] = nodes |> Node.without_inline() |> Node.ids()
    assert [{_, "before/0"}, {_, "before/0/each/0"}] = Node.flatten(nodes, "before")
  end

  test "it needs a step, and one or the other", %{tenant_id: t} do
    assert [message] = t |> save(loop([])) |> messages()
    assert message =~ "needs at least one step"

    id = Ecto.UUID.generate()

    assert t |> save(loop([returns()], %{"pipeline_id" => id})) |> messages() |> hd() =~
             "not both"
  end

  test "a loop with neither steps nor a pipeline is refused, as is the old plugin form", %{
    tenant_id: t
  } do
    step = Map.delete(loop([]), "steps")

    assert t |> save(step) |> messages() |> Enum.any?(&(&1 =~ "or holds steps"))

    old = step |> Map.delete("type") |> Map.put("plugin", "for_each")

    assert t |> save(old) |> messages() |> Enum.any?(&(&1 =~ "for_each is not a plugin"))
  end

  test "a pivot stands nowhere inside", %{tenant_id: t} do
    assert t |> save(loop([Map.put(@continue, "id", "inner")])) |> messages() |> hd() =~
             "stands only in Implementation"
  end

  describe "only inputs reach it" do
    test "a variable of the pipeline is refused, naming the way in", %{tenant_id: t} do
      assert [message] = t |> save(loop([returns("${var.own}")])) |> messages()
      assert message =~ "pass it to the loop as an input"
    end

    test "a variable passed as an input is read as one", %{tenant_id: t} do
      inputs = [%{"name" => "own", "from" => %{"in" => "vars", "name" => "own"}}]

      assert [] = t |> save(loop([returns("${input.own}")], %{"inputs" => inputs})) |> messages()
    end

    test "a variable it writes itself is read", %{tenant_id: t} do
      steps = [write_var("keep", input("item"), "kept"), returns("${var.kept}")]

      assert [] = t |> save(loop(steps)) |> messages()
    end

    test "a variable written inside does not satisfy a read outside", %{tenant_id: t} do
      outside = %{
        "id" => "after-loop",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "vars", "name" => "kept"},
          "target" => %{"in" => "vars", "name" => "copy"}
        }
      }

      result =
        Validation.validate(
          %{
            name: "example · leak",
            host_pattern: "api.example.com",
            before: [
              write_var("list", input("seed"), "list"),
              loop([write_var("keep", input("item"), "kept"), returns()]),
              outside
            ],
            implementation: [@continue]
          },
          tenant_id: t
        )

      assert result |> messages() |> Enum.any?(&(&1 =~ "reads variable kept"))
    end

    test "an input it is not passed is refused", %{tenant_id: t} do
      assert [message] = t |> save(loop([returns("${input.nope}")])) |> messages()
      assert message =~ "reads input nope"
    end

    test "a step of the pipeline is out of reach", %{tenant_id: t} do
      assert [message] = t |> save(loop([returns("${steps.own.body}")])) |> messages()
      assert message =~ "reads the output of step own"
    end

    test "a path value is refused", %{tenant_id: t} do
      assert t |> save(loop([returns("${path.id}")])) |> messages() |> hd() =~
               "pass it to the loop"
    end
  end

  test "a step inside the loop a phase skips is warned about", %{tenant_id: t} do
    body = %{
      "id" => "read-body",
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "request_body", "path" => "$.a"},
        "target" => %{"in" => "request_headers", "name" => "X-A"}
      }
    }

    result = save(t, loop([body, returns()]))

    assert messages(result) == []
    assert Enum.any?(result.warnings, &(&1 =~ "its inline steps" and &1 =~ "read-body"))
  end
end
