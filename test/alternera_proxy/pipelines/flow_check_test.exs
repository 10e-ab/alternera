defmodule AlterneraProxy.Pipelines.FlowCheckTest do
  @moduledoc """
  The save-time rules of the sections (spec 056 S1, contract case 12,
  data-model validation rules 1–4 and 10): a pivot stands only in
  Implementation, alone (or alone in a Try), Upstream refused on a site
  with no upstream, a Call to a pipeline with a pivot accepted (the call
  skips it), response targets only in After or among Implementation's own
  steps, and the `no_response` warning. Every message names the section
  and the step.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.FlowCheck

  defp step(id, plugin \\ "rewrite", settings \\ nil) do
    settings =
      settings || %{"rewrites" => [%{"type" => "headers", "set" => %{"x-#{id}" => "1"}}]}

    %{"id" => id, "plugin" => plugin, "settings" => settings}
  end

  defp continue(id \\ "next"), do: %{"id" => id, "plugin" => "continue"}
  defp upstream(id \\ "up"), do: %{"id" => id, "plugin" => "upstream"}

  defp respond(id),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => "ok"}}

  defp to_response_status(id),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return 201",
        "targets" => [%{"output" => "body", "to" => %{"in" => "response_status"}}]
      }
    }

  defp check(sections, opts \\ []), do: FlowCheck.check(sections, %{}, opts)

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))
  defp messages({:ok, _}), do: []

  describe "rule 1: the pivot's place" do
    test "alone in Implementation, or alone in a Try that is" do
      assert {:ok, %{"before" => [_], "implementation" => [_], "after" => [_]}} =
               check(%{
                 "before" => [step("a")],
                 "implementation" => [continue()],
                 "after" => [step("b")]
               })

      try_node = %{
        "type" => "try",
        "id" => "wrap",
        "steps" => [continue()],
        "catches" => [%{"errors" => ["*"], "steps" => [respond("shape")], "then" => "continue"}]
      }

      assert {:ok, _} = check(%{"implementation" => [try_node]})
    end

    test "in Before or After: refused, naming the step" do
      assert [message] = messages(check(%{"before" => [continue()]}))
      assert message =~ "before step next"
      assert message =~ "Continue stands only in Implementation"

      assert [message] = messages(check(%{"after" => [upstream()]}, upstream?: true))
      assert message =~ "after step up"
    end

    test "inside a Choice branch: refused" do
      choice = %{
        "type" => "choice",
        "id" => "pick",
        "branches" => [
          %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => [continue()]}
        ]
      }

      assert [message] = messages(check(%{"implementation" => [choice]}))
      assert message =~ "next"
      assert message =~ "stands only in Implementation"
    end

    test "a Try with the pivot beside another step: refused" do
      try_node = %{
        "type" => "try",
        "id" => "wrap",
        "steps" => [step("a"), continue()],
        "catches" => [%{"errors" => ["*"], "steps" => [respond("shape")], "then" => "continue"}]
      }

      assert [message] = messages(check(%{"implementation" => [try_node]}))
      assert message =~ "alone"
    end

    test "a pivot in a Try's catch: refused" do
      try_node = %{
        "type" => "try",
        "id" => "wrap",
        "steps" => [continue()],
        "catches" => [%{"errors" => ["*"], "steps" => [upstream()], "then" => "continue"}]
      }

      assert [message | _] = messages(check(%{"implementation" => [try_node]}, upstream?: true))
      assert message =~ "up"
    end

    test "a pivot in On error: refused" do
      assert [message] = messages(check(%{"on_error" => [continue()]}))
      assert message =~ "on_error"
      assert message =~ "next"
    end

    test "a pivot beside own steps: refused, naming the node to move" do
      assert [message] =
               messages(check(%{"implementation" => [continue("one"), step("two")]}))

      assert message =~ "two"
      assert message =~ "not both"
    end

    test "own steps before a pivot: the pivot is refused" do
      assert [message] = messages(check(%{"implementation" => [step("a"), continue()]}))
      assert message =~ "next"
    end
  end

  describe "rule 2: Upstream on a site with no upstream" do
    test "refused when the site has none" do
      assert [message] = messages(check(%{"implementation" => [upstream()]}, upstream?: false))
      assert message =~ "up"
      assert message =~ "no upstream"
    end

    test "accepted when the site has one, or when it is not known" do
      assert {:ok, _} = check(%{"implementation" => [upstream()]}, upstream?: true)
      assert {:ok, _} = check(%{"implementation" => [upstream()]})
    end

    test "Continue is accepted either way: it reaches the 404 on a site with none" do
      assert {:ok, _} = check(%{"implementation" => [continue()]}, upstream?: false)
    end
  end

  describe "rule 3: calls" do
    test "a Call to a pipeline that holds a pivot is accepted: the call skips it" do
      call = %{"id" => "call-1", "plugin" => "call", "settings" => %{"pipeline_id" => "callee-1"}}
      assert {:ok, _} = check(%{"before" => [call], "implementation" => [continue()]})
    end
  end

  describe "rule 4: response targets" do
    test "in After: accepted" do
      assert {:ok, _} =
               check(%{"implementation" => [continue()], "after" => [to_response_status("s")]})
    end

    test "among Implementation's own steps: accepted" do
      assert {:ok, _} = check(%{"implementation" => [to_response_status("s")]})
    end

    test "in Before: refused" do
      assert [message] = messages(check(%{"before" => [to_response_status("s")]}))
      assert message =~ "before step s"
      assert message =~ "response"
    end
  end

  describe "rule 10: own steps that cannot produce a response" do
    test "are accepted with a warning" do
      assert {:ok, _sections, warnings} =
               FlowCheck.check_with_warnings(%{"implementation" => [step("a")]}, %{}, [])

      assert [warning] = warnings
      assert warning =~ "no_response"
    end

    test "a private pipeline gets no warning: no request reaches it" do
      assert {:ok, _sections, []} =
               FlowCheck.check_with_warnings(%{"implementation" => [step("a")]}, %{},
                 private?: true
               )
    end

    test "a producing step, a Respond, or a pivot: no warning" do
      for implementation <- [[respond("r")], [continue()], [to_response_status("s")]] do
        assert {:ok, _sections, []} =
                 FlowCheck.check_with_warnings(%{"implementation" => implementation}, %{}, [])
      end
    end
  end

  describe "a Set step with no values" do
    test "is accepted with a warning naming it" do
      empty = step("s", "set", %{"values" => []})

      assert {:ok, _sections, warnings} =
               FlowCheck.check_with_warnings(
                 %{"before" => [empty], "implementation" => [continue()]},
                 %{},
                 []
               )

      assert warnings == ["Step s: a Set step with no values changes nothing"]

      assert {:ok, _sections, [_warning]} =
               FlowCheck.check_with_warnings(
                 %{"before" => [%{empty | "settings" => %{}}], "implementation" => [continue()]},
                 %{},
                 []
               )
    end

    test "a switched-off one, or one with values, gets no warning" do
      off = step("s", "set", %{"values" => []}) |> Map.put("enabled", false)

      set =
        step("t", "set", %{
          "values" => [%{"to" => %{"in" => "request_headers", "name" => "x-a"}, "value" => "1"}]
        })

      assert {:ok, _sections, []} =
               FlowCheck.check_with_warnings(
                 %{"before" => [off, set], "implementation" => [continue()]},
                 %{},
                 []
               )
    end
  end

  describe "the keys" do
    test "on_receive, on_send and continue are refused on a write" do
      assert [message] = messages(check(%{"on_receive" => [step("a")]}))
      assert message =~ "implementation"
    end

    test "a key a step does not have is refused, not dropped" do
      # A Set step's values written beside its settings: dropped, the step
      # would save with nothing to set.
      set = %{
        "id" => "tag",
        "plugin" => "set",
        "settings" => %{},
        "values" => [%{"to" => %{"in" => "request_headers", "name" => "X-Env"}, "value" => "a"}]
      }

      assert [message] =
               messages(check(%{"before" => [set], "implementation" => [upstream()]}))

      assert message =~ "tag"
      assert message =~ "values is not part of a step"

      # The keys a step keeps pass.
      kept =
        step("kept")
        |> Map.merge(%{"description" => "d", "enabled" => true, "timeout_ms" => 1000})

      assert {:ok, _} = check(%{"before" => [kept], "implementation" => [upstream()]})
    end
  end
end
