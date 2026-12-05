defmodule Alternera.MemoryQueuePlugin do
  @moduledoc """
  A plugin that offers only a message source, `Alternera.MemoryQueueSource`
  (`Plugin.Test.MemorySource` with a shorter wait a test may ask for), for
  the tests of source triggers. It is not installed:
  `config/test.exs` names it under `:trigger_test_sources`, which
  `Pipelines.Triggers.Source.fetch/1` reads before the plugin registry,
  so a source trigger can name `"memory_queue"` as its source.
  """

  @doc false
  def __plugin__, do: %{id: "memory_queue", name: "Memory queue"}

  @doc false
  def source, do: Alternera.MemoryQueueSource
end
