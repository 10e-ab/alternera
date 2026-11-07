defmodule AlterneraProxy.Assistant.PageContextDraftsTest do
  @moduledoc """
  A new pipeline open in the editor reaches the system prompt by its draft's
  "new:<uuid>", which the agent joins like a saved pipeline's id; and the
  prompt tells the agent to ask before it saves a draft.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxyWeb.PipelinesLive.Index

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
    assert prompt =~ "never a draft per pipeline"
  end

  test "the prompt joins a draft only when the user asks, and asks on a refused save" do
    prompt = PageContext.api_system_prompt()

    assert prompt =~ "Join a pipeline's shared draft only when the user asks for it in a message"
    assert prompt =~ "agreed to join after being asked"
    assert prompt =~ "do not retry the save"
    assert prompt =~ "join the draft (keeping those changes) or save over it"
    assert prompt =~ "Pass force only if the user asks for it in a message"
  end

  test "a draft takes the pipeline's text in one call" do
    prompt = PageContext.api_system_prompt()

    assert prompt =~ "with text: true"
    assert prompt =~ "apply it whole with apply_editing_text"
  end

  test "a new pipeline in the editor is named by its draft id" do
    draft = "new:" <> Ecto.UUID.generate()

    context =
      %{selected_pipeline: %{id: nil}, editor_new_draft: draft}
      |> Index.assistant_page_context()
      |> PageContext.new()

    assert context.pipeline_id == draft
    assert PageContext.system_prompt(context) =~ "pipeline #{draft}"
  end

  test "a saved pipeline is named by its id, whatever draft was seen before" do
    id = Ecto.UUID.generate()

    assert Index.assistant_page_context(%{
             selected_pipeline: %{id: id},
             editor_new_draft: "new:" <> Ecto.UUID.generate()
           })[:pipeline_id] == id
  end

  test "the list without the editor names no pipeline" do
    assert Index.assistant_page_context(%{
             selected_pipeline: nil,
             editor_new_draft: "new:" <> Ecto.UUID.generate()
           }) == [page: :pipelines]
  end

  test "the prompt asks the agent not to save a draft unasked" do
    prompt = PageContext.system_prompt(PageContext.new(page: :pipelines))

    assert prompt =~ "Do not save on your own"
    assert prompt =~ "starts with new:"
  end

  test "the prompt has the agent check a change with one preview and show it before saving" do
    prompt = PageContext.system_prompt(PageContext.new(page: :pipelines))

    assert prompt =~ "preview the draft once with preview_editing_draft"
    assert prompt =~ "when it works, stop previewing"
    assert prompt =~ "show the user what you changed"
    assert prompt =~ "ask whether to save it"
  end
end
