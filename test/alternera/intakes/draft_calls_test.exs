defmodule Alternera.Intakes.DraftCallsTest do
  @moduledoc """
  `Intakes.DraftCalls`: which open requests' drafts a send through a main
  flow runs, the main flows a private flow's draft is sent through, and the
  drafts its preview calls, with a main flow calling a private flow that
  calls another.
  """
  use Alternera.DataCase, async: true

  import Alternera.DraftTokenFixtures
  import Alternera.TestHelpers

  alias Alternera.Intakes.DraftCalls
  alias Alternera.Intakes.Submissions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft

  setup do
    tenant = create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    package = flow!(tenant, "Package", :private, [respond("package")])
    line = flow!(tenant, "Line", :private, [call(package)])
    main = flow!(tenant, "Main", "main.test", [call(line)])
    Engine.clear_cache(tenant.id)

    request = request!(tenant, admin, [package, line, main])
    %{tenant: tenant, admin: admin, main: main, middle: line, package: package, request: request}
  end

  defp offers(ctx, pipeline, actor \\ nil) do
    {:ok, offers} = DraftCalls.offers(pipeline.id, nil, actor || ctx.admin, ctx.tenant.id)
    Enum.map(offers, &{&1.id, &1.own?, Enum.map(&1.called, fn called -> called.name end)})
  end

  defp main_flows(ctx, pipeline, actor \\ nil) do
    ctx.request.id
    |> DraftCalls.main_flows(pipeline.id, actor || ctx.admin, ctx.tenant.id)
    |> Enum.map(& &1.name)
  end

  test "a draft two calls down is offered on the main flow, and leads back to it", ctx do
    assert offers(ctx, ctx.main) == []
    draft!(ctx.request, ctx.admin, ctx.package, %{})

    assert offers(ctx, ctx.main) == [{ctx.request.id, false, ["Package"]}]
    assert offers(ctx, ctx.middle) == [{ctx.request.id, false, ["Package"]}]
    assert offers(ctx, ctx.package) == [{ctx.request.id, true, []}]
    assert main_flows(ctx, ctx.package) == ["Main"]
    # The request holds no draft of it.
    assert main_flows(ctx, ctx.middle) == []
  end

  test "the main flow's own draft is told from those it calls", ctx do
    draft!(ctx.request, ctx.admin, ctx.package, %{})
    draft!(ctx.request, ctx.admin, ctx.main, %{})
    assert offers(ctx, ctx.main) == [{ctx.request.id, true, ["Package"]}]

    # The drafted main flow calls nothing now.
    resave(ctx, ctx.main, %{implementation: [respond("alone")]})
    assert offers(ctx, ctx.main) == [{ctx.request.id, true, []}]
    assert main_flows(ctx, ctx.package) == []
  end

  test "a draft that may wrap the main flow is told, and what it calls", ctx do
    draft!(ctx.request, ctx.admin, ctx.package, %{})

    around = fn ->
      with {:ok, [offer]} <- offers_of(ctx), do: Enum.map(offer.around, & &1.name)
    end

    assert around.() == []

    continue = %{"id" => "continue", "type" => "continue"}
    logged = flow!(ctx.tenant, "Logged", :private, [respond("log")])
    # Outside the main flow by its name, and one for another host.
    wrapper = flow!(ctx.tenant, "A wrapper", "main.test", [continue])
    elsewhere = flow!(ctx.tenant, "A second", "elsewhere.test", [continue])

    for flow <- [wrapper, elsewhere, logged],
        do: {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, flow.id)

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    draft!(request, ctx.admin, elsewhere, %{})
    draft!(request, ctx.admin, logged, %{})
    clear_cache(ctx)
    assert around.() == []

    draft!(request, ctx.admin, wrapper, %{before: [call(logged)]})
    assert around.() == ["A wrapper", "Logged"]
  end

  defp offers_of(ctx), do: DraftCalls.offers(ctx.main.id, nil, ctx.admin, ctx.tenant.id)

  test "a caller that only its draft makes public is no main flow yet", ctx do
    draft!(ctx.request, ctx.admin, ctx.package, %{})
    draft!(ctx.request, ctx.admin, ctx.middle, %{private: false, host_pattern: "line.test"})
    assert main_flows(ctx, ctx.package) == ["Main"]
  end

  test "a draft that is off is not run, nor what it would call", ctx do
    draft!(ctx.request, ctx.admin, ctx.package, %{})
    draft!(ctx.request, ctx.admin, ctx.middle, %{enabled: false})
    assert offers(ctx, ctx.main) == []
    assert main_flows(ctx, ctx.package) == []
  end

  test "a closed request offers nothing", ctx do
    draft!(ctx.request, ctx.admin, ctx.package, %{})
    {:ok, request} = Submissions.submit(ctx.request, ctx.admin, %{})
    {:ok, _request} = Submissions.transition(request, ctx.admin, :declined)

    assert offers(ctx, ctx.main) == []
    assert main_flows(ctx, ctx.package) == []
    assert DraftCalls.others(ctx.request.id, ctx.middle.id, ctx.admin, ctx.tenant.id) == %{}
  end

  test "who may not read the drafts, or is of another tenant, is offered nothing", ctx do
    draft!(ctx.request, ctx.admin, ctx.package, %{})
    stranger = MaskingFixtures.member(create_tenant(), "tenant_admin")

    assert offers(ctx, ctx.main, stranger) == []
    assert main_flows(ctx, ctx.package, stranger) == []

    other = create_tenant()

    assert {:ok, []} = DraftCalls.offers(ctx.main.id, nil, ctx.admin, other.id)
    assert DraftCalls.main_flows(ctx.request.id, ctx.package.id, ctx.admin, other.id) == []
  end

  test "the drafts beside one, for its preview, without one that is off", ctx do
    draft!(ctx.request, ctx.admin, ctx.main, %{})
    others = fn -> DraftCalls.others(ctx.request.id, ctx.main.id, ctx.admin, ctx.tenant.id) end
    assert others.() == %{}
    draft!(ctx.request, ctx.admin, ctx.package, %{implementation: [respond("drafted")]})

    draft!(ctx.request, ctx.admin, ctx.middle, %{enabled: false})

    called = others.()
    assert Map.keys(called) == [ctx.package.id]
    assert %{name: "Package", pipeline: %{implementation: [step]}} = called[ctx.package.id]
    assert step["settings"]["body"] == "drafted"
  end

  defp saved_main_flows(ctx, pipeline, actor \\ nil) do
    saved = Ash.read!(Pipeline, authorize?: false, tenant: ctx.tenant.id)

    pipeline.id
    |> DraftCalls.saved_main_flows(saved, actor || ctx.admin, ctx.tenant.id)
    |> Enum.map(& &1.name)
  end

  defp update!(ctx, pipeline, changes) do
    updated =
      pipeline
      |> Ash.Changeset.for_update(:update, changes)
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    clear_cache(ctx)
    updated
  end

  # The engine clears it in its own process: this waits for it.
  defp clear_cache(ctx) do
    Engine.clear_cache(ctx.tenant.id)
    :sys.get_state(Engine.server_name())
  end

  test "a saved private pipeline leads to its main flows, for who may read them", ctx do
    assert saved_main_flows(ctx, ctx.package) == ["Main"]
    assert saved_main_flows(ctx, ctx.middle) == ["Main"]
    stranger = MaskingFixtures.member(create_tenant(), "tenant_admin")
    assert saved_main_flows(ctx, ctx.package, stranger) == []

    # In a circle, and by a second one.
    flow!(ctx.tenant, "Another", "main.test", [call(ctx.package)])
    update!(ctx, ctx.package, %{implementation: [call(ctx.middle)]})
    assert saved_main_flows(ctx, ctx.package) == ["Another", "Main"]

    update!(ctx, ctx.middle, %{enabled: false})
    assert saved_main_flows(ctx, ctx.middle) == []
  end

  test "says which revision Live reaches, and that it reaches none", ctx do
    run = &DraftCalls.revision_run(ctx.main.id, &1.id, nil, ctx.tenant.id)
    assert run.(ctx.package) == {:ok, 1}

    release_control!(ctx.tenant, true)
    # Nothing was released, yet the saved main flow is found.
    clear_cache(ctx)
    assert run.(ctx.package) == :none
    assert saved_main_flows(ctx, ctx.package) == ["Main"]

    release_control!(ctx.tenant, false)
    update!(ctx, ctx.middle, %{implementation: [respond("alone")]})
    assert run.(ctx.package) == :none
    assert run.(ctx.middle) == {:ok, 2}
  end

  defp resave(ctx, pipeline, changes) do
    RequestDraft
    |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    |> Enum.find(&(&1.pipeline_id == pipeline.id))
    |> save_draft!(ctx.admin, pipeline, changes)
  end
end
