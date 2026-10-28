defmodule AlterneraProxy.Assistant.ContextWindow do
  @moduledoc """
  How full the model's context is, for the sidebar's heading.

  `tokens/1` reads a model call's usage, as the CLI's `assistant` lines and
  the Anthropic API report it (`input_tokens` plus the cache reads and
  writes, plus `output_tokens`) or as an OpenAI-compatible API does
  (`prompt_tokens` plus `completion_tokens`): what the next call starts
  from, near enough.

  `size/1` is the model's context window, when it is known: a CLI model
  name with the `[1m]` suffix is 1,000,000 tokens; otherwise the current
  Claude models by id (from the Anthropic models table). Anything else, an
  OpenAI-compatible model among them, is nil, and the sidebar then shows
  the tokens without a share.
  """

  @one_million ~w(
    claude-fable-5-1 claude-mythos-5-1 claude-fable-5 claude-opus-5-5 claude-opus-5
    claude-opus-4-8 claude-opus-4-7 claude-opus-4-6 claude-sonnet-5-5 claude-sonnet-5
    claude-sonnet-4-6 claude-haiku-5-5
  )
  @two_hundred_k ~w(claude-haiku-4-5)

  @doc """
  The current model ids this table knows, newest first: what **Fetch
  models** offers for the coding agent when there is no Anthropic API to
  ask.
  """
  @spec known_models() :: [String.t()]
  def known_models, do: @one_million ++ @two_hundred_k

  @doc "The tokens a model call's usage map accounts for, or nil without one."
  @spec tokens(map() | nil) :: non_neg_integer() | nil
  def tokens(%{} = usage) do
    anthropic =
      sum(
        usage,
        ~w(input_tokens cache_creation_input_tokens cache_read_input_tokens output_tokens)
      )

    openai = sum(usage, ~w(prompt_tokens completion_tokens))

    case anthropic + openai do
      0 -> nil
      total -> total
    end
  end

  def tokens(_usage), do: nil

  @doc "The context window of `model` in tokens, or nil when it is not known."
  @spec size(String.t() | nil) :: pos_integer() | nil
  def size(model) when is_binary(model) do
    cond do
      String.ends_with?(model, "[1m]") -> 1_000_000
      model in @one_million -> 1_000_000
      model in @two_hundred_k -> 200_000
      true -> nil
    end
  end

  def size(_model), do: nil

  defp sum(usage, keys) do
    Enum.reduce(keys, 0, fn key, acc ->
      case Map.get(usage, key) do
        n when is_integer(n) -> acc + n
        _ -> acc
      end
    end)
  end
end
