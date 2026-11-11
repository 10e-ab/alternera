defmodule AlterneraProxy.Pipelines.Constructs.Continue do
  @moduledoc """
  The pivot that runs the next matched pipeline (`Pipelines.Flow`): it
  stands alone in Implementation (or alone in a Try there); Before runs on
  the request, After on the response that comes back. When no inner
  pipeline matched, what answers is the site's upstream, or the proxy's
  404 on a site with no upstream.

      %{"id" => "next", "type" => "continue"}

  A node of its own type: no plugin and no settings. Its outputs are the response that came back up: `status`,
  `headers`, `body`. A construct (`Pipelines.Construct`):
  `Pipelines.Runner.prepare/2` takes it from the Implementation, and it is
  never walked as a step (`Constructs.Pivot`).

  Not to be confused with a step's error policy `"on_error": "continue"`
  (the editor's "on failure: go on").
  """

  use AlterneraProxy.Pipelines.Construct,
    id: "continue",
    name: "Continue",
    description:
      "An Implementation: the next matched pipeline runs, then the upstream (the 404 on a site with no upstream); After runs on the response that comes back. Stands alone in Implementation."

  alias AlterneraProxy.Pipelines.Constructs.Pivot

  @impl true
  def init(settings), do: Pivot.init(settings, "Continue")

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
  def describe(_settings), do: "Continue: the next pipeline, then the upstream"

  @impl true
  def raises(_settings), do: Pivot.raises()
end
