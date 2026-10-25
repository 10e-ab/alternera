defmodule ReactiveProxyWeb.SessionCookieNameTest do
  @moduledoc """
  The session cookie's name is read at runtime
  (`ReactiveProxyWeb.Endpoint.session_options/0`), so a dev instance on
  another port names its own (`config/dev.exs`) without a rebuild, and two
  instances on localhost stop signing each other out.
  """

  # async: false — sets :session_cookie_key in the application env.
  use ReactiveProxyWeb.ConnCase, async: false

  import ReactiveProxy.TestHelpers

  setup do
    previous = Application.fetch_env(:reactive_proxy, :session_cookie_key)
    Application.put_env(:reactive_proxy, :session_cookie_key, "_reactive_proxy_key_4013")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:reactive_proxy, :session_cookie_key, value)
        :error -> Application.delete_env(:reactive_proxy, :session_cookie_key)
      end
    end)
  end

  test "a configured name is the cookie a sign-in sets" do
    user = create_user(%{password: "password123", password_confirmation: "password123"})

    conn =
      post(build_conn(), "/auth/user/password/sign_in", %{
        "user" => %{"email" => to_string(user.email), "password" => "password123"}
      })

    assert conn.resp_cookies["_reactive_proxy_key_4013"]
    refute conn.resp_cookies["_reactive_proxy_key"]
  end
end
