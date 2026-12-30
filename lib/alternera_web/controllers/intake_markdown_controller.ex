defmodule AlterneraWeb.IntakeMarkdownController do
  @moduledoc """
  **Export as Markdown** on an intake (spec 071, FR-019): the intake as one
  Markdown document (`Intakes.Markdown`), downloaded.

  Session authenticated (`:browser_authenticated`). The tenant is the
  `tenant_id` parameter or the user's current one; the intake is read as the
  user under its own policy, so a user who cannot read it gets a 404, as
  for one that does not exist. One who reads it and may not export
  (`ExportImport.Picks.may_export?/2`: a log viewer) gets a 403.
  """

  use AlterneraWeb, :controller

  require Logger

  alias Alternera.ExportImport.Picks
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions

  def show(conn, %{"id" => id} = params) do
    user = conn.assigns.current_user
    tenant_id = present(params["tenant_id"]) || user.current_tenant_id

    with {:ok, %{} = intake} <- tenant_id && Submissions.get(tenant_id, user, id),
         {:may_export, true} <- {:may_export, Picks.may_export?(user, tenant_id)} do
      removed =
        Submissions.removed_references(
          intake.intake_type_version.fields,
          intake.answers,
          tenant_id
        )

      members = Map.new(Submissions.members(tenant_id), &{&1.id, &1.name})

      conn
      |> put_resp_content_type("text/markdown")
      |> put_resp_header(
        "content-disposition",
        ~s(attachment; filename="#{Markdown.filename(intake)}")
      )
      |> send_resp(200, Markdown.render(intake, removed: removed, members: members))
    else
      {:may_export, false} ->
        Logger.warning(
          "Intake: Markdown export of #{id} refused: user #{user.id} may not export from " <>
            "tenant #{tenant_id}"
        )

        conn |> put_status(:forbidden) |> text(Picks.export_refusal() <> ".")

      {:error, error} ->
        Logger.error(
          "Intake: Markdown export of #{id} failed for user #{user.id}: #{inspect(error)}"
        )

        conn |> put_status(:internal_server_error) |> text("The intake could not be exported.")

      _none ->
        Logger.warning(
          "Intake: Markdown export of #{inspect(id)} found no intake for user #{user.id}"
        )

        conn |> put_status(:not_found) |> text("No such intake.")
    end
  end

  defp present(""), do: nil
  defp present(value), do: value
end
