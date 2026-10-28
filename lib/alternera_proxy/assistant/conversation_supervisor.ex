defmodule AlterneraProxy.Assistant.ConversationSupervisor do
  @moduledoc """
  Starts the assistant's conversation servers
  (`AlterneraProxy.Assistant.ConversationServer`), one per active
  conversation, each registered in `AlterneraProxy.Assistant.ConversationRegistry`
  under the conversation id. A server is `:temporary`: it holds no state
  that is not in the database except the current turn and the key's
  plaintext, so the next sidebar action starts a fresh one (and mints a
  fresh key) instead of a restart replaying a half-finished turn.
  """

  use DynamicSupervisor

  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one, max_children: 100)
end
