defmodule Alternera.Testing do
  @moduledoc """
  Domain for testing functionality including mocks and assertions.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Alternera,
      Alternera.{Conformance, Pipelines, Proxy, Telemetry},
      Alternera.Proxy.Streaming.H1Grammar,
      Alternera.Testing.Assertions
    ],
    exports: :all

  use Ash.Domain,
    extensions: [AshJsonApi.Domain, AshPaperTrail.Domain]

  paper_trail do
    include_versions?(true)
  end

  resources do
    # Before `Test`: the JSON:API matches in this order, and its
    # `/tests/:id` would take "compilation-status" for an id.
    resource Alternera.Testing.TestCompilationStatus
    resource Alternera.Testing.CompiledTestModule
    resource Alternera.Testing.Test
    resource Alternera.Testing.TestExecution
    resource Alternera.Testing.TestUpdateCandidate
    resource Alternera.Testing.MigrationFinding
    resource Alternera.Testing.Scenario
    resource Alternera.Testing.ScenarioExecution
    resource Alternera.Testing.Environment
    resource Alternera.Testing.Variable
    resource Alternera.Testing.AuthProfile
    resource Alternera.Testing.PipelineTest
    resource Alternera.Testing.PipelineTestStub
    resource Alternera.Testing.PipelineTestRun
    resource Alternera.Testing.PipelineTestResult
    resource Alternera.Testing.PipelineTestSchedule
    resource Alternera.Testing.SavedRequest
    resource Alternera.Testing.Simulation
    resource Alternera.Testing.SimulationRun
    resource Alternera.Testing.SimulatorHost
    resource Alternera.Testing.SimulationExchange
  end
end
