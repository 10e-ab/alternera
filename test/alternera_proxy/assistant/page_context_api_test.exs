defmodule AlterneraProxy.Assistant.PageContextApiTest do
  @moduledoc """
  A model API turn gets the guidance as its system prompt and where the user
  is at the start of the message, so the prompt prefix does not change from
  page to page.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext

  test "the API system prompt is the guidance without where the user is" do
    opts = [user_name: "Ada", data_access: :masked]
    prompt = PageContext.api_system_prompt(opts)

    assert prompt =~ "working with Ada"
    assert prompt =~ "line in square brackets"
    refute prompt =~ "Where the user is"
    refute PageContext.system_prompt(nil, opts) =~ "square brackets"
  end

  test "the API message starts with where the user is" do
    context = PageContext.new(tenant_id: "t-1", page: :pipelines, pipeline_id: "p-1")

    assert PageContext.api_message(context, "hello") ==
             "[Where the user is in the proxy's web UI: tenant t-1, page pipelines, " <>
               "pipeline p-1. Read that pipeline with get_pipeline_text, not get_pipeline.]\n\nhello"
  end

  test "the recipes that may fit ride on the bracketed line, and the prompt stays as it was" do
    context = PageContext.new(tenant_id: "t-1", page: :pipelines)
    opts = [user_name: "Ada", data_access: :masked]
    recipes = [{"remove_a_response_header", "Remove a response header"}]

    assert PageContext.api_message(context, "drop Server", opts ++ [recipes: recipes]) ==
             "[Where the user is in the proxy's web UI: tenant t-1, page pipelines. " <>
               "Recipes that may fit: remove_a_response_header (Remove a response header); " <>
               "read one with get_pipeline_guide topic recipe:<slug>.]\n\ndrop Server"

    # With nowhere to name, the recipes make the line alone.
    assert PageContext.api_message(nil, "drop Server", recipes: recipes) =~
             ~r/\A\[Recipes that may fit: remove_a_response_header/

    assert PageContext.api_message(context, "hi", recipes: []) ==
             PageContext.api_message(context, "hi")

    assert PageContext.api_system_prompt(opts ++ [recipes: recipes]) ==
             PageContext.api_system_prompt(opts)
  end

  test "with nothing to say about where the user is, the message is sent as typed" do
    assert PageContext.api_message(nil, "hello") == "hello"
    assert PageContext.api_message(PageContext.new([]), "hello") == "hello"
  end

  test "the URL path says which screen of a page the user is on" do
    context = PageContext.new(tenant_id: "t-1", page: :pipelines, path: "/pipelines/p-1/flow")

    assert PageContext.api_message(context, "hello") ==
             "[Where the user is in the proxy's web UI: tenant t-1, page pipelines, " <>
               "path /pipelines/p-1/flow.]\n\nhello"
  end

  test "a path that is not made of id-like segments is dropped" do
    assert PageContext.new(path: "/").path == "/"
    assert PageContext.new(path: "/docs/the-assistant").path == "/docs/the-assistant"

    for path <- [
          "pipelines",
          "/search?url=/orders",
          "/a b",
          "/x//y",
          "/" <> String.duplicate("a", 201)
        ] do
      assert PageContext.new(path: path).path == nil, "kept #{inspect(path)}"
    end
  end
end
