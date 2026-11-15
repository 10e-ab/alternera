defmodule AlterneraProxyWeb.PipelinesLive.EditorContainersTest do
  @moduledoc """
  Containers in the pipeline editor: a choice (the picker's Choice entry) with its
  branches (Add branch), each with When conditions edited with the
  condition editor shared with the match, and an Otherwise list (Add
  otherwise, removable); a try (its Try entry) with its Try list and catches
  (Add catch), each with Errors, When conditions, its steps and Then; a
  cache (its Cache entry) with its settings, two condition lists and its
  steps.
  Nested cards collapse like steps; a save stores the tree and a reload
  shows it as it was left.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Containers Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "containers_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Containers #{System.unique_integer([:positive])}",
          host_pattern: "containers.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          # Writes the variable the tests' conditions read: a pipeline's
          # variables are its own, so the save refuses a read of one no
          # step of it writes (spec 063 S3).
          on_error: [
            %{
              "id" => "set-kind",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => ~s|return {tier = "a"}|,
                "target" => %{"in" => "vars", "name" => "kind"}
              }
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp request_steps(pipeline), do: Flow.split(pipeline).request
  defp response_steps(pipeline), do: Flow.split(pipeline).response

  defp click(view, id), do: view |> element("##{id}") |> render_click()

  # A container comes from the same picker as a step (`container:<type>`):
  # `:request` is Before's picker, `:response` After's.
  defp add_container(view, :request, type),
    do: add_step(view, "container:#{type}", "before", "before")

  defp add_container(view, :response, type),
    do: add_step(view, "container:#{type}", "after", "after")

  defp add_step(view, plugin, list_dom, list_key) do
    view
    |> element("#pipeline-add-step-#{list_dom}")
    |> render_change(%{"_target" => ["add_step", list_key], "add_step" => %{list_key => plugin}})
  end

  defp attribute(view, selector, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  # A branch's or catch's key, from its card part.
  defp part_key(view, selector, attribute), do: attribute(view, selector, attribute)

  defp list_key(view, list_dom),
    do: attribute(view, "#pipeline-list-#{list_dom}", "data-node-list")

  # A condition's key: the last row of the When list under `when_dom`.
  defp last_condition_key(view, when_dom) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{when_dom} [data-condition-type]")
    |> LazyHTML.attribute("id")
    |> List.last()
    |> String.replace_prefix("pipeline-condition-", "")
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  @choice "pipeline-step-before-0"

  describe "a choice" do
    test "picking Choice adds a choice with one branch and a When condition", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               view,
               "#pipeline-add-step-before option[value='container:choice']",
               "Choice"
             )

      add_container(view, :request, "choice")

      assert has_element?(view, "##{@choice}[data-node-kind='choice']")
      assert has_element?(view, "##{@choice}-title", "choice-1 · Choice")
      assert has_element?(view, "##{@choice}-branch-0", "Branch 1")
      assert has_element?(view, "##{@choice}-branch-0-when", "When")
      # No condition to start with: the user picks one.
      refute has_element?(view, "##{@choice}-branch-0-when [data-condition-type]")
      assert has_element?(view, "##{@choice}-branch-0-add-condition")
      # The branch's own list, with its pickers.
      assert has_element?(view, "#pipeline-add-step-before-0-branch-0")
      assert has_element?(view, "##{@choice}-add-branch", "Add branch")
      assert has_element?(view, "##{@choice}-add-otherwise", "Add otherwise")
      refute has_element?(view, "##{@choice}-otherwise")
      # The only branch cannot be removed.
      assert has_element?(view, "##{@choice}-branch-0-remove[disabled]")
    end

    test "the When picker offers head, variable, error and, below the pivot, the response", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "choice")
      add_container(view, :response, "choice")

      picker = "##{@choice}-branch-0-add-condition"
      assert has_element?(view, "#{picker} option[value='path']")
      assert has_element?(view, "#{picker} option[value='var']")
      assert has_element?(view, "#{picker} option[value='error']")
      refute has_element?(view, "#{picker} option[value='response_status']")
      refute has_element?(view, "#{picker} option[value='response_header']")
      assert has_element?(view, "#{picker} option[value='headers']", "Request Headers")
      # A branch is decided on the head: no body condition.
      refute has_element?(view, "#{picker} option[value='request_body']")

      # The response choice is After's first node.
      response = "#pipeline-step-after-0-branch-0-add-condition"
      assert has_element?(view, "#{response} option[value='response_status']")
      assert has_element?(view, "#{response} option[value='response_header']", "Response Header")
    end

    test "branches, their conditions, steps and Otherwise are saved and shown on reload", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "choice")

      # Branch 1: a var condition from the picker, kind equals "a" (the
      # condition editor's fields).
      first_branch = part_key(view, "##{@choice}-branch-0", "data-branch")

      view
      |> element("##{@choice}-branch-0-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", first_branch],
        "node_condition_type" => %{first_branch => "var"}
      })

      key = last_condition_key(view, "#{@choice}-branch-0-when")

      for {field, value} <- [{"name", "kind"}, {"path", "tier"}, {"value", "a"}] do
        view
        |> element("#pipeline-condition-#{key}-#{field}")
        |> render_change(%{
          "_target" => ["condition", key, field],
          "condition" => %{key => %{field => value}}
        })
      end

      add_step(view, "rewrite", "before-0-branch-0", list_key(view, "before-0-branch-0"))
      assert has_element?(view, "#pipeline-step-before-0-branch-0-0[data-plugin='rewrite']")

      # Branch 2: a method condition from the picker.
      click(view, "#{@choice}-add-branch")
      assert has_element?(view, "##{@choice}-branch-1")
      branch = part_key(view, "##{@choice}-branch-1", "data-branch")

      view
      |> element("##{@choice}-branch-1-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", branch],
        "node_condition_type" => %{branch => "method"}
      })

      assert has_element?(view, "##{@choice}-branch-1-when [data-condition-type='method']")
      refute has_element?(view, "##{@choice}-branch-1-when [data-condition-type='var']")

      # Otherwise, with a Fail step.
      click(view, "#{@choice}-add-otherwise")
      assert has_element?(view, "##{@choice}-otherwise", "Otherwise")
      refute has_element?(view, "##{@choice}-add-otherwise")
      add_step(view, "fail", "before-0-otherwise", list_key(view, "before-0-otherwise"))

      save(view, pipeline)

      assert [
               %{
                 "id" => "choice-1",
                 "type" => "choice",
                 "branches" => [
                   %{
                     "when" => [
                       %{"type" => "var", "name" => "kind", "path" => "tier", "value" => "a"}
                     ],
                     "steps" => [%{"id" => "rewrite-1", "plugin" => "rewrite"}]
                   },
                   %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => []}
                 ],
                 "otherwise" => [%{"id" => "fail-1", "plugin" => "fail"}]
               }
             ] = request_steps(stored(pipeline, tenant))

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{@choice}-title", "choice-1 · Choice")
      assert has_element?(view, "##{@choice}-branch-0-when [data-condition-type='var']")
      assert has_element?(view, "#pipeline-step-before-0-branch-0-0", "rewrite-1")
      assert has_element?(view, "##{@choice}-branch-1-when [data-condition-type='method']")
      assert has_element?(view, "#pipeline-step-before-0-otherwise-0", "fail-1")
    end

    test "a Response Header branch below the pivot is saved with its name, operator and value", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :response, "choice")

      # In After, on the response.
      choice = "pipeline-step-after-0"
      branch = part_key(view, "##{choice}-branch-0", "data-branch")

      view
      |> element("##{choice}-branch-0-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", branch],
        "node_condition_type" => %{branch => "response_header"}
      })

      key = last_condition_key(view, "#{choice}-branch-0-when")
      assert has_element?(view, "#pipeline-condition-#{key}", "Response Header")

      for {field, value} <- [{"name", "content-type"}, {"operator", "contains"}, {"value", "xml"}] do
        view
        |> element("#pipeline-condition-#{key}-#{field}")
        |> render_change(%{
          "_target" => ["condition", key, field],
          "condition" => %{key => %{field => value}}
        })
      end

      save(view, pipeline)

      assert [
               %{
                 "type" => "choice",
                 "branches" => [
                   %{
                     "when" => [
                       %{
                         "type" => "response_header",
                         "name" => "content-type",
                         "operator" => "contains",
                         "value" => "xml"
                       }
                     ]
                   }
                 ]
               }
             ] = response_steps(stored(pipeline, tenant))
    end

    test "a branch's id and description are saved, shown after its number, and must differ", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "choice")
      first_branch = part_key(view, "##{@choice}-branch-0", "data-branch")

      view
      |> element("##{@choice}-branch-0-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", first_branch],
        "node_condition_type" => %{first_branch => "var"}
      })

      key = last_condition_key(view, "#{@choice}-branch-0-when")

      view
      |> element("#pipeline-condition-#{key}-name")
      |> render_change(%{
        "_target" => ["condition", key, "name"],
        "condition" => %{key => %{"name" => "kind"}}
      })

      assert has_element?(view, "##{@choice}-branch-0-meta-toggle", "Id & description")

      view
      |> element("##{@choice}-branch-0-id")
      |> render_change(%{
        "_target" => ["branch_id", first_branch],
        "branch_id" => %{first_branch => "priority"}
      })

      view
      |> element("##{@choice}-branch-0-description")
      |> render_change(%{
        "_target" => ["branch_description", first_branch],
        "branch_description" => %{first_branch => "Priority orders"}
      })

      assert has_element?(view, "##{@choice}-branch-0-title", "Branch 1 · priority")

      save(view, pipeline)

      assert [%{"branches" => [%{"id" => "priority", "description" => "Priority orders"}]}] =
               request_steps(stored(pipeline, tenant))

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{@choice}-branch-0-title", "Branch 1 · priority")
      assert has_element?(view, "##{@choice}-branch-0-id[value='priority']")

      # A second branch with the same id is refused at save.
      click(view, "#{@choice}-add-branch")
      second = part_key(view, "##{@choice}-branch-1", "data-branch")

      view
      |> element("##{@choice}-branch-1-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", second],
        "node_condition_type" => %{second => "method"}
      })

      view
      |> element("##{@choice}-branch-1-id")
      |> render_change(%{
        "_target" => ["branch_id", second],
        "branch_id" => %{second => "priority"}
      })

      view |> element("#pipeline-editor-form") |> render_submit()
      assert render(view) =~ "two branches have the id &quot;priority&quot;"
    end

    test "a branch folds to its header on the chevron or the title, with a summary", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "choice")

      refute has_element?(view, "##{@choice}-branch-0[data-collapsed]")
      view |> element("##{@choice}-branch-0-collapse") |> render_click()
      assert has_element?(view, "##{@choice}-branch-0[data-collapsed='true']")
      assert has_element?(view, "##{@choice}-branch-0-body.hidden")
      assert has_element?(view, "##{@choice}-branch-0-summary", "no conditions · no steps")

      view |> element("##{@choice}-branch-0-title") |> render_click()
      refute has_element?(view, "##{@choice}-branch-0[data-collapsed]")
      refute has_element?(view, "##{@choice}-branch-0-summary")
    end

    test "Otherwise folds to its header on the chevron or the title, with its step count", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "choice")
      click(view, "#{@choice}-add-otherwise")

      refute has_element?(view, "##{@choice}-otherwise-body.hidden")
      view |> element("##{@choice}-otherwise-collapse") |> render_click()
      assert has_element?(view, "##{@choice}-otherwise-body.hidden")
      assert has_element?(view, "##{@choice}-otherwise-collapse[aria-expanded='false']")
      assert has_element?(view, "##{@choice}-otherwise-summary", "no steps")

      view |> element("##{@choice}-otherwise-title") |> render_click()
      refute has_element?(view, "##{@choice}-otherwise-body.hidden")
      refute has_element?(view, "##{@choice}-otherwise-summary")
    end

    test "the branches and Otherwise sit under a Configuration toggle", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "choice")
      click(view, "#{@choice}-add-otherwise")

      assert has_element?(view, "##{@choice}-configuration-toggle", "Configuration")
      assert has_element?(view, "##{@choice}-configuration-content ##{@choice}-branch-0")
      assert has_element?(view, "##{@choice}-configuration-content ##{@choice}-otherwise")
    end

    test "Otherwise can be removed again", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "choice")
      click(view, "#{@choice}-add-otherwise")
      click(view, "#{@choice}-remove-otherwise")

      refute has_element?(view, "##{@choice}-otherwise")
      assert has_element?(view, "##{@choice}-add-otherwise")

      # A condition, so the branch saves.
      first_branch = part_key(view, "##{@choice}-branch-0", "data-branch")

      view
      |> element("##{@choice}-branch-0-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", first_branch],
        "node_condition_type" => %{first_branch => "var"}
      })

      key = last_condition_key(view, "#{@choice}-branch-0-when")

      view
      |> element("#pipeline-condition-#{key}-name")
      |> render_change(%{
        "_target" => ["condition", key, "name"],
        "condition" => %{key => %{"name" => "kind"}}
      })

      save(view, pipeline)
      assert [choice] = request_steps(stored(pipeline, tenant))
      refute Map.has_key?(choice, "otherwise")
    end
  end

  describe "a try" do
    @try_card "pipeline-step-before-0"

    test "a catch folds to its header like a branch", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "try")

      view |> element("##{@try_card}-catch-0-collapse") |> render_click()
      assert has_element?(view, "##{@try_card}-catch-0[data-collapsed='true']")
      assert has_element?(view, "##{@try_card}-catch-0-body.hidden")

      view |> element("##{@try_card}-catch-0-title") |> render_click()
      refute has_element?(view, "##{@try_card}-catch-0[data-collapsed]")
    end

    test "picking Try adds a try with a Try list and one catch", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_container(view, :request, "try")

      assert has_element?(view, "##{@try_card}[data-node-kind='try']")
      assert has_element?(view, "##{@try_card}-title", "try-1 · Try")
      assert has_element?(view, "##{@try_card}-try", "Try")
      assert has_element?(view, "#pipeline-add-step-before-0-try")
      assert has_element?(view, "##{@try_card}-catch-0", "Catch 1")
      assert has_element?(view, "label[for='#{@try_card}-catch-0-errors']", "Errors")
      assert has_element?(view, "##{@try_card}-catch-0-when", "When")

      assert has_element?(
               view,
               "##{@try_card}-catch-0-then option[value='continue'][selected]",
               "Go on"
             )

      assert has_element?(
               view,
               "##{@try_card}-catch-0-then option[value='propagate']",
               "Propagate"
             )

      assert has_element?(view, "##{@try_card}-add-catch", "Add catch")
    end

    test "a catch's errors, then and steps are saved, and shown on reload", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "try")

      add_step(view, "script", "before-0-try", list_key(view, "before-0-try"))

      handler = part_key(view, "##{@try_card}-catch-0", "data-catch")

      view
      |> element("##{@try_card}-catch-0-errors")
      |> render_change(%{
        "_target" => ["catch_errors", handler],
        "catch_errors" => %{handler => "timeout, script_error"}
      })

      view
      |> element("##{@try_card}-catch-0-then")
      |> render_change(%{
        "_target" => ["catch_then", handler],
        "catch_then" => %{handler => "propagate"}
      })

      add_step(view, "respond", "before-0-catch-0", handler)

      click(view, "#{@try_card}-add-catch")
      assert has_element?(view, "##{@try_card}-catch-1")

      save(view, pipeline)

      assert [
               %{
                 "id" => "try-1",
                 "type" => "try",
                 "steps" => [%{"id" => "script-1", "plugin" => "script"}],
                 "catches" => [
                   %{
                     "errors" => ["timeout", "script_error"],
                     "then" => "propagate",
                     "steps" => [%{"id" => "respond-1", "plugin" => "respond"}]
                   },
                   %{"then" => "continue", "steps" => []} = any
                 ]
               }
             ] = request_steps(stored(pipeline, tenant))

      refute Map.has_key?(any, "errors")

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{@try_card}-catch-0-errors[value='timeout, script_error']")
      assert has_element?(view, "##{@try_card}-catch-0-then option[value='propagate'][selected]")
      assert has_element?(view, "#pipeline-step-before-0-try-0[data-plugin='script']")
      assert has_element?(view, "#pipeline-step-before-0-catch-0-0[data-plugin='respond']")
    end
  end

  describe "a cache" do
    @cache_card "pipeline-step-before-0"

    defp set_cache_field(view, field, value) do
      key = attribute(view, "##{@cache_card}", "data-node-key")

      view
      |> element("##{@cache_card}-cache-#{field}")
      |> render_change(%{
        "_target" => ["cache_field", key, field],
        "cache_field" => %{key => %{field => value}}
      })
    end

    test "picking Cache adds a cache with its settings, two condition lists and its steps", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               view,
               "#pipeline-add-step-before option[value='container:cache']",
               "Cache"
             )

      add_container(view, :request, "cache")

      assert has_element?(view, "##{@cache_card}[data-node-kind='cache']")
      assert has_element?(view, "##{@cache_card}-title", "cache-1 · Cache")
      assert has_element?(view, "##{@cache_card}-cache-help", "${steps.cache-1.status}")

      for field <- ~w(key store ttl wait_ms max_entries max_value_bytes max_bytes) do
        assert has_element?(view, "##{@cache_card}-cache-#{field}[value='']")
      end

      assert has_element?(
               view,
               "##{@cache_card}-cache-key[placeholder='Empty: method and full URL']"
             )

      assert has_element?(
               view,
               "##{@cache_card}-cache-key-hint",
               "${method} ${scheme} ${host} ${port} ${path}?${query}"
             )

      assert has_element?(view, "##{@cache_card}-skip-lookup-when", "Skip the lookup when")
      assert has_element?(view, "##{@cache_card}-store-when-when", "Keep only when")
      assert has_element?(view, "##{@cache_card}-cache", "Steps")
      assert has_element?(view, "#pipeline-add-step-before-0-cache")
      # A cache's list offers no pivot.
      refute has_element?(view, "#pipeline-add-step-before-0-cache option[value='upstream']")
    end

    test "its settings, conditions, steps and Enabled are saved, and shown on reload", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "cache")

      set_cache_field(view, "key", "${method} ${path}")
      set_cache_field(view, "ttl", "300")
      set_cache_field(view, "store", "rates")
      set_cache_field(view, "wait_ms", "2000")
      set_cache_field(view, "max_entries", "50")

      # Each setting went to the editing session as a `set_cache`.
      session = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id))
      %{document: document, activity: activity} = Session.snapshot(session)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "response_cache",
                 "settings" => %{
                   "key" => "${method} ${path}",
                   "ttl" => 300,
                   "store" => "rates",
                   "wait_ms" => 2000,
                   "limits" => %{"max_entries" => 50}
                 }
               }
             ] = document["before"]

      assert Enum.any?(activity, &(&1["type"] == "set_cache"))

      owner = "#{attribute(view, "##{@cache_card}", "data-node-key")}/skip_lookup_when"

      view
      |> element("##{@cache_card}-skip-lookup-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", owner],
        "node_condition_type" => %{owner => "method"}
      })

      assert has_element?(
               view,
               "##{@cache_card}-skip-lookup-when [data-condition-type='method']"
             )

      add_step(view, "rewrite", "before-0-cache", list_key(view, "before-0-cache"))
      assert has_element?(view, "#pipeline-step-before-0-cache-0[data-plugin='rewrite']")

      click(view, "#{@cache_card}-enabled")
      assert has_element?(view, "##{@cache_card}[data-disabled='true']")

      save(view, pipeline)

      assert [
               %{
                 "id" => "cache-1",
                 "type" => "around",
                 "plugin" => "response_cache",
                 "settings" => %{
                   "key" => "${method} ${path}",
                   "ttl" => 300,
                   "store" => "rates",
                   "wait_ms" => 2000,
                   "limits" => %{"max_entries" => 50},
                   "skip_lookup_when" => [%{"type" => "method", "value" => "GET"}]
                 },
                 "enabled" => false,
                 "steps" => [%{"id" => "rewrite-1", "plugin" => "rewrite"}]
               } = cache
             ] = request_steps(stored(pipeline, tenant))

      refute Map.has_key?(cache, "store_when")

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{@cache_card}[data-node-kind='cache'][data-disabled='true']")
      assert has_element?(view, "##{@cache_card}-cache-key[value='${method} ${path}']")
      assert has_element?(view, "##{@cache_card}-cache-ttl[value='300']")
      assert has_element?(view, "##{@cache_card}-cache-max_entries[value='50']")
      assert has_element?(view, "##{@cache_card}-cache-max_bytes[value='']")
      assert has_element?(view, "##{@cache_card}-skip-lookup-when [data-condition-type='method']")
      assert has_element?(view, "#pipeline-step-before-0-cache-0[data-plugin='rewrite']")

      # A cleared field goes back to its default: it is stored no more.
      set_cache_field(view, "ttl", "")
      save(view, pipeline)
      assert [%{"settings" => cache}] = request_steps(stored(pipeline, tenant))
      refute Map.has_key?(cache, "ttl")
      assert cache["key"] == "${method} ${path}"
    end

    test "a cache moves like any node and is removed with what it holds", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "rewrite", "before", "before")
      add_container(view, :request, "cache")
      assert has_element?(view, "#pipeline-step-before-1[data-node-kind='cache']")

      click(view, "pipeline-step-before-1-move-up")
      assert has_element?(view, "#pipeline-step-before-0[data-node-kind='cache']")

      # The Rewrite step dropped into the cache's steps.
      step = attribute(view, "#pipeline-step-before-1", "data-node-key")

      view
      |> element("#pipeline-list-before")
      |> render_hook("drop_node", %{
        "key" => step,
        "list" => list_key(view, "before-0-cache"),
        "index" => 0
      })

      assert has_element?(view, "#pipeline-step-before-0-cache-0[data-plugin='rewrite']")
      refute has_element?(view, "#pipeline-step-before-1")

      save(view, pipeline)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "response_cache",
                 "settings" => %{},
                 "steps" => [%{"plugin" => "rewrite"}]
               }
             ] =
               request_steps(stored(pipeline, tenant))

      click(view, "pipeline-step-before-0-remove")
      refute has_element?(view, "#pipeline-step-before-0")
      save(view, pipeline)
      assert request_steps(stored(pipeline, tenant)) == []
    end
  end

  describe "a response cache" do
    @impl_cache "pipeline-step-implementation-0"

    defp implementation(pipeline), do: Flow.get(pipeline, :implementation)

    # Upstream taken out of Implementation, a cache put there, and
    # Upstream picked in the cache's empty steps.
    defp wrap_upstream_in_cache(view) do
      click(view, "pipeline-step-implementation-0-remove")
      add_step(view, "container:cache", "implementation", "implementation")

      add_step(
        view,
        "upstream",
        "implementation-0-cache",
        list_key(view, "implementation-0-cache")
      )
    end

    test "Upstream wraps in a cache and back out; the stored shape follows", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      click(view, "pipeline-step-implementation-0-remove")
      add_step(view, "container:cache", "implementation", "implementation")

      # The cache's empty steps offer Upstream, never Continue.
      picker = "#pipeline-add-step-implementation-0-cache"
      assert has_element?(view, "#{picker} option[value='upstream']")
      refute has_element?(view, "#{picker} option[value='continue']")
      # Not a response cache yet: no response rules.
      refute has_element?(view, "##{@impl_cache}-cache-response")

      add_step(
        view,
        "upstream",
        "implementation-0-cache",
        list_key(view, "implementation-0-cache")
      )

      # The cache holds the pivot: Implementation says Upstream, nothing
      # else goes beside it or into the cache, and both stay pinned.
      assert has_element?(view, "#pipeline-section-implementation[data-state='upstream']")
      assert has_element?(view, "#pipeline-step-implementation-0-cache-0[data-plugin='upstream']")
      assert has_element?(view, "#pipeline-step-implementation-0-cache-0 #pipeline-upstream-node")
      refute has_element?(view, picker)
      refute has_element?(view, "#pipeline-add-step-implementation")
      assert has_element?(view, "##{@impl_cache}-cache-response")

      save(view, pipeline)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "response_cache",
                 "settings" => %{},
                 "steps" => [%{"type" => "upstream"}]
               } = cache
             ] =
               implementation(stored(pipeline, tenant))

      refute Map.has_key?(cache, "response")
      assert Flow.pivot_kind(stored(pipeline, tenant)) == :upstream

      # Out again: the cache goes, Upstream comes back on its own.
      click(view, "pipeline-step-implementation-0-remove")
      add_step(view, "upstream", "implementation", "implementation")
      save(view, pipeline)

      assert [%{"type" => "upstream"}] = implementation(stored(pipeline, tenant))
    end

    test "its response rules are saved under response and shown on reload", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      wrap_upstream_in_cache(view)

      key = attribute(view, "##{@impl_cache}", "data-node-key")

      view
      |> element("##{@impl_cache}-cache-statuses")
      |> render_change(%{
        "_target" => ["cache_field", key, "statuses"],
        "cache_field" => %{key => %{"statuses" => "200, 404"}}
      })

      for rule <- ~w(cache_authorized status_header) do
        view
        |> element("##{@impl_cache}-cache-#{rule}")
        |> render_change(%{
          "_target" => ["cache_rule", key, rule],
          "cache_rule" => %{key => %{rule => "true"}}
        })
      end

      # The rules went to the editing session as one `set_cache` field.
      session = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id))
      %{document: document} = Session.snapshot(session)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "response_cache",
                 "settings" => %{"response" => %{"statuses" => [200, 404]}}
               }
             ] = document["implementation"]

      save(view, pipeline)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "response_cache",
                 "settings" => %{
                   "response" =>
                     %{
                       "statuses" => [200, 404],
                       "cache_authorized" => true,
                       "status_header" => true
                     } = response
                 }
               }
             ] = implementation(stored(pipeline, tenant))

      refute Map.has_key?(response, "allow_set_cookie")

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{@impl_cache}-cache-statuses[value='200, 404']")
      assert has_element?(view, "##{@impl_cache}-cache-cache_authorized[checked]")
      refute has_element?(view, "##{@impl_cache}-cache-allow_set_cookie[checked]")

      # Back to the defaults: response is stored no more.
      key = attribute(view, "##{@impl_cache}", "data-node-key")

      view
      |> element("##{@impl_cache}-cache-statuses")
      |> render_change(%{
        "_target" => ["cache_field", key, "statuses"],
        "cache_field" => %{key => %{"statuses" => ""}}
      })

      for rule <- ~w(cache_authorized status_header) do
        view
        |> element("##{@impl_cache}-cache-#{rule}")
        |> render_change(%{
          "_target" => ["cache_rule", key, rule],
          "cache_rule" => %{key => %{rule => "false"}}
        })
      end

      save(view, pipeline)
      assert [cache] = implementation(stored(pipeline, tenant))
      refute Map.has_key?(cache, "response")
    end

    test "a Try around the cache around Upstream is the pivot too", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      click(view, "pipeline-step-implementation-0-remove")
      add_step(view, "container:try", "implementation", "implementation")

      add_step(
        view,
        "container:cache",
        "implementation-0-try",
        list_key(view, "implementation-0-try")
      )

      picker = "#pipeline-add-step-implementation-0-try-0-cache"
      assert has_element?(view, "#{picker} option[value='upstream']")
      refute has_element?(view, "#{picker} option[value='continue']")

      add_step(
        view,
        "upstream",
        "implementation-0-try-0-cache",
        list_key(view, "implementation-0-try-0-cache")
      )

      assert has_element?(view, "#pipeline-section-implementation[data-state='upstream']")
      assert has_element?(view, "#pipeline-step-implementation-0-try-0-cache-response")
      refute has_element?(view, picker)
      refute has_element?(view, "#pipeline-add-step-implementation-0-try")
      # The catches still take steps.
      assert has_element?(view, "#pipeline-add-step-implementation-0-catch-0")

      save(view, pipeline)

      assert [
               %{
                 "type" => "try",
                 "steps" => [
                   %{
                     "type" => "around",
                     "plugin" => "response_cache",
                     "settings" => %{},
                     "steps" => [%{"type" => "upstream"}]
                   }
                 ]
               }
             ] = implementation(stored(pipeline, tenant))
    end

    test "a cache around own steps shows no response rules and offers no pivot", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_container(view, :request, "cache")
      add_step(view, "rewrite", "before-0-cache", list_key(view, "before-0-cache"))

      refute has_element?(view, "#pipeline-step-before-0-cache-response")
      refute has_element?(view, "#pipeline-add-step-before-0-cache option[value='continue']")
    end
  end

  test "a container collapses to its header; its body is kept", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_container(view, :request, "try")

    click(view, "pipeline-step-before-0-collapse")
    assert has_element?(view, "#pipeline-step-before-0[data-collapsed='true']")

    assert has_element?(
             view,
             "#pipeline-step-before-0-card-body.hidden #pipeline-step-before-0-try"
           )

    click(view, "pipeline-step-before-0-collapse")
    refute has_element?(view, "#pipeline-step-before-0-card-body.hidden")
  end

  test "a node dropped into a branch moves there; a container cannot go into itself", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_container(view, :request, "choice")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rewrite"}
    })

    branch = list_key(view, "before-0-branch-0")
    step = attribute(view, "#pipeline-step-before-1", "data-node-key")

    view
    |> element("#pipeline-list-before")
    |> render_hook("drop_node", %{"key" => step, "list" => branch, "index" => 0})

    assert has_element?(view, "#pipeline-step-before-0-branch-0-0[data-plugin='rewrite']")
    # Before holds the choice alone; the Upstream pivot stays in
    # Implementation.
    refute has_element?(view, "#pipeline-step-before-1")
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")

    choice = attribute(view, "#pipeline-step-before-0", "data-node-key")

    ExUnit.CaptureLog.capture_log(fn ->
      view
      |> element("#pipeline-list-before")
      |> render_hook("drop_node", %{"key" => choice, "list" => branch, "index" => 0})
    end)

    assert has_element?(view, "#pipeline-step-before-0[data-node-kind='choice']")
  end

  test "removing a container removes what it holds", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_container(view, :request, "try")
    add_step(view, "fail", "before-0-try", list_key(view, "before-0-try"))

    assert has_element?(view, "#pipeline-step-before-0-remove[data-confirm]")
    click(view, "pipeline-step-before-0-remove")

    # Before is empty again; only the Upstream pivot is left.
    refute has_element?(view, "#pipeline-step-before-0")
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")
    save(view, pipeline)
    assert request_steps(stored(pipeline, tenant)) == []
  end
end
