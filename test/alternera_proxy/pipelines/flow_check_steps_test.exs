defmodule AlterneraProxy.Pipelines.FlowCheckStepsTest do
  @moduledoc """
  The save-time rule for step outputs (spec 056 S2,
  `contracts/step-outputs.md` cases 5 and 8; T068): a `steps` reference,
  in a location, a template, a `step` condition or a Script's source, must
  name an earlier step of the same pipeline's flow (Before, then
  Implementation, then After). On error sees the whole flow. A refusal
  names the step that reads and the step it names.

  The tasks name this file `sections_check_steps_test.exs`; the module is
  `Pipelines.FlowCheck` since S1.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.FlowCheck

  defp check(sections), do: FlowCheck.check(sections, %{}, [])

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))
  defp messages({:ok, _}), do: []

  defp produce(id),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return "made"|,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "made"}}]
      }
    }

  defp script_reads(id, ref),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return steps["#{ref}"].body|,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "got"}}]
      }
    }

  defp transform_reads(id, ref),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "steps", "id" => ref, "output" => "body"},
        "target" => %{"in" => "vars", "name" => "got"}
      }
    }

  defp respond_reads(id, ref),
    do: %{
      "id" => id,
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => "${steps.#{ref}.body}"}
    }

  defp choice_reads(id, ref),
    do: %{
      "id" => id,
      "type" => "choice",
      "branches" => [
        %{
          "when" => [
            %{"type" => "step", "id" => ref, "output" => "status", "operator" => "exists"}
          ],
          "steps" => [produce("#{id}-inner")]
        }
      ]
    }

  defp continue, do: %{"id" => "next", "plugin" => "continue"}

  describe "accepted" do
    test "each way of reading an earlier step, across the sections" do
      assert {:ok, _} =
               check(%{
                 "before" => [
                   produce("a"),
                   script_reads("s", "a"),
                   transform_reads("t", "a"),
                   choice_reads("c", "a")
                 ],
                 "implementation" => [continue()],
                 "after" => [script_reads("late", "a"), script_reads("pivot", "next")]
               })
    end

    test "a step inside an earlier Choice branch may be read (it reads missing when not run)" do
      assert {:ok, _} =
               check(%{
                 "before" => [produce("a"), choice_reads("c", "a"), script_reads("s", "c-inner")],
                 "implementation" => [continue()]
               })
    end

    test "On error sees the whole flow" do
      assert {:ok, _} =
               check(%{
                 "before" => [produce("a")],
                 "implementation" => [continue()],
                 "after" => [produce("z")],
                 "on_error" => [respond_reads("answer", "z"), script_reads("s", "a")]
               })
    end
  end

  describe "case 5: an unknown step (one of another pipeline, or none)" do
    test "refused for every way of reading it, naming both steps" do
      for {reader, section} <- [
            {script_reads("reader", "ghost"), "before"},
            {transform_reads("reader", "ghost"), "before"},
            {respond_reads("reader", "ghost"), "implementation"},
            {choice_reads("reader", "ghost"), "before"}
          ] do
        sections =
          case section do
            "before" -> %{"before" => [reader], "implementation" => [continue()]}
            "implementation" -> %{"implementation" => [reader]}
          end

        assert [message] = messages(check(sections)), inspect(reader)
        assert message =~ "#{section} step reader"
        assert message =~ "ghost"
      end
    end
  end

  describe "case 8: a later step" do
    test "refused, naming both" do
      assert [message] =
               messages(
                 check(%{
                   "before" => [script_reads("a", "b"), produce("b")],
                   "implementation" => [continue()]
                 })
               )

      assert message =~ "before step a"
      assert message =~ ~r/\bb\b/
    end

    test "Before cannot read After" do
      assert [message] =
               messages(
                 check(%{
                   "before" => [transform_reads("early", "late")],
                   "implementation" => [continue()],
                   "after" => [produce("late")]
                 })
               )

      assert message =~ "before step early"
      assert message =~ "late"
    end

    test "a step cannot read itself" do
      assert [message] =
               messages(
                 check(%{
                   "before" => [script_reads("self", "self")],
                   "implementation" => [continue()]
                 })
               )

      assert message =~ "before step self"
    end
  end
end
