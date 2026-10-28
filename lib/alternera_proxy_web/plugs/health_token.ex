defmodule AlterneraProxyWeb.Plugs.HealthToken do
  @moduledoc """
  Authenticates `/health` calls via a shared bearer token.

  The expected token is read from `Application.get_env(:alternera_proxy,
  :health_check_token)`. When unset or blank, every request is rejected so
  the endpoint never falls back to open access by accident.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    expected = Application.get_env(:alternera_proxy, :health_check_token)

    if valid_bearer?(conn, expected) do
      conn
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(401, ~s|{"status":"unauthorized"}|)
      |> halt()
    end
  end

  defp valid_bearer?(_conn, nil), do: false
  defp valid_bearer?(_conn, ""), do: false

  defp valid_bearer?(conn, expected) when is_binary(expected) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> presented] -> Plug.Crypto.secure_compare(presented, expected)
      _ -> false
    end
  end
end
