defmodule Alternera.Intakes.Validations.NotByAssistant do
  @moduledoc """
  Refuses the action to an assistant conversation's key: the assistant
  fills in a draft but never submits an intake, moves its status or
  assigns it (spec 071). The user does that on the intake's page.

  `Alternera.Assistant.Validations.NotByAssistant` does the same for the
  assistant's own records; this copy keeps `Alternera.Intakes` free of a
  dependency on `Alternera.Assistant`, which depends on it.
  """

  use Ash.Resource.Validation

  require Logger

  alias Alternera.Accounts.ApiKey

  @impl true
  def validate(changeset, _opts, context) do
    case ApiKey.from_actor(context.actor) do
      %{conversation_id: conversation_id} when is_binary(conversation_id) ->
        Logger.warning(
          "[Assistant] conversation #{conversation_id} refused: may not #{changeset.action.name} an intake"
        )

        {:error,
         message: "the assistant fills in an intake but never submits it or changes its status"}

      _ ->
        :ok
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)
end
