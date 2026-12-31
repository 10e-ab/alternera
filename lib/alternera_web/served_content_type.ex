defmodule AlterneraWeb.ServedContentType do
  @moduledoc """
  The content type a stored file is downloaded under.

  A stored type is what an uploader, a mail or a recorded server said. Sent
  as it is, `text/javascript` or `text/css` would make the download's URL
  loadable as a script or a stylesheet of the app's own origin, which
  neither `Content-Disposition: attachment` nor `nosniff` stops. So a
  download is sent under one of `@served_types` or a `+json` type, and
  under `application/octet-stream` otherwise. Every controller that serves
  a stored type goes through here.
  """

  @fallback "application/octet-stream"

  @served_types ~w(application/json application/pdf application/octet-stream text/plain
                   text/csv text/markdown image/png image/jpeg image/gif image/webp)

  @doc "`content_type` when it may be served, else `application/octet-stream`."
  @spec of(term()) :: String.t()
  def of(content_type) when is_binary(content_type) do
    if String.match?(content_type, ~r/[^\x20-\x7e]/), do: @fallback, else: served(content_type)
  end

  def of(_content_type), do: @fallback

  defp served(content_type) do
    media_type =
      content_type |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    if media_type in @served_types or
         (String.starts_with?(media_type, "application/") and
            String.ends_with?(media_type, "+json")),
       do: content_type,
       else: @fallback
  end
end
