defmodule Alternera.Intakes.Validations.NotByAssistant do
  @moduledoc """
  Refuses the action to an assistant conversation's key: approving a
  request, marking it as built, declining, assigning and confirming it,
  accepting its estimate and agreeing on its tests are a person's, on the
  request's page.

  Two steps it may take once the user allowed that very call: to submit a
  request, and to start building an approved one. The proof is the action's
  context, `person_allowed: <the request's id>`. Only the server sets it
  (`Mcp.IntakeTools`, from what `Plugs.McpNormalizeInput` found with
  `Assistant.RequestWork.person_allowed/3`); no argument, header or attribute
  reaches it.

  `Alternera.Assistant.Validations.NotByAssistant` does the same for the
  assistant's own records; this copy keeps `Alternera.Intakes` free of a
  dependency on `Alternera.Assistant`, which depends on it.
  """

  use Ash.Resource.Validation

  require Logger

  alias Alternera.Accounts.ApiKey

  @impl true
  def validate(changeset, _opts, context) do
    if may_ask?(changeset) and allowed?(changeset), do: :ok, else: refuse(changeset, context)
  end

  @doc "What the assistant is told of a step that is a person's."
  @spec refusal() :: String.t()
  def refusal,
    do:
      "this step is a person's, on the request's page: the assistant submits a request " <>
        "and starts building an approved one, and leaves the other steps to the user"

  defp allowed?(changeset),
    do: changeset.context[:person_allowed] == to_string(changeset.data.id)

  defp may_ask?(%{action: %{name: :submit}}), do: true

  defp may_ask?(%{action: %{name: :transition}, data: %{status: :approved}} = changeset),
    do: Ash.Changeset.get_argument(changeset, :to) == :in_progress

  defp may_ask?(_changeset), do: false

  defp refuse(changeset, context) do
    case ApiKey.from_actor(context.actor) do
      %{conversation_id: conversation_id} when is_binary(conversation_id) ->
        Logger.warning(
          "[Assistant] conversation #{conversation_id} refused: may not #{changeset.action.name} an intake"
        )

        {:error,
         message:
           if(may_ask?(changeset),
             do: "the user has not allowed this step: they are asked about it each time",
             else: refusal()
           )}

      _ ->
        :ok
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)
end
