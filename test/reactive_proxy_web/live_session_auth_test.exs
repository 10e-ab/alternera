defmodule ReactiveProxyWeb.LiveSessionAuthTest do
  @moduledoc """
  Pins `ReactiveProxyWeb.LiveSessionAuth` in place of AshAuthentication's own
  live-session hook. `opts/1` finds that hook in the list
  `AshAuthentication.Phoenix.LiveSession.opts/1` builds; if a dependency
  upgrade changes the list, the swap stops applying and the router silently
  falls back to the stock hook, which checks the token on the dead render
  too. That is safe, so nothing else would fail but the query count
  (`PageMountQueryCountTest`); this says what broke.
  """

  use ExUnit.Case, async: true

  alias AshAuthentication.Phoenix.LiveSession
  alias ReactiveProxyWeb.LiveSessionAuth

  test "the authenticated live session runs LiveSessionAuth, not the stock hook" do
    %{phoenix_live_view: {_view, _action, _opts, %{extra: %{on_mount: hooks}}}} =
      Phoenix.Router.route_info(ReactiveProxyWeb.Router, "GET", "/monitor", "localhost")

    ids = Enum.map(hooks, & &1.id)

    assert {LiveSessionAuth, :default} in ids
    refute Enum.any?(ids, &match?({LiveSession, _}, &1))
  end

  test "opts/1 keeps AshAuthentication's session and swaps only the hook" do
    opts = LiveSessionAuth.opts(on_mount: [{ReactiveProxyWeb.StaticVersion, :default}])

    assert opts[:on_mount] == [LiveSessionAuth, {ReactiveProxyWeb.StaticVersion, :default}]
    assert {LiveSession, :generate_session, _args} = opts[:session]
  end
end
