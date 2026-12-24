defmodule Alternera.Pipelines.RecipeTest do
  @moduledoc """
  A tenant's recipes (`Pipelines.Recipe`, saved through
  `Mcp.RecipeCheck`): kept only with a passing test and no masked value,
  capped, unique by slug, written by tenant admins (the assistant's key of
  one included), versioned, cached without the stale ones, and re-checked
  by `Workers.RecipeStalenessChecker`.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Mcp.RecipeCheck
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.Recipes
  alias Alternera.Repo
  alias Alternera.TestHelpers
  alias Alternera.Workers.RecipeStalenessChecker

  # The "Set a request header" recipe of the guide.
  @pipeline """
  name: orders team header
  host_pattern: api.shop.example
  before:
    - id: add-team
      plugin: set
      configuration:
        values:
          - {to: {in: request_headers, name: X-Team}, value: shop}
  implementation:
    - id: upstream
      type: upstream
  """

  @tests """
  - name: sends X-Team shop upstream
    request: {method: GET, url: http://api.shop.example/orders/1}
    expectations:
      assertions:
        - {type: request_header, header_name: X-Team, operator: equals, value: shop}
  """

  @failing_tests String.replace(@tests, "value: shop}", "value: retail}")

  @attrs %{
    title: "Set a request header",
    description: "Add or overwrite a header on the request before it goes upstream.",
    category: :headers,
    labels: %{"plugin" => "set", "side" => "before"},
    pipeline_text: @pipeline,
    tests_text: @tests
  }

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp save(ctx, attrs \\ %{}, actor \\ nil),
    do: RecipeCheck.create(Map.merge(@attrs, attrs), ctx.tenant.id, actor || ctx.actor)

  # A row written past the check, as an old or broken one would be.
  defp unchecked!(ctx, attrs) do
    Recipe
    |> Ash.Changeset.for_create(
      :create,
      @attrs |> Map.merge(attrs) |> Map.put(:tenant_id, ctx.tenant.id),
      tenant: ctx.tenant.id,
      authorize?: false,
      private_arguments: %{checked: true}
    )
    |> Ash.create!()
  end

  defp message({:error, error}) when is_binary(error), do: error
  defp message({:error, error}), do: Exception.message(error)

  defp with_key(user, key),
    do: %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}

  defp versions(tenant_id) do
    Recipe.Version
    |> Ash.Query.sort(version_inserted_at: :asc)
    |> Ash.read!(tenant: tenant_id, authorize?: false)
  end

  describe "saving" do
    test "a recipe whose test passes saves, checked and not stale", ctx do
      assert {:ok, recipe} = save(ctx)
      assert recipe.slug == "set_a_request_header"
      assert recipe.category == :headers
      assert recipe.stale == false
      assert recipe.stale_reason == nil
      assert %DateTime{} = recipe.checked_at
    end

    test "a failing test refuses the save, naming the test", ctx do
      result = save(ctx, %{tests_text: @failing_tests})
      assert message(result) =~ "Not every test of the recipe passes"
      assert message(result) =~ "sends X-Team shop upstream"
      assert Recipes.list(ctx.tenant.id) == {:ok, []}
    end

    test "a text that does not read refuses the save", ctx do
      assert message(save(ctx, %{pipeline_text: "name: [unclosed"})) =~ "nothing was"
    end

    test "a test holding a masked value is refused, naming it", ctx do
      tests = String.replace(@tests, "value: shop}", "value: masked:0a1b2c3d}")

      assert message(save(ctx, %{tests_text: tests})) =~
               ~s{a recipe's test cannot hold a masked value (test "sends X-Team shop upstream")}

      assert RecipeCheck.check(
               %{pipeline_text: @pipeline, tests_text: tests},
               ctx.tenant.id,
               ctx.actor
             ) ==
               {:error,
                ~s{a recipe's test cannot hold a masked value (test "sends X-Team shop upstream")}}

      # The resource refuses it too, past the check.
      assert_raise Ash.Error.Invalid, ~r/masked value/, fn ->
        unchecked!(ctx, %{tests_text: tests})
      end
    end

    test "the action alone, without the check, is refused", ctx do
      assert {:error, error} =
               Recipe
               |> Ash.Changeset.for_create(
                 :create,
                 Map.put(@attrs, :tenant_id, ctx.tenant.id),
                 tenant: ctx.tenant.id,
                 actor: ctx.actor
               )
               |> Ash.create()

      assert Exception.message(error) =~ "Mcp.RecipeCheck"

      # The private argument cannot come in through the input.
      assert {:error, _} =
               Recipe
               |> Ash.Changeset.for_create(
                 :create,
                 @attrs |> Map.put(:tenant_id, ctx.tenant.id) |> Map.put(:checked, true),
                 tenant: ctx.tenant.id,
                 actor: ctx.actor
               )
               |> Ash.create()
    end

    test "an update of a text is checked; of the title alone it is not", ctx do
      {:ok, recipe} = save(ctx)

      assert message(RecipeCheck.update(recipe, %{tests_text: @failing_tests}, ctx.actor)) =~
               "Not every test"

      assert {:ok, renamed} = RecipeCheck.update(recipe, %{title: "Team header"}, ctx.actor)
      assert renamed.slug == "team_header"
      assert renamed.checked_at == recipe.checked_at

      assert {:error, _} =
               renamed
               |> Ash.Changeset.for_update(:update, %{tests_text: @failing_tests},
                 actor: ctx.actor
               )
               |> Ash.update()
    end

    test "a recipe saved from a stored pipeline, with its name, is checked", ctx do
      assert {:ok, %{saved: true}} =
               Alternera.Mcp.PipelinesTools
               |> Ash.ActionInput.for_action(:save_pipeline_text, %{text: @pipeline},
                 actor: ctx.actor,
                 tenant: ctx.tenant.id
               )
               |> Ash.run_action()

      assert {:ok, recipe} = save(ctx)
      assert recipe.pipeline_text == @pipeline
    end

    test "an import that fails the check lands stale, never refused", ctx do
      assert {:ok, recipe} =
               RecipeCheck.import_create(
                 Map.put(@attrs, :tests_text, @failing_tests),
                 ctx.tenant.id,
                 ctx.actor
               )

      assert recipe.stale
      assert recipe.stale_reason =~ "sends X-Team shop upstream"

      assert {:ok, replaced} =
               RecipeCheck.import_replace(recipe, %{tests_text: @tests}, ctx.actor)

      refute replaced.stale
      assert replaced.stale_reason == nil
    end
  end

  describe "caps" do
    test "the texts' bytes and the description's length", ctx do
      long_pipeline = @pipeline <> "# " <> String.duplicate("x", Recipe.max_pipeline_bytes())

      assert_raise Ash.Error.Invalid, ~r/at most 4096 bytes/, fn ->
        unchecked!(ctx, %{pipeline_text: long_pipeline})
      end

      assert_raise Ash.Error.Invalid, ~r/at most 2048 bytes/, fn ->
        unchecked!(ctx, %{tests_text: @tests <> String.duplicate("#", 2_100)})
      end

      assert_raise Ash.Error.Invalid, ~r/description/, fn ->
        unchecked!(ctx, %{description: String.duplicate("d", 201)})
      end

      assert_raise Ash.Error.Invalid, ~r/title/, fn ->
        unchecked!(ctx, %{title: String.duplicate("t", 81)})
      end
    end

    test "a tenant has at most #{Recipe.max_per_tenant()} recipes", ctx do
      now = DateTime.utc_now()
      {:ok, tenant_id} = Ecto.UUID.dump(ctx.tenant.id)

      rows =
        for n <- 1..Recipe.max_per_tenant() do
          %{
            id: Ecto.UUID.bingenerate(),
            tenant_id: tenant_id,
            title: "Recipe #{n}",
            slug: "recipe_#{n}",
            description: "One of many.",
            category: "other",
            labels: %{},
            pipeline_text: @pipeline,
            tests_text: @tests,
            stale: false,
            inserted_at: now,
            updated_at: now
          }
        end

      Repo.insert_all("pipeline_recipes", rows)

      assert message(save(ctx)) =~ "at most #{Recipe.max_per_tenant()} recipes"
    end

    test "a second recipe of one title is refused on the title", ctx do
      assert {:ok, _} = save(ctx)
      assert message(save(ctx)) =~ "a recipe with this title already"

      assert {:ok, _} = save(ctx, %{title: "Set a request header, again"})
    end
  end

  describe "who may" do
    test "a developer writes as a tenant admin does", ctx do
      member = TestHelpers.member_with_key(ctx.tenant, :developer)

      assert {:ok, recipe} = save(ctx, %{title: "A developer's"}, member)
      assert {:ok, _} = RecipeCheck.update(recipe, %{title: "Renamed"}, member)
      assert :ok = Recipe.delete_recipe(recipe, actor: member, tenant: ctx.tenant.id)
    end

    test "a tenant admin writes; a log viewer reads and may not write", ctx do
      {:ok, recipe} = save(ctx)

      for role <- [:log_viewer] do
        member = TestHelpers.member_with_key(ctx.tenant, role)
        assert [%{id: id}] = Recipe.list_recipes!(actor: member, tenant: ctx.tenant.id)
        assert id == recipe.id

        assert {:error, %Ash.Error.Forbidden{}} =
                 save(ctx, %{title: "Another #{role}"}, member)

        assert {:error, %Ash.Error.Forbidden{}} =
                 RecipeCheck.update(recipe, %{title: "Renamed"}, member)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Recipe.delete_recipe(recipe, actor: member, tenant: ctx.tenant.id)
      end
    end

    test "the assistant's conversation key of a tenant admin may write", ctx do
      key = %{
        role: :tenant_admin,
        tenant_id: ctx.tenant.id,
        conversation_id: Ecto.UUID.generate()
      }

      assistant = with_key(ctx.actor, key)

      assert {:ok, recipe} = save(ctx, %{}, assistant)
      assert {:ok, recipe} = RecipeCheck.update(recipe, %{title: "Team header"}, assistant)
      assert :ok = Recipe.delete_recipe(recipe, actor: assistant, tenant: ctx.tenant.id)
    end
  end

  test "create, update and destroy each keep a version with the actor", ctx do
    {:ok, recipe} = save(ctx)
    {:ok, recipe} = RecipeCheck.update(recipe, %{description: "A team header."}, ctx.actor)
    :ok = Recipe.delete_recipe(recipe, actor: ctx.actor, tenant: ctx.tenant.id)

    assert [created, updated, destroyed] = versions(ctx.tenant.id)
    assert {created.version_action_type, updated.version_action_type} == {:create, :update}
    assert destroyed.version_action_type == :destroy
    assert updated.changes["description"] == "A team header."
    assert Enum.all?([created, updated, destroyed], &(&1.user_id == ctx.actor.id))
  end

  test "for_tenant leaves the stale ones out, and a write refreshes it", ctx do
    assert Recipes.for_tenant(ctx.tenant.id) == []

    {:ok, recipe} = save(ctx)
    assert [%{id: id}] = Recipes.for_tenant(ctx.tenant.id)
    assert id == recipe.id

    stale = unchecked!(ctx, %{title: "Broken", tests_text: @failing_tests})

    stale
    |> Ash.Changeset.for_update(:record_check, %{stale: true, stale_reason: "fails"},
      authorize?: false
    )
    |> Ash.update!()

    assert [%{id: ^id}] = Recipes.for_tenant(ctx.tenant.id)
    assert {:ok, [_, _]} = Recipes.list(ctx.tenant.id)

    # The record_check write keeps no version.
    assert Enum.all?(versions(ctx.tenant.id), &(&1.version_action_name != :record_check))
  end

  describe "the staleness worker" do
    test "marks a recipe whose test fails stale, and clears one that passes again", ctx do
      {:ok, good} = save(ctx)
      broken = unchecked!(ctx, %{title: "Broken", tests_text: @failing_tests})

      good =
        good
        |> Ash.Changeset.for_update(:record_check, %{stale: true, stale_reason: "old"},
          authorize?: false
        )
        |> Ash.update!()

      assert good.stale
      refute broken.stale

      assert :ok =
               RecipeStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => ctx.tenant.id}})

      {:ok, [broken, good]} = Recipes.list(ctx.tenant.id)
      assert broken.stale
      assert broken.stale_reason =~ "sends X-Team shop upstream"
      refute good.stale
      assert good.stale_reason == nil

      assert [%{title: "Set a request header"}] = Recipes.for_tenant(ctx.tenant.id)
    end

    test "the cron's fan-out runs the tenants that have recipes", ctx do
      broken = unchecked!(ctx, %{title: "Broken", tests_text: @failing_tests})
      refute broken.stale

      # Oban runs inline in the tests, so the per-tenant job runs here.
      assert :ok = RecipeStalenessChecker.perform(%Oban.Job{args: %{}})
      assert {:ok, [%{stale: true}]} = Recipes.list(ctx.tenant.id)
    end
  end
end
