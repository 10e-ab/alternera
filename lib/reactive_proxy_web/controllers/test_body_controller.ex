defmodule ReactiveProxyWeb.TestBodyController do
  @moduledoc """
  Serves the on-disk response body of a file-backed mock as a download.

  The test editor shows only a head-of-file preview for bodies over the
  inline threshold; this is how an operator gets the whole payload. Session
  authenticated (`:browser_authenticated`), scoped to the user's current
  tenant through the `Test` read policy, and — like every reader of
  `response_body_file_path` — gated on `BodyStorage.within_tenant_storage?/2`
  because the column is writable over the API.
  """

  use ReactiveProxyWeb, :controller

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Testing.Test, as: TestResource

  def download_response_body(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    with {:ok, test} <- Ash.get(TestResource, id, actor: user, tenant: user.current_tenant_id),
         {:ok, path} <- stored_body_file(test) do
      content_type = download_content_type(test)

      send_download(conn, {:file, path},
        filename: download_filename(path, content_type),
        content_type: content_type
      )
    else
      {:error, reason} ->
        Logger.warning(
          "[TestBodyController] response body download refused for test #{id} " <>
            "(user #{user.id}, tenant #{inspect(user.current_tenant_id)}): #{inspect(reason)}"
        )

        conn
        |> put_status(:not_found)
        |> text("No stored response body file for this test.")
    end
  end

  defp stored_body_file(test) do
    path = test.response_body_file_path

    cond do
      test.response_storage_type != :file or not is_binary(path) or path == "" ->
        {:error, :not_file_backed}

      not BodyStorage.within_tenant_storage?(path, test.tenant_id) ->
        {:error, {:outside_tenant_storage, path}}

      not File.regular?(path) ->
        {:error, {:file_missing, path}}

      true ->
        {:ok, path}
    end
  end

  # `response_content_type` is an unconstrained string writable over the API;
  # Ash trims its ends but a CR/LF in the middle survives, and Plug raises
  # `InvalidHeaderError` (a 500) on any control character in a header value.
  # Refuse to put such a value on the wire rather than crash.
  defp download_content_type(%{response_content_type: ct}) when is_binary(ct) and ct != "" do
    if Regex.match?(~r/[\x00-\x1f\x7f]/, ct) do
      Logger.warning(
        "[TestBodyController] response_content_type contains control characters, " <>
          "serving as octet-stream: #{inspect(ct)}"
      )

      "application/octet-stream"
    else
      ct
    end
  end

  defp download_content_type(_test), do: "application/octet-stream"

  # Files are stored as `mock_response_<ts>_<rand>.bin`; give the download an
  # extension that matches the content type so it opens sensibly.
  defp download_filename(path, content_type) do
    Path.rootname(Path.basename(path)) <> BodyStorage.content_type_to_extension(content_type)
  end
end
