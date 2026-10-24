defmodule ReactiveProxy.Assistant.PageContextApiTest do
  @moduledoc """
  A model API turn gets the guidance as its system prompt and where the user
  is at the start of the message, so the prompt prefix does not change from
  page to page.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Assistant.PageContext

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
               "pipeline p-1.]\n\nhello"
  end

  test "with nothing to say about where the user is, the message is sent as typed" do
    assert PageContext.api_message(nil, "hello") == "hello"
    assert PageContext.api_message(PageContext.new([]), "hello") == "hello"
  end
end
