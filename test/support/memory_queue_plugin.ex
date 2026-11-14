defmodule AlterneraProxy.MemoryQueuePlugin do
  @moduledoc """
  A plugin that offers only a message source, `Plugin.Test.MemorySource`,
  for the tests of consume schedules. It is not installed:
  `config/test.exs` names it under `:schedule_test_sources`, which
  `Pipelines.Schedules.Source.fetch/1` reads before the plugin registry,
  so a consume schedule can name `"memory_queue"` as its source.
  """

  @doc false
  def __plugin__, do: %{id: "memory_queue", name: "Memory queue"}

  @doc false
  def source, do: AlterneraProxy.Plugin.Test.MemorySource
end
