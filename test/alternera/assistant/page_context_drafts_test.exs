defmodule Alternera.Assistant.PageContextDraftsTest do
  @moduledoc """
  A new pipeline open in the flow reaches the system prompt by its draft's
  "new:<uuid>", which the agent joins like a saved pipeline's id; and the
  prompt tells the agent to ask before it saves a draft.
  """

  use ExUnit.Case, async: true

  alias Alternera.Assistant.PageContext
  alias Alternera.Pipelines.RecipeIndex
  alias AlterneraWeb.PipelinesLive.Flow
  alias AlterneraWeb.PipelinesLive.Index

  test "the prompt says a helper pipeline must be private, on every backend" do
    for prompt <- [PageContext.system_prompt(nil), PageContext.api_system_prompt()] do
      assert prompt =~ "must be private"
      assert prompt =~ ".invalid host"
      # The labels and the rest are in the recipe it names.
      assert prompt =~ "topic recipe:a_private_helper_and_its_call_step"
      assert RecipeIndex.fetch("a_private_helper_and_its_call_step")
    end
  end

  test "the prompt saves a pipeline's text after its test passes, on its own page too" do
    prompt = PageContext.api_system_prompt()

    assert prompt =~ "Write a test of what the user asked for"
    assert prompt =~ "as tests on check_pipeline_text, change the text until tests_passed"
    assert prompt =~ "then save_pipeline_text with the same tests"

    assert prompt =~ "Do this on a pipeline's own page too"
    assert prompt =~ "A refactor across several pipelines too."
  end

  test "the prompt joins a draft with unsaved changes, else only when asked, and asks on a refused save" do
    prompt = PageContext.api_system_prompt()

    assert prompt =~ "has unsaved edits in the open editor, join them and work there"
    assert prompt =~ "join them only when the user asks in a message"
    assert prompt =~ "agreed to join after being asked"
    assert prompt =~ "do not retry the save"
    assert prompt =~ "join the unsaved edits (keeping them) or save over them"
    assert prompt =~ "Pass force only if the user asks for it in a message"
  end

  test "a draft takes the pipeline's text in one call" do
    prompt = PageContext.api_system_prompt()

    assert prompt =~ "with text: true"
    assert prompt =~ "apply it whole with apply_editing_text"
  end

  test "a new pipeline in the flow is named by its draft id" do
    draft = "new:" <> Ecto.UUID.generate()

    context =
      %{flow: %{pipeline: %{id: draft}}}
      |> Flow.assistant_page_context()
      |> PageContext.new()

    assert context.pipeline_id == draft
    assert PageContext.system_prompt(context) =~ "pipeline #{draft}"
  end

  test "a saved pipeline is named by its id" do
    id = Ecto.UUID.generate()

    assert Flow.assistant_page_context(%{flow: %{pipeline: %{id: id}}})[:pipeline_id] == id
  end

  test "the list names no pipeline" do
    assert Index.assistant_page_context(%{}) ==
             [page: :pipelines]
  end

  test "the prompt asks the agent not to save a draft unasked" do
    prompt = PageContext.system_prompt(PageContext.new(page: :pipelines))

    assert prompt =~ "Do not save on your own"
    assert prompt =~ "A new: id is only unsaved edits"
  end

  test "the prompt has the agent check a change with one preview and show it before saving" do
    prompt = PageContext.system_prompt(PageContext.new(page: :pipelines))

    assert prompt =~ "preview the edits once with preview_editing_draft"
    assert prompt =~ "when it works, stop previewing"
    assert prompt =~ "show the user what you changed"
    assert prompt =~ "ask whether to save it"
  end
end
