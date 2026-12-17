defmodule Alternera.Mcp.PipelineRefactorToolsTest do
  @moduledoc """
  `check_pipeline_changes`, `rename_in_pipelines`, `replace_in_pipelines`,
  `save_pipeline_changes` (`Mcp.PipelineRefactorTools`) and
  `lint_pipelines`, on the assistant eval's tenant of a hundred pipelines
  (`AssistantEval.ExploreFixture`) where they reach across it.
  """
  use Alternera.DataCase, async: true

  alias Alternera.AssistantEval
  alias Alternera.AssistantEval.ExploreFixture
  alias Alternera.Mcp.PipelineExploreTools
  alias Alternera.Mcp.PipelineExtract
  alias Alternera.Mcp.PipelineRefactorTools
  alias Alternera.Pipelines.Cache
  alias Alternera.Pipelines.Pipeline
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTestStub

  # The eval's tenant of a hundred pipelines is built once, in the
  # module's shared sandbox (`DataCase.start_shared_sandbox/0`): each test
  # rolls back to it on exit, so a test's renames and saves never reach the
  # next. Building it took most of a second, before each of its tests.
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

  defp run(ctx, resource \\ PipelineRefactorTools, action, args) do
    resource
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp refs(ctx, kind, name) do
    {:ok, result} =
      run(ctx, PipelineExploreTools, :find_pipeline_references, %{kind: kind, name: name})

    result
  end

  defp stored(ctx, name), do: AssistantEval.pipeline(ctx, name)

  defp shop_text(ctx) do
    {:ok, %{text: text}} =
      Alternera.Mcp.PipelinesTools
      |> Ash.ActionInput.for_action(:get_pipeline_text, %{pipeline: "shop"},
        actor: ctx.actor,
        tenant: ctx.tenant.id
      )
      |> Ash.run_action()

    text
  end

  describe "on the eval's tenant" do
    @describetag :eval_tenant

    test "a pipeline renamed: its name and the scripts that call it by name", ctx do
      args = %{kind: "pipeline", name: "customer lookup", new_name: "customer finder"}

      assert {:ok, preview} = run(ctx, :rename_in_pipelines, args)
      assert %{saved: false, tests_passed: true} = preview
      # The Call steps name it by id; loyalty's script by name.
      assert preview.pipelines |> Enum.map(& &1.pipeline) |> Enum.sort() ==
               ["customer lookup", "loyalty"]

      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_changes, %{rename: args})
      assert stored(ctx, "customer lookup") == nil
      assert stored(ctx, "customer finder")

      [%{"settings" => %{"source" => source}}] = stored(ctx, "loyalty").before
      assert source =~ ~s|pipeline.call("customer finder")|
      callers = refs(ctx, "pipeline", "customer finder").callers |> Enum.map(& &1.pipeline)
      assert "loyalty" in callers
      assert "orders api" in callers
    end

    test "a pipeline is not renamed to a name another has", ctx do
      assert {:error, error} =
               run(ctx, :rename_in_pipelines, %{
                 kind: "pipeline",
                 name: "customer lookup",
                 new_name: "Loyalty"
               })

      assert Exception.message(error) =~ ~s(already named "loyalty")
    end

    test "a store renamed everywhere, Lua included: previewed, then saved as one", ctx do
      args = %{kind: "store", name: "sessions", new_name: "user_sessions"}
      before = refs(ctx, "store", "sessions").pipelines

      assert {:ok, preview} = run(ctx, :rename_in_pipelines, args)
      assert %{saved: false, tests_passed: true, notes: [note]} = preview
      assert note =~ "starts empty"

      assert preview.pipelines |> Enum.map(& &1.pipeline) |> Enum.sort() == before
      assert Enum.all?(preview.pipelines, &(&1.changed and &1.diff != []))
      # Nothing is saved by a preview.
      assert refs(ctx, "store", "user_sessions").pipelines == []

      assert {:ok, %{saved: true, pipelines_saved: saved}} =
               run(ctx, :save_pipeline_changes, %{
                 rename: Map.new(args, fn {k, v} -> {to_string(k), v} end)
               })

      assert saved |> Enum.map(& &1.pipeline) |> Enum.sort() == before
      assert refs(ctx, "store", "user_sessions").pipelines == before
      assert refs(ctx, "store", "sessions").pipelines == []
    end

    test "a step renamed takes the tests' mocks of its call along", ctx do
      args = %{
        kind: "step",
        name: "fetch-customer",
        new_name: "load-customer",
        pipeline: "customer lookup"
      }

      assert {:ok, preview} = run(ctx, :rename_in_pipelines, args)
      assert %{tests_passed: true, notes: [note]} = preview
      assert note =~ "orders for a known customer"
      assert "orders api" in preview.tested_pipelines

      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_changes, %{rename: args})

      stubs = Ash.read!(PipelineTestStub, tenant: ctx.tenant.id, authorize?: false)
      assert Enum.any?(stubs, &(&1.step_id == "load-customer"))
      refute Enum.any?(stubs, &(&1.step_id == "fetch-customer"))
    end

    test "a replace across pipelines is previewed with its lines, and saved", ctx do
      args = %{pattern: "billing.internal", replacement: "billing.example", literal: true}

      assert {:ok, preview} = run(ctx, :replace_in_pipelines, args)
      assert %{saved: false, pipelines: rows} = preview
      names = rows |> Enum.map(& &1.pipeline) |> Enum.sort()
      assert "checkout" in names and "admin reports" in names
      assert Enum.all?(rows, &(&1.lines_changed >= 1))

      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_changes, %{replace: args})

      assert {:ok, %{count: 0}} =
               run(ctx, PipelineExploreTools, :grep_pipelines, %{
                 pattern: "billing.internal",
                 literal: true
               })
    end

    test "a change set whose tests fail is refused whole; allow_failing_tests saves it", ctx do
      session = ExploreFixture.yaml("session check")
      broken = String.replace(session, "name: X-Session}", "name: X-Session-State}")
      tax = ExploreFixture.yaml("tax helper")
      retaxed = String.replace(tax, "eu", "eu-west")
      refute retaxed == tax

      changes = [
        %{"pipeline" => "session check", "text" => broken},
        %{"pipeline" => "tax helper", "text" => retaxed}
      ]

      assert {:ok, checked} = run(ctx, :check_pipeline_changes, %{changes: changes})
      assert %{tests_passed: false, failing_tests: [failing]} = checked
      assert %{name: "customers need a session", pipeline: "customers api"} = failing
      assert Enum.all?(checked.pipelines, & &1.changed)

      tax_before = stored(ctx, "tax helper").updated_at
      assert {:error, error} = run(ctx, :save_pipeline_changes, %{changes: changes})
      assert Exception.message(error) =~ "customers need a session (customers api)"
      assert stored(ctx, "tax helper").updated_at == tax_before

      assert {:ok, %{saved: true, pipelines_saved: [_, _]}} =
               run(ctx, :save_pipeline_changes, %{changes: changes, allow_failing_tests: true})
    end

    test "one stale pipeline refuses the whole set", ctx do
      tax = ExploreFixture.yaml("tax helper")
      audit = ExploreFixture.yaml("audit log")
      stale = DateTime.add(stored(ctx, "audit log").updated_at, -60, :second)
      tax_before = stored(ctx, "tax helper").updated_at

      changes = [
        %{"pipeline" => "tax helper", "text" => String.replace(tax, "eu", "eu-west")},
        %{
          "pipeline" => "audit log",
          "text" => audit <> "\ndescription: Audits\n",
          "expected_updated_at" => DateTime.to_iso8601(stale)
        }
      ]

      assert {:error, error} = run(ctx, :save_pipeline_changes, %{changes: changes})
      assert Exception.message(error) =~ "nothing was"
      assert stored(ctx, "tax helper").updated_at == tax_before
    end

    test "lint finds the uncalled helpers, and a mock left behind by a step renamed by hand",
         ctx do
      assert {:ok, %{findings: findings}} = run(ctx, PipelineExploreTools, :lint_pipelines, %{})

      uncalled = for %{check: "unused_private", pipeline: name} <- findings, do: name

      assert Enum.sort(uncalled) ==
               Enum.sort(ExploreFixture.answers()[:uncalled_private].expected)

      refute Enum.any?(findings, &(&1.check == "stale_mock"))

      {:ok, %{text: lookup}} =
        Alternera.Mcp.PipelinesTools
        |> Ash.ActionInput.for_action(:get_pipeline_text, %{pipeline: "customer lookup"},
          actor: ctx.actor,
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()

      assert {:ok, _saved} =
               run(ctx, :save_pipeline_changes, %{
                 changes: [
                   %{
                     "pipeline" => "customer lookup",
                     "text" => String.replace(lookup, "fetch-customer", "load-customer")
                   }
                 ],
                 allow_failing_tests: true
               })

      assert {:ok, %{findings: [stale]}} =
               run(ctx, PipelineExploreTools, :lint_pipelines, %{checks: ["stale_mock"]})

      assert %{severity: "error", pipeline: "orders api"} = stale
      assert stale.detail =~ ~s(step "fetch-customer" of customer lookup)

      # The fixes, as a client sends them back: the stale mock deleted and
      # the uncalled private pipelines deleted, as one save.
      fixes =
        for(%{fix: fix} <- findings, fix.check == "unused_private", do: fix)
        |> Kernel.++([stale.fix])
        |> Jason.encode!()
        |> Jason.decode!()

      assert {:ok, preview} = run(ctx, :check_pipeline_changes, %{lint_fixes: fixes})
      assert Enum.all?(preview.pipelines, &(&1.action == "delete"))

      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_changes, %{lint_fixes: fixes})

      assert {:ok, %{findings: []}} =
               run(ctx, PipelineExploreTools, :lint_pipelines, %{
                 checks: ["stale_mock", "unused_private"]
               })

      assert {:error, error} = run(ctx, :save_pipeline_changes, %{lint_fixes: fixes})
      assert Exception.message(error) =~ "no longer apply"
    end

    test "inline: a Call step replaced by the called pipeline's steps, its tests' mocks moved",
         ctx do
      args = %{pipeline: "orders api", step: "customer"}

      assert {:ok, preview} = run(ctx, :inline_pipeline, args)
      assert %{saved: false, tests_passed: true, pipelines: [row]} = preview
      assert row.pipeline == "orders api"
      assert Enum.any?(row.diff, &(&1 =~ "fetch-customer"))
      assert Enum.any?(preview.notes, &(&1 =~ "now mock the caller's"))

      # Another pipeline calls it (a script), so it cannot go.
      assert {:error, error} =
               run(ctx, :inline_pipeline, Map.put(args, :delete_callee, true))

      assert Exception.message(error) =~ "customer lookup is still called by"

      assert {:ok, %{saved: true, undo: undo}} =
               run(ctx, :save_pipeline_changes, %{inline: args})

      orders = stored(ctx, "orders api")
      ids = Enum.map(orders.before, & &1["id"])
      assert "fetch-customer" in ids
      refute "customer" in ids

      # The test of orders api mocked the call inside customer lookup; it
      # mocks orders api's own step now.
      stubs = Ash.read!(PipelineTestStub, tenant: ctx.tenant.id, authorize?: false)
      assert Enum.any?(stubs, &(&1.step_id == "fetch-customer" and &1.pipeline_id == orders.id))

      # A revision that is not a whole number is refused, never read as
      # "created by the save" (which would delete the pipeline).
      json = undo |> Jason.encode!() |> Jason.decode!()

      for bad <- ["abc", "1.5", -1, true] do
        garbled = update_in(json, ["pipelines", Access.at(0), "revision"], fn _ -> bad end)
        assert {:error, error} = run(ctx, :check_pipeline_changes, %{undo: garbled})
        assert Exception.message(error) =~ "revision must be a whole number or null"
      end

      # The same pipeline twice, or an entry with neither revision.
      [first | _] = json["pipelines"]

      assert {:error, error} =
               run(ctx, :check_pipeline_changes, %{
                 undo: Map.put(json, "pipelines", [first, first])
               })

      assert Exception.message(error) =~ "more than once"

      # An id in upper case is the same pipeline.
      upper =
        Map.update!(json, "pipelines", fn [entry | rest] ->
          [Map.update!(entry, "pipeline_id", &String.upcase/1) | rest]
        end)

      assert {:ok, _preview} = run(ctx, :check_pipeline_changes, %{undo: upper})

      no_id = Map.delete(first, "pipeline_id")

      assert {:error, error} =
               run(ctx, :check_pipeline_changes, %{undo: Map.put(json, "pipelines", [no_id])})

      assert Exception.message(error) =~ "needs the pipeline_id"

      neither = %{first | "revision" => nil, "saved_revision" => nil}

      assert {:error, error} =
               run(ctx, :check_pipeline_changes, %{undo: Map.put(json, "pipelines", [neither])})

      assert Exception.message(error) =~ "both null"

      # Mocks not as the save returned them are refused, not crashed on.
      [mock | _] = json["mocks"]

      for bad <- [
            ["x"],
            [%{"step_id" => "a"}],
            "x",
            [Map.delete(mock, "saved")],
            [Map.put(mock, "saved", %{})],
            [mock, mock]
          ] do
        assert {:error, error} =
                 run(ctx, :check_pipeline_changes, %{undo: Map.put(json, "mocks", bad)})

        assert Exception.message(error) =~ "undo.mocks"
      end

      # A mock moved again since the save is not put back over that.
      moved = Enum.find(stubs, &(&1.step_id == "fetch-customer" and &1.pipeline_id == orders.id))

      moved =
        moved
        |> Ash.Changeset.for_update(:edit, %{step_id: "elsewhere"})
        |> Ash.update!(tenant: ctx.tenant.id, authorize?: false)

      assert {:error, error} = run(ctx, :save_pipeline_changes, %{undo: json})
      assert Exception.message(error) =~ "Test mocks changed again since the save"
      assert "fetch-customer" in Enum.map(stored(ctx, "orders api").before, & &1["id"])

      moved
      |> Ash.Changeset.for_update(:edit, %{step_id: "fetch-customer"})
      |> Ash.update!(tenant: ctx.tenant.id, authorize?: false)

      # Undone: the Call step back, the mock pointing into customer lookup again.
      assert {:ok, %{saved: true, tests_passed: true}} =
               run(ctx, :save_pipeline_changes, %{undo: json})

      assert "customer" in Enum.map(stored(ctx, "orders api").before, & &1["id"])
      lookup_id = stored(ctx, "customer lookup").id
      stubs = Ash.read!(PipelineTestStub, tenant: ctx.tenant.id, authorize?: false)
      assert Enum.any?(stubs, &(&1.step_id == "fetch-customer" and &1.pipeline_id == lookup_id))
    end
  end

  describe "extract" do
    setup ctx do
      AssistantEval.pipeline!(ctx, """
      name: shop
      host_pattern: shop.example
      before:
        - id: region
          plugin: set
          configuration:
            values:
              - {to: {in: vars, name: region}, from: {in: request_headers, name: X-Region}}
        - id: tag
          plugin: set
          configuration:
            values:
              - {to: {in: request_headers, name: X-Tag}, value: 'r-${var.region}'}
        - id: stamp
          plugin: set
          configuration:
            values:
              - {to: {in: request_headers, name: X-Stamp}, value: v1}
      implementation:
        - id: upstream
          type: upstream
      """)

      :ok
    end

    test "moves steps into a private pipeline, their variable reads made inputs", ctx do
      args = %{pipeline: "shop", steps: ["tag", "stamp"], name: "tagging"}

      assert {:ok, preview} = run(ctx, :extract_pipeline, args)
      assert %{saved: false, pipelines: rows} = preview
      assert Enum.map(rows, & &1.pipeline) |> Enum.sort() == ["shop", "tagging"]
      assert Enum.find(rows, &(&1.pipeline == "tagging")).action == "create"
      assert Enum.any?(preview.notes, &(&1 =~ "passed as inputs of the same name: region"))
      assert stored(ctx, "tagging") == nil

      assert {:ok, %{saved: true, pipelines_saved: saved}} =
               run(ctx, :save_pipeline_changes, %{extract: args})

      assert Enum.any?(saved, &(&1[:created] == true and &1.pipeline == "tagging"))

      tagging = stored(ctx, "tagging")
      assert tagging.private
      assert inspect(tagging.before) =~ "${input.region}"
      refute inspect(tagging.before) =~ "${var.region}"

      shop = stored(ctx, "shop")

      assert [%{"id" => "region"}, %{"id" => "call-tagging", "plugin" => "call"} = call] =
               shop.before

      assert call["settings"]["pipeline_id"] == to_string(tagging.id)
      assert call["settings"]["inputs"] == [%{"name" => "region", "value" => "${var.region}"}]
    end

    test "a save's undo restores it: the new pipeline deleted, the old steps back", ctx do
      before = stored(ctx, "shop").before
      args = %{pipeline: "shop", steps: ["tag", "stamp"], name: "tagging"}
      assert {:ok, %{undo: undo}} = run(ctx, :save_pipeline_changes, %{extract: args})

      # As a client sends it back: JSON.
      undo = undo |> Jason.encode!() |> Jason.decode!()

      assert {:ok, preview} = run(ctx, :check_pipeline_changes, %{undo: undo})
      assert %{saved: false, pipelines: rows} = preview
      assert Enum.find(rows, &(&1.pipeline == "tagging")).action == "delete"

      assert {:ok, %{saved: true, undo: redo}} = run(ctx, :save_pipeline_changes, %{undo: undo})
      assert stored(ctx, "tagging") == nil
      assert stored(ctx, "shop").before == before

      # Undoing the undo brings the extract back, the new pipeline with its id.
      assert {:ok, %{saved: true}} =
               run(ctx, :save_pipeline_changes, %{
                 undo: redo |> Jason.encode!() |> Jason.decode!()
               })

      assert [_, %{"plugin" => "call"}] = stored(ctx, "shop").before
      assert stored(ctx, "tagging")
    end

    test "an undo refuses a pipeline saved again since", ctx do
      args = %{pipeline: "shop", steps: ["tag", "stamp"], name: "tagging"}
      assert {:ok, %{undo: undo}} = run(ctx, :save_pipeline_changes, %{extract: args})

      {:ok, %{text: text}} =
        Alternera.Mcp.PipelinesTools
        |> Ash.ActionInput.for_action(:get_pipeline_text, %{pipeline: "shop"},
          actor: ctx.actor,
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()

      assert {:ok, %{saved: true}} =
               run(ctx, :save_pipeline_changes, %{
                 changes: [%{"pipeline" => "shop", "text" => text <> "description: later\n"}]
               })

      assert {:error, error} = run(ctx, :save_pipeline_changes, %{undo: undo})
      assert Exception.message(error) =~ "shop was saved again since"
      assert stored(ctx, "tagging")
    end

    test "the new pipeline's text names the client a moved step acts as", ctx do
      client =
        TestHelpers.create_client(ctx.tenant, %{
          display_name: "stock pipelines",
          pipelines_may_act_as: true
        })

      AssistantEval.pipeline!(ctx, """
      name: stock
      host_pattern: stock.example
      before:
        - id: fetch
          plugin: request
          configuration:
            url: https://stock.example/items
            as_client_id: #{client.id}
      implementation:
        - id: upstream
          type: upstream
      """)

      assert {:ok, %{changes: changes}} =
               PipelineExtract.plan_extract(
                 %{pipeline: "stock", steps: ["fetch"], name: "fetching"},
                 %{actor: ctx.actor, tenant: ctx.tenant.id}
               )

      created = Enum.find(changes, &(&1[:create] == true))
      # The YAML writer quotes an id that reads as a number (`0b7e…`, `12e4…`).
      assert created.text =~ ~r/as_client_id: '?#{client.id}'?\n/
      assert created.text =~ "as_client_name: stock pipelines"
      refute created.text =~ "tenant_id"
    end

    test "refuses steps whose variable the pipeline reads after them", ctx do
      assert {:error, error} =
               run(ctx, :extract_pipeline, %{pipeline: "shop", steps: ["region"], name: "regions"})

      assert Exception.message(error) =~ "writes variable region"

      assert {:error, error} =
               run(ctx, :extract_pipeline, %{
                 pipeline: "shop",
                 steps: ["region", "stamp"],
                 name: "x"
               })

      assert Exception.message(error) =~ "not in a row"
    end

    test "a change set creates and deletes pipelines", ctx do
      text = """
      name: helper
      host_pattern: shop.example
      private: true
      before:
        - id: mark
          plugin: set
          configuration:
            values:
              - {to: {in: request_headers, name: X-Helper}, value: yes}
      """

      assert {:ok, %{saved: true, pipelines_saved: [created]}} =
               run(ctx, :save_pipeline_changes, %{
                 changes: [%{"pipeline" => "helper", "text" => text, "create" => true}]
               })

      assert created.created
      assert stored(ctx, "helper").private

      assert {:error, error} =
               run(ctx, :save_pipeline_changes, %{
                 changes: [%{"pipeline" => "helper", "text" => text, "create" => true}]
               })

      assert Exception.message(error) =~ "a pipeline of that name exists"

      assert {:ok, %{saved: true, pipelines_saved: [%{deleted: true}]}} =
               run(ctx, :save_pipeline_changes, %{
                 changes: [%{"pipeline" => "helper", "delete" => true}]
               })

      assert stored(ctx, "helper") == nil
    end

    test "replay runs the change old and new on the exchanges the pipeline ran on", ctx do
      shop = stored(ctx, "shop")

      for region <- ["eu", "us"] do
        exchange =
          Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
            url: "https://shop.example/cart",
            request_headers: %{"x-region" => region}
          })

        Alternera.Pipelines.PipelineExecution
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          pipeline_id: shop.id,
          exchange_id: exchange.id,
          method: "GET",
          original_url: exchange.url,
          transformed_url: exchange.url,
          conditions_matched: true,
          summary: %{"steps" => []},
          execution_time_us: 900,
          success: true
        })
        |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
      end

      text = shop_text(ctx)
      changed = String.replace(text, "value: v1", "value: v2")
      assert changed != text

      assert {:ok, %{replay: [replay]}} =
               run(ctx, :check_pipeline_changes, %{
                 changes: [%{"pipeline" => "shop", "text" => changed}],
                 replay: 5
               })

      assert %{pipeline: "shop", replayed: 2, same: 0, differ: [first, _second]} = replay
      assert Enum.any?(first.differences, &(&1 =~ ~r/request headers differ: x-stamp/i))
      refute Enum.any?(first.differences, &(&1 =~ "v1" or &1 =~ "v2"))

      # A change that answers the same reads as such.
      described = text <> "description: same answers\n"

      assert {:ok, %{replay: [%{replayed: 2, same: 2, differ: []}]}} =
               run(ctx, :check_pipeline_changes, %{
                 changes: [%{"pipeline" => "shop", "text" => described}],
                 replay: 5
               })
    end

    test "a key of a step's output renamed with what reads it", ctx do
      AssistantEval.pipeline!(ctx, """
      name: totals
      host_pattern: totals.example
      before:
        - id: calc
          plugin: script
          configuration:
            source: |
              outputs.total = 1
              return nil
            outputs:
              - {name: total, type: number}
        - id: show
          plugin: set
          configuration:
            values:
              - {to: {in: vars, name: total}, value: '${steps.calc.outputs.total}'}
      implementation:
        - id: upstream
          type: upstream
      """)

      args = %{
        kind: "step_output",
        pipeline: "totals",
        step: "calc",
        name: "total",
        new_name: "sum"
      }

      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_changes, %{rename: args})

      [calc, show] = stored(ctx, "totals").before
      assert calc["settings"]["source"] =~ "outputs.sum = 1"
      assert [%{"name" => "sum"}] = calc["settings"]["outputs"]
      assert inspect(show["settings"]) =~ "${steps.calc.outputs.sum}"
    end

    test "replay says when the pipeline ran on no recorded exchange", ctx do
      changed = ctx |> shop_text() |> String.replace("value: v1", "value: v2")

      assert {:ok, %{replay: [%{replayed: 0, differ: [], note: note}]}} =
               run(ctx, :check_pipeline_changes, %{
                 changes: [%{"pipeline" => "shop", "text" => changed}],
                 replay: 3
               })

      assert note =~ "No recorded exchange"
    end
  end

  test "an input renamed in its pipeline and in each caller's Call step", ctx do
    greeter =
      AssistantEval.pipeline!(ctx, """
      name: greeter
      host_pattern: greeter.internal
      private: true
      parameters:
        - {name: who, type: text}
      before:
        - id: greet
          plugin: set
          configuration:
            values:
              - {to: {in: request_headers, name: X-Greeting}, value: 'hello ${input.who}'}
      implementation:
        - id: upstream
          type: upstream
      """)

    AssistantEval.pipeline!(
      ctx,
      """
      name: front
      host_pattern: front.example
      before:
        - id: hello
          plugin: call
          configuration:
            pipeline_name: greeter
            inputs:
              - {name: who, value: world}
      implementation:
        - id: upstream
          type: upstream
      """,
      %{"greeter" => to_string(greeter.id)}
    )

    args = %{kind: "input", name: "who", new_name: "person", pipeline: "greeter"}
    assert {:ok, preview} = run(ctx, :rename_in_pipelines, args)
    assert preview.pipelines |> Enum.map(& &1.pipeline) |> Enum.sort() == ["front", "greeter"]

    assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_changes, %{rename: args})

    greeter = stored(ctx, "greeter")
    assert [%{"name" => "person"}] = greeter.parameters
    assert inspect(greeter.before) =~ "${input.person}"
    assert inspect(stored(ctx, "front").before) =~ ~s("name" => "person")
  end

  test "a name nothing uses, and a step the pipeline lacks, are refused", ctx do
    AssistantEval.pipeline!(ctx, """
    name: lone
    host_pattern: lone.example
    implementation:
      - id: upstream
        type: upstream
    """)

    assert {:error, error} =
             run(ctx, :rename_in_pipelines, %{kind: "store", name: "nowhere", new_name: "x"})

    assert Exception.message(error) =~ "nothing to rename"

    assert {:error, error} =
             run(ctx, :rename_in_pipelines, %{
               kind: "step",
               name: "missing",
               new_name: "x",
               pipeline: "lone"
             })

    assert Exception.message(error) =~ ~s(lone has no step "missing")

    assert {:error, error} = run(ctx, :save_pipeline_changes, %{})
    assert Exception.message(error) =~ "exactly one"
    assert Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false) |> length() == 1
  end

  describe "lint's own checks" do
    alias Alternera.Pipelines.Explore.Lint

    defp lint(ctx, checks, extra \\ %{}) do
      {:ok, %{findings: findings}} =
        run(ctx, PipelineExploreTools, :lint_pipelines, Map.put(extra, :checks, checks))

      findings
    end

    defp set_steps(ids) do
      Enum.map_join(ids, "", fn id ->
        """
          - id: #{id}
            plugin: set
            configuration:
              values:
                - {to: {in: request_headers, name: X-#{String.capitalize(id)}}, value: '1'}
        """
      end)
    end

    test "a private pipeline that is called and has no call tests is untested", ctx do
      helper =
        AssistantEval.pipeline!(ctx, """
        name: client header
        host_pattern: '*'
        private: true
        before:
        #{set_steps(["client"])}
        """)

      AssistantEval.pipeline!(ctx, """
      name: lonely helper
      host_pattern: '*'
      private: true
      before:
      #{set_steps(["lonely"])}
      """)

      AssistantEval.pipeline!(
        ctx,
        """
        name: orders
        host_pattern: orders.shop.example
        before:
          - id: shared
            plugin: call
            configuration:
              pipeline_name: client header
        implementation:
          - id: upstream
            type: upstream
        """,
        %{"client header" => helper.id}
      )

      findings = lint(ctx, ["untested"])
      by_pipeline = Map.new(findings, &{&1.pipeline, &1.detail})

      assert by_pipeline["client header"] =~ "called by 1, and has no call tests"
      assert by_pipeline["orders"] =~ "has no tests"
      # Called by no one: `unused_private`'s, not this check's.
      refute Map.has_key?(by_pipeline, "lonely helper")
    end

    test "a pipeline behind one that matches its hosts first never runs", ctx do
      AssistantEval.pipeline!(ctx, """
      name: every shop
      host_pattern: '*.shop.example'
      priority: 10
      implementation:
        - id: upstream
          type: upstream
      """)

      AssistantEval.pipeline!(ctx, """
      name: cart
      host_pattern: cart.shop.example
      priority: 50
      implementation:
        - id: upstream
          type: upstream
      """)

      AssistantEval.pipeline!(ctx, """
      name: other host
      host_pattern: shop.example
      priority: 50
      implementation:
        - id: upstream
          type: upstream
      """)

      assert [finding] = lint(ctx, ["shadowed"])
      assert %{pipeline: "cart", severity: "warning"} = finding
      assert finding.detail =~ "every shop"
    end

    test "runs of steps repeated across pipelines, the longest run once", ctx do
      for {name, prefix} <- [{"north", "n"}, {"south", "s"}] do
        AssistantEval.pipeline!(ctx, """
        name: #{name}
        host_pattern: #{name}.example
        before:
        #{set_steps(["#{prefix}a", "#{prefix}b", "#{prefix}c"]) |> String.replace(~r/X-[NS]/, "X-")}
        implementation:
          - id: upstream
            type: upstream
        """)
      end

      assert [finding] = lint(ctx, ["duplicate_steps"])
      assert finding.detail =~ "3 steps are the same"
      assert finding.detail =~ "north (na, nb, nc)"
      assert finding.detail =~ "south (sa, sb, sc)"
    end

    test "traffic: idle pipelines and steps no sampled execution ran" do
      old = DateTime.add(DateTime.utc_now(), -90, :day)

      lists = %{
        before: [
          %{"id" => "tag", "plugin" => "set", "settings" => %{}},
          %{"id" => "rare", "plugin" => "set", "settings" => %{}}
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      }

      busy = Map.merge(%{id: "p1", name: "busy", inserted_at: old, host_pattern: "a"}, lists)
      idle = %{id: "p2", name: "idle", inserted_at: old, host_pattern: "b"}
      young = %{id: "p3", name: "young", inserted_at: DateTime.utc_now(), host_pattern: "c"}

      traffic = %{
        days: 30,
        matched: %{"p1" => 40},
        sampled: %{"p1" => {Lint.min_sample(), MapSet.new(["tag"])}}
      }

      findings =
        Lint.run([busy, idle, young], [],
          checks: ["no_traffic", "unreached_step"],
          traffic: traffic
        )

      assert [
               %{check: "no_traffic", pipeline: "idle"},
               %{check: "unreached_step", pipeline: "busy"} = step
             ] =
               findings

      assert step.detail =~ "Step rare"
      # No traffic read: no finding.
      assert Lint.run([busy, idle], [], checks: ["no_traffic", "unreached_step"]) == []
    end

    test "the traffic checks read the tenant's executions", ctx do
      AssistantEval.pipeline!(ctx, """
      name: sampled
      host_pattern: sampled.example
      before:
      #{set_steps(["tag", "rare"])}
      implementation:
        - id: upstream
          type: upstream
      """)

      pipeline = stored(ctx, "sampled")

      for _ <- 1..Lint.min_sample() do
        Alternera.Pipelines.PipelineExecution
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          pipeline_id: pipeline.id,
          method: "GET",
          original_url: "https://sampled.example/",
          transformed_url: "https://sampled.example/",
          conditions_matched: true,
          summary: %{
            "steps" => [
              %{"id" => "tag", "plugin" => "set", "outcome" => "applied"},
              %{"id" => "rare", "plugin" => "set", "outcome" => "skipped"}
            ]
          },
          execution_time_us: 900,
          success: true
        })
        |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
      end

      assert [%{pipeline: "sampled", detail: detail}] = lint(ctx, ["unreached_step"])
      assert detail =~ "Step rare ran on none of its last #{Lint.min_sample()}"
      # No pipeline metrics: nothing reads as idle.
      assert lint(ctx, ["no_traffic"]) == []
    end

    test "an input no step reads is dropped by its fix", ctx do
      AssistantEval.pipeline!(ctx, """
      name: helper
      host_pattern: helper.example
      private: true
      parameters:
        - {name: region, kind: input}
      implementation:
        - id: upstream
          type: upstream
      """)

      assert [%{fix: fix}] = lint(ctx, ["unused_parameter"])
      assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_changes, %{lint_fixes: [fix]})
      assert stored(ctx, "helper").parameters in [nil, []]
    end
  end

  describe "tests from traffic" do
    test "a test saved from an exchange the pipeline ran on", ctx do
      AssistantEval.pipeline!(ctx, """
      name: shop
      host_pattern: shop.example
      implementation:
        - id: upstream
          type: upstream
      """)

      shop = stored(ctx, "shop")

      exchange =
        Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
          url: "https://shop.example/cart",
          applied_pipeline_ids: [shop.id]
        })

      Alternera.Pipelines.PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        pipeline_id: shop.id,
        exchange_id: exchange.id,
        method: "GET",
        original_url: exchange.url,
        transformed_url: exchange.url,
        conditions_matched: true,
        summary: %{"steps" => []},
        execution_time_us: 900,
        success: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

      assert {:ok, result} = run(ctx, :create_pipeline_tests_from_traffic, %{})
      assert %{created: [created], skipped: []} = result
      assert %{pipeline: "shop", exchange_id: id} = created
      assert id == exchange.id

      # Tested now: nothing left to do.
      assert {:ok, %{created: [], skipped: []}} =
               run(ctx, :create_pipeline_tests_from_traffic, %{})
    end
  end
end
