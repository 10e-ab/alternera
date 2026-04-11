defmodule ReactiveProxyWeb.ImportController do
  use ReactiveProxyWeb, :controller

  require Logger

  alias ReactiveProxy.ExportImport.Importer

  @doc "Validate an import file and return a preview."
  def validate(conn, %{"tenant_id" => tenant_id} = params) do
    case read_upload(params) do
      {:ok, data} ->
        case Importer.validate(data, tenant_id, actor: conn.assigns[:current_user]) do
          {:ok, preview} ->
            json(conn, %{data: preview})

          {:error, errors} ->
            conn |> put_status(422) |> json(%{errors: errors})
        end

      {:error, reason} ->
        conn |> put_status(400) |> json(%{error: reason})
    end
  end

  @doc "Apply an import with the specified mode."
  def apply_import(conn, %{"tenant_id" => tenant_id, "import_mode" => mode_str} = params) do
    mode =
      case mode_str do
        "create_only" -> :create_only
        "update_existing" -> :update_existing
        "overwrite_all" -> :overwrite_all
        _ -> :create_only
      end

    case read_upload(params) do
      {:ok, data} ->
        case Importer.apply_import(data, tenant_id, mode, actor: conn.assigns[:current_user]) do
          {:ok, results} ->
            json(conn, %{data: %{results: results, errors: []}})

          {:error, errors} ->
            conn |> put_status(422) |> json(%{errors: errors})
        end

      {:error, reason} ->
        conn |> put_status(400) |> json(%{error: reason})
    end
  end

  defp read_upload(%{"file" => %Plug.Upload{} = upload}) do
    # Use Erlang :file module to read Plug.Upload temp path
    case :file.read_file(upload.path) do
      {:ok, data} -> {:ok, data}
      {:error, reason} -> {:error, "Failed to read uploaded file: #{inspect(reason)}"}
    end
  end

  defp read_upload(%{"data" => data}) when is_binary(data), do: {:ok, data}

  defp read_upload(_), do: {:error, "No file provided. Send as multipart 'file' or JSON 'data'."}
end
