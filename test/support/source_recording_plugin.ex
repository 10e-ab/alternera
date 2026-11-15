defmodule AlterneraProxy.Test.SourceRecordingPlugin do
  @moduledoc """
  A plugin that offers only a message source,
  `AlterneraProxy.Test.SourceRecordingPlugin.Source`, for the tests of what
  a consume schedule's `record_source_calls` records
  (`schedules_source_recording_test.exs`): the test makes the source's calls
  itself, so the source's verbs are never called.
  """

  def __plugin__, do: %{id: "source_recording_test", name: "Source recording test"}

  def source, do: AlterneraProxy.Test.SourceRecordingPlugin.Source
end
