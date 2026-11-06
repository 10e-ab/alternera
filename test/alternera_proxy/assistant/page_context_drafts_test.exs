defmodule AlterneraProxy.Assistant.PageContextDraftsTest do
  @moduledoc """
  A new pipeline open in the editor reaches the system prompt by its draft's
  "new:<uuid>", which the agent joins like a saved pipeline's id; and the
  prompt tells the agent to ask before it saves a draft.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxyWeb.PipelinesLive.Index

  test "the prompt says a helper pipeline must be private, on every backend" do
    for prompt <- [PageContext.system_prompt(nil), PageContext.api_system_prompt()] do
      assert prompt =~ "must be private"
      assert prompt =~ ".invalid host"
      assert prompt =~ "label path with the value [private]"
    end
  end

  test "the prompt keeps drafts to the one pipeline the user has open" do
    prompt = PageContext.api_system_prompt()

    assert prompt =~ "Join a draft only to change one pipeline: the one the user's page names"
    assert prompt =~ "save it whole with save_pipeline_text"
    assert prompt =~ "or use create_pipeline or update_pipeline"
    assert prompt =~ "never a draft per pipeline"
  end

  test "the prompt asks before joining the draft of a pipeline the user is not on" do
    prompt = PageContext.api_system_prompt()

    assert prompt =~ "or one whose draft the user agreed to join after being asked"
    assert prompt =~ "Before update_pipeline or save_pipeline_text, check list_editing_sessions"
    assert prompt =~ "do not retry the save"
    assert prompt =~ "Pass force only if the user asks for it in a message"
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
    assert prompt =~ "an id that starts with new:"
  end

  test "the prompt has the agent check a change with one preview and show it before saving" do
    prompt = PageContext.system_prompt(PageContext.new(page: :pipelines))

    assert prompt =~ "preview the draft once with preview_editing_draft"
    assert prompt =~ "when it works, stop previewing"
    assert prompt =~ "show the user what you changed"
    assert prompt =~ "ask whether to save it"
  end
end
