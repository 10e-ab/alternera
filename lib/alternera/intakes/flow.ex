defmodule Alternera.Intakes.Flow do
  @moduledoc """
  The one status flow of every intake, the same for every type and tenant
  (spec 071, FR-009):

      draft ─submit→ submitted ─→ needs_information ─resubmit→ submitted
                         │                │
                         ├─→ approved ─→ in_progress ─→ done
                         └─→ declined

  `next/1` lists where an intake may go from a status. Who may move it
  (`Intake`'s policies, FR-010): the requester or a tenant admin submits a
  draft and resubmits after "needs information" (`:submit`); every other
  move is a tenant admin's (`:transition`). Answers change only in draft
  and needs information, so an answer changed after approval goes back
  through needs information and is in the history.
  """

  @statuses [:draft, :submitted, :needs_information, :approved, :in_progress, :done, :declined]

  @next %{
    draft: [:submitted],
    submitted: [:needs_information, :approved, :declined],
    needs_information: [:submitted, :declined],
    approved: [:in_progress, :needs_information, :declined, :done],
    in_progress: [:done, :needs_information, :declined],
    done: [:in_progress],
    declined: [:submitted]
  }

  @labels %{
    draft: "Draft",
    submitted: "Submitted",
    needs_information: "Needs information",
    approved: "Approved",
    in_progress: "In progress",
    done: "Done",
    declined: "Declined"
  }

  @doc "Every status, in flow order."
  @spec statuses() :: [atom()]
  def statuses, do: @statuses

  @doc "The statuses an intake may move to from `status`."
  @spec next(atom()) :: [atom()]
  def next(status), do: Map.get(@next, status, [])

  @doc "Whether `from` → `to` is a move of the flow."
  @spec allowed?(atom(), atom()) :: boolean()
  def allowed?(from, to), do: to in next(from)

  @doc "Statuses in which the answers and title may change."
  @spec editable?(atom()) :: boolean()
  def editable?(status), do: status in [:draft, :needs_information]

  @doc "Statuses from which the requester submits (`:submit`)."
  @spec submittable?(atom()) :: boolean()
  def submittable?(status), do: status in [:draft, :needs_information]

  @doc "A status's name on screen."
  @spec label(atom() | String.t()) :: String.t()
  def label(status) when is_binary(status), do: label(parse(status) || status)
  def label(status), do: Map.get(@labels, status, to_string(status))

  @doc "A status named in text, or nil."
  @spec parse(term()) :: atom() | nil
  def parse(status) when is_atom(status), do: if(status in @statuses, do: status)

  def parse(status) when is_binary(status),
    do: Enum.find(@statuses, &(Atom.to_string(&1) == status))

  def parse(_status), do: nil

  @doc """
  A status's badge colour. Outcome pairs stay readable with red-green colour
  blindness: done is sky, declined orange, and the badge says the status in
  words.
  """
  @spec color(atom()) :: String.t()
  def color(:draft), do: "gray"
  def color(:submitted), do: "blue"
  def color(:needs_information), do: "amber"
  def color(:approved), do: "indigo"
  def color(:in_progress), do: "purple"
  def color(:done), do: "sky"
  def color(:declined), do: "orange"
  def color(_other), do: "gray"
end
