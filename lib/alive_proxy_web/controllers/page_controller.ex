defmodule AliveProxyWeb.PageController do
  use AliveProxyWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
