defmodule AlterneraWeb.AssistantPictureFill do
  @moduledoc """
  Opens a picture the assistant prepared (`propose_picture`,
  `Alternera.Mcp.PictureProposal`) on a system's or a person's page.

  The sidebar's card links to the record's page with
  `assistant_fill=<conversation>.<proposal>`. Once the page is connected,
  `take/5` asks the conversation's server for the proposal, which hands it
  out once, to the conversation's user, for the conversation's tenant
  (`ConversationServer.take_proposal/4`), checks that it is a picture for
  this very record, and opens the record's picture dialog with its values
  (`AlterneraWeb.Components.PictureSetting`). An attached image is fetched
  and cropped by the browser there, as an upload is; the user saves it
  with the dialog's own Save. The parameter is then dropped from the URL,
  so a reload does not ask for a proposal that was already handed out.

  It is taken only on the connected mount: the first, static render would
  take it once and leave nothing for the live page.
  """

  import Phoenix.LiveView
  import AlterneraWeb.NotificationHelpers, only: [notify_error: 2]

  require Logger

  alias Alternera.Assistant.ConversationServer
  alias Alternera.Mcp.PictureProposal
  alias AlterneraWeb.Components.PictureSetting

  @doc """
  Takes the proposal `param` names for `record` (`owner` is `:system` or
  `:person`) and opens the picture dialog `component_id` with it, when
  `editable?`. `path` is the page without the parameter.
  """
  @spec take(Phoenix.LiveView.Socket.t(), String.t() | nil, map(), keyword(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def take(socket, nil, _record, _opts, _path), do: socket
  def take(socket, _param, nil, _opts, _path), do: socket

  def take(socket, param, record, opts, path) do
    if connected?(socket), do: open(socket, param, record, opts, path), else: socket
  end

  defp open(socket, param, record, opts, path) do
    %{current_user: user} = socket.assigns
    owner = Keyword.fetch!(opts, :owner)
    form = PictureProposal.form(owner)
    record_id = record.id

    result =
      with true <- Keyword.fetch!(opts, :editable?) || {:error, :not_editable},
           {:ok, {conversation_id, proposal_id}} <- ConversationServer.parse_fill_param(param),
           {:ok, proposal} <-
             ConversationServer.take_proposal(
               conversation_id,
               proposal_id,
               user.id,
               record.tenant_id
             ) do
        case proposal do
          %{form: ^form, values: %{"record_id" => ^record_id} = values} -> {:ok, values}
          _other -> {:error, :not_for_this_record}
        end
      end

    socket =
      case result do
        {:ok, values} ->
          send_update(PictureSetting, id: Keyword.fetch!(opts, :component_id), proposal: values)
          socket

        error ->
          # The parameter comes from the URL: logged short.
          Logger.warning(
            "Assistant picture proposal #{String.slice(inspect(param), 0, 100)} " <>
              "not opened for user #{user.id} on #{owner} #{record_id}: #{inspect(error)}"
          )

          notify_error(
            socket,
            "This picture from the assistant is no longer available. Ask the assistant to prepare it again."
          )
      end

    push_patch(socket, to: path, replace: true)
  end
end
