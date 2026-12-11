defmodule Alternera.Pipelines.PluginUsageTest do
  @moduledoc "`Pipelines.PluginUsage`: which stored pipelines hold steps of which plugins."
  use Alternera.DataCase, async: true

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginUsage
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
      after: [Map.put(step("rewrite", %{}), "disabled", true)]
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
end
