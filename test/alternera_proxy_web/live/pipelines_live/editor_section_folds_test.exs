defmodule AlterneraProxyWeb.PipelinesLive.EditorSectionFoldsTest do
  @moduledoc """
  A section's ⋮ menu in the pipeline editor (`Editor.Folds`): Collapse and
  Expand for the cards (nested ones too), the branches, catches and
  Otherwise lists, and each kind of disclosure inside the cards; the
  server pushes every card or part fold for the browser to remember
  (`pipeline_folds`) and folds again what it sends back (`restore_folds`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.Editor.Folds

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Folds Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "folds_#{System.unique_integer([:positive])}@example.com",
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
          name: "Folds #{System.unique_integer([:positive])}",
          host_pattern: "folds.example.com",
          priority: 50,
          before: [
            rewrite("tag"),
            %{
              "id" => "pick",
              "type" => "choice",
              "branches" => [
                %{
                  "when" => [%{"type" => "method", "value" => "GET"}],
                  "steps" => [rewrite("get")]
                }
              ],
              "otherwise" => [rewrite("other")]
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [
            %{
              "id" => "guard",
              "type" => "try",
              "steps" => [rewrite("inner")],
              "catches" => [%{"steps" => [], "then" => "continue"}]
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, view, _html} =
      live(log_in_user(conn, user), "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    {:ok, view: view, pipeline: pipeline}
  end

  defp rewrite(id) do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
    }
  end

  @before_cards ~w(pipeline-step-before-0 pipeline-step-before-1
                   pipeline-step-before-1-branch-0-0 pipeline-step-before-1-otherwise-0)

  defp click(view, id), do: view |> element("##{id}") |> render_click()

  defp collapsed?(view, card), do: has_element?(view, "##{card}[data-collapsed='true']")

  test "each section with steps has a menu of the folds its cards have", %{view: view} do
    for name <- ~w(before implementation after) do
      assert has_element?(
               view,
               "#pipeline-section-#{name}-header #pipeline-section-#{name}-fold-menu"
             )

      assert has_element?(view, "#pipeline-section-#{name}-fold-steps-collapse")
      assert has_element?(view, "#pipeline-section-#{name}-fold-steps-expand")
      assert has_element?(view, "#pipeline-section-#{name}-fold-meta-collapse")
      assert has_element?(view, "#pipeline-section-#{name}-fold-advanced-expand")
    end

    refute has_element?(view, "#pipeline-section-on_error-fold-menu")

    # Branches and catches only where a choice or a try is; Configuration
    # only where a card has one (the pivot Upstream has none).
    assert has_element?(view, "#pipeline-section-before-fold-parts-collapse")
    assert has_element?(view, "#pipeline-section-after-fold-parts-collapse")
    refute has_element?(view, "#pipeline-section-implementation-fold-parts-collapse")
    assert has_element?(view, "#pipeline-section-before-fold-configuration-collapse")
    refute has_element?(view, "#pipeline-section-implementation-fold-configuration-collapse")
  end

  test "Collapse steps folds every card of the section, nested ones too; Expand opens them",
       %{view: view, pipeline: pipeline} do
    pipeline_id = pipeline.id
    # A folded section opens, so the result shows.
    click(view, "pipeline-section-before-collapse")
    assert has_element?(view, "#pipeline-section-before-body.hidden")

    click(view, "pipeline-section-before-fold-steps-collapse")

    refute has_element?(view, "#pipeline-section-before-body.hidden")
    for card <- @before_cards, do: assert(collapsed?(view, card), card)
    refute collapsed?(view, "pipeline-step-after-0")

    assert_push_event(view, "pipeline_folds", %{
      pipeline: ^pipeline_id,
      cards: %{"tag" => true, "pick" => true, "get" => true, "other" => true},
      parts: parts
    })

    assert parts == %{}

    click(view, "pipeline-section-before-fold-steps-expand")

    for card <- @before_cards, do: refute(collapsed?(view, card), card)
    assert_push_event(view, "pipeline_folds", %{cards: %{"tag" => false, "get" => false}})
  end

  test "Collapse branches & catches folds the parts of the section's containers", %{view: view} do
    click(view, "pipeline-section-before-fold-parts-collapse")

    assert has_element?(view, "#pipeline-step-before-1-branch-0-body.hidden")
    assert has_element?(view, "#pipeline-step-before-1-otherwise-body.hidden")
    refute has_element?(view, "#pipeline-step-after-0-catch-0[data-collapsed='true']")
    # The cards stay open.
    refute collapsed?(view, "pipeline-step-before-1")

    assert_push_event(view, "pipeline_folds", %{
      parts: %{"pick#branch:0" => true, "pick#otherwise" => true}
    })

    click(view, "pipeline-section-before-fold-parts-expand")
    refute has_element?(view, "#pipeline-step-before-1-branch-0-body.hidden")
  end

  test "a single card's, branch's or Otherwise's fold is pushed to be remembered", %{view: view} do
    click(view, "pipeline-step-before-0-collapse")
    assert_push_event(view, "pipeline_folds", %{cards: %{"tag" => true}})

    click(view, "pipeline-step-before-1-branch-0-collapse")
    assert_push_event(view, "pipeline_folds", %{parts: %{"pick#branch:0" => true}})

    click(view, "pipeline-step-before-1-otherwise-collapse")
    assert_push_event(view, "pipeline_folds", %{parts: %{"pick#otherwise" => true}})

    click(view, "pipeline-step-after-0-catch-0-collapse")
    assert_push_event(view, "pipeline_folds", %{parts: %{"guard#catch:0" => true}})
  end

  test "restore_folds folds the remembered step ids and parts and ignores unknown ones",
       %{view: view} do
    raise_module_level(AlterneraProxyWeb.PipelinesLive.Editor, :debug)

    log =
      capture_log(fn ->
        view
        |> element("#pipeline-steps")
        |> render_hook("restore_folds", %{
          "cards" => ["get", "gone"],
          "parts" => ["guard#catch:0", "pick#branch:7"]
        })
      end)

    assert collapsed?(view, "pipeline-step-before-1-branch-0-0")
    refute collapsed?(view, "pipeline-step-before-0")
    refute collapsed?(view, "pipeline-step-before-1")
    assert has_element?(view, "#pipeline-step-after-0-catch-0[data-collapsed='true']")
    assert log =~ "restore_folds: no step or part gone, pick#branch:7"
  end

  test "a malformed restore_folds changes nothing and is logged", %{view: view} do
    raise_module_level(AlterneraProxyWeb.PipelinesLive.Editor, :warning)

    log =
      capture_log(fn ->
        view |> element("#pipeline-steps") |> render_hook("restore_folds", %{"cards" => [1]})
      end)

    assert log =~ "ignored restore_folds"
    refute collapsed?(view, "pipeline-step-before-0")
  end

  test "the disclosure items fold every toggle of their kind in the section's body on the client",
       %{view: view, pipeline: pipeline} do
    assert has_element?(view, "#pipeline-steps[phx-hook='PipelineFolds']")
    assert has_element?(view, "#pipeline-steps[data-pipeline-id='#{pipeline.id}']")

    for {kind, open} <- [{"configuration", false}, {"meta", true}, {"advanced", false}] do
      item = if open, do: "expand", else: "collapse"

      [command] =
        view
        |> element("#pipeline-section-before-fold-#{kind}-#{item}")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("phx-click")

      assert [["dispatch", %{"event" => "rp:pipeline-fold", "to" => to, "detail" => detail}]] =
               Jason.decode!(command)

      assert to == "#pipeline-section-before-body"
      assert detail == %{"kind" => kind, "open" => open}
    end

    # The toggles the hook finds by their kind, in the cards of the body.
    assert has_element?(
             view,
             "#pipeline-section-before-body #pipeline-step-before-0-meta-toggle[data-fold-kind='meta']"
           )

    assert has_element?(
             view,
             "#pipeline-section-before-body #pipeline-step-before-0-advanced-toggle[data-fold-kind='advanced']"
           )

    assert has_element?(
             view,
             "#pipeline-section-before-body #pipeline-step-before-1-configuration-toggle[data-fold-kind='configuration']"
           )

    assert has_element?(
             view,
             "#pipeline-step-before-1-branch-0-meta-toggle[data-fold-kind='meta']"
           )

    assert has_element?(view, "#pipeline-step-before-0[data-step-id='tag']")
  end

  test "the editors with a Configuration toggle are the ones Folds lists" do
    dir = Path.expand("../../../../lib/alternera_proxy_web/live/pipelines_live/plugins", __DIR__)

    with_toggle =
      for file <- File.ls!(dir),
          String.ends_with?(file, "_editor.ex"),
          File.read!(Path.join(dir, file)) =~ "StepFields.section_toggle",
          do: file |> String.replace_suffix("_editor.ex", "") |> String.to_atom()

    assert Enum.sort(with_toggle) == Enum.sort(Folds.configuration_editors())
  end
end
