defmodule AlterneraProxy.ReservedUpstreamTestPlugin do
  @moduledoc """
  A plugin that claims `.sdktest.internal` (`Plugin.Provisional.Upstream`) for
  the tests of reserved upstream names. It is no step plugin: it answers only
  what `ReservedUpstreams` asks (`__plugin__/0` for its id). A name it serves
  is `<member>.sdktest.internal`; the test says where each member listens with
  `serve/2`, and `dial/2` answers loopback for exactly that port.
  """

  @behaviour AlterneraProxy.Plugin.Provisional.Upstream

  @key {__MODULE__, :members}

  def __plugin__, do: %{id: "sdk_test_upstream"}

  @impl true
  def upstream_suffix, do: ".sdktest.internal"

  @impl true
  def dial(host, port) do
    case Map.get(members(), host) do
      ^port -> {:ok, [{127, 0, 0, 1}]}
      :raise -> raise "the member broke"
      _other -> {:error, :not_listening}
    end
  end

  @impl true
  def tls(_host), do: {:error, :no_certificate}

  @doc "Says `host` listens on loopback `port` (`:raise` makes `dial/2` raise)."
  def serve(host, port), do: :persistent_term.put(@key, Map.put(members(), host, port))

  @doc "Forgets every member."
  def reset, do: :persistent_term.erase(@key)

  defp members, do: :persistent_term.get(@key, %{})
end
