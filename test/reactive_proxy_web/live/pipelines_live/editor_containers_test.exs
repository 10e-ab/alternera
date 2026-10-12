defmodule ReactiveProxyWeb.PipelinesLive.EditorContainersTest do
  @moduledoc """
  Containers in the pipeline editor: a choice (the picker's Choice entry) with its
  branches (Add branch), each with When conditions edited with the
  condition editor shared with the match, and an Otherwise list (Add
  otherwise, removable); a try (its Try entry) with its Try list and catches
  (Add catch), each with Errors, When conditions, its steps and Then.
  Nested cards collapse like steps; a save stores the tree and a reload
  shows it as it was left.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Pipelines.Pipeline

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
          priority: 50
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp click(view, id), do: view |> element("##{id}") |> render_click()

  # A container comes from the same picker as a step (`container:<type>`).
  defp add_container(view, list_key, type),
    do: add_step(view, "container:#{type}", list_key, list_key)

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

  @choice "pipeline-step-on_receive-0"

  describe "a choice" do
    test "picking Choice adds a choice with one branch and a When condition", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(
               view,
               "#pipeline-add-step-on_receive option[value='container:choice']",
               "Choice"
             )

      add_container(view, "on_receive", "choice")

      assert has_element?(view, "##{@choice}[data-node-kind='choice']")
      assert has_element?(view, "##{@choice}-title", "choice-1 · Choice")
      assert has_element?(view, "##{@choice}-branch-0", "Branch 1")
      assert has_element?(view, "##{@choice}-branch-0-when", "When")
      # No condition to start with: the user picks one.
      refute has_element?(view, "##{@choice}-branch-0-when [data-condition-type]")
      assert has_element?(view, "##{@choice}-branch-0-add-condition")
      # The branch's own list, with its pickers.
      assert has_element?(view, "#pipeline-add-step-on_receive-0-branch-0")
      assert has_element?(view, "##{@choice}-add-branch", "Add branch")
      assert has_element?(view, "##{@choice}-add-otherwise", "Add otherwise")
      refute has_element?(view, "##{@choice}-otherwise")
      # The only branch cannot be removed.
      assert has_element?(view, "##{@choice}-branch-0-remove[disabled]")
    end

    test "the When picker offers head, variable, error and, outside On receive, the response", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_receive", "choice")
      add_container(view, "on_send", "choice")

      picker = "##{@choice}-branch-0-add-condition"
      assert has_element?(view, "#{picker} option[value='path']")
      assert has_element?(view, "#{picker} option[value='var']")
      assert has_element?(view, "#{picker} option[value='error']")
      refute has_element?(view, "#{picker} option[value='response_status']")
      refute has_element?(view, "#{picker} option[value='response_header']")
      assert has_element?(view, "#{picker} option[value='headers']", "Request Headers")
      # A branch is decided on the head: no body condition.
      refute has_element?(view, "#{picker} option[value='request_body']")

      response = "#pipeline-step-on_send-0-branch-0-add-condition"
      assert has_element?(view, "#{response} option[value='response_status']")
      assert has_element?(view, "#{response} option[value='response_header']", "Response Header")
    end

    test "branches, their conditions, steps and Otherwise are saved and shown on reload", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_receive", "choice")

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

      add_step(view, "rewrite", "on_receive-0-branch-0", list_key(view, "on_receive-0-branch-0"))
      assert has_element?(view, "#pipeline-step-on_receive-0-branch-0-0[data-plugin='rewrite']")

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
      add_step(view, "fail", "on_receive-0-otherwise", list_key(view, "on_receive-0-otherwise"))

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
             ] = stored(pipeline, tenant).on_receive

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      assert has_element?(view, "##{@choice}-title", "choice-1 · Choice")
      assert has_element?(view, "##{@choice}-branch-0-when [data-condition-type='var']")
      assert has_element?(view, "#pipeline-step-on_receive-0-branch-0-0", "rewrite-1")
      assert has_element?(view, "##{@choice}-branch-1-when [data-condition-type='method']")
      assert has_element?(view, "#pipeline-step-on_receive-0-otherwise-0", "fail-1")
    end

    test "a Response Header branch in On send is saved with its name, operator and value", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_send", "choice")

      choice = "pipeline-step-on_send-0"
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
             ] = stored(pipeline, tenant).on_send
    end

    test "a branch's id and description are saved, shown after its number, and must differ", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_receive", "choice")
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
               stored(pipeline, tenant).on_receive

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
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
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_receive", "choice")

      refute has_element?(view, "##{@choice}-branch-0[data-collapsed]")
      view |> element("##{@choice}-branch-0-collapse") |> render_click()
      assert has_element?(view, "##{@choice}-branch-0[data-collapsed='true']")
      assert has_element?(view, "##{@choice}-branch-0-body.hidden")
      assert has_element?(view, "##{@choice}-branch-0-summary", "no conditions · no steps")

      view |> element("##{@choice}-branch-0-title") |> render_click()
      refute has_element?(view, "##{@choice}-branch-0[data-collapsed]")
      refute has_element?(view, "##{@choice}-branch-0-summary")
    end

    test "Otherwise can be removed again", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_receive", "choice")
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
        "condition" => %{key => %{"name" => "x"}}
      })

      save(view, pipeline)
      assert [choice] = stored(pipeline, tenant).on_receive
      refute Map.has_key?(choice, "otherwise")
    end
  end

  describe "a try" do
    @try_card "pipeline-step-on_receive-0"

    test "a catch folds to its header like a branch", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_receive", "try")

      view |> element("##{@try_card}-catch-0-collapse") |> render_click()
      assert has_element?(view, "##{@try_card}-catch-0[data-collapsed='true']")
      assert has_element?(view, "##{@try_card}-catch-0-body.hidden")

      view |> element("##{@try_card}-catch-0-title") |> render_click()
      refute has_element?(view, "##{@try_card}-catch-0[data-collapsed]")
    end

    test "picking Try adds a try with a Try list and one catch", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_container(view, "on_receive", "try")

      assert has_element?(view, "##{@try_card}[data-node-kind='try']")
      assert has_element?(view, "##{@try_card}-title", "try-1 · Try")
      assert has_element?(view, "##{@try_card}-try", "Try")
      assert has_element?(view, "#pipeline-add-step-on_receive-0-try")
      assert has_element?(view, "##{@try_card}-catch-0", "Catch 1")
      assert has_element?(view, "label[for='#{@try_card}-catch-0-errors']", "Errors")
      assert has_element?(view, "##{@try_card}-catch-0-when", "When")

      assert has_element?(
               view,
               "##{@try_card}-catch-0-then option[value='continue'][selected]",
               "Continue"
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
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      add_container(view, "on_receive", "try")

      add_step(view, "script", "on_receive-0-try", list_key(view, "on_receive-0-try"))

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

      add_step(view, "respond", "on_receive-0-catch-0", handler)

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
             ] = stored(pipeline, tenant).on_receive

      refute Map.has_key?(any, "errors")

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      assert has_element?(view, "##{@try_card}-catch-0-errors[value='timeout, script_error']")
      assert has_element?(view, "##{@try_card}-catch-0-then option[value='propagate'][selected]")
      assert has_element?(view, "#pipeline-step-on_receive-0-try-0[data-plugin='script']")
      assert has_element?(view, "#pipeline-step-on_receive-0-catch-0-0[data-plugin='respond']")
    end
  end

  test "a container collapses to its header; its body is kept", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_container(view, "on_receive", "try")

    click(view, "pipeline-step-on_receive-0-collapse")
    assert has_element?(view, "#pipeline-step-on_receive-0[data-collapsed='true']")

    assert has_element?(
             view,
             "#pipeline-step-on_receive-0-card-body.hidden #pipeline-step-on_receive-0-try"
           )

    click(view, "pipeline-step-on_receive-0-collapse")
    refute has_element?(view, "#pipeline-step-on_receive-0-card-body.hidden")
  end

  test "a node dropped into a branch moves there; a container cannot go into itself", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_container(view, "on_receive", "choice")

    view
    |> element("#pipeline-add-step-on_receive")
    |> render_change(%{
      "_target" => ["add_step", "on_receive"],
      "add_step" => %{"on_receive" => "rewrite"}
    })

    branch = list_key(view, "on_receive-0-branch-0")
    step = attribute(view, "#pipeline-step-on_receive-1", "data-node-key")

    view
    |> element("#pipeline-list-on_receive")
    |> render_hook("drop_node", %{"key" => step, "list" => branch, "index" => 0})

    assert has_element?(view, "#pipeline-step-on_receive-0-branch-0-0[data-plugin='rewrite']")
    refute has_element?(view, "#pipeline-step-on_receive-1")

    choice = attribute(view, "#pipeline-step-on_receive-0", "data-node-key")

    ExUnit.CaptureLog.capture_log(fn ->
      view
      |> element("#pipeline-list-on_receive")
      |> render_hook("drop_node", %{"key" => choice, "list" => branch, "index" => 0})
    end)

    assert has_element?(view, "#pipeline-step-on_receive-0[data-node-kind='choice']")
  end

  test "removing a container removes what it holds", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_container(view, "on_receive", "try")
    add_step(view, "fail", "on_receive-0-try", list_key(view, "on_receive-0-try"))

    assert has_element?(view, "#pipeline-step-on_receive-0-remove[data-confirm]")
    click(view, "pipeline-step-on_receive-0-remove")

    refute has_element?(view, "#pipeline-step-on_receive-0")
    save(view, pipeline)
    assert stored(pipeline, tenant).on_receive == []
  end
end
