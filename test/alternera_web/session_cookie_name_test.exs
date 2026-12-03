defmodule AlterneraWeb.SessionCookieNameTest do
  @moduledoc """
  The session cookie's name is read at runtime
  (`AlterneraWeb.Endpoint.session_options/0`), so a dev instance on
  another port names its own (`config/dev.exs`) without a rebuild, and two
  instances on localhost stop signing each other out.
  """

  # async: false — sets :session_cookie_key in the application env.
  use AlterneraWeb.ConnCase, async: false

  import Alternera.TestHelpers

  setup do
    previous = Application.fetch_env(:alternera, :session_cookie_key)
    Application.put_env(:alternera, :session_cookie_key, "_alternera_key_4013")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera, :session_cookie_key, value)
        :error -> Application.delete_env(:alternera, :session_cookie_key)
      end
    end)
  end

  test "a configured name is the cookie a sign-in sets" do
    user = create_user(%{password: "password123", password_confirmation: "password123"})

    conn =
      post(build_conn(), "/auth/user/password/sign_in", %{
        "user" => %{"email" => to_string(user.email), "password" => "password123"}
      })

    assert conn.resp_cookies["_alternera_key_4013"]
    refute conn.resp_cookies["_alternera_key"]
  end
end
