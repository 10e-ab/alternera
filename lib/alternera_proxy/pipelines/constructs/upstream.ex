defmodule AlterneraProxy.Pipelines.Constructs.Upstream do
  @moduledoc """
  The pivot that calls the site's upstream at once (`Pipelines.Flow`),
  with the request as the steps above it left it, skipping any inner
  pipeline: the matched set ends at this pipeline. The steps below it run
  on the upstream's response.

      %{"id" => "upstream", "type" => "upstream"}

  A node of its own type: no plugin and no settings. Refused at save on a site with no upstream
  (`Pipelines.FlowCheck`); a site that loses its upstream later makes the
  step fail `no_upstream` when it is reached, logged. Its outputs are the
  response: `status`, `headers`, `body`. A construct
  (`Pipelines.Construct`): `Pipelines.Runner.prepare/2` takes it from the
  Implementation, and it is never walked as a step (`Constructs.Pivot`).
  """

  use AlterneraProxy.Pipelines.Construct,
    id: "upstream",
    name: "Upstream",
    description:
      "An Implementation that calls the site's upstream now, with the request as Before left it, skipping any inner pipeline; After runs on the upstream's response. Stands alone in Implementation; not offered on a site with no upstream."

  alias AlterneraProxy.Pipelines.Constructs.Pivot

  @impl true
  def init(settings), do: Pivot.init(settings, "Upstream")

  @impl true
  def phases, do: [:request, :response]

  @impl true
  def requirements(_opts), do: [:request, :response]

  @impl true
  def sides, do: [:pivot]

  @impl true
  def outputs, do: Pivot.outputs()

  @impl true
  def editor, do: {:builtin, :pivot}

  @impl true
  def describe(_settings), do: "Upstream: the site's upstream, now"

  @impl true
  def raises(_settings), do: Pivot.raises()
end
