defmodule AlterneraProxy.Pipelines.ValidationCallParametersTest do
  @moduledoc """
  The save checks for declared parameters (spec 059 FR-001, FR-004 to
  FR-006, scenarios 2 to 4), through `Pipelines.Validation` as the editor,
  the JSON:API and the MCP tools reach them:

    * the declaration itself (shape, a required one with a default, a
      default that does not convert);
    * a declaring pipeline's step that reads an input it does not declare
      is refused, keyed by section and node;
    * a caller passing a name its declaring callee does not declare is
      refused; one omitting a required parameter is warned about (Q2);
    * the callee's save warns about a parameter no step reads and about
      the callers that omit a required one or pass an undeclared name;
    * a callee with no declaration keeps the 056 S4 behaviour.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ExUnit.CaptureLog

  alias AlterneraProxy.LogLevelHelpers
  alias AlterneraProxy.Pipelines.Changes.ValidateSections
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "type" => "continue"}

  @greeting [
    %{"name" => "name", "required" => true, "description" => "the name to greet"},
    %{"name" => "lang", "default" => "en", "description" => "sv, de or en"}
  ]

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp call(id, callee, names),
    do: %{
      "id" => id,
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => callee,
        "inputs" => Enum.map(names, &%{"name" => &1, "value" => "x"}),
        "targets" => []
      }
    }

  defp copy(id, source),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{
        "source" => source,
        "target" => %{"in" => "request_headers", "name" => "X-#{id}"}
      }
    }

  defp input(name), do: %{"in" => "input", "name" => name}

  defp reads(names), do: Enum.map(names, &copy("read-#{&1}", input(&1)))

  defp greeting(t, steps \\ reads(["name", "lang"])) do
    insert_pipeline(%{
      tenant_id: t,
      name: "example · greeting",
      host_pattern: "callee.example.com",
      parameters: @greeting,
      before: steps,
      implementation: [@continue],
      after: []
    })
  end

  defp caller_attrs(callee, names),
    do: %{
      name: "example · hello",
      host_pattern: "api.example.com",
      before: [call("greet", callee.id, names)],
      implementation: [@continue]
    }

  describe "the declaration" do
    test "is stored normalized", %{tenant_id: t} do
      callee = greeting(t)

      assert [%{"name" => "name", "required" => true, "type" => "text"}, lang] =
               callee.parameters

      assert lang["default"] == "en"
      assert lang["required"] == false
    end

    test "a required parameter with a default is refused on the parameters field", %{
      tenant_id: t
    } do
      result =
        Validation.validate(
          %{
            name: "p",
            host_pattern: "api.example.com",
            parameters: [%{"name" => "a", "required" => true, "default" => "x"}],
            implementation: [@continue]
          },
          tenant_id: t
        )

      refute result.valid
      assert [%{field: "parameters", message: message}] = result.errors
      assert message =~ "a default makes it optional"
    end
  end

  describe "a step reading an input the pipeline does not declare (scenario 2)" do
    test "is refused, keyed by section and node, naming the declared ones", %{tenant_id: t} do
      callee = greeting(t)

      result =
        Validation.validate(%{before: reads(["name", "nmae"])}, tenant_id: t, pipeline: callee)

      refute result.valid
      assert [error] = result.errors
      assert error.section == "before"
      assert error.node == "read-nmae"
      assert error.message =~ "nmae is not a parameter of this pipeline (declared: name, lang)"
    end

    test "as a template, a condition and a Lua read", %{tenant_id: t} do
      callee = greeting(t)

      respond = %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "hi ${input.nmae}"}
      }

      choice = %{
        "id" => "check",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [%{"type" => "input", "name" => "nmae", "operator" => "exists"}],
            "steps" => []
          }
        ],
        "otherwise" => []
      }

      script = %{
        "id" => "lua",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return input.nmae",
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "x"}}]
        }
      }

      for {section, nodes, node} <- [
            {:implementation, [respond], "answer"},
            {:before, [choice], "check"},
            {:before, [script], "lua"}
          ] do
        result = Validation.validate(%{section => nodes}, tenant_id: t, pipeline: callee)

        refute result.valid, node
        assert Enum.any?(result.errors, &(&1.node == node and &1.message =~ "nmae")), node
      end
    end

    test "is checked when only the declaration changes", %{tenant_id: t} do
      callee = greeting(t)

      result =
        Validation.validate(%{parameters: [%{"name" => "name", "required" => true}]},
          tenant_id: t,
          pipeline: callee
        )

      refute result.valid
      assert Enum.any?(result.errors, &(&1.node == "read-lang"))
    end

    test "a pipeline with no declaration reads any input", %{tenant_id: t} do
      result =
        Validation.validate(
          %{
            name: "p",
            host_pattern: "api.example.com",
            before: reads(["anything"]),
            implementation: [@continue]
          },
          tenant_id: t
        )

      assert result.valid
    end
  end

  describe "the caller's save" do
    test "refuses a name the callee does not declare (scenario 3)", %{tenant_id: t} do
      callee = greeting(t)

      result = Validation.validate(caller_attrs(callee, ["name", "nmae"]), tenant_id: t)

      refute result.valid
      assert [error] = result.errors
      assert error.node == "greet"
      assert error.message =~ "example · greeting"
      assert error.message =~ callee.id
      assert error.message =~ "takes no parameter nmae"
    end

    test "warns about a required parameter it does not pass (scenario 4)", %{tenant_id: t} do
      callee = greeting(t)

      result = Validation.validate(caller_attrs(callee, ["lang"]), tenant_id: t)

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "name is required by example · greeting"))
    end

    test "passes anything to a callee with no declaration", %{tenant_id: t} do
      callee =
        insert_pipeline(%{
          tenant_id: t,
          name: "plain",
          host_pattern: "callee.example.com",
          before: reads(["a"]),
          implementation: [@continue],
          after: []
        })

      result = Validation.validate(caller_attrs(callee, ["a", "b"]), tenant_id: t)

      assert result.valid
    end
  end

  describe "a value against its parameter's type" do
    @typed [
      %{"name" => "flag", "type" => "boolean"},
      %{"name" => "count", "type" => "number"},
      %{"name" => "label"}
    ]

    defp typed(t) do
      insert_pipeline(%{
        tenant_id: t,
        name: "example · typed",
        host_pattern: "callee.example.com",
        parameters: @typed,
        before: reads(["flag", "count", "label"]),
        implementation: [@continue],
        after: []
      })
    end

    defp passing(callee, inputs),
      do: %{
        name: "example · typed caller",
        host_pattern: "api.example.com",
        before: [
          %{
            "id" => "greet",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => callee.id,
              "inputs" =>
                Enum.map(inputs, fn {name, value} ->
                  %{"name" => to_string(name), "value" => value}
                end),
              "targets" => []
            }
          }
        ],
        implementation: [@continue]
      }

    test "takes a JSON boolean and number for parameters of those types, stored as text", %{
      tenant_id: t
    } do
      callee = typed(t)

      caller = insert_pipeline(Map.put(passing(callee, flag: false, count: 3), :tenant_id, t))

      assert [%{"settings" => %{"inputs" => inputs}}] = caller.before

      assert [%{"name" => "flag", "value" => "false"}, %{"name" => "count", "value" => "3"}] =
               inputs
    end

    test "takes the text true, false and a number, and any template", %{tenant_id: t} do
      callee = typed(t)

      for inputs <- [
            [flag: "true", count: "1.5"],
            [flag: "${input.on}", count: "{{LIMIT}}"]
          ] do
        result = Validation.validate(passing(callee, inputs), tenant_id: t)
        assert result.valid, inspect({inputs, result.errors})
      end
    end

    test "refuses a constant the type cannot convert, saying what to write", %{tenant_id: t} do
      callee = typed(t)

      result =
        Validation.validate(passing(callee, flag: ~s("true"), count: "three"), tenant_id: t)

      refute result.valid
      messages = Enum.map(result.errors, & &1.message)

      assert Enum.any?(
               messages,
               &(&1 =~ ~s(flag is a boolean parameter: "\\"true\\"" is not a boolean) and
                   &1 =~ "write true or false, without quotes")
             )

      assert Enum.any?(messages, &(&1 =~ "count is a number parameter"))
    end

    test "refuses a JSON boolean for a text parameter", %{tenant_id: t} do
      callee = typed(t)

      result = Validation.validate(passing(callee, label: true), tenant_id: t)

      refute result.valid
      assert [error] = result.errors
      assert error.message =~ "label is a text parameter: write the value as text"
    end
  end

  describe "a value against its parameter's schema" do
    @order %{"type" => "object", "required" => ["id"]}

    defp ordering(t, schema) do
      insert_pipeline(%{
        tenant_id: t,
        name: "example · orders",
        host_pattern: "callee.example.com",
        parameters: [%{"name" => "order", "type" => "json", "schema" => schema}],
        before: reads(["order"]),
        implementation: [@continue],
        after: []
      })
    end

    defp ordering_caller(callee, value),
      do: %{
        name: "example · order caller",
        host_pattern: "api.example.com",
        before: [
          %{
            "id" => "send",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => callee.id,
              "inputs" => [%{"name" => "order", "value" => value}],
              "targets" => []
            }
          }
        ],
        implementation: [@continue]
      }

    test "refuses a constant the schema written in refuses, never showing it", %{tenant_id: t} do
      callee = ordering(t, @order)

      result = Validation.validate(ordering_caller(callee, ~s({"ref":"s3cr3t"})), tenant_id: t)

      refute result.valid
      assert [error] = result.errors
      assert error.message =~ "order does not match its schema: $: missing id"
      refute error.message =~ "s3cr3t"
      # The callee leads, its id in its own parentheses, not nested in a
      # trailing pair.
      assert error.message =~ "calling #{callee.name} (#{callee.id}): order does not match"
      refute error.message =~ "))"

      for value <- [~s({"id":1}), "${input.order}", "{{ORDER}}"] do
        result = Validation.validate(ordering_caller(callee, value), tenant_id: t)
        assert result.valid, inspect({value, result.errors})
      end
    end

    test "resolves a schema the callee names from the registry", %{tenant_id: t} do
      user = AlterneraProxy.TestHelpers.create_user(%{current_tenant_id: t})

      {:ok, _schema} =
        Schema.create(
          %{tenant_id: t, name: "orders/Order", body: @order},
          actor: user,
          tenant: t
        )

      callee = ordering(t, "orders/Order")

      result = Validation.validate(ordering_caller(callee, "{}"), tenant_id: t)
      refute result.valid
      assert [error] = result.errors
      assert error.message =~ "order does not match its schema: $: missing id"

      assert Validation.validate(ordering_caller(callee, ~s({"id":1})), tenant_id: t).valid
    end

    test "resolves a schema two parameters share once, warning once when it does not resolve",
         %{tenant_id: t} do
      LogLevelHelpers.raise_module_level(Declarations, :warning)

      # Saved with the caller (a change set), as a callee whose schema is
      # gone since: a stored callee's own save refuses that.
      callee_id = Ecto.UUID.generate()

      pending = %{
        callee_id => %{
          name: "example · pair",
          parameters:
            for(
              name <- ["first", "second"],
              do: %{"name" => name, "type" => "json", "schema" => "orders/Gone"}
            )
        }
      }

      caller = %{
        name: "example · pair caller",
        host_pattern: "api.example.com",
        before: [
          %{
            "id" => "send",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => callee_id,
              "inputs" => [
                %{"name" => "first", "value" => "{}"},
                %{"name" => "second", "value" => "{}"}
              ],
              "targets" => []
            }
          }
        ],
        implementation: [@continue]
      }

      log =
        capture_log(fn ->
          Validation.validate(caller,
            tenant_id: t,
            context: %{ValidateSections.pending_key() => pending}
          )
        end)

      assert length(String.split(log, "The parameter schema orders/Gone did not resolve")) == 2
    end

    test "refuses a JSON number for a callee that declares no parameters", %{tenant_id: t} do
      callee =
        insert_pipeline(%{
          tenant_id: t,
          name: "example · bare",
          host_pattern: "bare.example.com",
          implementation: [@continue],
          after: []
        })

      result = Validation.validate(ordering_caller(callee, 3), tenant_id: t)

      refute result.valid
      assert [error] = result.errors

      assert error.message =~
               "order is an input the called pipeline does not declare a type for"
    end

    # The Call step's own settings refuse it (`Plugin.Provisional.Inputs`),
    # before the schema is asked: one error, not a schema verdict.
    test "refuses an object or a list, which a call stores only as text", %{tenant_id: t} do
      callee = ordering(t, @order)

      for value <- [%{"id" => 1}, [%{"id" => 1}]] do
        result = Validation.validate(ordering_caller(callee, value), tenant_id: t)
        refute result.valid, inspect(value)
        assert [error] = result.errors
        assert error.message =~ "the value of order must be text (a template)"
        refute error.message =~ "schema"
      end
    end
  end

  describe "the callee's save (FR-005)" do
    test "warns about a declared parameter no step reads", %{tenant_id: t} do
      callee = greeting(t)

      result = Validation.validate(%{before: reads(["name"])}, tenant_id: t, pipeline: callee)

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "lang" and &1 =~ "no step reads"))
    end

    test "warns about a caller that omits a required parameter, naming it", %{tenant_id: t} do
      callee = greeting(t)

      insert_pipeline(Map.merge(caller_attrs(callee, ["lang"]), %{tenant_id: t, after: []}))

      result =
        Validation.validate(%{parameters: @greeting ++ [%{"name" => "extra"}]},
          tenant_id: t,
          pipeline: callee
        )

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "example · hello" and &1 =~ "name"))
    end

    test "warns about a caller passing a name it no longer declares", %{tenant_id: t} do
      callee = greeting(t)

      insert_pipeline(
        Map.merge(caller_attrs(callee, ["name", "lang"]), %{tenant_id: t, after: []})
      )

      result =
        Validation.validate(
          %{
            parameters: [%{"name" => "name", "required" => true}],
            before: reads(["name"])
          },
          tenant_id: t,
          pipeline: callee
        )

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "example · hello" and &1 =~ "lang"))
    end
  end
end
