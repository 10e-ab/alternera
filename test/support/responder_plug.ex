defmodule AlterneraProxy.ResponderPlug do
  @moduledoc """
  A plug that answers every request with the function it is given:
  `Bandit.start_link(plug: {AlterneraProxy.ResponderPlug, fn conn -> … end})`.
  """
  @behaviour Plug

  @impl Plug
  def init(respond) when is_function(respond, 1), do: respond

  @impl Plug
  def call(conn, respond), do: respond.(conn)
end
