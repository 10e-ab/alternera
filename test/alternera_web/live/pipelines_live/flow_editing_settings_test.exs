defmodule AlterneraWeb.PipelinesLive.FlowEditingSettingsTest do
  @moduledoc """
  The flow view as an editor: the Pipeline and Match boxes, a container's
  own settings, the declared parameters and context, renaming an output or
  a step, a refused save, a choice's branches, the linked exchange, and the
  quiet session participant the flow writes with (`Editing.Session.join/3`'s
  `quiet:`).

  Split from `AlterneraWeb.PipelinesLive.FlowEditingTest` so that ExUnit
  runs the parts side by side; the setup and helpers are
  `AlterneraWeb.FlowEditingHelpers`. Each test's editing session is keyed
  by its own pipeline and carries its opener's `$callers`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraWeb.FlowEditingHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions

  setup :setup_flow_editing

  describe "the Pipeline and Match boxes" do
    test "the canvas draws the pipeline's settings and its match", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)

      assert has_element?(view, ~s|[data-flow-node="pipeline"]|, pipeline.name)
      assert has_element?(view, ~s|[data-flow-node="pipeline"]|, "team=core")
      assert has_element?(view, ~s|[data-flow-node="match"]|, "flow-edit-")
      assert has_element?(view, ~s|[data-flow-node="match"]|, "every request")

      render_hook(view, "select_node", %{"path" => "match"})
      assert has_element?(view, "#pipeline-flow-match-conditions", "None")
    end

    test "a key exchange row's is not stores negate in the draft",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "match"})

      view
      |> element("#pipeline-flow-match-add-condition")
      |> render_change(%{"condition_type" => "key_exchange"})

      [%{"type" => "key_exchange", "_eid" => eid}] = draft_document(key)["conditions"]

      view
      |> element("#pipeline-flow-match-condition-#{eid}-negate")
      |> render_change(%{
        "_target" => ["condition", eid, "negate"],
        "condition" => %{eid => %{"negate" => "true"}}
      })

      assert [%{"negate" => true}] = draft_document(key)["conditions"]

      assert has_element?(
               view,
               "#pipeline-flow-match-condition-#{eid}-negate option[selected]",
               "is not"
             )
    end

    test "in edit mode the match's conditions and host change in the draft",
         %{conn: conn, pipeline: pipeline, tenant: tenant, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "match"})

      view
      |> element("#pipeline-flow-match-add-condition")
      |> render_change(%{"condition_type" => "method"})

      [%{"type" => "method", "value" => "GET", "_eid" => eid}] = draft_document(key)["conditions"]
      assert has_element?(view, ~s|[data-flow-node="match"]|, "method GET")

      view
      |> element(~s|#pipeline-flow-match-condition-#{eid} [phx-value-value="POST"]|)
      |> render_click()

      assert [%{"value" => "POST"}] = draft_document(key)["conditions"]

      view
      |> element("#pipeline-flow-match-host")
      |> render_change(%{"host_pattern" => " api.example.test "})

      assert draft_document(key)["host_pattern"] == "api.example.test"

      # The Private switch (`Pipelines.Private`) flips the draft's field and
      # leaves the host.
      view |> element("#pipeline-flow-match-private") |> render_click()
      assert draft_document(key)["private"] == true
      assert draft_document(key)["labels"]["path"] == "[private]"
      assert draft_document(key)["host_pattern"] == "api.example.test"
      assert has_element?(view, "#pipeline-flow-match-host-private")
      # Drawn as a call from then on (`FlowState.private?/1`).
      assert has_element?(view, ~s|[data-flow-node="match"]|, "Parameters")
      assert has_element?(view, "#pipeline-flow[data-private='true']")

      view |> element("#pipeline-flow-match-private") |> render_click()
      assert draft_document(key)["private"] == false
      # Switching back leaves the label: it is the user's now.
      assert draft_document(key)["labels"]["path"] == "[private]"

      view
      |> element(~s|#pipeline-flow-match-condition-#{eid} [phx-click="remove_condition"]|)
      |> render_click()

      assert draft_document(key)["conditions"] == []
      assert stored(tenant, pipeline).conditions == []
    end

    test "the host is Any host or Specific hosts, as in the editor",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "match"})
      assert has_element?(view, "#pipeline-flow-match-conditions")
      assert has_element?(view, "#pipeline-flow-match-host-specific[aria-checked='true']")
      assert has_element?(view, "#pipeline-flow-match-host-input")

      view |> element("#pipeline-flow-match-host-any") |> render_click()
      assert draft_document(key)["host_pattern"] == "*"
      assert has_element?(view, "#pipeline-flow-match-host-any[aria-checked='true']")
      assert has_element?(view, "#pipeline-flow-match-host-any-note", "performance")
      refute has_element?(view, "#pipeline-flow-match-host-input")
      # The canvas says it in words, never the `*`.
      assert has_element?(view, ~s|[data-flow-node="match"]|, "any host")

      # Specific hosts puts the saved host back.
      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      assert draft_document(key)["host_pattern"] == pipeline.host_pattern

      assert has_element?(
               view,
               "#pipeline-flow-match-host-input[value='#{pipeline.host_pattern}']"
             )
    end

    test "a draft put back as it was saved has nothing to save or discard",
         %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "match"})

      view |> element("#pipeline-flow-match-host-any") |> render_click()
      assert has_element?(view, "#pipeline-flow-edit-changes", "1 unsaved change")
      refute has_element?(view, "#pipeline-flow-edit-save[disabled]")

      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      assert has_element?(view, "#pipeline-flow-edit-changes", "No unsaved changes")
      assert has_element?(view, "#pipeline-flow-edit-save[disabled]")
      assert has_element?(view, "#pipeline-flow-edit-discard[disabled]")
    end

    test "Specific hosts puts back a host typed since the draft began",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "match"})
      render_click(view, "flow_set_host", %{"host_pattern" => "typed.example.com"})

      view |> element("#pipeline-flow-match-host-any") |> render_click()
      view |> element("#pipeline-flow-match-host-specific") |> render_click()

      assert draft_document(key)["host_pattern"] == "typed.example.com"
    end

    test "Discard forgets a typed host, so Specific hosts does not bring it back",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "match"})
      view |> element("#pipeline-flow-match-host-any") |> render_click()
      view |> element("#pipeline-flow-edit-save") |> render_click()

      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      render_click(view, "flow_set_host", %{"host_pattern" => "typed.example.com"})
      view |> element("#pipeline-flow-match-host-any") |> render_click()
      view |> edit() |> set_name("Thrown away")
      view |> element("#pipeline-flow-edit-discard") |> render_click()

      render_hook(view, "select_node", %{"path" => "match"})
      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      refute draft_document(key)["host_pattern"] == "typed.example.com"
    end

    test "Save and Discard stand in the bottom bar, off until something changed",
         %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      assert has_element?(view, "#pipeline-flow-edit-save[disabled]")
      assert has_element?(view, "#pipeline-flow-edit-discard[disabled]")

      set_name(view, "Changed")
      refute has_element?(view, "#pipeline-flow-edit-save[disabled]")
      refute has_element?(view, "#pipeline-flow-edit-discard[disabled]")

      assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-save")
      assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-discard")
      refute has_element?(view, "#pipeline-flow-edit-bar button")
    end
  end

  describe "a container's own settings" do
    setup %{tenant: tenant, pipeline: pipeline} do
      pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            before: [
              %{
                "id" => "pick",
                "type" => "choice",
                "branches" => [
                  %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => []}
                ]
              },
              %{
                "id" => "guard",
                "type" => "try",
                "steps" => [],
                "catches" => [%{"steps" => [], "then" => "continue"}]
              },
              %{
                "id" => "kept",
                "type" => "around",
                "plugin" => "response_cache",
                "settings" => %{},
                "steps" => [
                  %{"id" => "inner", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}
                ]
              }
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!()

      {:ok, pipeline: pipeline}
    end

    defp doc_node(key, id),
      do: Enum.find(draft_document(key)["before"], &(&1["id"] == id))

    test "a choice: branches, their fields and conditions, and Otherwise",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})
      dom = "#pipeline-flow-container"

      view |> element("#{dom}-add-branch") |> render_click()
      assert [_, second] = doc_node(key, "pick")["branches"]
      eid = second["_eid"]

      view
      |> element("form[id^='pipeline-flow-container-branch-1-fields-']")
      |> render_change(%{
        "_target" => ["description"],
        "path" => "before/0",
        "part" => eid,
        "description" => "Posts"
      })

      # The picker sends itself alone, as a browser does: its owner names
      # the choice's path and the branch.
      owner = "part|before/0|#{eid}"

      view
      |> element("#{dom}-branch-1-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", owner],
        "node_condition_type" => %{owner => "method"}
      })

      branch = Enum.at(doc_node(key, "pick")["branches"], 1)
      assert branch["description"] == "Posts"
      assert [%{"type" => "method"}] = branch["when"]

      view |> element("#{dom}-otherwise") |> render_click()
      assert doc_node(key, "pick")["otherwise"] == []
      assert has_element?(view, "#{dom}-otherwise", "Remove Otherwise")

      view |> element("#{dom}-branch-1-remove") |> render_click()
      assert [_only] = doc_node(key, "pick")["branches"]
      assert has_element?(view, "#{dom}-branch-0-remove[disabled]")
    end

    test "a try: catches, their errors and Then",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/1"})
      dom = "#pipeline-flow-container"

      [first] = doc_node(key, "guard")["catches"]

      view
      |> element("form[id^='pipeline-flow-container-catch-0-fields-']")
      |> render_change(%{
        "_target" => ["errors"],
        "path" => "before/1",
        "part" => first["_eid"],
        "errors" => "timeout, not_found"
      })

      view
      |> element("form[id^='pipeline-flow-container-catch-0-fields-']")
      |> render_change(%{
        "_target" => ["then"],
        "path" => "before/1",
        "part" => first["_eid"],
        "then" => "propagate"
      })

      assert [%{"errors" => ["timeout", "not_found"], "then" => "propagate"}] =
               doc_node(key, "guard")["catches"]

      view |> element("#{dom}-add-catch") |> render_click()
      assert [_, _] = doc_node(key, "guard")["catches"]
    end

    test "a cache: its settings, limits and condition lists",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/2"})
      form = "form[id^='pipeline-flow-container-cache-fields-']"

      view
      |> element(form)
      |> render_change(%{"_target" => ["ttl"], "path" => "before/2", "ttl" => "60"})

      view
      |> element(form)
      |> render_change(%{
        "_target" => ["max_entries"],
        "path" => "before/2",
        "max_entries" => "10"
      })

      owner = "cache|before/2|skip_lookup_when"

      view
      |> element("#pipeline-flow-container-skip-lookup-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", owner],
        "node_condition_type" => %{owner => "method"}
      })

      cache = doc_node(key, "kept")["settings"]
      assert cache["ttl"] == 60
      assert cache["limits"] == %{"max_entries" => 10}
      assert [%{"type" => "method"}] = cache["skip_lookup_when"]

      render_click(view, "remove_condition", %{"key" => owner <> "|0"})
      refute Map.has_key?(doc_node(key, "kept")["settings"], "skip_lookup_when")
    end
  end

  describe "the declared parameters and context" do
    test "are the editor's panels in edit mode, each change into the draft",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "pipeline"})
      assert has_element?(view, "#pipeline-flow-pipeline-declarations", "Parameters")

      edit(view)
      render_hook(view, "select_node", %{"path" => "pipeline"})

      view |> element("#pipeline-flow-pipeline-parameters-add") |> render_click()

      view
      |> element("#pipeline-flow-pipeline-parameter-0-name")
      |> render_change(%{"parameters" => %{"0" => %{"name" => "region"}}})

      view
      |> element("#pipeline-flow-pipeline-parameter-0-required")
      |> render_change(%{"parameters" => %{"0" => %{"required" => "true"}}})

      assert [%{"name" => "region", "required" => true, "kind" => "input"}] =
               draft_document(key)["parameters"]

      view |> element("#pipeline-flow-pipeline-context-add") |> render_click()

      view
      |> element("#pipeline-flow-pipeline-context-0-name")
      |> render_change(%{"context" => %{"0" => %{"name" => "tenant_code"}}})

      assert [%{"name" => "tenant_code", "type" => "text"}] = draft_document(key)["context"]

      view |> element("#pipeline-flow-pipeline-parameter-0-remove") |> render_click()
      assert draft_document(key)["parameters"] == []
    end

    test "the match is edited in the Match box, which the settings link to",
         %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "pipeline"})
      view |> element("#pipeline-flow-pipeline-open-match") |> render_click()
      assert has_element?(view, "#pipeline-flow-details", "Match")
      refute has_element?(view, "#pipeline-flow-pipeline-open-editor")
    end
  end

  describe "renaming an output" do
    # A Script step that declares `total`, a later step reading it as a
    # location and a template, a branch condition and a script reading it.
    defp declared_pipeline(pipeline, tenant) do
      calc = %{
        "id" => "calc",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "outputs.total = 1\nreturn nil",
          "outputs" => [%{"name" => "total", "type" => "number", "description" => ""}],
          "targets" => [
            %{"output" => "outputs", "key" => "total", "to" => %{"in" => "vars", "name" => "t"}}
          ]
        }
      }

      reader = %{
        "id" => "reader",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "steps", "id" => "calc", "output" => "outputs", "key" => "total"},
          "target" => %{"in" => "vars", "name" => "seen"},
          "actions" => []
        }
      }

      lua = %{
        "id" => "lua",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return tostring(steps.calc.outputs.total)"
        }
      }

      branch = %{
        "when" => [
          %{
            "type" => "step",
            "id" => "calc",
            "output" => "outputs",
            "key" => "total",
            "operator" => "equals",
            "value" => "${steps.calc.outputs.total}"
          }
        ],
        "steps" => []
      }

      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{
          before: [
            calc,
            reader,
            lua,
            %{"id" => "pick", "type" => "choice", "branches" => [branch]}
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()
    end

    defp script_field(view, suffix) do
      [id] =
        view
        |> element("#pipeline-flow-step-editor #{suffix}")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("id")

      id
    end

    test "in the list takes the readers, the script and its To row along",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      declared_pipeline(pipeline, tenant)
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      name = script_field(view, "[id$='-declared-0-name']")
      view |> element("##{name}") |> render_change(%{"_target" => [name], name => "sum"})

      # The step editor's change reaches the flow after the event returns.
      render(view)
      assert [calc, reader, lua, pick] = draft_document(key)["before"]
      assert calc["settings"]["source"] == "outputs.sum = 1\nreturn nil"
      assert [%{"name" => "sum"}] = calc["settings"]["outputs"]
      assert [%{"key" => "sum"}] = calc["settings"]["targets"]
      assert reader["settings"]["source"]["key"] == "sum"
      assert lua["settings"]["source"] == "return tostring(steps.calc.outputs.sum)"

      assert [%{"key" => "sum", "value" => "${steps.calc.outputs.sum}"}] =
               pick["branches"] |> hd() |> Map.fetch!("when")
    end

    test "typed in the script alone moves nothing; the offer then renames",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      declared_pipeline(pipeline, tenant)
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      source = script_field(view, "textarea[id$='-source']")

      view
      |> element("##{source}")
      |> render_change(%{"_target" => [source], source => "outputs.sum = 1\nreturn nil"})

      render(view)

      assert [calc, reader | _rest] = draft_document(key)["before"]
      assert [%{"name" => "total"}] = calc["settings"]["outputs"]
      assert reader["settings"]["source"]["key"] == "total"

      view
      |> element("#pipeline-flow-step-editor [id$='-declared-rename-button']")
      |> render_click()

      render(view)

      assert [calc, reader, lua | _rest] = draft_document(key)["before"]
      assert [%{"name" => "sum"}] = calc["settings"]["outputs"]
      assert calc["settings"]["source"] == "outputs.sum = 1\nreturn nil"
      assert [%{"key" => "sum"}] = calc["settings"]["targets"]
      assert reader["settings"]["source"]["key"] == "sum"
      assert lua["settings"]["source"] == "return tostring(steps.calc.outputs.sum)"
    end
  end

  describe "renaming a step" do
    test "takes a later step's From, a step condition and a template along",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      calc = %{
        "id" => "calc",
        "plugin" => "transform",
        "settings" => %{"target" => %{"in" => "vars", "name" => "calc"}, "actions" => []}
      }

      reader = %{
        "id" => "reader",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "steps", "id" => "calc", "output" => "body"},
          "target" => %{"in" => "vars", "name" => "seen"},
          "actions" => []
        }
      }

      branch = %{
        "when" => [
          %{
            "type" => "step",
            "id" => "calc",
            "output" => "body",
            "operator" => "equals",
            "value" => "${steps.calc.body}"
          }
        ],
        "steps" => []
      }

      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{before: [calc, reader, %{"id" => "pick", "type" => "choice", "branches" => [branch]}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      render_hook(view, "flow_set_node", %{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "price"
      })

      assert [%{"id" => "price"}, read, pick] = draft_document(key)["before"]
      assert read["settings"]["source"]["id"] == "price"

      assert [%{"id" => "price", "value" => "${steps.price.body}"}] =
               pick["branches"] |> hd() |> Map.fetch!("when")
    end

    test "a save takes the pipeline's tests along", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      calc = %{
        "id" => "calc",
        "plugin" => "transform",
        "settings" => %{"target" => %{"in" => "vars", "name" => "calc"}, "actions" => []}
      }

      pipeline
      |> Ash.Changeset.for_update(:update, %{before: [calc]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      check = %{
        "type" => "step_called",
        "operator" => "exactly",
        "value" => 1,
        "pipeline_id" => to_string(pipeline.id),
        "step_id" => "calc"
      }

      test =
        Alternera.Testing.PipelineTest
        |> Ash.Changeset.for_create(:create, %{
          pipeline_id: pipeline.id,
          name: "calc is called",
          input: %{
            "method" => "GET",
            "url" => "http://x.example/",
            "headers" => %{},
            "body" => ""
          },
          expectations: %{"combinator" => "and", "assertions" => [check], "groups" => []},
          stubs: [
            %{
              kind: :call,
              pipeline_id: pipeline.id,
              step_id: "calc",
              ordinal: 0,
              method: "GET",
              url: "http://token.example/",
              status_code: 200
            }
          ]
        })
        |> Ash.create!(tenant: tenant.id, authorize?: false)

      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_set_node", %{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "price"
      })

      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert [%{"id" => "price"}] = stored(tenant, pipeline).before

      test =
        Alternera.Testing.PipelineTest
        |> Ash.get!(test.id, tenant: tenant.id, authorize?: false)
        |> Ash.load!(:stubs, tenant: tenant.id, authorize?: false)

      assert [%{step_id: "price"}] = test.stubs
      assert [%{"step_id" => "price"}] = test.expectations["assertions"]
    end
  end

  describe "a refused save" do
    test "marks the step it names, and its details say where",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      calc = %{
        "id" => "calc",
        "plugin" => "transform",
        "settings" => %{"target" => %{"in" => "vars", "name" => "calc"}, "actions" => []}
      }

      reader = %{
        "id" => "reader",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "steps", "id" => "calc", "output" => "body"},
          "target" => %{"in" => "vars", "name" => "seen"},
          "actions" => []
        }
      }

      pipeline
      |> Ash.Changeset.for_update(:update, %{before: [calc, reader]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "before/0"})

      card = ~s|[data-flow-node="before/0"]|
      # Not before a save was tried, as the name's errors.
      refute has_element?(view, card <> ".alternera-flow-node-unsaveable")

      view |> element("#pipeline-flow-edit-save") |> render_click()

      assert has_element?(view, "#pipeline-flow-edit-notice", "Not saved")
      assert has_element?(view, card <> ".alternera-flow-node-unsaveable", "Fix to save")

      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(
               view,
               ~s|#pipeline-flow-step-editor[data-save-errors]|,
               "step calc, which is not a step of this pipeline"
             )

      # A Discard takes the mark away with the draft's changes.
      view |> element("#pipeline-flow-edit-discard") |> render_click()
      refute has_element?(view, ".alternera-flow-node-unsaveable")
    end
  end

  test "a choice's Step Output condition offers the steps before it, as the pipeline editor does",
       %{conn: conn, pipeline: pipeline, tenant: tenant} do
    first = %{"id" => "first", "plugin" => "transform", "settings" => %{"actions" => []}}

    choice = %{
      "id" => "pick",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [
            %{"type" => "step", "id" => "first", "output" => "body", "operator" => "exists"}
          ],
          "steps" => []
        }
      ]
    }

    pipeline
    |> Ash.Changeset.for_update(:update, %{before: [first, choice]},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!()

    view = conn |> open(pipeline) |> edit()
    render_hook(view, "select_node", %{"path" => "before/1"})
    html = view |> element("#pipeline-flow-container-branch-0") |> render()

    assert has_element?(
             view,
             "#pipeline-flow-container-branch-0 select option[value='first'][selected]"
           )

    assert has_element?(
             view,
             "#pipeline-flow-container-branch-0 select option[value='body'][selected]"
           )

    refute html =~ "not a step before this one"
    refute html =~ "not an output of this step"
    refute html =~ "No step before this one leaves an output to read."
  end

  describe "moving a choice's branches" do
    setup %{tenant: tenant, pipeline: pipeline} do
      branch = fn method ->
        %{
          "description" => method,
          "when" => [%{"type" => "method", "value" => method}],
          "steps" => []
        }
      end

      pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            after: [
              %{
                "id" => "pick",
                "type" => "choice",
                "branches" => Enum.map(~w(GET POST PUT), branch)
              },
              %{"id" => "one", "type" => "choice", "branches" => [branch.("GET")]}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!()

      {:ok, pipeline: pipeline}
    end

    defp methods(key),
      do: Enum.map(hd(draft_document(key)["after"])["branches"], & &1["description"])

    test "arrows show in edit mode only, and only where there is more than one branch",
         %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)

      assert has_element?(view, "[id='pipeline-flow-branch-after/0-0-earlier'][disabled]")
      assert has_element?(view, "[id='pipeline-flow-branch-after/0-2-later'][disabled]")

      assert has_element?(
               view,
               ~s|[data-flow-branch-of="after/0"][data-branch="1"] [data-flow-branch-handle]|
             )

      refute has_element?(view, ~s|[data-flow-branch-of="after/1"]|)
    end

    test "an arrow moves a branch one place", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant,
      key: key
    } do
      view = open(conn, pipeline)

      view |> element("[id='pipeline-flow-branch-after/0-0-later']") |> render_click()
      assert methods(key) == ~w(POST GET PUT)

      view |> element("[id='pipeline-flow-branch-after/0-2-earlier']") |> render_click()
      assert methods(key) == ~w(POST PUT GET)

      # The pipeline itself is unchanged until Save.
      assert ~w(GET POST PUT) ==
               Enum.map(hd(stored(tenant, pipeline).after)["branches"], & &1["description"])
    end

    test "a branch dragged onto another takes its place", %{
      conn: conn,
      pipeline: pipeline,
      key: key
    } do
      view = open(conn, pipeline)

      render_hook(view, "flow_move_branch", %{"path" => "after/0", "from" => 2, "to" => 0})
      assert methods(key) == ~w(PUT GET POST)

      # Not a choice of this pipeline: nothing moves, and it says so.
      render_hook(view, "flow_move_branch", %{"path" => "before/9", "from" => 0, "to" => 1})
      assert methods(key) == ~w(PUT GET POST)
      assert has_element?(view, "#pipeline-flow-edit-notice", "no longer in the flow")
    end
  end

  describe "the linked exchange" do
    setup %{tenant: tenant, pipeline: pipeline} do
      exchange =
        Alternera.ListFixtures.create_http_exchange(tenant, %{
          url: "https://flow-edit.example.com/parts/1",
          applied_pipeline_ids: [pipeline.id]
        })

      {:ok, exchange: exchange}
    end

    defp settings(view) do
      render_hook(view, "select_node", %{"path" => "pipeline"})
      view
    end

    test "is shown, and changed only in edit mode", %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> settings()

      assert has_element?(view, "#pipeline-flow-linked-exchange-form")
    end

    test "a pasted id links the exchange in the draft, and Clear unlinks it",
         %{conn: conn, pipeline: pipeline, tenant: tenant, exchange: exchange, key: key} do
      view = conn |> open(pipeline) |> edit()

      view
      |> element("#pipeline-flow-linked-exchange-form")
      |> render_submit(%{"exchange_id" => " #{exchange.id} "})

      assert draft_document(key)["source_exchange_id"] == exchange.id
      assert has_element?(view, "#pipeline-flow-linked-exchange-id", exchange.id)
      assert has_element?(view, "#pipeline-flow-pipeline-linked", String.slice(exchange.id, 0, 8))
      assert stored(tenant, pipeline).source_exchange_id == nil

      view |> element("#pipeline-flow-linked-exchange-clear") |> render_click()
      assert draft_document(key)["source_exchange_id"] == nil
      assert has_element?(view, "#pipeline-flow-linked-exchange-none")
    end

    test "an id that is no exchange of the tenant is refused, saying why",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      view
      |> element("#pipeline-flow-linked-exchange-form")
      |> render_submit(%{"exchange_id" => "nope"})

      assert has_element?(view, "#pipeline-flow-edit-notice", "not an exchange id")

      missing = Ecto.UUID.generate()

      view
      |> element("#pipeline-flow-linked-exchange-form")
      |> render_submit(%{"exchange_id" => missing})

      assert has_element?(view, "#pipeline-flow-edit-notice", "No exchange with id #{missing}")

      assert draft_document(key)["source_exchange_id"] == nil
    end

    test "Connect it links the exchange the flow was opened with",
         %{conn: conn, pipeline: pipeline, exchange: exchange, key: key} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      edit(view)

      view |> element("#pipeline-flow-link-opened-exchange") |> render_click()

      assert draft_document(key)["source_exchange_id"] == exchange.id
      refute has_element?(view, "#pipeline-flow-link-opened-exchange")
    end

    test "outside edit mode a writer connects the opened exchange, written at once",
         %{conn: conn, pipeline: pipeline, tenant: tenant, exchange: exchange} do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&exchange=#{exchange.id}"
        )

      view = settings(view)
      refute has_element?(view, "#pipeline-flow-linked-exchange-form")

      view |> element("#pipeline-flow-link-opened-exchange") |> render_click()

      assert stored(tenant, pipeline).source_exchange_id == exchange.id
      refute has_element?(view, "#pipeline-flow-link-opened-exchange")
    end
  end

  describe "a quiet participant" do
    test "is told nothing; an observer is", %{user: user, pipeline: pipeline, key: key} do
      {:ok, pid} = Sessions.open(key, seed: %{})
      {:ok, quiet, _snapshot} = Session.join(pid, user, mode: :edit, quiet: true)
      Session.observe(pid)

      other = spawn_link(fn -> Process.sleep(:infinity) end)
      {:ok, loud, _snapshot} = Session.join(pid, user, mode: :edit, pid: other)

      {:ok, _rev} =
        Session.apply(pid, loud, %{"type" => "set_meta", "field" => "name", "value" => "Loud"})

      assert_receive {:editing_observed, ^key}
      refute_receive {:editing, ^key, _message}, 100

      # It still writes.
      {:ok, _rev} =
        Session.apply(pid, quiet, %{
          "type" => "set_meta",
          "field" => "name",
          "value" => pipeline.name
        })

      assert draft_document(key)["name"] == pipeline.name
    end
  end
end
