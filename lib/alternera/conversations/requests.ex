defmodule Alternera.Conversations.Requests do
  @moduledoc """
  Approving a request without every owner's yes (plan 072), which tells
  each owner whose yes is missing. The request page and MCP's
  `change_request_status` both come here, so the two do the same.

  Here, not in `Alternera.Intakes`: a message is a conversation's, and
  `Alternera.Conversations` depends on `Alternera.Intakes`, not the other
  way round.
  """

  require Logger

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Submissions

  @doc """
  Approves `intake` without every owner's yes: keeps `reason`, moves it to
  approved, then tells each owner whose yes is missing in their
  conversation.

  The flow and a system that requires its yes are checked before the
  reason is kept, and the reason is taken back should the move fail (one
  too long for the move's note): a reason left behind would let a later
  plain approval through without telling anyone. Once approved, an owner
  who could not be told is logged, and the approval stands.
  """
  @spec approve_without_yes(map(), term(), String.t()) :: {:ok, map()} | {:error, term()}
  def approve_without_yes(intake, actor, reason) do
    case String.trim(reason) do
      "" ->
        {:error, "say why it goes on without the yes"}

      reason ->
        waiver = Owners.stamp(actor, %{"reason" => reason})

        with :ok <- may_approve(intake, waiver),
             {:ok, asks} <- Owners.asks(intake),
             {:ok, waived} <- Submissions.plan(intake, actor, %{yes_waived: waiver}),
             {:ok, approved} <- approve(intake, waived, actor, reason) do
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
    if Flow.allowed?(intake.status, :approved),
      do: Owners.approvable(%{intake | yes_waived: waiver}),
      else: {:error, "a request that is #{Flow.label(intake.status)} cannot be approved"}
  end

  defp approve(intake, waived, actor, reason) do
    note = "Approved without every owner's yes: " <> reason

    with {:error, error} <- Submissions.transition(waived, actor, :approved, note) do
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
    for ask <- asks, is_nil(ask.yes) do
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
    end
  end
end
