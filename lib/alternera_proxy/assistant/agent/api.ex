defmodule AlterneraProxy.Assistant.Agent.Api do
  @moduledoc """
  What a model API backend provides to `AlterneraProxy.Assistant.Turn.Api`,
  which runs the tool loop itself: the proxy sends the conversation, the
  model answers with text and tool calls, the proxy runs the calls through
  its own MCP endpoint and sends the results back, until the model answers
  without a call.

  A conversation stays on one backend, so its history is kept in the
  provider's own message format (a list of JSON-ready maps) and only ever
  appended to: an assistant message goes back exactly as it came, thinking
  blocks included.
  """

  @typedoc """
  Settings of the backend: `:api_key` (nil for an OpenAI-compatible server on
  the loopback, which needs none), `:model`, `:base_url`, and optionally
  `:effort` and `:tools` (`"compact"` for `Turn.ToolProfile`'s compact
  profile, else every tool).
  """
  @type config :: %{
          required(:api_key) => String.t() | nil,
          required(:model) => String.t(),
          required(:base_url) => String.t(),
          optional(:effort) => String.t() | nil,
          optional(:tools) => String.t() | nil
        }

  @typedoc "A tool the model may call, as `AlterneraProxy.Assistant.McpClient.list_tools/1` lists it."
  @type tool :: %{name: String.t(), description: String.t(), input_schema: map()}

  @typedoc "A tool call: `input` is nil when the model sent arguments that do not parse."
  @type tool_use :: %{id: String.t(), name: String.t(), input: map() | nil}

  @type tool_result :: %{tool_use_id: String.t(), content: String.t(), is_error: boolean()}

  @typedoc """
  One answer of the model. `messages` are what to append to the history
  (the assistant message as it came). `stop` is `:tool_use` when the model
  waits for tool results, `:end_turn` when it is done, `:max_tokens` when
  it was cut off and `:refusal` when it declined.
  """
  @type answer :: %{
          messages: [map()],
          text: String.t(),
          tool_uses: [tool_use()],
          stop: :tool_use | :end_turn | :max_tokens | :refusal | :other,
          usage: map()
        }

  @doc "The history entry for the user's message."
  @callback user_message(String.t()) :: map()

  @doc "The history entries that carry tool results back to the model."
  @callback tool_results_messages([tool_result()]) :: [map()]

  @doc """
  Asks the model for its next answer, streaming: `on_text` gets each piece
  of answer text as it arrives.
  """
  @callback answer(
              config(),
              %{system: String.t(), messages: [map()], tools: [tool()]},
              (String.t() -> any())
            ) :: {:ok, answer()} | {:error, term()}

  @doc """
  The ids of the models the provider offers with these settings, for the
  Admin Assistant page's **Fetch models**. Only `:api_key` and `:base_url` are read.
  """
  @callback list_models(config()) :: {:ok, [String.t()]} | {:error, term()}
end
