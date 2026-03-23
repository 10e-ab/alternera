defmodule ReactiveProxy.Observatory do
  @moduledoc """
  Ash domain for the Test Observatory - continuous test monitoring and benchmarking.
  """
  use Ash.Domain,
    otp_app: :reactive_proxy,
    extensions: [AshJsonApi.Domain]

  resources do
    resource ReactiveProxy.Observatory.TestRun
    resource ReactiveProxy.Observatory.TestResult
    resource ReactiveProxy.Observatory.PerformanceMetric
  end
end
