defmodule Alternera.RequestHelpers do
  @moduledoc """
  Requests in tests: the builder's review done, which the move to approved
  waits for (`Alternera.Intakes.Readiness`).
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  alias Alternera.Intakes.Readiness
  alias Alternera.Intakes.Submissions

  @doc "All four sections checked, a flow and an estimate. Returns the request."
  def reviewed!(intake, actor) do
    {:ok, intake} =
      Submissions.plan(intake, actor, %{
        review: Map.new(Readiness.sections(), &{&1, %{"state" => "checked"}}),
        flows: if(intake.flows in [nil, []], do: [%{"name" => "The flow"}], else: intake.flows),
        estimate: %{"agent" => 60}
      })

    intake
  end
end
