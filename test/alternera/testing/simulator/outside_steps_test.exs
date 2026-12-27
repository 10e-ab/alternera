defmodule Alternera.Testing.Simulator.OutsideStepsTest do
  @moduledoc "The steps a simulation can let through one by one are those a run would leave out."
  use Alternera.DataCase, async: true

  import Alternera.SimulatorFixtures

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Testing.Environment
  alias Alternera.Testing.Simulator.OutsideSteps

  setup do
    simulating()
  end

  defp pipeline(ctx, name, steps, attrs \\ %{}) do
    Ash.Seed.seed!(
      Pipeline,
      Map.merge(
        %{tenant_id: ctx.tenant.id, name: name, host_pattern: "*", before: steps, enabled: true},
        attrs
      ),
      tenant: ctx.tenant.id
    )
  end

  defp sqs(id, more \\ %{}),
    do: Map.merge(%{"plugin" => "sqs", "id" => id, "settings" => %{}}, more)

  test "lists the steps no answer rule sees, in order, with their pipeline", ctx do
    choice = fn id, inner ->
      %{
        "type" => "choice",
        "id" => id,
        "branches" => [%{"when" => [], "steps" => [sqs(inner)]}],
        "otherwise" => []
      }
    end

    b = pipeline(ctx, "B", [sqs("tell")])

    pipeline(ctx, "A", [
      %{"plugin" => "script", "id" => "calc", "settings" => %{}},
      # Its calls come back in at the proxy's door and meet the rules.
      %{"plugin" => "request", "id" => "call", "settings" => %{}},
      sqs("off", %{"enabled" => false}),
      Map.put(choice.("closed", "in-closed"), "enabled", false),
      choice.("maybe", "inner")
    ])

    pipeline(ctx, "C", [sqs("never")], %{enabled: false})

    assert {:ok, steps} = OutsideSteps.list(ctx.tenant.id, nil)
    assert %{key: key, name: "tell", pipeline: "B"} = List.last(steps)
    assert key == "#{b.id}/tell"
    ids = Enum.map(steps, &(&1.key |> String.split("/") |> List.last()))
    assert ids == ["inner", "tell"]
    assert Enum.all?(steps, &(&1.kind =~ "SQS"))
  end

  test "in an environment that runs a release, they are the release's, and a private pipeline's as saved",
       ctx do
    qa =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "QA", source: :releases},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

    b = pipeline(ctx, "B", [sqs("tell")])
    private = pipeline(ctx, "Number", [sqs("old")], %{private: true})
    assert [_tell, _old] = keys(ctx, qa.id)

    admin = MaskingFixtures.member(ctx.tenant, "tenant_admin", %{})
    {:ok, release} = Releases.create(ctx.tenant.id, admin, [])
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, qa.id, admin)

    for {pipeline, before} <- [{b, []}, {private, [sqs("new")]}] do
      Ash.Seed.update!(pipeline, %{before: before}, tenant: ctx.tenant.id)
    end

    assert "#{b.id}/tell" in keys(ctx, qa.id)
    assert "#{private.id}/new" in keys(ctx, qa.id)
    assert keys(ctx, nil) == ["#{private.id}/new"]
  end

  defp keys(ctx, environment_id) do
    {:ok, steps} = OutsideSteps.list(ctx.tenant.id, environment_id)
    Enum.map(steps, & &1.key)
  end

  test "another tenant's steps are not listed", ctx do
    pipeline(simulating(), "Other", [sqs("tell")])
    assert OutsideSteps.list(ctx.tenant.id, nil) == {:ok, []}
  end
end
