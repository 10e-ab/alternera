defmodule AlterneraProxy.Mcp.PipelineRecipesTest do
  @moduledoc """
  The guide's recipes (`Pipelines.RecipeIndex`, topics `recipes` and
  `recipe:<slug>`) are what a small model copies, so each must be a
  pipeline the save check takes whose test passes on it: each recipe's
  pipeline and tests go through `check_pipeline_text` as a new pipeline.
  A recipe with a helper (three blocks: the helper, the caller, its
  tests) saves the helper first.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxy.TestHelpers

  defp blocks(text) do
    ~r/```yaml\n(.*?)```/s
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
  end

  defp run(ctx, action, args) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  setup do
    tenant = TestHelpers.create_tenant()
    # The settings a running proxy holds for the tenant: body steps run.
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  test "every shipped and plugin recipe is indexed, with a description and a category" do
    shipped = RecipeIndex.shipped()
    assert length(shipped) == 11
    assert length(Enum.filter(shipped, & &1.index?)) == 6
    assert Enum.all?(shipped, &(&1.source == :shipped and is_nil(&1.plugin)))

    # One recipe per extracted plugin package, slugged under its id.
    plugin = RecipeIndex.plugin_entries()
    assert Enum.map(plugin, & &1.plugin) == ~w(throttle circuit_breaker response_cache validate)

    assert Enum.all?(
             plugin,
             &(&1.source == :plugin and &1.index? and &1.topic == "plugin:" <> &1.plugin)
           )

    assert Enum.all?(plugin, &String.starts_with?(&1.slug, &1.plugin <> "/"))

    entries = RecipeIndex.entries()
    assert entries == shipped ++ plugin

    for entry <- entries do
      assert entry.description != "", entry.slug
      assert entry.category in ~w(headers body routing answering auth caching testing other)
      # No category or labels line is left outside the YAML blocks.
      assert RecipeIndex.Source.strip(entry.text) == entry.text, entry.slug
    end

    assert entries |> Enum.map(& &1.slug) |> Enum.uniq() |> length() == length(entries)
  end

  test "a recipe's category and labels lines go, and a YAML key of the same name stays" do
    text = """
    ##### Tag a request
    category: headers
    labels: plugin=set

    ```yaml
    labels: kept
    category: kept
    ```
    """

    assert RecipeIndex.Source.strip(text) ==
             "##### Tag a request\n\n```yaml\nlabels: kept\ncategory: kept\n```\n"
  end

  test "the recipes topic holds the first ones in full and an index of the rest" do
    assert {:ok, recipes} = PipelineGuide.guide("recipes")
    assert recipes == PipelineGuide.recipes()
    refute recipes =~ "category: "
    refute recipes =~ "<!-- index -->"

    for entry <- RecipeIndex.entries(), entry.topic == "recipes" or entry.source == :plugin do
      if entry.index?,
        do: assert(recipes =~ "- recipe:#{entry.slug}: #{entry.title}."),
        else: assert(recipes =~ "##### #{entry.title}\n")
    end

    {:ok, core} = PipelineGuide.guide(nil)
    assert core =~ "First find a recipe: get_pipeline_guide with query"
    assert core =~ "- recipes: whole pipelines with their tests"
  end

  test "topic recipe:<slug> serves that recipe alone" do
    assert {:ok, text} = PipelineGuide.guide("recipe:rename_a_field_in_a_json_response")
    assert text =~ "##### Rename a field in a JSON response"
    assert text =~ "json_rename"
    assert text =~ "check_pipeline_text"
    refute text =~ "json_remove"

    assert {:error, message} = PipelineGuide.guide("recipe:no_such_thing")
    assert message =~ "set_a_request_header"
  end

  test "a query lists at most three recipes, the title hit first" do
    assert {:ok, text} = PipelineGuide.guide(nil, "rename a json field")
    lines = text |> String.split("\n", trim: true) |> tl()
    assert length(lines) <= 3
    assert hd(lines) =~ "recipe:rename_a_field_in_a_json_response"

    assert {:ok, ^text} = PipelineGuide.guide("recipes", "rename a json field")
    assert {:ok, "No recipe fits" <> _} = PipelineGuide.guide(nil, "zebra")

    # A query beside another topic is that topic.
    assert PipelineGuide.guide("conditions", "rename") == PipelineGuide.guide("conditions")
  end

  test "the hint names a recipe only for a message about one" do
    assert [%{slug: "remove_a_response_header"} | _] =
             RecipeIndex.hint("remove the Server header from the responses")

    assert [%{slug: "a_private_helper_and_its_call_step"}] =
             RecipeIndex.hint("share steps between pipelines")

    assert [%{slug: "set_plugin_settings_once_for_the_tenant"} | _] =
             RecipeIndex.hint("set the rate limit once for the whole tenant")

    assert RecipeIndex.hint("can you help me") == []
    assert RecipeIndex.hint("hi") == []
  end

  test "a pipeline's steps match the recipes that do the same" do
    assert [%{slug: "remove_a_response_header"} | _] =
             RecipeIndex.match(["rewrite", "after", "response_headers"])

    assert RecipeIndex.match(["upstream", "implementation"]) == []
  end

  test "the large-bodies topic is served, and named in the core's index" do
    assert {:ok, text} = PipelineGuide.guide("large-bodies")
    assert text == PipelineGuide.large_bodies()
    assert length(blocks(text)) == 2
    refute text =~ "labels: "

    {:ok, core} = PipelineGuide.guide(nil)
    assert core =~ "- large-bodies:"
  end

  test "each recipe passes the save check and its test passes on it", ctx do
    for entry <- RecipeIndex.entries() do
      {pipeline, tests} =
        case blocks(entry.text) do
          [pipeline, tests] ->
            {pipeline, tests}

          [helper, pipeline, tests] ->
            assert {:ok, %{saved: true}} = run(ctx, :save_pipeline_text, %{text: helper}),
                   entry.slug

            {pipeline, tests}

          # A helper with call tests of its own, saved only when they pass.
          [helper, helper_tests, pipeline, tests] ->
            assert {:ok, %{saved: true, tests: [_ | _]}} =
                     run(ctx, :save_pipeline_text, %{text: helper, tests: helper_tests}),
                   entry.slug

            {pipeline, tests}
        end

      result = run(ctx, :check_pipeline_text, %{text: pipeline, tests: tests})

      assert {:ok, %{valid: true, tests_passed: true}} = result,
             "#{entry.slug}: #{inspect(result)}"
    end
  end
end
