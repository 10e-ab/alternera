defmodule AlterneraProxy.Pipelines.ConventionsTest do
  @moduledoc """
  A tenant's conventions (`Pipelines.Convention`, `Pipelines.Conventions`):
  who may write them, what a rule must say, the cache a write refreshes,
  and the checks on every way a pipeline, a test or a variable is saved.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Pipelines.Changes.ValidateSections
  alias AlterneraProxy.Pipelines.Convention
  alias AlterneraProxy.Pipelines.Conventions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Validation
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Variable

  @name_rule %{
    applies_to: :pipeline_name,
    rule_kind: :pattern,
    rule: "[a-z]+-[a-z]+",
    severity: :refuse,
    message: "Pipeline names are team-service",
    example: "shop-orders"
  }

  @pipeline """
  name: shop-orders
  host_pattern: api.shop.example
  implementation:
    - id: upstream
      plugin: upstream
  """

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp rule!(ctx, attrs) do
    Convention.create_convention!(Map.put(attrs, :tenant_id, ctx.tenant.id),
      tenant: ctx.tenant.id,
      authorize?: false
    )
  end

  defp create_rule(ctx, attrs, actor) do
    Convention.create_convention(Map.put(attrs, :tenant_id, ctx.tenant.id),
      tenant: ctx.tenant.id,
      actor: actor
    )
  end

  defp run(ctx, action, args, module \\ PipelinesTools) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp message({:error, error}) when is_binary(error), do: error
  defp message({:error, error}), do: Exception.message(error)

  defp with_key(user, key),
    do: %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}

  defp create_pipeline(ctx, attrs, opts \\ []) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{tenant_id: ctx.tenant.id, host_pattern: "api.shop.example"}, attrs),
      Keyword.merge([tenant: ctx.tenant.id, authorize?: false], opts)
    )
    |> Ash.create()
  end

  describe "the resource" do
    test "a tenant admin writes a rule, a member reads it and may not write", ctx do
      assert {:ok, rule} = create_rule(ctx, @name_rule, ctx.actor)

      member = TestHelpers.member_with_key(ctx.tenant, :log_viewer)
      assert [%{id: id}] = Convention.list_conventions!(actor: member, tenant: ctx.tenant.id)
      assert id == rule.id

      assert {:error, %Ash.Error.Forbidden{}} = create_rule(ctx, @name_rule, member)

      assert {:error, %Ash.Error.Forbidden{}} =
               Convention.update_convention(rule, %{severity: :warn},
                 actor: member,
                 tenant: ctx.tenant.id
               )
    end

    test "the assistant's conversation key may read and never write", ctx do
      rule = rule!(ctx, @name_rule)

      key = %{
        role: :tenant_admin,
        tenant_id: ctx.tenant.id,
        conversation_id: Ecto.UUID.generate()
      }

      assistant = with_key(ctx.actor, key)

      assert [_] = Convention.list_conventions!(actor: assistant, tenant: ctx.tenant.id)

      assert message(create_rule(ctx, @name_rule, assistant)) =~
               "the assistant may not change the tenant's conventions"

      assert {:error, _} =
               Convention.update_convention(rule, %{severity: :warn},
                 actor: assistant,
                 tenant: ctx.tenant.id
               )

      assert {:error, _} =
               Convention.delete_convention(rule, actor: assistant, tenant: ctx.tenant.id)

      assert {:ok, _} =
               Convention.update_convention(rule, %{severity: :warn},
                 actor: ctx.actor,
                 tenant: ctx.tenant.id
               )
    end

    test "a pattern compiles, holds no backreference, is short and keeps its own example", ctx do
      refuse = fn attrs -> message(create_rule(ctx, Map.merge(@name_rule, attrs), ctx.actor)) end

      assert refuse.(%{rule: "[a-z"}) =~ "does not compile"
      assert refuse.(%{rule: "(a)\\1"}) =~ "backreference"
      assert refuse.(%{rule: "(?<x>a)\\k<x>"}) =~ "backreference"
      assert refuse.(%{rule: "(?<x>a)\\k'x'"}) =~ "backreference"
      assert refuse.(%{rule: "(a)\\g{-1}"}) =~ "backreference"
      assert refuse.(%{rule: "(?P<x>a)(?P=x)"}) =~ "backreference"
      assert refuse.(%{rule: "\\\\(a)\\1"}) =~ "backreference"
      assert refuse.(%{rule: String.duplicate("a", 201)}) =~ "200"
      assert refuse.(%{example: "Shop Orders"}) =~ "does not match the pattern"
      assert refuse.(%{example: nil}) =~ "give an example"
    end

    test "an escaped backslash before a digit is not a backreference" do
      assert {:ok, regex} = Conventions.compile_pattern("a\\\\1")
      assert Regex.match?(regex, "a\\1")
      assert {:ok, _} = Conventions.compile_pattern("\\(\\?P=")
      assert {:error, _} = Conventions.compile_pattern("(a)\\\\\\1")
    end

    test "a list rule needs values and an example among them; a label rule its label", ctx do
      one_of = %{@name_rule | rule_kind: :one_of, rule: nil}
      refuse = fn attrs -> message(create_rule(ctx, Map.merge(one_of, attrs), ctx.actor)) end

      assert refuse.(%{values: []}) =~ "at least one value"
      assert refuse.(%{values: ["shop-cart"]}) =~ "is not one of the values"

      assert {:ok, _} =
               create_rule(ctx, Map.put(one_of, :values, ["shop-orders", "shop-cart"]), ctx.actor)

      label = %{@name_rule | applies_to: :pipeline_label, rule_kind: :required, rule: nil}
      assert message(create_rule(ctx, label, ctx.actor)) =~ "name the label"
    end

    test "the needs-test rule takes no example and no pattern", ctx do
      needs = %{
        applies_to: :pipeline_needs_test,
        rule_kind: :required,
        severity: :refuse,
        message: "a new pipeline is saved with the tests that prove it"
      }

      assert {:ok, _} = create_rule(ctx, needs, ctx.actor)
      assert message(create_rule(ctx, %{needs | rule_kind: :pattern}, ctx.actor)) =~ "takes no"
    end

    test "a tenant has at most #{Convention.max_per_tenant()} rules", ctx do
      for _ <- 1..Convention.max_per_tenant(), do: rule!(ctx, @name_rule)
      assert message(create_rule(ctx, @name_rule, ctx.actor)) =~ "at most"
    end

    test "a write refreshes the cached rules at once", ctx do
      assert Conventions.check(:pipeline_name, "Orders", ctx.tenant.id) == []

      rule = rule!(ctx, @name_rule)

      assert [{:refuse, "Pipeline names are team-service (for example shop-orders)"}] =
               Conventions.check(:pipeline_name, "Orders", ctx.tenant.id)

      rule =
        Convention.update_convention!(rule, %{severity: :warn},
          tenant: ctx.tenant.id,
          authorize?: false
        )

      assert [{:warn, _}] = Conventions.check(:pipeline_name, "Orders", ctx.tenant.id)

      Convention.update_convention!(rule, %{enabled: false},
        tenant: ctx.tenant.id,
        authorize?: false
      )

      assert Conventions.check(:pipeline_name, "Orders", ctx.tenant.id) == []
    end
  end

  describe "the checks" do
    test "each kind of rule, on a value that keeps it and one that breaks it" do
      rules =
        [
          @name_rule,
          %{@name_rule | applies_to: :step_id, rule: "[a-z][a-z0-9-]*", example: "add-env"},
          %{
            @name_rule
            | applies_to: :pipeline_label,
              rule_kind: :one_of,
              rule: nil,
              example: "shop"
          }
          |> Map.merge(%{label_key: "team", values: ["shop", "pay"]}),
          %{@name_rule | applies_to: :pipeline_description, rule_kind: :required, rule: nil},
          %{@name_rule | applies_to: :test_name, rule: "[a-z ]+", example: "adds the header"},
          %{@name_rule | applies_to: :variable_key, rule: "SHOP_[A-Z_]+", example: "SHOP_URL"}
        ]
        |> Enum.map(&Conventions.compile/1)

      check = &Conventions.check_rules(rules, &1, &2)

      assert check.(:pipeline_name, "shop-orders") == []
      assert [{:refuse, _}] = check.(:pipeline_name, "orders")
      # The pattern matches the whole value.
      assert [{:refuse, _}] = check.(:pipeline_name, "shop-orders-v2")
      assert check.(:step_id, "add-env") == []
      assert [_] = check.(:step_id, "AddEnv")
      assert check.(:pipeline_label, %{"team" => "pay"}) == []
      assert [_] = check.(:pipeline_label, %{"team" => "billing"})
      assert [_] = check.(:pipeline_label, %{})
      assert check.(:pipeline_description, "what it does") == []
      assert [_] = check.(:pipeline_description, " ")
      assert [_] = check.(:pipeline_description, nil)
      assert check.(:test_name, "adds the header") == []
      assert [_] = check.(:test_name, "Adds-Header")
      assert check.(:variable_key, "SHOP_URL") == []
      assert [_] = check.(:variable_key, "API_URL")
    end

    test "the hint names the rules on the kinds asked for, and nothing without rules", ctx do
      assert Conventions.hint(ctx.tenant.id, [:pipeline_name]) == nil

      rule!(ctx, @name_rule)

      assert Conventions.hint(ctx.tenant.id, [:pipeline_name, :step_id]) ==
               "Pipeline names here: Pipeline names are team-service, for example shop-orders."

      assert Conventions.hint(ctx.tenant.id, [:test_name]) == nil
    end
  end

  describe "a pipeline write" do
    test "a refusing rule refuses the name on create and on a rename, not on other edits", ctx do
      # Saved before the rule: still editable, and refused only on a new name.
      {:ok, old} = create_pipeline(ctx, %{name: "Legacy"})
      rule!(ctx, @name_rule)

      assert {:error, error} = create_pipeline(ctx, %{name: "Orders"})

      assert Exception.message(error) =~
               "Pipeline names are team-service (for example shop-orders)"

      {:ok, old} =
        old
        |> Ash.Changeset.for_update(:update, %{priority: 5}, authorize?: false)
        |> Ash.update()

      assert {:error, _} =
               old
               |> Ash.Changeset.for_update(:update, %{name: "Still Wrong"}, authorize?: false)
               |> Ash.update()

      assert {:ok, _} = create_pipeline(ctx, %{name: "shop-orders"})
    end

    test "a warning rule saves the pipeline with the message among its warnings", ctx do
      rule!(ctx, %{@name_rule | severity: :warn})

      assert {:ok, pipeline} = create_pipeline(ctx, %{name: "Orders"})
      assert pipeline.name == "Orders"

      result =
        Validation.validate(%{name: "Orders", host_pattern: "a.example"},
          tenant_id: ctx.tenant.id
        )

      assert result.valid
      assert "name: Pipeline names are team-service (for example shop-orders)" in result.warnings
    end

    test "only the ids of nodes a write adds are checked", ctx do
      {:ok, pipeline} =
        create_pipeline(ctx, %{
          name: "orders",
          before: [%{"id" => "oldstep", "plugin" => "set", "settings" => %{"values" => []}}]
        })

      rule!(ctx, %{@name_rule | applies_to: :step_id, example: "add-env"})

      update = fn before ->
        pipeline
        |> Ash.Changeset.for_update(:update, %{before: before}, authorize?: false)
        |> Ash.update()
      end

      old = %{"id" => "oldstep", "plugin" => "set", "settings" => %{"values" => []}}
      assert {:ok, _} = update.([old, %{old | "id" => "add-env"}])

      assert {:error, error} = update.([old, %{old | "id" => "newstep"}])
      assert Exception.message(error) =~ "before step newstep: Pipeline names are team-service"
    end

    test "an import is never refused by a convention: the rule's message is a warning", ctx do
      rule!(ctx, @name_rule)

      assert {:ok, pipeline} =
               create_pipeline(ctx, %{name: "Imported"},
                 context: ValidateSections.import_context()
               )

      assert pipeline.name == "Imported"
    end

    test "labels and the description are checked on create", ctx do
      rule!(
        ctx,
        %{
          @name_rule
          | applies_to: :pipeline_label,
            rule_kind: :required,
            rule: nil,
            message: "Every pipeline names its owner",
            example: "team-shop"
        }
        |> Map.put(:label_key, "owner")
      )

      assert {:error, error} = create_pipeline(ctx, %{name: "a"})
      assert Exception.message(error) =~ "Every pipeline names its owner"
      assert {:ok, _} = create_pipeline(ctx, %{name: "b", labels: %{"owner" => "shop"}})
    end
  end

  describe "the pipeline text tools" do
    test "a refusal lands on the name line, and a step id's on the step's line", ctx do
      rule!(ctx, @name_rule)
      rule!(ctx, %{@name_rule | applies_to: :step_id, example: "add-env"})

      text = String.replace(@pipeline, "name: shop-orders", "name: Orders")

      assert message(run(ctx, :check_pipeline_text, %{text: text})) =~
               "line 1: name: Pipeline names"

      text = String.replace(@pipeline, "- id: upstream", "- id: upstream1")
      assert message(run(ctx, :check_pipeline_text, %{text: text})) =~ ~r/line 4: .*upstream1/
    end

    test "a warning lands on the name line and is reported by the check", ctx do
      rule!(ctx, %{@name_rule | severity: :warn})
      text = String.replace(@pipeline, "name: shop-orders", "name: Orders")

      assert {:ok, %{valid: true, warnings: warnings}} =
               run(ctx, :check_pipeline_text, %{text: text})

      assert Enum.any?(warnings, &(&1 =~ "Pipeline names are team-service"))
    end

    test "get_pipeline_text's note names the rules, and the template the test-name rule", ctx do
      {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @pipeline})
      {:ok, %{note: note}} = run(ctx, :get_pipeline_text, %{pipeline_id: id})
      refute note =~ "here:"

      rule!(ctx, %{@name_rule | applies_to: :step_id, rule: "[a-z-]+", example: "add-env"})

      rule!(ctx, %{
        @name_rule
        | applies_to: :test_name,
          rule: "[a-z ]+",
          example: "adds the header",
          message: "Test names say what they prove"
      })

      {:ok, result} = run(ctx, :get_pipeline_text, %{pipeline_id: id})
      assert result.note =~ "Step ids here: Pipeline names are team-service, for example add-env."
      # The test-name rule sits above the template's test, not in the note too.
      refute result.note =~ "Test names here"

      assert result.tests_template =~
               "# Test names here: Test names say what they prove, for example adds the header."
    end

    test "a test name that breaks a refusing rule is refused on its line, nothing saved", ctx do
      rule!(ctx, %{
        @name_rule
        | applies_to: :test_name,
          rule: "[a-z ]+",
          example: "adds the header",
          message: "Test names say what they prove"
      })

      tests = """
      - name: Adds-Header
        request: {method: GET, url: http://api.shop.example/orders/1}
        answers: [{kind: upstream, status_code: 200}]
        expectations:
          assertions:
            - {type: status_code, operator: equals, value: 200}
      """

      result = run(ctx, :save_pipeline_text, %{text: @pipeline, tests: tests})
      assert message(result) =~ "line 1: Test Adds-Header: Test names say what they prove"
      assert Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false) == []
    end
  end

  describe "the needs-test rule" do
    @needs %{
      applies_to: :pipeline_needs_test,
      rule_kind: :required,
      severity: :refuse,
      message: "A new pipeline is saved with the tests that prove it"
    }

    @tests """
    - name: answers through the upstream
      request: {method: GET, url: http://api.shop.example/orders/1}
      answers: [{kind: upstream, status_code: 200}]
      expectations:
        assertions:
          - {type: status_code, operator: equals, value: 200}
    """

    test "without the rule a new pipeline saves without tests", ctx do
      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_text, %{text: @pipeline})
    end

    test "save_pipeline_text refuses a new pipeline without tests, saves it with them", ctx do
      rule!(ctx, @needs)

      result = run(ctx, :save_pipeline_text, %{text: @pipeline})
      assert message(result) =~ "Nothing was saved: A new pipeline is saved with the tests"
      assert message(result) =~ "as tests, the tests that passed in check_pipeline_text"
      assert Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false) == []

      assert {:ok, %{saved: true, pipeline_id: id}} =
               run(ctx, :save_pipeline_text, %{text: @pipeline, tests: @tests})

      # A stored pipeline keeps its stored tests: its save is not asked again.
      text = String.replace(@pipeline, "api.shop.example", "api.shop.example")

      assert {:ok, %{saved: true}} =
               run(ctx, :save_pipeline_text, %{text: text, pipeline_id: id})
    end

    test "create_pipeline and create_pipeline_from_exchange are refused the same way", ctx do
      rule!(ctx, @needs)

      result =
        run(ctx, :create_pipeline, %{name: "shop-orders", host_pattern: "api.shop.example"})

      assert message(result) =~ "Nothing was saved"
      assert message(result) =~ "save_pipeline_text with text and tests"

      result = run(ctx, :create_pipeline_from_exchange, %{exchange_id: Ecto.UUID.generate()})
      assert message(result) =~ "get_pipeline_text with exchange_id"
    end

    test "a private pipeline, which takes no request of its own, saves without tests", ctx do
      rule!(ctx, @needs)
      private = "private: true\n" <> @pipeline

      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_text, %{text: private})

      assert {:ok, _} =
               run(ctx, :create_pipeline, %{
                 name: "shop-helper",
                 host_pattern: "*",
                 private: true
               })
    end

    test "as a warning the pipeline is saved and the result says so", ctx do
      rule!(ctx, %{@needs | severity: :warn})

      assert {:ok, %{saved: true, warnings: warnings}} =
               run(ctx, :save_pipeline_text, %{text: @pipeline})

      assert Enum.any?(warnings, &(&1 =~ "A new pipeline is saved with the tests"))
    end
  end

  describe "tests and variables" do
    test "a mock's name is refused by a refusing rule and warned by a warning one", ctx do
      rule!(ctx, %{@name_rule | applies_to: :test_name, rule: "[a-z ]+", example: "orders mock"})

      args = %{
        name: "Orders-Mock",
        type: "mock",
        host_pattern: "api.shop.example",
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      }

      assert message(run(ctx, :create_test, args, TestingTools)) =~ "for example orders mock"

      [rule] = Convention.list_conventions!(tenant: ctx.tenant.id, authorize?: false)

      Convention.update_convention!(rule, %{severity: :warn},
        tenant: ctx.tenant.id,
        authorize?: false
      )

      assert {:ok, %{warnings: [warning]}} = run(ctx, :create_test, args, TestingTools)
      assert warning =~ "for example orders mock"
    end

    test "a variable's key is checked after its format", ctx do
      rule!(ctx, %{
        @name_rule
        | applies_to: :variable_key,
          rule: "SHOP_[A-Z_]+",
          example: "SHOP_URL",
          message: "Keys start with the team"
      })

      create = fn key ->
        Variable
        |> Ash.Changeset.for_create(:create, %{key: key, value: "x", is_global: true},
          tenant: ctx.tenant.id
        )
        |> Ash.create(tenant: ctx.tenant.id, authorize?: false)
      end

      assert {:error, error} = create.("API_URL")
      assert Exception.message(error) =~ "Keys start with the team"

      assert {:error, error} = create.("shop_url")
      refute Exception.message(error) =~ "Keys start with the team"

      assert {:ok, _} = create.("SHOP_URL")
    end
  end
end
