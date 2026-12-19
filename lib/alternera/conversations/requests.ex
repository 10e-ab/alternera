defmodule Alternera.Conversations.Requests do
  @moduledoc """
  The builder's two moves of a request that also say something to someone
  (plan 072): approving without every owner's yes, which tells each owner
  whose yes is missing, and handing over, which leaves the message in the
  request's conversation. The request page and MCP's
  `change_intake_status` both come here, so the two do the same.

  Here, not in `Alternera.Intakes`: a message is a conversation's, and
  `Alternera.Conversations` depends on `Alternera.Intakes`, not the other
  way round.
  """

  require Logger

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Readiness
  alias Alternera.Intakes.Submissions

  @doc """
  Approves `intake` without every owner's yes: keeps `reason`, moves it to
  approved, then tells each owner whose yes is missing in their
  conversation.

  What the move would refuse is checked before the reason is kept: the
  flow, the review (`Intakes.Readiness`) and a system that requires its
  yes. So a refused approval leaves no reason behind that a later plain
  approval would go on. Should the move still fail (the actor may plan
  but not move), the reason is taken back. Once approved, an owner who
  could not be told is logged, and the approval stands.
  """
  @spec approve_without_yes(map(), term(), String.t()) :: {:ok, map()} | {:error, term()}
  def approve_without_yes(intake, actor, reason) do
    case String.trim(reason || "") do
      "" ->
        {:error, "say why it goes on without the yes"}

      reason ->
        waiver = Owners.stamp(actor, %{"reason" => reason})

        with :ok <- may_approve(intake, waiver),
             {:ok, asks} <- Owners.asks(intake),
             {:ok, waived} <- Submissions.plan(intake, actor, %{yes_waived: waiver}),
             {:ok, approved} <- move(intake, waived, actor, reason) do
          tell_owners(approved, actor, asks, reason)
          {:ok, approved}
        else
          {:error, error} ->
            Logger.error(
              "Requests: failed to approve #{intake.id} without a yes: #{inspect(error)}"
            )

            {:error, error}
        end
    end
  end

  defp may_approve(intake, waiver) do
    cond do
      not Flow.allowed?(intake.status, :approved) ->
        {:error, "a #{Flow.label(intake.status)} request cannot be approved"}

      Readiness.reviewed(intake) != :ok ->
        Readiness.reviewed(intake)

      true ->
        Owners.approvable(%{intake | yes_waived: waiver})
    end
  end

  # The move, or the reason taken back when the move is refused.
  defp move(intake, waived, actor, reason) do
    case Submissions.transition(
           waived,
           actor,
           :approved,
           "Approved without every owner's yes: " <> reason
         ) do
      {:ok, approved} ->
        {:ok, approved}

      {:error, error} ->
        case Submissions.plan(waived, actor, %{yes_waived: intake.yes_waived}) do
          {:ok, _} ->
            :ok

          {:error, undo} ->
            Logger.error(
              "Requests: could not take back the reason on #{intake.id}: #{inspect(undo)}"
            )
        end

        {:error, error}
    end
  end

  defp tell_owners(intake, actor, asks, reason) do
    asks
    |> Enum.filter(&is_nil(&1.yes))
    |> Enum.each(fn ask ->
      body =
        "#{Submissions.user_name(actor)} approved \"#{intake.title}\" against #{ask.system} without your yes: #{reason}"

      case Threads.add_message(intake.tenant_id, actor, {:person, ask.decider_id}, %{
             kind: :note,
             body: body
           }) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Requests: #{intake.id} was approved, but #{ask.decider} could not be told: #{inspect(error)}"
          )
      end
    end)
  end

  @doc """
  Hands a request over: the request is done with `message` as the move's
  note, then `message` goes into the request's conversation for the
  requester. A refused move posts nothing; once done, a message that could
  not be posted is logged, and the history keeps it as the note.
  """
  @spec hand_over(map(), term(), String.t()) :: {:ok, map()} | {:error, term()}
  def hand_over(intake, actor, message) do
    case String.trim(message || "") do
      "" ->
        {:error, "write the message to the requester"}

      message ->
        case Submissions.transition(intake, actor, :done, message) do
          {:ok, done} ->
            post(done, actor, message)
            {:ok, done}

          {:error, error} ->
            Logger.error("Requests: failed to hand over #{intake.id}: #{inspect(error)}")
            {:error, error}
        end
    end
  end

  defp post(intake, actor, message) do
    case Threads.add_message(intake.tenant_id, actor, {:intake, intake.id}, %{
           kind: :note,
           body: message
         }) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Requests: #{intake.id} is done, but the hand-over could not be posted: #{inspect(error)}"
        )
    end
  end
end
