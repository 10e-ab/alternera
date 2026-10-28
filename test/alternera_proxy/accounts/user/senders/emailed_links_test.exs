defmodule AlterneraProxy.Accounts.User.Senders.EmailedLinksTest do
  @moduledoc """
  The confirmation and password-reset senders build their link with
  `AlterneraProxy.EndpointConfig.url/1`, not `url(~p"...")`, so the core does
  not reference the web layer. `~p` verified the path against the router at
  compile time; this test is that check now: each path a sender links to is
  a route the router serves, and the link is the endpoint's URL plus it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.EndpointConfig

  @token "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.c2lnbmF0dXJl"

  for segment <- ["confirm_change", "confirm_new_user", "password-reset"] do
    test "/#{segment}/:token is a route and the link is the endpoint URL plus it" do
      url = EndpointConfig.url([unquote(segment), @token])
      path = "/" <> unquote(segment) <> "/" <> @token

      assert url == EndpointConfig.url() <> path

      assert %{route: "/" <> unquote(segment) <> "/:token"} =
               Phoenix.Router.route_info(AlterneraProxyWeb.Router, "GET", path, "localhost")
    end
  end

  test "a segment is encoded as an interpolated ~p segment is" do
    assert EndpointConfig.url(["confirm_change", "a b/c"]) ==
             EndpointConfig.url() <> "/confirm_change/a%20b%2Fc"
  end
end
