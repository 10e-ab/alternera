defmodule AlterneraProxyWeb.SessionCookieTest do
  @moduledoc """
  The session cookie carries the user's session token. It was signed but not
  encrypted, so the token could be read out of it and presented as a bearer
  token; it had no lifetime of its own and no `secure` flag. It is encrypted
  now, lives as long as the token in it (14 days), and is `secure` in
  production (`config/prod.exs`, compile-time).
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  test "a signed-in session's cookie does not show its token" do
    user = create_user(%{password: "password123", password_confirmation: "password123"})

    conn =
      build_conn()
      |> post("/auth/user/password/sign_in", %{
        "user" => %{"email" => to_string(user.email), "password" => "password123"}
      })

    cookie = conn.resp_cookies["_alternera_proxy_key"]
    assert cookie, "expected a session cookie"

    # A JWT's header is base64url of `{"alg":...`, which starts `eyJ`; a
    # signed-only cookie carries it base64-encoded once more.
    decoded =
      cookie.value
      |> String.split(".")
      |> Enum.map_join(&(Base.url_decode64(&1, padding: false) |> elem_or_empty()))

    refute decoded =~ "eyJ"
    refute decoded =~ "user_token"
    assert cookie.max_age == 14 * 24 * 60 * 60
  end

  test "the cookie's name is read at runtime, so each dev instance can have its own" do
    # Unset outside dev; config/dev.exs names it after a PORT other than 4000.
    assert AlterneraProxyWeb.Endpoint.session_options()[:key] == "_alternera_proxy_key"
  end

  defp elem_or_empty({:ok, bin}), do: bin
  defp elem_or_empty(:error), do: ""
end
