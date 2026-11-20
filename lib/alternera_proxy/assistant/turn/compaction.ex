defmodule AlterneraProxy.Assistant.Turn.Compaction do
  @moduledoc """
  Room for a long conversation on an API backend (`Assistant.Turn.Api`):
  when the history a turn starts from has grown past a size, the model
  writes a working note of it and the note replaces it.

  `Turn.ContextClearing` keeps one turn within the window by clearing old
  tool results, but what it leaves (the user's messages, the answers, the
  calls with their arguments, a pipeline's text among them) grows with
  every turn. Compaction happens between turns, before the new message is
  added, so no call is ever cut off from its result.

  The note is asked for with the turn's own system prompt and tools and
  the stored history, so a server that cached the history on the last
  turn reads only the request for the note. The model is told to call no
  tool; an answer that calls one anyway, or has no text, leaves the
  history as it was, and the turn goes on with clearing alone.

  The size counts the system prompt, the tools, the history and the new
  message as JSON, an image or a PDF by what it costs the model
  (`Assistant.Attachments.measure/1`). It is 70% of the model's context window (four bytes a
  token): the backend's setting, or the window a model id is known to
  have (`Assistant.ContextWindow.size/1`). What the note is written from,
  and the room the note's answer needs, must fit. With no window known
  there is no compaction: the full tool list alone is some 170,000 bytes,
  so no fixed size suits every backend. `:assistant_compact_at_bytes` in
  the application env sets the size whatever the window (tests and the
  eval).
  """

  alias AlterneraProxy.Assistant.Attachments

  @request """
  Before we go on: the earlier messages of this conversation are about to \
  be removed to make room, and only a working note you write now will \
  remain. Write that note. Do not call any tool. Include:

  - what the user asked for, and the goal;
  - the names and ids of everything read, created or changed (pipelines, \
  tests, sites, exchanges, settings), and what changed in each;
  - the decisions taken, and why;
  - what is done and what is still open.

  Plain text, at most 400 words. Write only the note.\
  """

  @intro "[The earlier messages of this conversation were replaced by this " <>
           "working note, written when they no longer fitted.]\n\n"

  @doc """
  The size, in bytes, past which a turn's history is compacted, for a
  model with `context_window` tokens; nil, never, when the window is not
  known.
  """
  @spec at_bytes(pos_integer() | nil) :: pos_integer() | nil
  def at_bytes(context_window) do
    case Application.fetch_env(:alternera_proxy, :assistant_compact_at_bytes) do
      {:ok, bytes} -> bytes
      :error when is_integer(context_window) -> div(context_window * 4 * 7, 10)
      :error -> nil
    end
  end

  @doc """
  Whether a turn that opens with `prefix_bytes` (system prompt and tools)
  and sends `messages` (the history and the new message) compacts first.
  An empty history never does.
  """
  @spec due?([map()], [map()], non_neg_integer(), pos_integer() | nil) :: boolean()
  def due?([], _messages, _prefix_bytes, _at_bytes), do: false
  def due?(_history, _messages, _prefix_bytes, nil), do: false

  def due?(_history, messages, prefix_bytes, at_bytes),
    do: prefix_bytes + Attachments.measure(messages) > at_bytes

  @doc "The user message that asks for the note."
  @spec request() :: String.t()
  def request, do: @request

  @doc """
  The note as the text of the message that replaces the history, or nil
  when the answer cannot be one: it called a tool, or wrote nothing.
  """
  @spec note(%{text: String.t() | nil, tool_uses: list()}) :: String.t() | nil
  def note(%{tool_uses: [_ | _]}), do: nil

  def note(%{text: text}) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      note -> @intro <> note
    end
  end

  def note(_answer), do: nil
end
