defmodule AlterneraProxy.Conformance.EchoWsHandler do
  @moduledoc """
  `WebSock` echo handler behind `AlterneraProxy.Conformance.EchoWsUpstream`:
  every text or binary message is sent straight back with the same opcode.

  This is the peer the Autobahn `fuzzingclient` is really talking to when
  it tests our server role — the proxy relays bytes verbatim between them,
  so anything this handler or Bandit gets wrong shows up as a red case that
  is not the proxy's fault. One such case is known and waived
  (`Conformance.Waivers`, N9): Bandit closes with 1008 on a zero-byte
  non-final continuation frame, which Autobahn `6.1.2` sends on purpose.
  Every other case is green through this handler, which is what makes any
  new red here attributable to the relay.

  Ping/pong and close are handled by Bandit itself (`handle_control` is
  deliberately not implemented — the default responds to pings), and
  fragmented messages arrive here already reassembled.
  """

  @behaviour WebSock

  @impl WebSock
  def init(state), do: {:ok, state}

  @impl WebSock
  def handle_in({data, opcode: opcode}, state), do: {:push, {opcode, data}, state}

  @impl WebSock
  def handle_info(_message, state), do: {:ok, state}

  @impl WebSock
  def terminate(_reason, state), do: {:ok, state}
end
