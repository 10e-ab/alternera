defmodule AlterneraProxyWeb.PipelinesLive.EditorStepParamTest do
  @moduledoc """
  `?step=<step id>` on a pipeline's flow in the Parallel layout (a link the
  assistant writes):
  the step it names unfolds, with every container, branch and section
  around it, the browser is asked to bring its card into view with a
  flash (`pipeline_scroll_to_node`, `flash: true`), and the param leaves
  the URL, every other param kept. An id no step has changes nothing.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.FlowParallel

  @tag_step %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }

  @tag_card "pipeline-step-before-0"
  @choice_card "pipeline-step-before-1"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Step Param #{System.unique_integer([:positive])}"})
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Step Param #{System.unique_integer([:positive])}",
        host_pattern: "step-param.example.com",
        before: [
          @tag_step,
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{
                "id" => "gets",
                "when" => [%{"type" => "method", "value" => "GET"}],
                "steps" => [Map.put(@tag_step, "id", "inner")]
              }
            ]
          }
        ]
      })
      |> Ash.create!(authorize?: false)

    # The test config logs nothing; the refusals below are warnings.
    for module <- [FlowParallel, Editor], do: raise_module_level(module, :warning)

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline}
  end

  defp node_key(view, card) do
    view
    |> element("##{card}")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-node-key")
    |> List.first()
  end

  # A patch made while the view mounts travels in the join reply, which
  # `assert_patch/2` does not see; the patch tests below check the URL.
  test "opening the editor on ?step= brings the step into view", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} =
      live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel&step=tag")

    key = node_key(view, @tag_card)
    assert_push_event(view, "pipeline_scroll_to_node", %{key: ^key, flash: true})
    refute has_element?(view, "##{@tag_card}[data-collapsed]")
  end

  test "a patch to ?step= on an open editor unfolds the collapsed step, other params kept", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view |> element("##{@tag_card}-collapse") |> render_click()
    assert has_element?(view, "##{@tag_card}[data-collapsed]")

    render_patch(
      view,
      "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel&preview=last&step=tag"
    )

    key = node_key(view, @tag_card)
    assert_push_event(view, "pipeline_scroll_to_node", %{key: ^key, flash: true})
    assert_patch(view, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel&preview=last")
    refute has_element?(view, "##{@tag_card}[data-collapsed]")
  end

  test "a step inside a folded choice and branch unfolds them too", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view |> element("##{@choice_card}-branch-0-collapse") |> render_click()
    view |> element("##{@choice_card}-collapse") |> render_click()
    assert has_element?(view, "##{@choice_card}[data-collapsed]")

    render_patch(view, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel&step=inner")

    assert_push_event(view, "pipeline_scroll_to_node", %{key: key, flash: true})
    assert has_element?(view, "##{@choice_card}-branch-0 [data-node-key='#{key}']")
    refute has_element?(view, "##{@choice_card}[data-collapsed]")
    refute has_element?(view, "##{@choice_card}-branch-0[data-collapsed]")
    refute has_element?(view, "[data-node-key='#{key}'][data-collapsed]")
  end

  test "an id no step has changes nothing, is logged, and leaves the URL", %{
    conn: conn,
    pipeline: pipeline
  } do
    log =
      capture_log(fn ->
        {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
        render_patch(view, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel&step=nope")

        assert_patch(view, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
        refute_push_event(view, "pipeline_scroll_to_node", %{})
        assert has_element?(view, "##{@tag_card}")
      end)

    assert log =~ ~s(no step "nope" to bring into view in pipeline "#{pipeline.id}")
  end

  test "a value that is not id-shaped is refused before the editor sees it", %{
    conn: conn,
    pipeline: pipeline
  } do
    log =
      capture_log(fn ->
        {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

        render_patch(
          view,
          "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel&step=#{URI.encode_www_form("a b<c>")}"
        )

        assert_patch(view, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
        refute_push_event(view, "pipeline_scroll_to_node", %{})
      end)

    assert log =~ "Pipeline flow: ignoring step="
  end
end
