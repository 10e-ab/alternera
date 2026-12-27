defmodule Alternera.Intakes.Validations.NotByAssistant do
  @moduledoc """
  Refuses the action to an assistant conversation's key: approving a
  request, marking it as built, declining, assigning and confirming it,
  accepting its estimate and agreeing on its tests are a person's, on the
  request's page.

  Two steps it may take when the user asks, and the user is asked before
  each, whatever they allowed (`Assistant.RequestWork.always_asks?/3`): to
  submit a request, and to start building an approved one.

  `Alternera.Assistant.Validations.NotByAssistant` does the same for the
  assistant's own records; this copy keeps `Alternera.Intakes` free of a
  dependency on `Alternera.Assistant`, which depends on it.
  """

  use Ash.Resource.Validation

  require Logger

  alias Alternera.Accounts.ApiKey

  @impl true
  def validate(changeset, _opts, context) do
    if when_asked?(changeset), do: :ok, else: refuse(changeset, context)
  end

  defp when_asked?(%{action: %{name: :submit}}), do: true

  defp when_asked?(%{action: %{name: :transition}, data: %{status: :approved}} = changeset),
    do: Ash.Changeset.get_argument(changeset, :to) == :in_progress

  defp when_asked?(_changeset), do: false

  defp refuse(changeset, context) do
    case ApiKey.from_actor(context.actor) do
      %{conversation_id: conversation_id} when is_binary(conversation_id) ->
        Logger.warning(
          "[Assistant] conversation #{conversation_id} refused: may not #{changeset.action.name} an intake"
        )

        {:error,
         message:
           "this step is a person's, on the request's page: the assistant submits a request " <>
             "and starts building an approved one, and leaves the other steps to the user"}

      _ ->
        :ok
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)
end
