defmodule AlterneraProxy.Pipelines.RaisesTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Raises
  alias AlterneraProxy.Plugins.Script

  defp step(id, plugin, settings \\ %{}, extra \\ %{}),
    do: Map.merge(%{"id" => id, "plugin" => plugin, "settings" => settings}, extra)

  defp types(pipeline),
    do: pipeline |> Raises.of() |> Map.fetch!(:types) |> Map.new(&{&1.type, &1})

  describe "of/1" do
    test "lists each step's types with the client's status and where they come from" do
      pipeline = %{
        "before" => [
          step("lookup", "request", %{"url" => "https://partner.test/{{PARTNER}}"}),
          step("no-route", "fail", %{"type" => "no_route", "status" => 404})
        ],
        "implementation" => [step("upstream", "upstream")],
        "after" => [step("check", "validate", %{"schema" => %{}})]
      }

      types = types(pipeline)

      assert types["connection"].status == "502"
      assert types["http_status"].status == "upstream 4xx, else 502"
      assert types["unresolved_variable"].from |> Enum.map(& &1.id) == ["lookup"]
      assert types["no_route"].status == "404"
      assert types["validation"].from == [%{id: "check", path: "after/0", plugin: "validate"}]
      assert Enum.map(types["connection"].from, & &1.id) == ["lookup", "upstream"]

      assert pipeline |> Raises.of() |> Map.fetch!(:types) |> hd() |> Map.fetch!(:type) ==
               "connection"
    end

    test "a try's unconditioned catch takes its types; a conditioned one may not" do
      pipeline = %{
        "before" => [
          %{
            "id" => "try-1",
            "type" => "try",
            "steps" => [step("call", "request", %{"url" => "https://partner.test"})],
            "catches" => [
              %{"errors" => ["connection", "tls"], "steps" => []},
              %{"errors" => ["timeout"], "when" => [%{"type" => "var"}], "steps" => []},
              %{"errors" => ["blocked"], "then" => "propagate", "steps" => []}
            ]
          }
        ]
      }

      types = types(pipeline)

      refute Map.has_key?(types, "connection")
      refute Map.has_key?(types, "tls")
      assert Map.has_key?(types, "timeout")
      assert Map.has_key?(types, "blocked")
    end

    test "a catch that names no type takes them all, others included" do
      pipeline = %{
        "before" => [
          %{
            "id" => "try-1",
            "type" => "try",
            "steps" => [step("call", "call", %{"pipeline" => "x"})],
            "catches" => [%{"steps" => [step("again", "fail", %{"type" => "gave_up"})]}]
          }
        ]
      }

      assert %{types: [%{type: "gave_up"}], others: []} = Raises.of(pipeline)
    end

    test "openers raise their refusal unless they skip to After; guard containers raise theirs" do
      pipeline = %{
        "before" => [
          step("turn", "throttle", %{"calls" => 5, "per_ms" => 1000}),
          step("breaker", "circuit_breaker", %{"on_refusal" => "skip_to_after"}),
          %{
            "id" => "cb",
            "type" => "around",
            "plugin" => "circuit_breaker",
            "settings" => %{},
            "steps" => []
          }
        ]
      }

      types = types(pipeline)

      assert types["throttled"].status == "429"
      assert types["circuit_open"].from |> Enum.map(& &1.id) == ["cb"]
      assert types["circuit_open"].status == "503"
    end

    test "a step that goes on, a disabled one and On error raise nothing" do
      pipeline = %{
        "before" => [
          step("soft", "validate", %{}, %{"on_error" => "continue"}),
          step("off", "fail", %{"type" => "never"}, %{"enabled" => false}),
          %{
            "id" => "c",
            "type" => "around",
            "plugin" => "response_cache",
            "settings" => %{},
            "enabled" => false,
            "steps" => [step("in", "fail")]
          }
        ],
        "on_error" => [step("err", "fail", %{"type" => "in_on_error"})]
      }

      assert Raises.of(pipeline) == %{types: [], others: []}
    end

    test "steps whose types are not all named are listed apart" do
      pipeline = %{"before" => [step("callee", "call", %{"pipeline" => "x"})]}

      assert %{others: [%{id: "callee", path: "before/0", plugin: "call"}]} = Raises.of(pipeline)
    end
  end

  test "any_step/1 adds deadline only when the pipeline has one" do
    assert Raises.any_step(%{}) == ["crashed", "timeout"]
    assert Raises.any_step(%{"deadline_ms" => 500}) == ["crashed", "timeout", "deadline"]
  end

  test "handled/1 reads the types On error's choice branches name" do
    pipeline = %{
      "on_error" => [
        %{
          "id" => "choice-1",
          "type" => "choice",
          "branches" => [
            %{"when" => [%{"type" => "error", "operator" => "equals", "value" => "throttled"}]},
            %{"when" => [%{"type" => "error", "name" => "type", "value" => ["timeout", "tls"]}]},
            %{"when" => [%{"type" => "error", "name" => "status", "value" => "404"}]}
          ],
          "otherwise" => []
        }
      ]
    }

    assert Raises.handled(pipeline) == ["throttled", "timeout", "tls"]
  end

  describe "Script.raises/1" do
    test "reads the literal types of fail(...) and marks a computed one" do
      source = """
      -- fail("commented_out", "x")
      --[[ fail("in_a_block") ]]
      if res.status == 404 then fail("not_here", "gone", 404) end
      fail('partner_down')
      local kind = "x"
      fail(kind, "computed")
      obj.fail("method_call")
      """

      assert Script.raises(%{"source" => source}) ==
               [
                 "script_error",
                 "memory_limit",
                 "body_too_large",
                 "not_here",
                 "partner_down",
                 :others
               ]
    end

    test "a script without fail raises script_error and the claim refusals only" do
      assert Script.raises(%{"source" => "return 1"}) == [
               "script_error",
               "memory_limit",
               "body_too_large"
             ]

      assert Script.raises(%{}) == ["script_error", "memory_limit", "body_too_large"]
    end
  end
end
