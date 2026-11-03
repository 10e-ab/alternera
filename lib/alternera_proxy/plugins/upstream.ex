defmodule AlterneraProxy.Plugins.Upstream do
  @moduledoc """
  The pivot that calls the site's upstream at once (`Pipelines.Flow`),
  with the request as the steps above it left it, skipping any inner
  pipeline: the matched set ends at this pipeline. The steps below it run
  on the upstream's response.

      %{"id" => "upstream", "plugin" => "upstream"}

  No settings. Refused at save on a site with no upstream
  (`Pipelines.FlowCheck`); a site that loses its upstream later makes the
  step fail `no_upstream` when it is reached, logged. Its outputs are the
  response: `status`, `headers`, `body`. It is a marker for
  `Pipelines.Runner.prepare/2`, never run as a step (`Plugins.Pivot`).
  """

  use AlterneraProxy.Plugin,
    id: "upstream",
    name: "Upstream",
    description:
      "An Implementation that calls the site's upstream now, with the request as Before left it, skipping any inner pipeline; After runs on the upstream's response. Stands alone in Implementation; not offered on a site with no upstream.",
    feature: nil

  alias AlterneraProxy.Plugins.Pivot

  @impl true
  def init(settings), do: Pivot.init(settings, "Upstream")

  @impl true
  def requirements(_opts), do: [:request, :response]

  @impl true
  def sides, do: [:pivot]

  @impl true
  def request(_request, _opts, _context), do: Pivot.misplaced("Upstream")

  @impl true
  def response(_response, _opts, _context), do: Pivot.misplaced("Upstream")

  @impl true
  def outputs, do: Pivot.outputs()

  @impl true
  def editor, do: {:builtin, :pivot}

  @impl true
  def describe(_settings), do: "Upstream: the site's upstream, now"

  @impl true
  def raises(_settings), do: Pivot.raises()
end
