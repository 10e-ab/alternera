defmodule AlterneraProxy.Assistant.ContextWindowTest do
  @moduledoc "How full the model's context is: usage sums and window sizes."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.ContextWindow

  test "tokens/1 sums an Anthropic usage, cache reads and writes included" do
    usage = %{
      "input_tokens" => 2,
      "cache_creation_input_tokens" => 7112,
      "cache_read_input_tokens" => 100,
      "output_tokens" => 30
    }

    assert ContextWindow.tokens(usage) == 7244
  end

  test "tokens/1 sums an OpenAI-compatible usage" do
    assert ContextWindow.tokens(%{"prompt_tokens" => 900, "completion_tokens" => 100}) == 1000
  end

  test "tokens/1 is nil without a usage" do
    assert ContextWindow.tokens(nil) == nil
    assert ContextWindow.tokens(%{}) == nil
  end

  test "size/1 knows the [1m] suffix and the current Claude models, nothing else" do
    assert ContextWindow.size("claude-opus-5-5[1m]") == 1_000_000
    assert ContextWindow.size("claude-sonnet-5-5") == 1_000_000
    assert ContextWindow.size("claude-haiku-4-5") == 200_000
    assert ContextWindow.size("llama3.2") == nil
    assert ContextWindow.size(nil) == nil
  end
end
