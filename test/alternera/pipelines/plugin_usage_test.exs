defmodule Alternera.Pipelines.PluginUsageTest do
  @moduledoc "`Pipelines.PluginUsage`: which stored pipelines hold steps of which plugins."
  use Alternera.DataCase, async: true

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginUsage
  alias Alternera.Pipelines.Revisions
  alias Alternera.Repo
  alias Alternera.TestHelpers

  # The steps are written straight to the row: the usage is read from what
  # is stored, whatever the save's checks would say of the settings.
  defp create(tenant, name, sections) do
    pipeline =
      %{tenant_id: tenant.id, name: name}
      |> PipelineFactory.pipeline_attrs()
      |> then(
        &Ash.Changeset.for_create(Pipeline, :create, &1, authorize?: false, tenant: tenant.id)
      )
      |> Ash.create!(tenant: tenant.id)

    for {section, steps} <- sections do
      from(p in "pipelines", where: p.id == type(^pipeline.id, Ecto.UUID))
      |> update([p], set: [{^section, fragment("?::text::jsonb", ^Jason.encode!(steps))}])
      |> Repo.update_all([])
    end

    pipeline
  end

  defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

  setup do
    one = TestHelpers.create_tenant()
    two = TestHelpers.create_tenant()

    create(one, "sets", %{before: [step("set", %{"values" => []})]})

    create(two, "nested", %{
      implementation: [
        %{
          "type" => "for_each",
          "settings" => %{},
          "steps" => [step("set", %{"values" => []})]
        }
      ],
      after: [Map.put(step("rewrite", %{}), "enabled", false)]
    })

    {:ok, one: one, two: two}
  end

  test "finds a plugin in every tenant, inside constructs and disabled steps too", ctx do
    assert {:ok, %{"set" => set, "rewrite" => rewrite, "sqs" => []}} =
             PluginUsage.pipelines_using(["set", "rewrite", "sqs"])

    assert Enum.map(set, &{&1.tenant_id, &1.name}) |> Enum.sort() ==
             Enum.sort([{ctx.one.id, "sets"}, {ctx.two.id, "nested"}])

    assert [%{name: "nested", tenant_name: name}] = rewrite
    assert name == ctx.two.name
  end

  test "one tenant's", ctx do
    assert {:ok, %{"set" => [%{name: "sets"}]}} =
             PluginUsage.pipelines_using(["set"], tenant_id: ctx.one.id)
  end

  test "plugins_in/1 reads a stored pipeline's sections, each plugin once" do
    pipeline = %{
      "before" => [step("set", %{}), step("set", %{})],
      "on_error" => [step("respond", %{})]
    }

    assert PluginUsage.plugins_in(pipeline) == ["set", "respond"]
  end

  describe "unavailable_steps/2" do
    test "marks each enabled step failing, or skipped under continue; disabled ones are left out",
         ctx do
      create(ctx.one, "gate", %{
        before: [
          Map.put(step("rewrite", %{}), "id", "strict"),
          step("rewrite", %{}) |> Map.put("id", "lenient") |> Map.put("on_error", "continue"),
          step("rewrite", %{}) |> Map.put("id", "parked") |> Map.put("enabled", false)
        ],
        after: [
          %{
            "type" => "choice",
            "enabled" => false,
            "branches" => [%{"steps" => [Map.put(step("rewrite", %{}), "id", "inside-off")]}]
          }
        ]
      })

      assert {:ok, [%{name: "gate", steps: steps} = gate]} =
               PluginUsage.unavailable_steps(["rewrite"], tenant_id: ctx.one.id)

      assert steps == [
               %{label: "strict", effect: :failing},
               %{label: "lenient", effect: :skipped}
             ]

      assert PluginUsage.counts([gate]) == %{failing: 1, skipped: 1, caught: 0}
    end

    test "a pipeline with only disabled steps of the plugin is not affected", ctx do
      # The setup's "nested" holds a disabled rewrite step, and a set step
      # in a For each.
      assert {:ok, []} = PluginUsage.unavailable_steps(["rewrite"], tenant_id: ctx.two.id)

      assert {:ok, [%{name: "nested", steps: [%{effect: :failing}]}]} =
               PluginUsage.unavailable_steps(["set"], tenant_id: ctx.two.id)
    end

    test "a step a try's catch takes is caught; a conditional or propagating catch takes nothing",
         ctx do
      try_of = fn id, catches ->
        %{
          "type" => "try",
          "steps" => [Map.put(step("rewrite", %{}), "id", id)],
          "catches" => catches
        }
      end

      create(ctx.one, "tries", %{
        before: [
          try_of.("any", [%{"errors" => [], "steps" => []}]),
          try_of.("named", [%{"errors" => ["step_unavailable"], "steps" => []}]),
          try_of.("other", [%{"errors" => ["validation"], "steps" => []}]),
          try_of.("when", [%{"when" => [%{"type" => "method"}], "steps" => []}]),
          try_of.("passes", [%{"then" => "propagate", "steps" => []}]),
          %{
            "type" => "try",
            "steps" => [],
            "catches" => [%{"steps" => [Map.put(step("rewrite", %{}), "id", "handler")]}]
          }
        ]
      })

      assert {:ok, [%{steps: steps} = tries]} =
               PluginUsage.unavailable_steps(["rewrite"], tenant_id: ctx.one.id)

      assert Map.new(steps, &{&1.label, &1.effect}) == %{
               "any" => :caught,
               "named" => :caught,
               "other" => :failing,
               "when" => :failing,
               "passes" => :failing,
               "handler" => :failing
             }

      assert PluginUsage.counts([tries]) == %{failing: 4, skipped: 0, caught: 2}
    end

    test "a Throttle or Circuit breaker container counts, caught by its own refusal", ctx do
      guard = fn kind, id ->
        %{"type" => "around", "plugin" => kind, "id" => id, "settings" => %{}, "steps" => []}
      end

      create(ctx.one, "guarded", %{
        before: [
          guard.("throttle", "pace"),
          %{
            "type" => "try",
            "steps" => [guard.("circuit_breaker", "breaker")],
            "catches" => [%{"errors" => ["circuit_open"], "steps" => []}]
          },
          %{
            "type" => "try",
            "steps" => [guard.("throttle", "unavailable-only")],
            "catches" => [%{"errors" => ["step_unavailable"], "steps" => []}]
          }
        ]
      })

      assert {:ok, [%{steps: steps}]} =
               PluginUsage.unavailable_steps(["throttle", "circuit_breaker"],
                 tenant_id: ctx.one.id
               )

      assert Map.new(steps, &{&1.label, &1.effect}) == %{
               "pace" => :failing,
               "breaker" => :caught,
               "unavailable-only" => :failing
             }
    end

    test "lists the tenant's pipelines that call an affected one", ctx do
      target = create(ctx.one, "target", %{before: [step("rewrite", %{})]})

      create(ctx.one, "by name", %{
        before: [%{"plugin" => "call", "settings" => %{"pipeline_id" => "target"}}]
      })

      create(ctx.one, "by id", %{
        before: [%{"plugin" => "call", "settings" => %{"pipeline_id" => target.id}}]
      })

      create(ctx.two, "elsewhere", %{
        before: [%{"plugin" => "call", "settings" => %{"pipeline_id" => "target"}}]
      })

      assert {:ok, [%{name: "target", callers: callers}]} =
               PluginUsage.unavailable_steps(["rewrite"], tenant_id: ctx.one.id)

      assert Enum.map(callers, & &1.name) == ["by id", "by name"]
    end

    test "every tenant's without a tenant id", ctx do
      assert {:ok, affected} = PluginUsage.unavailable_steps(["set"])
      tenants = affected |> Enum.map(& &1.tenant_id) |> MapSet.new()
      assert MapSet.subset?(MapSet.new([ctx.one.id, ctx.two.id]), tenants)
    end

    test "counts the released revision when the stored one dropped the step", ctx do
      pipeline =
        create(ctx.one, "released", %{before: [Map.put(step("rewrite", %{}), "id", "old")]})

      # The create's version predates the steps written to the row: drop it,
      # so the pin copies the row as it stands into the revision's version.
      from(v in "pipelines_versions",
        where: v.version_source_id == type(^pipeline.id, Ecto.UUID)
      )
      |> Repo.delete_all()

      :ok = Revisions.pin(ctx.one.id, %{pipeline.id => pipeline.revision})

      # The stored draft no longer holds the step; the release still runs it.
      from(p in "pipelines", where: p.id == type(^pipeline.id, Ecto.UUID))
      |> update([p],
        set: [
          before: fragment("'[]'::jsonb"),
          revision: ^(pipeline.revision + 1),
          released_revision: ^pipeline.revision
        ]
      )
      |> Repo.update_all([])

      assert {:ok, [%{name: "released", steps: [%{label: "old", effect: :failing}]}]} =
               PluginUsage.unavailable_steps(["rewrite"], tenant_id: ctx.one.id)
    end
  end
end
