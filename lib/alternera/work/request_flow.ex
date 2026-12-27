defmodule Alternera.Work.RequestFlow do
  @moduledoc """
  A request's stages and steps (`Intakes.Steps.flow/2`) for a caller that has
  only the request: the assistant's turn and `get_request`. Reads what the
  request's page reads before it draws them.
  """

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Checks
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.SpecChange
  alias Alternera.Intakes.Steps
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestTurns
  alias Alternera.Pipelines.Releases
  alias Alternera.Work.Tasks

  @doc """
  The steps of `request` (as `Submissions.get/3` gives it) as `user` sees
  them, in the form the assistant is told them (`Steps.told/3`); nil when
  the caller is no user or something they are made of cannot be read (logged).
  """
  @spec told(Intake.t(), term()) :: map() | nil
  def told(%Intake{} = request, %{id: id} = user) when is_binary(id) do
    links = Submissions.resolve_links(request)

    with {:ok, drafts} <- Drafts.for_request(request, user),
         {:ok, asks} <- Owners.asks(request),
         {:ok, tasks} <- Tasks.list(request.tenant_id, user, %{intake_id: request.id}),
         {:ok, view} <- ScenarioChanges.view(request, user) do
      facts = %{links: links, drafts: drafts, asks: asks, tasks: tasks, view: view}

      request
      |> Steps.flow(Map.merge(facts, reader(request, user)))
      |> Steps.told(request, drafts)
    else
      {:error, error} ->
        Logger.error("Requests: the steps of #{request.id} were not read: #{inspect(error)}")
        nil
    end
  end

  def told(_request, _no_user), do: nil

  @doc """
  What comes next on the request `id`, read again: the step that is open and
  how the assistant takes it, for the result of a call that wrote to it; nil
  when no step is, or it cannot be read (logged where it was).
  """
  @spec next(String.t(), String.t(), term()) :: String.t() | nil
  def next(tenant_id, id, user) do
    with {:ok, %Intake{} = request} <- Submissions.get(tenant_id, user, id),
         %{steps: steps} <- told(request, user),
         %{step: step, how: how} <- Enum.find(steps, &(&1.state == "next")) do
      "#{step}: #{how}"
    else
      _none -> nil
    end
  end

  defp reader(request, user) do
    can_build = can_build?(user, request.tenant_id)
    members = Submissions.members(request.tenant_id)

    context = %{
      spec_marks: spec_marks(request),
      counts: Threads.counts(request.tenant_id, user, {:intake, request.id}),
      requester_builds: Checks.requester_builds?(request, user, can_build, members)
    }

    same_person = Checks.same_person?(request, context)

    %{
      user: user,
      can_build: can_build,
      missing: Checks.missing(request),
      submittable:
        Flow.submittable?(request.status) and (can_build or request.requester_id == user.id),
      # A draft is nobody's to build yet: the line says what will hold.
      same_person:
        if(request.status == :draft,
          do: Checks.same_person?(%{request | status: :submitted}, context),
          else: same_person
        ),
      sections: Checks.asked_sections(request, context),
      approvable: Owners.approvable(request),
      estimate: Steps.estimate_asked(request, same_person),
      can_accept_estimate: Submissions.may_accept_estimate?(request, user),
      start: start(request),
      release_control: Releases.control?(request.tenant_id),
      word: TestTurns.reader(request, user, can_build),
      can_confirm: Submissions.may_confirm?(request, user)
    }
  end

  defp start(%{status: status} = request) when status in [:approved, :in_progress],
    do: Drafts.start(request, Submissions.resolve_links(request))

  defp start(_request), do: :none

  defp spec_marks(request) do
    case SpecChange.spec(request) do
      nil ->
        %{spec: nil, changes: nil}

      spec ->
        case SpecChange.landscape_changes(request) do
          {:ok, changes} ->
            %{spec: spec, changes: changes}

          {:error, error} ->
            Logger.error(
              "Requests: what #{request.id} changes in its spec was not read: #{inspect(error)}"
            )

            %{spec: spec, changes: nil}
        end
    end
  end

  @doc """
  Where the request's plan stands (`Intakes.Plan.state/2`), its tasks read as
  `user`; `:written` when they cannot be (logged), so that nothing passes
  for reviewed.
  """
  @spec plan_state(Intake.t(), term()) :: :none | :written | {:changed | :reviewed, map()}
  def plan_state(request, user) do
    case Tasks.list(request.tenant_id, user, %{intake_id: request.id}) do
      {:ok, tasks} ->
        Plan.state(request, tasks)

      {:error, error} ->
        Logger.error("Requests: the tasks of #{request.id} were not read: #{inspect(error)}")
        if Plan.text(request), do: :written, else: :none
    end
  end

  @doc "Whether `user` builds `request`, and so reads its plan: as on its page."
  @spec builder?(Intake.t(), term()) :: boolean()
  def builder?(%{status: :draft}, _user), do: false

  def builder?(request, %{id: id} = user) when is_binary(id),
    do: request.assignee_id == id or can_build?(user, request.tenant_id)

  def builder?(_request, _no_user), do: false

  defp can_build?(user, tenant_id) do
    # A failed read is logged by EffectiveRole and answers no.
    case EffectiveRole.fetch(user, tenant_id, nil) do
      {:ok, role} -> role in [:super_admin, :tenant_admin, :developer]
      {:error, _error} -> false
    end
  end
end
