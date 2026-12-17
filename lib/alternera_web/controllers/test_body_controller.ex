defmodule AlterneraWeb.TestBodyController do
  @moduledoc """
  Serves the on-disk response body of a file-backed mock as a download.

  The test editor shows only a head-of-file preview for bodies over the
  inline threshold; this is how an operator gets the whole payload. Session
  authenticated (`:browser_authenticated`), scoped to the user's current
  tenant through the `Test` read policy, and — like every reader of
  `response_body_file_path` — gated on `BodyStorage.within_tenant_storage?/2`
  because the column is writable over the API.

  A download is a body leaving the server whole, so it passes the tenant's
  masking like the preview the editor shows (`Alternera.BodyEgress`): a
  viewer `Alternera.MaskingAccess.unmasked?/2` allows gets the stored
  file, anyone else the body masked by the tenant's `mask_body_patterns`,
  decompressed first when it is stored compressed. A compressed body that
  cannot be decompressed while patterns apply is refused; a binary body
  cannot be masked and passes as stored.

  The body is tenant-authored bytes on the admin origin, so the response
  must never be a script or a page the browser would run: the stored
  content type is sent only when it is one of `@served_types` (data, text,
  raster images, PDF), anything else, JavaScript, HTML, SVG and XML
  included, goes as `application/octet-stream`; and the response carries
  `content-security-policy: default-src 'none'; sandbox` and
  `cross-origin-resource-policy: same-origin`, as the assistant's
  attachments do. The download's file name still follows the stored type.
  """

  use AlterneraWeb, :controller

  require Logger

  alias Alternera.BodyEgress
  alias Alternera.BodyStorage
  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Testing.Test, as: TestResource

  def download_response_body(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    with {:ok, test} <- Ash.get(TestResource, id, actor: user, tenant: user.current_tenant_id),
         {:ok, path} <- stored_body_file(test),
         {:ok, body} <- egress(path, test, MaskingAccess.scope(user, test.tenant_id)) do
      content_type = download_content_type(test)

      conn
      |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
      |> put_resp_header("cross-origin-resource-policy", "same-origin")
      |> send_download(body,
        filename: download_filename(path, content_type),
        content_type: served_content_type(content_type)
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

  # What is sent: the file itself when nothing is to be masked (the viewer
  # may see the stored body, or the tenant has no body patterns), the masked
  # content otherwise.
  defp egress(path, _test, :unmasked), do: {:ok, {:file, path}}

  defp egress(path, test, scope) do
    if DataMasker.body_patterns(scope) == [] do
      {:ok, {:file, path}}
    else
      masked_body(path, test, scope)
    end
  end

  defp masked_body(path, test, scope) do
    fields = %{
      content_type: test.response_content_type,
      headers: test.response_headers || %{},
      # A test does not record whether its body was decompressed before it
      # was stored; its content-encoding header, which creation drops for a
      # decompressed body, says how the bytes are stored.
      decompressed: false
    }

    # Through BodyStorage, which refuses a path outside the storage root.
    with {:ok, stored} <- BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}),
         {:ok, content, _decompressed?} <- BodyEgress.decompress(stored, fields, scope) do
      {masked, _masked?} = BodyEgress.mask_text(content, fields, scope)
      {:ok, {:binary, masked}}
    else
      {:error, reason} -> {:error, {:masking_failed, reason}}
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

  @served_types ~w(application/json application/pdf application/octet-stream text/plain
                   text/csv image/png image/jpeg image/gif image/webp)

  # The content type put on the wire: the stored one when its media type is
  # one of @served_types or a `+json` type, application/octet-stream
  # otherwise, so the URL can never be loaded as a script or rendered as a
  # page on the admin origin.
  defp served_content_type(content_type) do
    media_type =
      content_type
      |> String.split(";", parts: 2)
      |> hd()
      |> String.trim()
      |> String.downcase()

    if media_type in @served_types or
         (String.starts_with?(media_type, "application/") and
            String.ends_with?(media_type, "+json")),
       do: content_type,
       else: "application/octet-stream"
  end

  # Files are stored as `mock_response_<ts>_<rand>.bin`; give the download an
  # extension that matches the content type so it opens sensibly.
  defp download_filename(path, content_type) do
    Path.rootname(Path.basename(path)) <> BodyStorage.content_type_to_extension(content_type)
  end
end
