defmodule Alternera.Intakes.Flow do
  @moduledoc """
  The one status flow of every request, the same for every type and tenant.
  The status says only where the work is; the answers are never locked
  (`Intakes.Versions`):

      draft ─submit→ submitted ─→ approved ─→ in_progress ─→ built
                         │            │            │           │
                         └─→ declined ←────────────┘     (back to in_progress)

  `next/1` lists where a request may go from a status. Who may move it
  (`Intake`'s policies): the requester or a tenant admin submits a draft
  (`:submit`); every other move is a tenant admin's or the builder's
  (`:transition`). A question to the requester is a Question message in
  the conversation, not a status.

  Before the first submit the whole request is a draft and is written
  directly (`direct?/1`); after it, a change goes into the request's draft
  change and becomes a version when it is saved.
  """

  @statuses [:draft, :submitted, :approved, :in_progress, :built, :declined]

  @open [:draft, :submitted, :approved, :in_progress]

  @next %{
    draft: [:submitted],
    submitted: [:approved, :declined],
    approved: [:in_progress, :declined, :built],
    in_progress: [:built, :declined],
    built: [:in_progress],
    declined: [:submitted]
  }

  @labels %{
    draft: "Draft",
    submitted: "Submitted",
    approved: "Approved",
    in_progress: "In progress",
    built: "Built",
    declined: "Declined"
  }

  @doc "Every status, in flow order."
  @spec statuses() :: [atom()]
  def statuses, do: @statuses

  @doc "The statuses of a request still on its way: neither built nor declined."
  @spec open() :: [atom()]
  def open, do: @open

  @doc "The statuses a request may move to from `status`."
  @spec next(atom()) :: [atom()]
  def next(status), do: Map.get(@next, status, [])

  @doc "Whether `from` → `to` is a move of the flow."
  @spec allowed?(atom(), atom()) :: boolean()
  def allowed?(from, to), do: to in next(from)

  @doc """
  Whether the answers are written without a history (a draft before its
  first submit); after it every change is written through
  `Intakes.Versions.write/4` and kept.
  """
  @spec direct?(atom()) :: boolean()
  def direct?(status), do: status == :draft

  @doc "Statuses from which the requester submits (`:submit`)."
  @spec submittable?(atom()) :: boolean()
  def submittable?(status), do: status == :draft

  @doc "A status's name on screen; `build_number` (from 1) adds the version its build stamped."
  @spec label(atom() | String.t(), pos_integer() | nil) :: String.t()
  def label(status, build_number \\ nil)

  def label(status, build_number) when is_binary(status),
    do: label(parse(status) || status, build_number)

  def label(:built, number) when is_integer(number) and number > 0,
    do: "Built · version #{number}"

  def label(status, _build_number), do: Map.get(@labels, status, to_string(status))

  @doc "A status named in text, or nil."
  @spec parse(term()) :: atom() | nil
  def parse(status) when is_atom(status), do: if(status in @statuses, do: status)

  def parse(status) when is_binary(status),
    do: Enum.find(@statuses, &(Atom.to_string(&1) == status))

  def parse(_status), do: nil

  @doc """
  A status's badge colour. Outcome pairs stay readable with red-green colour
  blindness: built is sky, declined orange, and the badge says the status in
  words.
  """
  @spec color(atom()) :: String.t()
  def color(:draft), do: "gray"
  def color(:submitted), do: "blue"
  def color(:approved), do: "indigo"
  def color(:in_progress), do: "purple"
  def color(:built), do: "sky"
  def color(:declined), do: "orange"
  def color(_other), do: "gray"
end
