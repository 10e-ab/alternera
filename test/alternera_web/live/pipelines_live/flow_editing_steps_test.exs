defmodule AlterneraWeb.PipelinesLive.FlowEditingStepsTest do
  @moduledoc """
  The flow view as an editor: adding, moving and removing steps, and the
  draft each change writes.

  Split from `AlterneraWeb.PipelinesLive.FlowEditingTest` so that ExUnit
  runs the parts side by side; the setup and helpers are
  `AlterneraWeb.FlowEditingHelpers`. Each test's editing session is keyed
  by its own pipeline and carries its opener's `$callers`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraWeb.FlowEditingHelpers

  setup :setup_flow_editing

  describe "adding, moving and removing steps" do
    setup %{tenant: tenant, pipeline: pipeline} do
      pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            before: [
              %{"id" => "rw", "plugin" => "rewrite", "settings" => %{"rewrites" => []}},
              %{"id" => "tf", "plugin" => "transform", "settings" => %{"actions" => []}}
            ],
            after: [
              %{
                "id" => "pick",
                "type" => "choice",
                "branches" => [
                  %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => []}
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

    defp ids(nodes), do: Enum.map(nodes, & &1["id"])

    test "a Set step added on the canvas is stored with go on, others fail",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_add_at", %{"list" => "before", "index" => "2"})
      render_hook(view, "flow_add", %{"picked" => "set"})
      render_hook(view, "flow_add_at", %{"list" => "before", "index" => "3"})
      render_hook(view, "flow_add", %{"picked" => "transform"})

      assert [_rw, _tf, set, transform] = draft_document(key)["before"]
      assert set["on_error"] == "continue"
      refute Map.has_key?(transform, "on_error")

      render_hook(view, "select_node", %{"path" => "before/2"})
      assert has_element?(view, "[id$='-node-on-error'] option[value='continue'][selected]")
    end

    test "a step's error policy and timeout are fields in edit mode",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})
      form = "form[id^='pipeline-flow-node-policy-']"

      view
      |> element(form)
      |> render_change(%{
        "_target" => ["on_error"],
        "path" => "before/0",
        "on_error" => "continue"
      })

      view
      |> element(form)
      |> render_change(%{
        "_target" => ["timeout_ms"],
        "path" => "before/0",
        "timeout_ms" => "2500"
      })

      assert [%{"id" => "rw", "on_error" => "continue", "timeout_ms" => 2500} | _] =
               draft_document(key)["before"]

      # Not a number: refused, and said why.
      view
      |> element(form)
      |> render_change(%{
        "_target" => ["timeout_ms"],
        "path" => "before/0",
        "timeout_ms" => "soon"
      })

      # The field keeps what was typed, marked, with why under it.
      assert has_element?(
               view,
               "[id^='pipeline-flow-node-timeout'].alternera-input-error[value='soon']"
             )

      assert has_element?(view, "#pipeline-flow-details", "whole number")
      refute has_element?(view, "#pipeline-flow-edit-notice")

      # Empty: the default again.
      view
      |> element(form)
      |> render_change(%{"_target" => ["timeout_ms"], "path" => "before/0", "timeout_ms" => ""})

      refute Map.has_key?(hd(draft_document(key)["before"]), "timeout_ms")
    end

    test "a step's id and description are fields in edit mode, each change into the draft",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      edit(view)
      render_hook(view, "select_node", %{"path" => "before/0"})

      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["description"],
        "path" => "before/0",
        "step_id" => "rw",
        "description" => "Rewrites the head"
      })

      assert [%{"id" => "rw", "description" => "Rewrites the head"} | _] =
               draft_document(key)["before"]

      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "rewrite-head",
        "description" => "Rewrites the head"
      })

      assert [%{"id" => "rewrite-head"} | _] = draft_document(key)["before"]
      assert has_element?(view, "#pipeline-flow-details", "rewrite-head")

      form_id =
        view
        |> element("form[id^='pipeline-flow-node-fields-']")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("id")
        |> hd()

      # An id another step has: refused, and said why.
      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "tf",
        "description" => "Rewrites the head"
      })

      assert [%{"id" => "rewrite-head"} | _] = draft_document(key)["before"]

      # The refused id stays in its field, marked, with why under it; the
      # form is not drawn anew under the user's typing.
      assert has_element?(view, "form[id='#{form_id}']")

      assert has_element?(
               view,
               "[id^='pipeline-flow-node-step-id'].alternera-input-error[value='tf']"
             )

      assert has_element?(view, "#pipeline-flow-details", "already used")
      refute has_element?(view, "#pipeline-flow-edit-notice")

      # Another field's change leaves the refused id as it is.
      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["description"],
        "path" => "before/0",
        "step_id" => "tf",
        "description" => "Rewrites it"
      })

      assert has_element?(
               view,
               "[id^='pipeline-flow-node-step-id'].alternera-input-error[value='tf']"
             )

      # Save waits while the field shows what the draft refused: it would
      # save the old id, not the one shown.
      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert has_element?(view, "#pipeline-flow-edit-notice", ~s(the id "tf" was refused))
      assert [%{"id" => "rewrite-head"} | _] = draft_document(key)["before"]
      assert has_element?(view, "#pipeline-flow-edit-save")

      # An id the draft takes clears the mark.
      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "head",
        "description" => "Rewrites it"
      })

      assert [%{"id" => "head"} | _] = draft_document(key)["before"]
      refute has_element?(view, "[id^='pipeline-flow-node-step-id'].alternera-input-error")
      assert has_element?(view, "[id^='pipeline-flow-node-step-id'][value='head']")
    end

    test "the id and timeout fields send as typed, not on leaving the field",
         %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      for field <- ["step-id", "timeout"] do
        assert has_element?(view, "[id^='pipeline-flow-node-#{field}'][phx-debounce='300']")
      end
    end

    # Enter in a field: the fields send their own changes, so the submit
    # LiveView takes in the browser's place changes nothing (no inline
    # handler: the CSP refuses them).
    test "Enter in the step's forms submits nothing", %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      edit(view)
      render_hook(view, "select_node", %{"path" => "before/0"})
      before = draft_document(key)

      view |> element("form[id^='pipeline-flow-node-fields-']") |> render_submit()
      view |> element("form[id^='pipeline-flow-node-policy-']") |> render_submit()
      view |> element("#pipeline-flow-step-editor-form") |> render_submit()

      assert draft_document(key) == before
      refute has_element?(view, "#pipeline-flow-edit-notice")
    end

    test "a step's Enabled switch changes it in edit mode only",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      edit(view)
      render_hook(view, "select_node", %{"path" => "before/0"})
      view |> element("#pipeline-flow-details-enabled") |> render_click()

      assert [%{"id" => "rw", "enabled" => false} | _] = draft_document(key)["before"]
      assert has_element?(view, "#pipeline-flow-details-enabled[aria-checked='false']")
      assert has_element?(view, ~s|[data-flow-node="before/0"]|, "disabled")

      view |> element("#pipeline-flow-details-enabled") |> render_click()
      assert [%{"id" => "rw"} = rw | _] = draft_document(key)["before"]
      assert rw["enabled"] in [true, nil]

      # The step the response comes from has none.
      render_hook(view, "select_node", %{"path" => "implementation/0"})
      refute has_element?(view, "#pipeline-flow-details-enabled")
    end

    test "places show in edit mode only, and none beside the response's source",
         %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)

      assert has_element?(view, ~s|[data-flow-slot][data-list="before"][data-index="2"]|)
      assert has_element?(view, ~s|[data-flow-slot][data-list="after/0/branch:0"]|)
      refute has_element?(view, ~s|[data-flow-slot][data-list="implementation"]|)
      assert has_element?(view, ~s|[data-flow-node="before/0"][data-flow-draggable]|)
      refute has_element?(view, ~s|[data-flow-node="implementation/0"][data-flow-draggable]|)
    end

    # The command palette and a screen reader have only a place's name: it
    # says where the step goes, by the steps around it or by its list.
    test "each place and step is named for the command palette", %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()

      assert has_element?(view, "[data-palette-section='Steps'] #pipeline-flow-slot-before-0")
      assert has_element?(view, "#pipeline-flow-slot-before-0[aria-label='Add a step before rw']")

      assert has_element?(
               view,
               "#pipeline-flow-slot-before-1[aria-label='Add a step between rw and tf']"
             )

      assert has_element?(view, "#pipeline-flow-slot-before-2[aria-label='Add a step after tf']")

      assert has_element?(
               view,
               ~s|[data-flow-slot][data-list="after/0/branch:0"][aria-label^="Add a step to pick, "]|
             )

      assert has_element?(view, ~s|[data-flow-node="before/0"][data-palette-label$=" rw"]|)
      assert has_element?(view, ~s|[data-flow-node="before/0"][data-palette-label^="Step: "]|)
    end

    test "a Try added is one the pipeline saves: its catch says what happens then",
         %{conn: conn, pipeline: pipeline, tenant: tenant} do
      view = conn |> open(pipeline) |> edit()

      view |> element("#pipeline-flow-slot-before-0") |> render_click()
      view |> element("#pipeline-flow-add-container-try") |> render_click()
      view |> element("#pipeline-flow-edit-save") |> render_click()

      refute has_element?(view, "#pipeline-flow-edit-notice", "then")

      assert [%{"type" => "try", "catches" => [%{"then" => "continue"}]} | _] =
               stored(tenant, pipeline).before
    end

    test "a + opens the picker; a pick adds the step there and opens it",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      view |> element("#pipeline-flow-slot-before-1") |> render_click()
      assert has_element?(view, "#pipeline-flow-add-plugins")
      refute has_element?(view, "#pipeline-flow-add-upstream")

      view |> element("#pipeline-flow-add-store") |> render_click()

      [rw, added, tf] = draft_document(key)["before"]
      assert {rw["id"], tf["id"]} == {"rw", "tf"}
      assert added["plugin"] == "store"
      assert added["settings"]["operation"] == "get"
      assert has_element?(view, "#pipeline-flow-details", added["id"])
    end

    test "the picker's filter narrows the plugins", %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      view |> element("#pipeline-flow-slot-before-0") |> render_click()

      view |> element("#pipeline-flow-add-filter") |> render_change(%{"filter" => "rewrite"})

      assert has_element?(view, "#pipeline-flow-add-rewrite")
      refute has_element?(view, "#pipeline-flow-add-store")
    end

    test "a step and a container go into a choice's branch",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      view |> element(~s|[data-list="after/0/branch:0"][data-index="0"]|) |> render_click()
      view |> element("#pipeline-flow-add-transform") |> render_click()
      view |> element(~s|[data-list="after/0/branch:0"][data-index="1"]|) |> render_click()
      view |> element("#pipeline-flow-add-container-try") |> render_click()

      [%{"branches" => [%{"steps" => [transform, try]}]}] = draft_document(key)["after"]
      assert transform["plugin"] == "transform"
      assert try["type"] == "try"
    end

    test "a step dropped on a place moves there", %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_move", %{"path" => "before/0", "list" => "before", "index" => 2})
      assert ids(draft_document(key)["before"]) == ["tf", "rw"]

      render_hook(view, "flow_move", %{
        "path" => "before/1",
        "list" => "after/0/branch:0",
        "index" => 0
      })

      assert ids(draft_document(key)["before"]) == ["tf"]
      [%{"branches" => [%{"steps" => moved}]}] = draft_document(key)["after"]
      assert ids(moved) == ["rw"]
    end

    test "Move earlier and Move later move a step one place", %{
      conn: conn,
      pipeline: pipeline,
      key: key
    } do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(view, "#pipeline-flow-details-move-earlier[disabled]")
      view |> element("#pipeline-flow-details-move-later") |> render_click()
      assert ids(draft_document(key)["before"]) == ["tf", "rw"]

      # The moved step stays open, now at its new place.
      assert has_element?(view, "#pipeline-flow-details-move-later[disabled]")
      view |> element("#pipeline-flow-details-move-earlier") |> render_click()
      assert ids(draft_document(key)["before"]) == ["rw", "tf"]
    end

    test "Remove takes the step out of the draft", %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/1"})

      view |> element("#pipeline-flow-details-remove") |> render_click()

      assert ids(draft_document(key)["before"]) == ["rw"]
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "the response's source stays put", %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_move", %{
        "path" => "implementation/0",
        "list" => "before",
        "index" => 0
      })

      assert ids(draft_document(key)["before"]) == ["rw", "tf"]
      assert has_element?(view, "#pipeline-flow-edit-notice", "stays where it is")

      render_hook(view, "select_node", %{"path" => "implementation/0"})
      refute has_element?(view, "#pipeline-flow-details-move-earlier")
      refute has_element?(view, "#pipeline-flow-details-move-later")
    end

    test "Remove takes the response's source out; Implementation's + adds Continue instead",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      view |> element("#pipeline-flow-details-remove") |> render_click()

      assert draft_document(key)["implementation"] == []
      assert has_element?(view, ~s|[data-flow-slot][data-list="implementation"]|)

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-pivots")
      assert has_element?(view, "#pipeline-flow-add-plugins")

      view |> element("#pipeline-flow-add-continue") |> render_click()

      assert [%{"type" => "continue", "id" => "continue"}] =
               draft_document(key)["implementation"]

      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert [%{"type" => "continue"}] = stored(tenant, pipeline).implementation
    end

    test "with the response's source removed, own steps make the response",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0"})

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      view |> element("#pipeline-flow-add-store") |> render_click()

      assert [%{"plugin" => "store"}] = draft_document(key)["implementation"]

      # Beside own steps no pivot is offered.
      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "1"})
      refute has_element?(view, "#pipeline-flow-add-pivots")
      refute has_element?(view, "#pipeline-flow-add-continue")
    end

    defp set_implementation(pipeline, tenant, implementation, attrs \\ %{}) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        Map.put(attrs, :implementation, implementation),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()
    end

    defp cached_upstream do
      %{
        "id" => "cache-1",
        "type" => "around",
        "plugin" => "response_cache",
        "settings" => %{},
        "steps" => [%{"id" => "upstream", "type" => "upstream"}]
      }
    end

    test "Remove on an Upstream in a response cache takes the cache along",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      set_implementation(pipeline, tenant, [cached_upstream()])

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "implementation/0/cache/0"})

      assert view
             |> element("#pipeline-flow-details-remove")
             |> render()
             |> String.contains?("response cache around it")

      view |> element("#pipeline-flow-details-remove") |> render_click()

      assert draft_document(key)["implementation"] == []

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-continue")
      assert has_element?(view, "#pipeline-flow-add-upstream")
    end

    test "an empty response cache offers Upstream, not Continue",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0"})
      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      view |> element("#pipeline-flow-add-container-cache") |> render_click()

      assert [%{"plugin" => "response_cache", "steps" => []}] =
               draft_document(key)["implementation"]

      render_hook(view, "flow_add_at", %{"list" => "implementation/0/cache", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-upstream")
      refute has_element?(view, "#pipeline-flow-add-continue")

      render_hook(view, "flow_add", %{"picked" => "continue"})
      assert [%{"steps" => []}] = draft_document(key)["implementation"]

      render_hook(view, "flow_add", %{"picked" => "upstream"})

      assert [%{"steps" => [%{"type" => "upstream", "id" => "upstream"}]}] =
               draft_document(key)["implementation"]
    end

    test "a pivot removed from its Try is added back inside the Try, by its kind's id",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      set_implementation(pipeline, tenant, [
        %{
          "id" => "guard",
          "type" => "try",
          "steps" => [%{"id" => "upstream", "type" => "upstream"}],
          "catches" => [%{"errors" => [], "when" => [], "steps" => [], "then" => "propagate"}]
        }
      ])

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0/try/0"})
      assert [%{"id" => "guard", "steps" => []}] = draft_document(key)["implementation"]

      render_hook(view, "flow_add_at", %{"list" => "implementation/0/try", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-continue")
      view |> element("#pipeline-flow-add-continue") |> render_click()

      assert [%{"id" => "guard", "steps" => [%{"type" => "continue", "id" => "continue"}]}] =
               draft_document(key)["implementation"]
    end

    test "Upstream is not offered while the host reaches only an answer-only site",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      Alternera.ReverseProxyTestHelpers.set_tenant_reverse_proxy!(tenant, true)

      Alternera.ReverseProxyTestHelpers.create_reverse_site!(tenant,
        hostname: pipeline.host_pattern,
        answer_only: true
      )

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0"})

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-continue")
      refute has_element?(view, "#pipeline-flow-add-upstream")

      render_hook(view, "flow_add", %{"picked" => "upstream"})
      assert draft_document(key)["implementation"] == []
    end

    test "nothing is added beside the response's source", %{
      conn: conn,
      pipeline: pipeline,
      key: key
    } do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "1"})

      assert has_element?(view, "#pipeline-flow-edit-notice", "Nothing goes beside")
      assert ids(draft_document(key)["implementation"]) == ["upstream"]
    end
  end
end
