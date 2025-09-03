defmodule ReactiveProxyWeb.PageController do
  use ReactiveProxyWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
