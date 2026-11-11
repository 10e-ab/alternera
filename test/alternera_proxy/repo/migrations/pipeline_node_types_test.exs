defmodule AlterneraProxy.Repo.Migrations.PipelineNodeTypesTest do
  @moduledoc """
  The migration that rewrites stored pipelines in the node forms of step
  10b (`priv/repo/migrations/*_pipeline_node_types.exs`): around
  containers, For each and the pivots as nodes of their own type. The
  node and text conversions are checked on their own, then the data step
  on rows written in the old forms, whose result the save accepts.
  """
  # async: false — the data step reads and updates every pipeline row.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Repo

  @migration_file Path.wildcard("priv/repo/migrations/*_pipeline_node_types.exs") |> List.first()

  Code.require_file(@migration_file)

  @migration AlterneraProxy.Repo.Migrations.PipelineNodeTypes

  @old_cache %{
    "id" => "rates",
    "type" => "cache",
    "description" => "Rates for a minute",
    "key" => "${path}",
    "ttl" => 60,
    "steps" => [%{"id" => "upstream", "plugin" => "upstream", "settings" => %{}}]
  }

  @old_loop %{
    "id" => "each",
    "plugin" => "for_each",
    "settings" => %{"inline" => true, "each" => %{"in" => "request_body", "path" => "items"}},
    "steps" => [
      %{
        "id" => "guard",
        "type" => "throttle",
        "name" => "erp",
        "calls" => 5,
        "per_ms" => 1000,
        "steps" => [%{"id" => "ask", "plugin" => "request", "settings" => %{"url" => "http://x"}}]
      }
    ]
  }

  describe "nodes/3" do
    test "a cache becomes an around container with its settings apart" do
      assert [
               %{
                 "id" => "rates",
                 "type" => "around",
                 "plugin" => "response_cache",
                 "description" => "Rates for a minute",
                 "settings" => %{"key" => "${path}", "ttl" => 60},
                 "steps" => [%{"id" => "upstream", "type" => "upstream"}]
               } = node
             ] = @migration.nodes([@old_cache], :up, :stored)

      refute Map.has_key?(node, "key")
    end

    test "a disabled cache is a container with enabled false" do
      [node] = @migration.nodes([Map.put(@old_cache, "disabled", true)], :up, :stored)
      assert node["enabled"] == false
      refute Map.has_key?(node["settings"], "disabled")
    end

    test "an inline For each keeps its steps, which are rewritten too, and loses the flag" do
      [loop] = @migration.nodes([@old_loop], :up, :stored)

      assert %{
               "id" => "each",
               "type" => "for_each",
               "settings" => %{"each" => %{"in" => "request_body", "path" => "items"}},
               "steps" => [
                 %{
                   "type" => "around",
                   "plugin" => "throttle",
                   "settings" => %{"name" => "erp", "calls" => 5, "per_ms" => 1000},
                   "steps" => [%{"id" => "ask", "plugin" => "request"}]
                 }
               ]
             } = loop

      refute Map.has_key?(loop, "plugin")
      refute Map.has_key?(loop["settings"], "inline")
    end

    test "a parked list goes from a stored pipeline and stays parked in a draft" do
      parked = put_in(@old_loop, ["settings", "inline"], false)

      [stored] = @migration.nodes([parked], :up, :stored)
      refute Map.has_key?(stored, "steps")
      refute Map.has_key?(stored, "parked_steps")

      [draft] = @migration.nodes([parked], :up, :draft)
      refute Map.has_key?(draft, "steps")
      assert [%{"type" => "around"}] = draft["parked_steps"]
    end

    test "pivots lose their plugin and settings, keeping their own keys, at any depth" do
      nodes = [
        %{
          "id" => "guarded",
          "type" => "try",
          "steps" => [
            %{"id" => "next", "plugin" => "continue", "settings" => %{}, "_eid" => "e1"}
          ],
          "catches" => [
            %{
              "errors" => [],
              "steps" => [%{"id" => "x", "plugin" => "upstream"}],
              "then" => "continue"
            }
          ]
        }
      ]

      assert [
               %{
                 "steps" => [%{"id" => "next", "type" => "continue", "_eid" => "e1"} = pivot],
                 "catches" => [%{"steps" => [%{"id" => "x", "type" => "upstream"}]}]
               }
             ] = @migration.nodes(nodes, :up, :stored)

      refute Map.has_key?(pivot, "settings")
    end

    test "the new forms are left as they are, and down gives the old ones back" do
      new = @migration.nodes([@old_cache, @old_loop], :up, :draft)
      assert @migration.nodes(new, :up, :draft) == new

      assert [cache, loop] = @migration.nodes(new, :down, :draft)
      assert cache == @old_cache
      assert loop["plugin"] == "for_each"
      assert loop["settings"]["inline"] == true
      assert [%{"type" => "throttle", "name" => "erp"}] = loop["steps"]
    end
  end

  describe "text/2" do
    test "a recipe's YAML: containers, loops and pivots, comments and layout kept" do
      text = """
      # Rates, cached
      implementation:
        - id: rates
          type: cache
          key: ${path}
          # a minute
          ttl: 60
          limits:
            max_entries: 10
          steps:
            - id: upstream
              plugin: upstream
      before:
        - plugin: for_each
          configuration:
            inline: true
            each:
              in: request_body
          steps:
            - type: throttle
              name: erp
              calls: 5
              steps: []
        - id: next
          plugin: continue
          configuration: {}
      """

      assert @migration.text(text, :up) == """
             # Rates, cached
             implementation:
               - id: rates
                 type: around
                 plugin: response_cache
                 configuration:
                   key: ${path}
                   # a minute
                   ttl: 60
                   limits:
                     max_entries: 10
                 steps:
                   - id: upstream
                     type: upstream
             before:
               - type: for_each
                 configuration:
                   each:
                     in: request_body
                 steps:
                   - type: around
                     plugin: throttle
                     configuration:
                       name: erp
                       calls: 5
                     steps: []
               - id: next
                 type: continue
             """
    end

    test "a parked loop loses its steps; an inline: true outside a loop stays" do
      text = """
      before:
        - id: each
          plugin: for_each
          configuration:
            inline: false
            each:
              in: request_body
          steps:
            - id: ask
              plugin: request
        - id: other
          plugin: something
          configuration:
            inline: true
      """

      assert @migration.text(text, :up) == """
             before:
               - id: each
                 type: for_each
                 configuration:
                   each:
                     in: request_body
               - id: other
                 plugin: something
                 configuration:
                   inline: true
             """
    end

    test "only the loop's own flag goes, not one of a loop inside it" do
      text = """
      before:
        - plugin: for_each
          steps:
            - plugin: for_each
              configuration:
                inline: false
              steps:
                - plugin: request
          configuration:
            inline: true
      """

      assert @migration.text(text, :up) == """
             before:
               - type: for_each
                 steps:
                   - type: for_each
             """
    end

    test "four-space indentation: an inline loop keeps its steps and loses the flag" do
      text = """
      before:
          -   id: each
              plugin: for_each
              configuration:
                  inline: true
                  each:
                      in: request_body
              steps:
                  -   id: ask
                      plugin: request
      """

      assert @migration.text(text, :up) == """
             before:
                 -   id: each
                     type: for_each
                     configuration:
                         each:
                             in: request_body
                     steps:
                         -   id: ask
                             plugin: request
             """
    end

    test "keys above the plugin line are the loop's too" do
      text = """
      before:
        - configuration:
            inline: false
          steps:
            - plugin: request
          plugin: for_each
          id: each
        - steps:
            - plugin: request
          configuration: {inline: true, each: {in: request_body}}
          plugin: for_each
      """

      assert @migration.text(text, :up) == """
             before:
               - type: for_each
                 id: each
               - steps:
                   - plugin: request
                 configuration: {each: {in: request_body}}
                 type: for_each
             """
    end
  end

  describe "run/2" do
    setup do
      tenant = create_tenant()

      pipeline =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "old-forms-#{System.unique_integer([:positive])}"
        })

      %{tenant: tenant, pipeline: pipeline}
    end

    test "rewrites a stored pipeline, which saves afterwards", %{
      tenant: tenant,
      pipeline: pipeline
    } do
      before = [Map.delete(@old_loop, "id") |> Map.put("id", "loop")]
      implementation = [@old_cache]

      Repo.query!(
        ~s(UPDATE pipelines SET "before" = $1, "implementation" = $2 WHERE id = $3),
        [before, implementation, Ecto.UUID.dump!(pipeline.id)]
      )

      assert %{pipelines: count} = @migration.run(Repo, :up)
      assert count >= 1

      reloaded =
        Ash.get!(AlterneraProxy.Pipelines.Pipeline, pipeline.id,
          tenant: tenant.id,
          authorize?: false
        )

      assert [
               %{
                 "type" => "around",
                 "plugin" => "response_cache",
                 "steps" => [%{"type" => "upstream"}]
               }
             ] =
               reloaded.implementation

      assert [%{"type" => "for_each", "steps" => [%{"type" => "around"}]}] = reloaded.before

      assert {:ok, _saved} =
               reloaded
               |> Ash.Changeset.for_update(:update, %{description: "after the migration"},
                 tenant: tenant.id
               )
               |> Ash.update(authorize?: false)
    end

    test "reads the rows in batches, every one of them", %{tenant: tenant, pipeline: first} do
      others =
        for n <- 1..4 do
          insert_pipeline(%{
            tenant_id: tenant.id,
            name: "old-forms-batch-#{n}-#{System.unique_integer([:positive])}"
          })
        end

      for pipeline <- [first | others] do
        Repo.query!(~s(UPDATE pipelines SET "implementation" = $1 WHERE id = $2), [
          [@old_cache],
          Ecto.UUID.dump!(pipeline.id)
        ])
      end

      assert %{pipelines: count} = @migration.run(Repo, :up, batch_size: 2)
      assert count >= 5

      for pipeline <- [first | others] do
        %{rows: [[implementation]]} =
          Repo.query!(~s(SELECT "implementation" FROM pipelines WHERE id = $1), [
            Ecto.UUID.dump!(pipeline.id)
          ])

        assert [%{"type" => "around", "plugin" => "response_cache"}] = implementation
      end
    end

    test "a recipe is rewritten only when its new text holds the same pipeline", %{
      tenant: tenant
    } do
      good = """
      implementation:
        - id: rates
          type: cache
          ttl: 60
          steps:
            - id: upstream
              plugin: upstream
      """

      # The pattern also matches a line of a block scalar, which is no node.
      odd = """
      description: |
        type: cache
      implementation:
        - id: upstream
          plugin: upstream
      """

      loops = """
      before:
        - plugin: for_each
          configuration:
            inline: true
            each:
              in: request_body
          steps:
            - type: throttle
              name: erp
              calls: 5
              steps:
                - plugin: continue
                  configuration: {}
        - id: parked
          plugin: for_each
          configuration:
            inline: false
            pipeline_id: other
          steps:
            - plugin: request
      """

      [good_id, odd_id, loops_id] = Enum.map([good, odd, loops], &insert_recipe(tenant, &1))

      assert %{recipes: 2} = @migration.run(Repo, :up)
      assert recipe_text(loops_id) =~ "plugin: throttle"

      assert recipe_text(good_id) =~ "plugin: response_cache"
      assert recipe_text(odd_id) == odd
    end
  end

  defp insert_recipe(tenant, text) do
    id = Ecto.UUID.generate()
    n = System.unique_integer([:positive])

    Repo.query!(
      "INSERT INTO pipeline_recipes (id, title, slug, description, pipeline_text, tests_text, tenant_id) " <>
        "VALUES ($1, $2, $3, '', $4, '', $5)",
      [Ecto.UUID.dump!(id), "Recipe #{n}", "recipe-#{n}", text, Ecto.UUID.dump!(tenant.id)]
    )

    id
  end

  defp recipe_text(id) do
    %{rows: [[text]]} =
      Repo.query!("SELECT pipeline_text FROM pipeline_recipes WHERE id = $1", [
        Ecto.UUID.dump!(id)
      ])

    text
  end
end
