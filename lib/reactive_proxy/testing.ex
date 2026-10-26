defmodule ReactiveProxy.Testing do
  @moduledoc """
  Domain for testing functionality including mocks and assertions.
  """

  use Ash.Domain,
    extensions: [AshJsonApi.Domain, AshPaperTrail.Domain]

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource ReactiveProxy.Testing.Test
    resource ReactiveProxy.Testing.TestExecution
    resource ReactiveProxy.Testing.TestUpdateCandidate
    resource ReactiveProxy.Testing.Scenario
    resource ReactiveProxy.Testing.ScenarioExecution
    resource ReactiveProxy.Testing.Environment
    resource ReactiveProxy.Testing.Variable
    resource ReactiveProxy.Testing.AuthProfile
    resource ReactiveProxy.Testing.TestCompilationStatus
    resource ReactiveProxy.Testing.CompiledTestModule
    resource ReactiveProxy.Testing.PipelineTest
    resource ReactiveProxy.Testing.PipelineTestStub
    resource ReactiveProxy.Testing.PipelineTestRun
    resource ReactiveProxy.Testing.PipelineTestResult
    resource ReactiveProxy.Testing.PipelineTestSchedule
  end
end
