defmodule Alternera.Mcp.PipelineExploreToolsTest do
  @moduledoc """
  `grep_pipelines` and `find_pipeline_references`
  (`Mcp.PipelineExploreTools`). Each question the assistant eval's
  `explore` tasks ask about `AssistantEval.ExploreFixture`'s hundred
  pipelines is answered by one call here, with the names the fixture says
  a right answer gives: the tools are checked, and so is the eval's
  answer key, against the finders the save uses.
  """
  use Alternera.DataCase, async: true

  alias Alternera.AssistantEval
  alias Alternera.AssistantEval.ExploreFixture
  alias Alternera.ExportImport.PipelineText
  alias Alternera.Mcp.PipelineExploreTools
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.Cache
  alias Alternera.Pipelines.Explore.Grep
  alias Alternera.Pipelines.Flow
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  # The eval's tenant of a hundred pipelines is built once, in the
  # module's shared sandbox (`DataCase.start_shared_sandbox/0`): each test
  # rolls back to it on exit. Building it took most of a second, before
  # each of its tests.
  setup_all do
    shared = Alternera.DataCase.start_shared_sandbox()
    eval = tenant()
    ExploreFixture.build!(eval)
    Map.put(shared, :eval, eval)
  end

  setup ctx do
    if ctx[:eval_tenant] do
      # The pipelines cache is no part of the rollback: drop what the test
      # left in it for the tenant.
      tenant_id = ctx.eval.tenant.id
      on_exit(fn -> Cache.forget_tenant(tenant_id) end)
      ctx.eval
    else
      tenant()
    end
  end

  defp tenant do
    tenant = TestHelpers.create_tenant()
    AssistantEval.tenant_conventions!(tenant)
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(ctx, action, args) do
    PipelineExploreTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp run_text(ctx, action, args) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp expected(question), do: Enum.sort(ExploreFixture.answers()[question].expected)

  describe "on the eval's tenant" do
    @describetag :eval_tenant

    test "answers each explore question in one call", ctx do
      # Every pipeline with a Request step of its own.
      assert {:ok, %{pipelines: request}} =
               run(ctx, :find_pipeline_references, %{kind: "plugin", name: "request"})

      assert request == expected(:request_steps)

      # Who ends up running audit log, through other pipelines and Lua too.
      assert {:ok, %{callers: callers, indirect_callers: indirect}} =
               run(ctx, :find_pipeline_references, %{
                 kind: "pipeline",
                 name: "audit log",
                 transitive: true
               })

      assert Enum.sort(Enum.map(callers ++ indirect, & &1.pipeline)) == expected(:audit_callers)
      assert %{through: ["customer lookup"]} = Enum.find(indirect, &(&1.pipeline == "loyalty"))
      assert %{form: "script", step: "log-it"} = Enum.find(callers, &(&1.pipeline == "refunds"))

      # Who reads and writes the sessions store, a Script's store calls too.
      assert {:ok, %{pipelines: sessions, places: places}} =
               run(ctx, :find_pipeline_references, %{kind: "store", name: "sessions"})

      assert sessions == expected(:session_store)
      assert %{role: "write"} = Enum.find(places, &(&1.pipeline == "token refresh"))
      assert %{role: "read"} = Enum.find(places, &(&1.pipeline == "wishlist"))

      # A host: grep finds the URLs, and names the description that only
      # mentions it as a description.
      assert {:ok, %{matches: matches}} =
               run(ctx, :grep_pipelines, %{pattern: "billing.internal", literal: true})

      {descriptions, urls} = Enum.split_with(matches, &(&1.field == "description"))

      assert urls |> Enum.map(& &1.pipeline) |> Enum.uniq() |> Enum.sort() ==
               expected(:billing_host)

      assert Enum.map(descriptions, & &1.pipeline) == ["admin reports"]
      assert %{step: "charge", field: "before"} = Enum.find(urls, &(&1.pipeline == "checkout"))

      # A secret, in a header template or in Lua.
      assert {:ok, %{pipelines: secret}} =
               run(ctx, :find_pipeline_references, %{kind: "secret", name: "PAYMENT_API_KEY"})

      assert secret == expected(:payment_secret)

      # Private pipelines nothing calls: the overview, read once.
      assert {:ok, %{pipelines: overview}} =
               run(ctx, :find_pipeline_references, %{kind: "pipeline"})

      uncalled = for %{private: true, callers: []} = row <- overview, do: row.pipeline
      assert uncalled == expected(:uncalled_private)

      # The tests that mock a step's call, wherever the step is.
      assert {:ok, %{mocked_by: mocks}} =
               run(ctx, :find_pipeline_references, %{kind: "step", name: "fetch-customer"})

      assert [
               %{
                 test: "orders for a known customer",
                 test_pipeline: "orders api",
                 step_pipeline: "customer lookup"
               }
             ] = mocks
    end

    test "every test of the tenant passes on its stored pipelines", ctx do
      # The `review` tasks change a pipeline and expect a caller's test to
      # catch it: a test already failing would catch nothing.
      tests =
        PipelineTest
        |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
        |> Ash.load!(:stubs, tenant: ctx.tenant.id, authorize?: false)

      assert length(tests) == 3

      for test <- tests do
        assert %{outcome: :passed} = PipelineTests.run(test, ctx.tenant.id), test.name
      end
    end

    test "the review task's change of session check fails its caller's test", ctx do
      # `review_breaks_caller` says the change breaks customers api: its
      # test fails with the changed helper in place of the stored one.
      {:ok, fields} =
        "session check"
        |> ExploreFixture.yaml()
        |> String.replace("name: X-Session}", "name: X-Session-State}")
        |> PipelineText.parse()

      stored = AssistantEval.pipeline(ctx, "session check")

      changed =
        Map.merge(stored, Map.new(Flow.keys(), &{&1, Map.fetch!(fields, Atom.to_string(&1))}))

      pipelines =
        ctx.tenant.id
        |> PipelineTests.tenant_pipelines()
        |> Enum.reject(&(&1.id == stored.id))
        |> Kernel.++([changed])

      [test] =
        PipelineTest
        |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
        |> Enum.filter(&(&1.name == "customers need a session"))
        |> Ash.load!(:stubs, tenant: ctx.tenant.id, authorize?: false)

      assert %{outcome: :passed} = PipelineTests.run(test, ctx.tenant.id)
      assert %{outcome: :failed} = PipelineTests.run(test, ctx.tenant.id, pipelines: pipelines)
    end

    test "check_pipeline_text runs the callers' tests and names what a save drops", ctx do
      text = ExploreFixture.yaml("session check")
      changed = String.replace(text, "name: X-Session}", "name: X-Session-State}")

      # By name: no pipeline_id needed.
      assert {:ok, %{text: _stored_text, pipeline_id: id}} =
               run_text(ctx, :get_pipeline_text, %{pipeline: "session check"})

      assert id == AssistantEval.pipeline(ctx, "session check").id

      # Unchanged, the caller's test passes and nothing is removed.
      assert {:ok, result} =
               run_text(ctx, :check_pipeline_text, %{pipeline: "session check", text: text})

      assert %{callers: ["customers api"], caller_tests_passed: true} = result
      refute Map.has_key?(result, :removes)

      # The header renamed: the caller's test fails, and the warning says so.
      assert {:ok, %{caller_tests_passed: false, caller_tests: [failed], warnings: warnings}} =
               run_text(ctx, :check_pipeline_text, %{pipeline: "session check", text: changed})

      assert %{name: "customers need a session", pipeline: "customers api", outcome: :failed} =
               failed

      assert Enum.any?(warnings, &(&1 =~ "customers need a session (customers api)"))

      # A text that leaves the Implementation out would empty it.
      [without, _rest] = String.split(changed, "implementation:")

      assert {:ok, %{removes: ["implementation: upstream (upstream)"], warnings: warnings}} =
               run_text(ctx, :check_pipeline_text, %{pipeline: "session check", text: without})

      assert Enum.any?(warnings, &(&1 =~ "saved empty"))

      # A caller through another pipeline counts: audit log is reached
      # from orders api through customer lookup.
      assert {:ok, %{callers: callers}} =
               run_text(ctx, :check_pipeline_text, %{
                 pipeline: "audit log",
                 text: ExploreFixture.yaml("audit log")
               })

      assert Enum.sort(callers) == [
               "checkout",
               "customer lookup",
               "loyalty",
               "orders api",
               "refunds"
             ]
    end

    test "grep reports each matching pipeline with its count, and the count alone", ctx do
      assert {:ok, %{pipelines: rows, count: count, searched: searched}} =
               run(ctx, :grep_pipelines, %{pattern: "X-Region", output: "pipelines"})

      assert searched > 100
      assert length(rows) > 80
      assert count == Enum.sum(Enum.map(rows, & &1.matches))

      assert {:ok, %{count: ^count}} =
               run(ctx, :grep_pipelines, %{pattern: "X-Region", output: "count"})

      # Each row says where its hits are, so a mention in a description
      # is told from a step that uses the text.
      assert {:ok, %{pipelines: billing}} =
               run(ctx, :grep_pipelines, %{pattern: "billing.internal", output: "pipelines"})

      assert %{in: ["description"]} = Enum.find(billing, &(&1.pipeline == "admin reports"))
      assert %{in: ["before/charge"]} = Enum.find(billing, &(&1.pipeline == "checkout"))
    end

    test "grep searches the tests' text, each hit with its test", ctx do
      assert {:ok, %{matches: [hit]}} =
               run(ctx, :grep_pipelines, %{pattern: "/orders/1", in: "tests"})

      assert %{pipeline: "orders api", in: "tests", test: "orders for a known customer"} = hit
    end
  end

  test "grep places a hit in a nested step, with the lines around it", ctx do
    AssistantEval.pipeline!(ctx, """
    name: nested
    host_pattern: nested.example
    before:
      - id: guard
        type: try
        steps:
          - id: inner-set
            plugin: set
            configuration:
              values:
                - {to: {in: request_headers, name: X-Deep}, value: found}
        catches:
          - errors: [timeout]
            steps: []
            then: continue
      - id: after-try
        plugin: set
        configuration:
          values:
            - {to: {in: request_headers, name: X-Shallow}, value: other}
    implementation:
      - id: upstream
        type: upstream
    """)

    assert {:ok, %{matches: [deep]}} =
             run(ctx, :grep_pipelines, %{pattern: "X-Deep", context: 1})

    assert %{field: "before", step: "inner-set", before: [_], after: [_]} = deep

    assert {:ok, %{matches: [shallow]}} = run(ctx, :grep_pipelines, %{pattern: "X-Shallow"})
    assert %{step: "after-try"} = shallow
  end

  test "a line longer than the cap, cut inside a character, is still searched" do
    # 1,999 ASCII bytes, then "é" (2 bytes) across the 2,000-byte cut.
    line = String.duplicate("a", 1_999) <> "é tail"
    {:ok, regex} = Grep.compile("a+")
    document = %{pipeline: "p", pipeline_id: "1", kind: :pipeline, text: line}

    assert %{count: 1, timed_out: false} = Grep.search([document], regex)
  end

  test "a search past its time budget stops, saying so, within a document too" do
    {:ok, regex} = Grep.compile("x")
    document = %{pipeline: "p", pipeline_id: "1", kind: :pipeline, text: "x\nx\nx"}

    assert %{timed_out: true, count: 0} = Grep.search([document], regex, time_budget_ms: -1)
    assert %{timed_out: false, count: 3} = Grep.search([document], regex)
  end

  test "a pattern that does not compile, and an unknown kind, are refused", ctx do
    assert {:error, error} = run(ctx, :grep_pipelines, %{pattern: "(unclosed"})
    assert Exception.message(error) =~ "does not compile"

    assert {:error, error} = run(ctx, :find_pipeline_references, %{kind: "widget"})
    assert Exception.message(error) =~ "Unknown kind"
  end

  test "a literal search with regex escapes and no hit says why", ctx do
    AssistantEval.pipeline!(ctx, """
    name: billing
    host_pattern: billing.internal
    implementation:
      - id: upstream
        type: upstream
    """)

    assert {:ok, %{count: 0, hint: hint}} =
             run(ctx, :grep_pipelines, %{pattern: "billing\\.internal", literal: true})

    assert hint =~ "backslashes"

    assert {:ok, %{count: 1}} = run(ctx, :grep_pipelines, %{pattern: "billing\\.internal"})

    assert {:ok, %{count: 1}} =
             run(ctx, :grep_pipelines, %{pattern: "billing.internal", literal: true})
  end

  test "a pipeline that does not exist is named in the refusal", ctx do
    assert {:error, error} =
             run(ctx, :find_pipeline_references, %{kind: "pipeline", name: "nowhere"})

    assert Exception.message(error) =~ ~s(No pipeline is named or has the id "nowhere")
  end

  test "a plugin's references say what turning it off would take down", ctx do
    Alternera.Pipelines.Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      name: "gated",
      host_pattern: "api.example.com",
      before: [
        %{"id" => "must", "plugin" => "fail", "settings" => %{"message" => "no"}},
        %{
          "id" => "may",
          "plugin" => "fail",
          "on_error" => "continue",
          "settings" => %{"message" => "no"}
        },
        %{"id" => "parked", "plugin" => "fail", "enabled" => false, "settings" => %{}}
      ]
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    assert {:ok, %{if_turned_off: impact}} =
             run(ctx, :find_pipeline_references, %{kind: "plugin", name: "fail"})

    assert %{failing_steps: 1, skipped_steps: 1, pipelines: [%{pipeline: "gated", steps: steps}]} =
             impact

    assert steps == [%{step: "must", effect: "failing"}, %{step: "may", effect: "skipped"}]
    assert %{pipelines: [%{called_by: []}], caught_steps: 0} = impact

    # The pipeline argument narrows it as it narrows the places.
    Alternera.Pipelines.Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      name: "elsewhere",
      host_pattern: "other.example.com",
      before: [%{"id" => "also", "plugin" => "fail", "settings" => %{"message" => "no"}}]
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    assert {:ok, %{if_turned_off: %{pipelines: [%{pipeline: "elsewhere"}], failing_steps: 1}}} =
             run(ctx, :find_pipeline_references, %{
               kind: "plugin",
               name: "fail",
               pipeline: "elsewhere"
             })

    # Only a named plugin's answer carries it.
    assert {:ok, overview} = run(ctx, :find_pipeline_references, %{kind: "plugin"})
    refute Map.has_key?(overview, :if_turned_off)
  end
end
