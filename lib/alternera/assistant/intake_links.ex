defmodule Alternera.Assistant.IntakeLinks do
  @moduledoc """
  Links what an assistant conversation creates to the intake it works on
  (spec 071, FR-017). A conversation started or used on an intake's page
  holds that intake (`Conversation.intake_id`, set by
  `Assistant.Conversations.start/3` and `attach_intake/3`); the MCP tools
  that create a pipeline, an API definition, a reverse-proxy site or a
  client call `link_created/4` with the acting key's actor after the
  create succeeds, and the object joins the intake's Result with `via:
  :assistant`.

  A call from anything but an assistant conversation's key, or from a
  conversation with no intake, does nothing. A link that cannot be made is
  logged and does not fail the create: the object exists either way, and
  a tenant admin can still link it on the intake.
  """

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Assistant.Conversation
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions

  @kinds [:pipeline, :api_definition, :reverse_site, :client]

  @doc """
  Links `target_id` (of `kind`, one of #{inspect(@kinds)}) to the intake of
  the conversation whose key `actor` carries. Returns `:ok` when linked,
  `:none` when there was nothing to link to, `:error` when the link failed
  (logged).
  """
  @spec link_created(term(), atom(), String.t() | nil, String.t() | nil) :: :ok | :none | :error
  def link_created(actor, kind, target_id, _name \\ nil)

  def link_created(actor, kind, target_id, _name)
      when kind in @kinds and is_binary(target_id) do
    with %{conversation_id: conversation_id} when is_binary(conversation_id) <-
           ApiKey.from_actor(actor),
         %Conversation{intake_id: intake_id, tenant_id: tenant_id} when is_binary(intake_id) <-
           conversation(conversation_id) do
      case link(tenant_id, intake_id, kind, target_id) do
        {:ok, _link} ->
          :ok

        {:error, error} ->
          Logger.warning(
            "[Assistant] #{kind} #{target_id} created in conversation #{conversation_id} " <>
              "not linked to intake #{intake_id}: #{inspect(error)}"
          )

          :error
      end
    else
      _none -> :none
    end
  end

  def link_created(_actor, _kind, _target_id, _name), do: :none

  # As the system: the conversation's user may create the object without
  # being a tenant admin, who alone links by hand; `via: :assistant` says
  # who made the link.
  defp link(tenant_id, intake_id, kind, target_id) do
    actor = Alternera.SystemActor.new()

    with {:ok, intake} <- Ash.get(Intake, intake_id, actor: actor, tenant: tenant_id) do
      Submissions.link(intake, actor, kind, target_id, via: :assistant)
    end
  end

  defp conversation(id) do
    case Ash.get(Conversation, id, authorize?: false) do
      {:ok, conversation} ->
        conversation

      {:error, error} ->
        Logger.warning(
          "[Assistant] conversation #{id} not read for an intake link: #{inspect(error)}"
        )

        nil
    end
  end
end
