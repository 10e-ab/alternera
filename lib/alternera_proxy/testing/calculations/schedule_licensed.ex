defmodule AlterneraProxy.Testing.Calculations.ScheduleLicensed do
  @moduledoc """
  Whether a pipeline test schedule runs: `scheduled_pipeline_tests` is
  licensed (spec 067 S8). Setting one is free, so the API says so beside it
  (FR-069).
  """
  use Ash.Resource.Calculation

  @impl true
  def calculate(records, _opts, _context) do
    licensed? = AlterneraProxy.Licensing.feature_enabled?(:scheduled_pipeline_tests)
    Enum.map(records, fn _record -> licensed? end)
  end
end
