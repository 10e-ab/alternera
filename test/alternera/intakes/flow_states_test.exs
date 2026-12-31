defmodule Alternera.Intakes.FlowStatesTest do
  @moduledoc "How far a flow has come: by its pipeline's tests, builds and drafts."

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures
  import Alternera.TestHelpers

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.FlowStates
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory

  setup do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "stock-lookup"})
    {:ok, tenant: tenant, admin: admin, pipeline: pipeline}
  end

  defp state(ctx) do
    flow = %{"name" => "Look up stock", "pipeline_id" => to_string(ctx.pipeline.id)}
    FlowStates.of(flow, FlowStates.read(ctx.tenant.id, ctx.admin, [flow]))
  end

  test "a flow that names no pipeline is not built", ctx do
    assert FlowStates.read(ctx.tenant.id, ctx.admin, [%{"name" => "x"}, %{"pipeline_id" => ""}]) ==
             %{}

    assert %{state: :not_built} = none = FlowStates.of(%{"name" => "x"}, %{})
    assert FlowStates.proof(none) == nil
  end

  test "naming a pipeline is not enough: its tests have to pass, all of them", ctx do
    assert %{state: :named, tests: 0} = state(ctx)
    assert FlowStates.proof(state(ctx)) =~ "no test yet"

    one = pipeline_test!(ctx.pipeline, "one")
    two = pipeline_test!(ctx.pipeline, "two")
    assert FlowStates.proof(state(ctx)) =~ "0 of 2 tests pass. Nothing shows yet"

    result!(one, :passed)
    result!(two, :failed)
    assert %{state: :named, passed: 1, tests: 2} = state(ctx)
    assert FlowStates.proof(state(ctx)) == "1 of 2 tests pass."

    result!(two, :passed)
    assert %{state: :built} = state(ctx)
    assert FlowStates.proof(state(ctx)) == "2 of 2 tests pass."
  end

  test "a test that is off counts neither way", ctx do
    result!(pipeline_test!(ctx.pipeline, "on"), :passed)
    pipeline_test!(ctx.pipeline, "off", %{enabled: false})
    assert %{state: :built, tests: 1} = state(ctx)
  end

  describe "with a request" do
    setup ctx do
      {:ok, type} =
        Types.create(ctx.tenant.id, ctx.admin, %{key: "request", name: "Request"}, [
          %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
        ])

      {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Show stock", %{}, [])
      flows = [%{"name" => "Look up stock", "pipeline_id" => to_string(ctx.pipeline.id)}]

      {:ok, request} =
        request
        |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attributes(flows: flows, status: :in_progress)
        |> Ash.update(authorize?: false)

      {:ok, request: request}
    end

    test "being built while an open request holds a draft, built when it is proven", ctx do
      assert %{state: :named} = state(ctx)
      {:ok, _draft} = Drafts.take(ctx.request, to_string(ctx.pipeline.id), ctx.admin)

      assert %{state: :being_built, request: %{id: id, title: "Show stock"}} = state(ctx)
      assert id == ctx.request.id

      # What runs is proven, whoever is changing it.
      result!(pipeline_test!(ctx.pipeline, "one"), :passed)
      assert %{state: :built} = state(ctx)
    end

    test "built once the request that names it was marked as built", ctx do
      ctx.request
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attributes(status: :built, build_number: 1)
      |> Ash.update!(authorize?: false)

      assert %{state: :built, tests: 0} = state(ctx)
      assert FlowStates.proof(state(ctx)) == "The request that made it is marked as built."
    end
  end
end
