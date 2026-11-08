defmodule AlterneraProxy.Mcp.RecipeToolsTest do
  @moduledoc """
  A tenant's own recipes over MCP (`list_recipes`, `save_recipe`,
  `delete_recipe`, `Mcp.RecipeTools`) and in the index a model searches
  (`Pipelines.RecipeIndex` with a tenant, `get_pipeline_guide`): served as
  `recipe:tenant/<slug>`, found by a query and the hint, first on a tie,
  and the recipes topic kept within its budget however many there are.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxy.TestHelpers

  @pipeline """
  name: orders trace header
  host_pattern: api.shop.example
  before:
    - id: add-trace
      plugin: set
      configuration:
        values:
          - {to: {in: request_headers, name: X-Trace-Origin}, value: edge}
  implementation:
    - id: upstream
      plugin: upstream
  """

  @tests """
  - name: sends the trace origin upstream
    request: {method: GET, url: http://api.shop.example/orders/1}
    expectations:
      assertions:
        - {type: request_header, header_name: X-Trace-Origin, operator: equals, value: edge}
  """

  @args %{
    title: "Add the standard tracing header",
    description:
      "Every request upstream carries X-Trace-Origin: edge, as the platform team asks.",
    category: :headers,
    labels: %{"plugin" => "set", "side" => "before"},
    pipeline_text: @pipeline,
    tests_text: @tests
  }

  setup do
    tenant = TestHelpers.create_tenant()
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(ctx, action, args, actor \\ nil) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args,
      actor: actor || ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.run_action()
  end

  # A row past the check, as many as a test needs.
  defp unchecked!(ctx, attrs) do
    Recipe
    |> Ash.Changeset.for_create(
      :create,
      @args |> Map.merge(attrs) |> Map.put(:tenant_id, ctx.tenant.id),
      tenant: ctx.tenant.id,
      authorize?: false,
      private_arguments: %{checked: true}
    )
    |> Ash.create!()
  end

  test "a saved recipe is listed, served as recipe:tenant/<slug>, and deleted", ctx do
    assert {:ok, %{saved: true, slug: "tenant/add_the_standard_tracing_header" = slug} = saved} =
             run(ctx, :save_recipe, @args)

    assert {:ok, %{tenant: [listed], shipped: shipped}} = run(ctx, :list_recipes, %{})
    assert listed.slug == slug
    refute listed.stale
    assert length(shipped) == length(RecipeIndex.entries())

    assert {:ok, text} = run(ctx, :get_pipeline_guide, %{topic: "recipe:" <> slug})
    assert text =~ "##### Add the standard tracing header"
    assert text =~ "X-Trace-Origin"
    assert text =~ "check_pipeline_text"

    # Asked for without its tenant/, as a model does: no shipped recipe
    # has that slug, so the tenant's is served.
    assert {:ok, ^text} =
             run(ctx, :get_pipeline_guide, %{topic: "recipe:add_the_standard_tracing_header"})

    # Or with the slug alone as the topic, without the recipe: (a model
    # did, and gave up on the recipe when told there was no such topic).
    assert {:ok, ^text} =
             run(ctx, :get_pipeline_guide, %{topic: "tenant/add_the_standard_tracing_header"})

    assert {:error, _} = run(ctx, :get_pipeline_guide, %{topic: "tenant/no_such_recipe"})

    assert {:ok, query} = run(ctx, :get_pipeline_guide, %{query: "standard tracing header"})
    assert query |> String.split("\n") |> Enum.at(1) =~ "recipe:#{slug}"

    assert {:ok, %{deleted: true}} = run(ctx, :delete_recipe, %{recipe_id: saved.recipe_id})
    assert {:error, _} = run(ctx, :get_pipeline_guide, %{topic: "recipe:" <> slug})
  end

  test "a recipe whose test fails is not kept", ctx do
    tests = String.replace(@tests, "value: edge}", "value: core}")

    assert {:error, error} = run(ctx, :save_recipe, %{@args | tests_text: tests})
    assert Exception.message(error) =~ "Not every test of the recipe passes"
    assert {:ok, %{tenant: []}} = run(ctx, :list_recipes, %{})
  end

  test "a recipe from a stored pipeline takes its text and its tests", ctx do
    assert {:ok, %{saved: true, pipeline_id: id}} =
             run(ctx, :save_pipeline_text, %{text: @pipeline, tests: @tests})

    args = Map.drop(@args, [:pipeline_text, :tests_text]) |> Map.put(:pipeline_id, id)
    assert {:ok, %{saved: true, recipe_id: recipe_id}} = run(ctx, :save_recipe, args)

    {:ok, recipe} = Recipe.get_recipe(recipe_id, authorize?: false, tenant: ctx.tenant.id)
    assert recipe.source_pipeline_id == id
    assert recipe.pipeline_text =~ "X-Trace-Origin"
    assert recipe.tests_text =~ "sends the trace origin upstream"
  end

  test "a log viewer may list recipes and may not save one", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

    assert {:ok, %{tenant: []}} = run(ctx, :list_recipes, %{}, viewer)
    assert {:error, %Ash.Error.Forbidden{}} = run(ctx, :save_recipe, @args, viewer)
  end

  test "the tenant's recipe wins a tie with the shipped one, in the hint and the note", ctx do
    # Scored as the shipped one is: the same title, description and labels.
    shipped = RecipeIndex.fetch("set_a_request_header")

    unchecked!(ctx, %{
      title: shipped.title,
      description: shipped.description,
      labels: shipped.labels
    })

    assert [%{slug: "tenant/set_a_request_header"} | _] =
             RecipeIndex.hint("set a request header", ctx.tenant.id)

    assert [%{slug: "set_a_request_header"} | _] = RecipeIndex.hint("set a request header")

    assert [%{slug: "tenant/set_a_request_header"} | _] =
             RecipeIndex.match(["set", "before", "request_headers", "headers"], ctx.tenant.id)
  end

  test "the recipes topic keeps its budget with 200 of the tenant's, and says how to find the rest",
       ctx do
    for n <- 1..Recipe.max_per_tenant() do
      unchecked!(ctx, %{title: "House recipe number #{n}", slug: "house_recipe_#{n}"})
    end

    {:ok, text} = PipelineGuide.guide("recipes", nil, ctx.tenant.id)
    assert byte_size(Jason.encode!(text)) <= ContextBudget.get(:recipes_topic)
    assert text =~ "#### This tenant's recipes"
    assert text =~ ~r/…and \d+ more of this tenant's: find one with get_pipeline_guide/

    # Without a tenant, the topic is the shipped one.
    assert PipelineGuide.guide("recipes", nil, nil) == {:ok, PipelineGuide.recipes()}
  end
end
