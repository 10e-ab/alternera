defmodule Alternera.Intakes.FlowPath do
  @moduledoc """
  Where a request's flow goes, among the request's systems: what the
  request page draws (`AlterneraWeb.RequestLive.Components.picture/4`),
  its flow tables, the guest page and the request's Markdown say.

  A flow's `from` and `to` are lists of system ids. Left out, `from` is
  every system that sends and `to` every system on the far side (all but
  the senders and the systems in between), as for a flow written before
  them; an empty list is none, the flow starting or ending in Alternera
  itself. Any system of the request but one in between may be named on
  either side: a sender named in `to` is drawn a second time on the far
  side, as a system that both sends and receives, so a line never runs
  back across Alternera.

  `comes_through` and `goes_through` each name one system in between
  (role `between`): on the way in, between the senders and Alternera, and
  on the way out, between Alternera and the receivers. A flow may use
  either, both or neither. A flow with a `pipeline_id` names the
  pipeline that runs it; any other is planned.

  `no_caller` ("true") marks a flow that nothing is known to start: an
  operation offered that no system calls yet. It has no start, whatever
  `from` holds, and its path begins "No known caller".

  The rules themselves are `Alternera.Landscape.FlowPath`, which a
  spec's flows share; this module is them for a request.
  """

  alias Alternera.Landscape.FlowPath

  @doc "The label of the `between` role, as the request page and these sentences show it."
  @spec between_label() :: String.t()
  defdelegate between_label, to: FlowPath

  @doc """
  Whether a system with this role sends: `sends`, or `sends_receives`, a
  system the data both comes from and goes to (one that sends records and
  is sent reports back, say). A flow that names no start starts at these.
  """
  @spec sends?(String.t() | nil) :: boolean()
  defdelegate sends?(role), to: FlowPath

  @doc "Whether nothing is known to start a flow (its `no_caller` mark)."
  defdelegate no_caller?(flow), to: FlowPath

  @doc "Whether a flow names the pipeline that runs it (`Intakes.FlowStates` says how far that is)."
  @spec named?(map()) :: boolean()
  defdelegate named?(flow), to: FlowPath

  @doc """
  Where a flow goes, among the request's `systems` (`%{id:, name:, role:}`):
  `from` and `to` (system maps), `comes_through` and `goes_through` (a
  system in between, or nil) and `off`, sentences on what the flow names
  but cannot be drawn: a system no longer in the request, a system in
  between named as where it starts or goes, or a `comes_through` or
  `goes_through` that is not a system in between. That part is left out
  of the picture (a middle system left out, the flow goes straight).
  """
  def flow_ends(flow, systems), do: FlowPath.flow_ends(flow, systems, "request")

  @doc "A flow's `from` or `to` as a list of ids: a list, or one id written by hand."
  defdelegate ids(ids), to: FlowPath

  @doc """
  A flow's path in words, Alternera in its place:
  "Profisee → Message queue → Alternera → Shofia". A side left out is
  "Every sender" or "every system it reaches"; an empty one is Alternera
  itself, said once. A flow nothing is known to start begins "No known
  caller".
  """
  def path_words(flow, systems), do: FlowPath.path_words(flow, systems, "request")
end
