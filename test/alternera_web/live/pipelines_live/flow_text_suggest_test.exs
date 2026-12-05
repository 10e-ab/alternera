defmodule AlterneraWeb.PipelinesLive.FlowTextSuggestTest do
  @moduledoc """
  The Text layout's suggestions (`Editor.TextMode`, `Assistant.Completion`):
  offered, with the Suggest button, where the assistant runs on an API
  backend for the user; the answer comes back to the browser, an error as
  a sentence.
  """

  # The installation's assistant settings and the API keys are this test's
  # own: `SystemSettings.put_test_override/2` and `ScopedEnv` both reach the
  # processes that list the test in `$callers`.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.FakeModelApi
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemSettings

  setup %{conn: conn} do
    Alternera.ScopedEnv.put_test_override(:assistant_api_keys, openai: "test-openai-key")
    on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-text-ai-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        is_super_admin: true
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Suggest #{System.unique_integer([:positive])}",
          host_pattern: "suggest-#{tenant.id}.example.com",
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline, user: user}
  end

  defp backend(base_url) do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "claude_code" => %{"enabled" => false},
        "openai_api" => %{"enabled" => true, "model" => "test-model", "base_url" => base_url}
      },
      openai_api_key_set?: true
    })
  end

  test "Suggest asks the assistant and sends its answer back", %{conn: conn, pipeline: pipeline} do
    fake = FakeModelApi.start([{:text, "  - id: tag\n    plugin: rewrite"}])
    backend(fake.url)

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text")
    assert has_element?(view, "#pipeline-text[data-ai='true']")
    assert has_element?(view, "#pipeline-text-suggest[role='switch'][aria-checked='false']")

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_suggest", %{
      "before" => "before:\n",
      "after" => "",
      "request" => 3
    })

    # The model is called in the background: a loaded machine takes its time.
    render_async(view, 10_000)

    assert_push_event(
      view,
      "pipeline_text:suggestion",
      %{
        id: "pipeline-text",
        request: 3,
        text: "  - id: tag\n    plugin: rewrite"
      },
      10_000
    )
  end

  test "one suggestion at a time: a request while one is on its way calls nothing", %{
    conn: conn,
    pipeline: pipeline
  } do
    fake = FakeModelApi.start([{:delay, 300, {:text, "first"}}, {:text, "second"}])
    backend(fake.url)
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text")
    hook = element(view, "#pipeline-text")

    render_hook(hook, "pipeline_text_suggest", %{"before" => "a", "after" => "", "request" => 1})
    render_hook(hook, "pipeline_text_suggest", %{"before" => "b", "after" => "", "request" => 2})

    assert_push_event(view, "pipeline_text:suggestion", %{
      request: 2,
      error: "A suggestion is still" <> _
    })

    # The first answer takes 300 ms, and longer on a loaded machine.
    render_async(view, 10_000)
    assert_push_event(view, "pipeline_text:suggestion", %{request: 1, text: "first"}, 10_000)
    assert length(FakeModelApi.requests(fake)) == 1

    # Once it is answered, the next one goes.
    render_hook(hook, "pipeline_text_suggest", %{"before" => "c", "after" => "", "request" => 3})
    render_async(view, 10_000)
    assert_push_event(view, "pipeline_text:suggestion", %{request: 3, text: "second"}, 10_000)
  end

  test "a member who may only read the pipeline gets no Suggest, and a request by hand calls nothing",
       %{conn: conn, pipeline: pipeline} do
    fake = FakeModelApi.start([{:text, "never"}])

    # Shared with tenants, so the assistant is offered to a plain member.
    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "claude_code" => %{"enabled" => false},
        "openai_api" => %{
          "enabled" => true,
          "model" => "test-model",
          "base_url" => fake.url,
          "shared" => true
        }
      },
      openai_api_key_set?: true
    })

    viewer = Alternera.MaskingFixtures.member(%{id: pipeline.tenant_id}, "log_viewer")
    {:ok, view, _html} = live(log_in_user(conn, viewer), ~p"/pipelines/#{pipeline}/flow")
    view |> element("#pipeline-flow-layout-text") |> render_click()
    refute has_element?(view, "#pipeline-text-suggest")

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_suggest", %{"before" => "a", "after" => "", "request" => 1})

    render_async(view, 10_000)
    refute_push_event(view, "pipeline_text:suggestion", %{}, 200)
    assert FakeModelApi.requests(fake) == []
  end

  test "without an API backend there is no Suggest, and a request is answered with why",
       %{conn: conn, pipeline: pipeline} do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{"claude_code" => %{"enabled" => false}}
    })

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text")
    assert has_element?(view, "#pipeline-text[data-ai='false']")
    refute has_element?(view, "#pipeline-text-suggest")

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_suggest", %{"before" => "a", "after" => "b", "request" => 1})

    assert_push_event(view, "pipeline_text:suggestion", %{
      request: 1,
      error: "Suggestions are switched off here" <> _
    })
  end

  test "a switch turned off since the editor opened refuses the request and takes the button away",
       %{conn: conn, pipeline: pipeline, user: user} do
    fake = FakeModelApi.start([])
    backend(fake.url)

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text")
    assert has_element?(view, "#pipeline-text-suggest")

    # Off in another tab: this editor's user still says on.
    {:ok, _off} =
      Ash.update(user, %{pipeline_suggestions: false},
        action: :update_assistant_preferences,
        actor: user
      )

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_suggest", %{"before" => "a", "after" => "", "request" => 1})

    render_async(view, 10_000)

    assert_push_event(view, "pipeline_text:suggestion", %{
      request: 1,
      error: "Suggestions are switched off here" <> _
    })

    refute has_element?(view, "#pipeline-text-suggest")
    assert FakeModelApi.requests(fake) == []
  end
end
