defmodule AlterneraProxy.Assistant.PageContextReviewTest do
  @moduledoc """
  The item open in a test review reaches the system prompt, with the tool
  that reads it, so "why does this one fail?" names the item.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext

  test "an open review item is named, with how to read it" do
    item = "candidate:0b6f3c1e-2a4d-4c55-9a43-1f7f0e0c9a11"
    prompt = PageContext.system_prompt(PageContext.new(page: :tests, review_item: item))

    assert prompt =~ "open test review item #{item}"
    assert prompt =~ "get_review_item"
  end

  test "without a review open the prompt says nothing about one" do
    prompt = PageContext.system_prompt(PageContext.new(page: :tests))

    refute prompt =~ "review item"
    refute prompt =~ "get_review_item"
  end
end
