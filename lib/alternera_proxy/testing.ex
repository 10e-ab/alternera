defmodule AlterneraProxy.Testing do
  @moduledoc """
  Domain for testing functionality including mocks and assertions.
  """

  use AlterneraProxy.DomainBoundary,
    top_level?: true,
    deps: [
      AlterneraProxy,
      AlterneraProxy.{Conformance, Pipelines, Proxy, Telemetry},
      AlterneraProxy.Testing.Assertions
    ],
    dirty_xrefs: [
      AlterneraProxy.Editing.TestDocument,
      AlterneraProxy.Plugins.Script.Lua,
      AlterneraProxy.Plugins.Script.Reads,
      AlterneraProxy.Plugins.Script.Sandbox,
      AlterneraProxy.Plugins.Script.Settings,
      AlterneraProxy.Workers.CandidateSweepWorker,
      AlterneraProxy.Workers.TestStalenessChecker
    ],
    exports: :all

  use Ash.Domain,
    extensions: [AshJsonApi.Domain, AshPaperTrail.Domain]

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource AlterneraProxy.Testing.Test
    resource AlterneraProxy.Testing.TestExecution
    resource AlterneraProxy.Testing.TestUpdateCandidate
    resource AlterneraProxy.Testing.Scenario
    resource AlterneraProxy.Testing.ScenarioExecution
    resource AlterneraProxy.Testing.Environment
    resource AlterneraProxy.Testing.Variable
    resource AlterneraProxy.Testing.AuthProfile
    resource AlterneraProxy.Testing.TestCompilationStatus
    resource AlterneraProxy.Testing.CompiledTestModule
    resource AlterneraProxy.Testing.PipelineTest
    resource AlterneraProxy.Testing.PipelineTestStub
    resource AlterneraProxy.Testing.PipelineTestRun
    resource AlterneraProxy.Testing.PipelineTestResult
    resource AlterneraProxy.Testing.PipelineTestSchedule
  end
end
