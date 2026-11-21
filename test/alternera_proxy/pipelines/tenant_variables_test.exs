defmodule AlterneraProxy.Pipelines.TenantVariablesTest do
  @moduledoc """
  Tenant variables in pipeline steps, end to end through the runner:
  `{{NAME}}` and `{{secret.NAME}}` in each setting that takes them. A
  plain reference resolves when the step runs; a secret one is checked
  and left as written, so no step ever holds the value
  (`Pipelines.WireSecrets` puts it in at the socket). A reference that
  does not resolve fails the step with `unresolved_variable` and nothing
  literal is sent; a secret reference is refused where its result goes to
  the client (a response header, a Respond answer, a Fail message, a
  response script); plain variables in conditions.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.Compiler
  alias AlterneraProxy.Pipelines.Evaluator
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.TenantVars

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "BASE", "https://partner.example.com")
    create_variable(tenant.id, "ENV", "staging")
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant}
  end

  defp pipeline(tenant, sections) do
    Map.merge(
      %{id: "p", name: "vars", tenant_id: tenant.id},
      Runner.prepare(sections, %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "vars"})
    )
  end

  defp request(tenant),
    do: %{
      method: "GET",
      url: "http://api.example.com/x",
      path: "/x",
      query_string: "",
      host: "api.example.com",
      headers: %{},
      tenant_id: tenant.id
    }

  defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

  defp headers(set), do: step("rewrite", %{"rewrites" => [%{"type" => "headers", "set" => set}]})

  describe "Rewrite" do
    test "a request header resolves a plain reference and keeps a secret one", %{tenant: tenant} do
      p =
        pipeline(tenant, %{
          on_receive: [
            headers(%{"Authorization" => "Bearer {{secret.TOKEN}}", "X-Env" => "{{ENV}}"})
          ]
        })

      %Result{status: :cont, message: request} = Runner.run_request(p, request(tenant))

      assert request.headers["Authorization"] == "Bearer {{secret.TOKEN}}"
      assert request.headers["X-Env"] == "staging"
      refute Map.has_key?(request, :tenant_vars)
    end

    test "a query value keeps a secret reference, percent-encoded as any value", %{
      tenant: tenant
    } do
      p =
        pipeline(tenant, %{
          on_receive: [
            step("rewrite", %{
              "rewrites" => [%{"type" => "query", "add" => %{"key" => "{{secret.TOKEN}}"}}]
            })
          ]
        })

      %Result{status: :cont, message: request} = Runner.run_request(p, request(tenant))
      assert request.query_string == "key=%7B%7Bsecret.TOKEN%7D%7D"
      refute request.url =~ "s3cr3t"
    end

    test "an undefined name fails the step and sends nothing literal", %{tenant: tenant} do
      p = pipeline(tenant, %{on_receive: [headers(%{"X-A" => "{{NOPE}}"})]})

      %Result{status: :error, error: error, message: message} =
        Runner.run_request(p, request(tenant))

      assert error.type == "unresolved_variable"
      assert error.message == "variable {{NOPE}} is not defined"
      refute get_in(message || %{}, [:headers, "X-A"])
    end

    test "a plain reference to a secret variable fails without the value", %{tenant: tenant} do
      p = pipeline(tenant, %{on_receive: [headers(%{"X-A" => "{{TOKEN}}"})]})

      %Result{status: :error, error: error} = Runner.run_request(p, request(tenant))
      assert error.type == "unresolved_variable"
      refute error.message =~ "s3cr3t"
    end

    test "a response header never takes a secret", %{tenant: tenant} do
      p =
        pipeline(tenant, %{on_send: [headers(%{"X-A" => "{{secret.TOKEN}}", "X-B" => "{{ENV}}"})]})

      exchange = Runner.exchange(request(tenant))

      %Result{status: :error, error: error} =
        Runner.run_response([p], %{status: 200, headers: %{}}, exchange)

      assert error.type == "unresolved_variable"
      assert error.message =~ "cannot be used here"
    end

    test "a response header takes a plain variable", %{tenant: tenant} do
      p = pipeline(tenant, %{on_send: [headers(%{"X-B" => "{{ENV}}"})]})

      %Result{status: :cont, message: response} =
        Runner.run_response([p], %{status: 200, headers: %{}}, Runner.exchange(request(tenant)))

      assert response.headers["X-B"] == "staging"
    end
  end

  describe "Transform" do
    test "a body value keeps a secret reference on the request side", %{tenant: tenant} do
      p =
        pipeline(tenant, %{
          on_receive: [
            step("transform", %{
              "actions" => [
                %{"action" => "json_set", "field" => "token", "value" => "{{secret.TOKEN}}"}
              ]
            })
          ]
        })

      %Result{body: body} =
        Runner.run_body(
          [p],
          :request_body,
          ~s({"id":1}),
          "application/json",
          Runner.exchange(request(tenant))
        )

      assert Jason.decode!(body) == %{"id" => 1, "token" => "{{secret.TOKEN}}"}
    end
  end

  describe "Respond and Fail" do
    test "a Respond answer takes plain variables", %{tenant: tenant} do
      p = pipeline(tenant, %{on_receive: [step("respond", %{"body" => "env={{ENV}}"})]})

      %Result{status: :respond, answer: answer} = Runner.run_request(p, request(tenant))
      assert answer.body == "env=staging"
    end

    test "a Respond answer never takes a secret", %{tenant: tenant} do
      p = pipeline(tenant, %{on_receive: [step("respond", %{"body" => "{{secret.TOKEN}}"})]})

      %Result{status: :error, error: error} = Runner.run_request(p, request(tenant))
      assert error.type == "unresolved_variable"
    end

    test "a Fail message takes plain variables", %{tenant: tenant} do
      p = pipeline(tenant, %{on_receive: [step("fail", %{"message" => "in {{ENV}}"})]})

      %Result{status: :error, error: error} = Runner.run_request(p, request(tenant))
      assert error.message == "in staging"
    end
  end

  describe "Script" do
    defp script(source, target \\ %{"in" => "request_headers", "name" => "X-Out"}),
      do: step("script", %{"source" => source, "target" => target})

    test "tenant.var reads a variable; tenant.secret gives the reference", %{tenant: tenant} do
      p =
        pipeline(tenant, %{
          on_receive: [
            script(~s|return tenant.var("ENV") .. ":" .. tenant.secret("TOKEN")|)
          ]
        })

      %Result{status: :cont, message: request} = Runner.run_request(p, request(tenant))
      assert request.headers["X-Out"] == "staging:{{secret.TOKEN}}"
    end

    test "a missing name fails the step as unresolved_variable", %{tenant: tenant} do
      p = pipeline(tenant, %{on_receive: [script(~s|return tenant.var("NOPE")|)]})

      %Result{status: :error, error: error} = Runner.run_request(p, request(tenant))
      assert error.type == "unresolved_variable"
      assert error.message == "variable {{NOPE}} is not defined"
    end

    test "a script that quotes a secret in its error quotes the reference", %{tenant: tenant} do
      p =
        pipeline(tenant, %{
          on_receive: [script(~s|local t = tenant.secret("TOKEN")\nerror("leak " .. t)|)]
        })

      %Result{status: :error, error: error} = Runner.run_request(p, request(tenant))
      assert error.type == "script_error"
      refute error.message =~ "s3cr3t"
      assert error.message =~ "leak {{secret.TOKEN}}"
    end

    # The runner loads the tenant's variables only for a script whose text
    # names `tenant` (`Script.Reads.tenant_vars?/1`, the signature's
    # `tenant_vars`), not for every Script step.
    test "a script that never names tenant is not given the variables", %{tenant: tenant} do
      [plain] = pipeline(tenant, %{on_receive: [script(~s|return "x"|)]}).flow.request
      refute plain.tenant_vars?

      # Reaching the table without naming it finds no variables: the scope
      # was never loaded for the step. `_G` is a read the analysis cannot
      # follow, so the step runs on the request body.
      hidden = script(~s|return _G["ten" .. "ant"].var("ENV")|, %{"in" => "request_body"})
      p = pipeline(tenant, %{on_receive: [hidden]})
      [step] = p.flow.request
      refute step.tenant_vars?

      %Result{status: :error, error: error} =
        Runner.run_body([p], :request_body, "x", "text/plain", Runner.exchange(request(tenant)))

      assert error.type == "unresolved_variable"
    end

    test "a script that names tenant sees the variables, by a name built at run time too",
         %{tenant: tenant} do
      for source <- [
            ~s|local n = "EN" .. "V"\nreturn tenant.var(n)|,
            ~s|local t = tenant\nreturn t["var"]("ENV")|
          ] do
        p = pipeline(tenant, %{on_receive: [script(source)]})
        [step] = p.flow.request
        assert step.tenant_vars?, source

        %Result{status: :cont, message: request} = Runner.run_request(p, request(tenant))
        assert request.headers["X-Out"] == "staging", source
      end

      # The table reached through an alias may give a secret's stamped
      # reference, which the exchange's masking must look for.
      aliased = %{"source" => ~s|local t = tenant\nreturn t["secret"]("TOKEN")|}
      assert StepAnalysis.secret_references?("script", aliased)

      refute StepAnalysis.secret_references?("script", %{"source" => ~s|return tenant.var("ENV")|})

      # A call on another name does not stand for the alias.
      shadowed = ~s|local mytenant = {var = print}\nmytenant.var("X")\n| <> aliased["source"]
      assert StepAnalysis.secret_references?("script", %{"source" => shadowed})
    end
  end

  describe "conditions" do
    test "a match condition compares a plain variable's value", %{tenant: tenant} do
      condition = %{
        "type" => "header",
        "name" => "x-env",
        "operator" => "equals",
        "value" => "{{ENV}}"
      }

      assert Matcher.conditions_match?(
               %{conditions: [condition]},
               Map.put(request(tenant), :headers, %{"x-env" => "staging"})
             )

      refute Matcher.conditions_match?(
               %{conditions: [condition]},
               Map.put(request(tenant), :headers, %{"x-env" => "{{ENV}}"})
             )
    end

    test "a secret variable is never compared", %{tenant: tenant} do
      condition = %{
        "type" => "header",
        "name" => "x-t",
        "operator" => "equals",
        "value" => "{{TOKEN}}"
      }

      refute Matcher.conditions_match?(
               %{conditions: [condition]},
               Map.put(request(tenant), :headers, %{"x-t" => "s3cr3t-value"})
             )
    end

    # 047 FR-054: the compiler leaves a condition that carries `{{` in the
    # clause body and hands it to the Matcher, so a compiled tenant answers
    # as an interpreted one.
    test "compiled and interpreted matching agree on variable conditions", %{tenant: tenant} do
      conditions = [
        %{"type" => "header", "name" => "x-env", "operator" => "equals", "value" => "{{ENV}}"},
        %{"type" => "header", "name" => "x-t", "operator" => "equals", "value" => "{{TOKEN}}"}
      ]

      for condition <- conditions,
          value <- ["staging", "{{ENV}}", "s3cr3t-value", "{{TOKEN}}", "other"] do
        pipeline = %{
          "id" => Ecto.UUID.generate(),
          "name" => "vars",
          "enabled" => true,
          "priority" => 100,
          "continue" => false,
          "host_pattern" => "*",
          "conditions" => [condition],
          "on_receive" => [],
          "on_send" => []
        }

        req = Map.put(request(tenant), :headers, %{condition["name"] => value})

        {:ok, _, applied} =
          Evaluator.evaluate(
            req,
            tenant.id,
            [
              %{
                id: pipeline["id"],
                name: "vars",
                priority: 100,
                continue: false,
                host_pattern: "*",
                conditions: [condition],
                on_receive: [],
                on_send: [],
                on_error: []
              }
            ],
            compiled_version_override: 0
          )

        {:ok, compiled} =
          Compiler.compile_pipelines(tenant.id, [pipeline],
            version: System.unique_integer([:positive])
          )

        compiled_ids =
          case compiled.module_name.evaluate_cascade(req) do
            nil -> []
            {_request, matched} -> Enum.map(matched, & &1.id)
          end

        interpreted_ids = Enum.map(applied, & &1.id)
        assert compiled_ids == interpreted_ids, "#{condition["value"]} vs #{value}"

        # A secret is never substituted, so its reference is compared as
        # written, like any unresolved name (`Matcher.condition_variables/2`).
        expected =
          {condition["value"], value} in [{"{{ENV}}", "staging"}, {"{{TOKEN}}", "{{TOKEN}}"}]

        assert interpreted_ids != [] == expected, "#{condition["value"]} vs #{value}"
      end
    end
  end

  # Call, For each and Async listed no texts that take references, so a
  # `{{NAME}}` in an input was never given the variables and failed as
  # undefined (a trigger's inputs among them: its run is a Call step).
  describe "inputs of a Call or For each" do
    setup %{tenant: tenant} do
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant.id, :pipelines}) end)

      callee = %{
        id: "callee",
        name: "callee",
        tenant_id: tenant.id,
        enabled: true,
        before: [],
        implementation: [
          %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "${input.who}"}}
        ],
        after: [],
        on_error: []
      }

      :ets.insert(:pipelines_cache, {{tenant.id, :pipelines}, [callee]})
      :ok
    end

    defp out_row, do: [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]

    test "a Call step's input resolves a plain variable", %{tenant: tenant} do
      call = %{
        "id" => "c",
        "plugin" => "call",
        "settings" => %{
          "pipeline_id" => "callee",
          "inputs" => [%{"name" => "who", "value" => "{{ENV}}"}],
          "targets" => out_row()
        }
      }

      result = Runner.run_request(pipeline(tenant, %{on_receive: [call]}), request(tenant))
      assert result.status == :cont
      assert result.message.pipeline_vars["out"] == "staging"
    end

    test "a For each's input resolves a plain variable", %{tenant: tenant} do
      loop = %{
        "id" => "loop",
        "type" => "for_each",
        "settings" => %{
          "pipeline_id" => "callee",
          "each" => %{"in" => "request_headers", "name" => "X-List"},
          "inputs" => [%{"name" => "who", "value" => "{{ENV}}"}],
          "targets" => out_row()
        }
      }

      request = put_in(request(tenant).headers["X-List"], ~s(["a","b"]))
      result = Runner.run_request(pipeline(tenant, %{on_receive: [loop]}), request)

      assert result.status == :cont
      assert result.message.pipeline_vars["out"] == ["staging", "staging"]
    end

    test "a secret goes into a Call's or For each's input, never an Async's" do
      inputs = %{"inputs" => [%{"name" => "who", "value" => "{{secret.TOKEN}}"}]}

      for {plugin, kind} <- [{"call", :secret}, {"for_each", :secret}, {"async", :plain}] do
        assert TenantVars.step_templates(%{"plugin" => plugin, "settings" => inputs}, "request") ==
                 [{"{{secret.TOKEN}}", kind}],
               plugin
      end
    end
  end

  test "a step without references does not read the variables" do
    [step] = Runner.prepare(%{flow: [headers(%{"X-A" => "1"})]}).flow.request
    refute step.tenant_vars?

    [named] = Runner.prepare(%{flow: [headers(%{"X-A" => "{{A}}"})]}).flow.request
    assert named.tenant_vars?
  end
end
