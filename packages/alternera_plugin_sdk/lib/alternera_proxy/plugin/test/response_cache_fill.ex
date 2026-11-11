defmodule AlterneraProxy.Plugin.Test.ResponseCacheFill do
  @moduledoc """
  The test host's response-cache fill (`AlterneraProxy.Plugin.Test.Host`): a
  `Plugin.BodyObserver` that gathers the body and keeps the response in the
  calling process when it ends cleanly, and keeps nothing on an abort.
  """

  @behaviour AlterneraProxy.Plugin.BodyObserver

  alias AlterneraProxy.Plugin.Test.Host

  @impl true
  def open(head, state), do: {:ok, state |> Map.put(:headers, head.headers) |> Map.put(:body, [])}

  @impl true
  def chunk(bytes, state), do: {:ok, Map.update(state, :body, [bytes], &[&1, bytes])}

  @impl true
  def finish(trailers, state) do
    Host.put_response(state.key, %{
      status: state.status,
      headers: Map.get(state, :headers, []),
      body: state |> Map.get(:body, []) |> IO.iodata_to_binary(),
      trailers: trailers
    })

    :ok
  end

  @impl true
  def abort(_reason, _state), do: :ok
end
