defmodule AlterneraProxy.Plugins.Map.Filter do
  @moduledoc """
  A Map step's body filter (`AlterneraProxy.Plugin.BodyFilter`).

  With `each` over the root array (`:scan`), `JsonArrayStream` hands over
  each element's text as it completes, mapped as `Mapper.element/2` maps
  it. A body that is not an array is told apart before anything is sent and
  goes on as it came: the step skips. One that breaks off after elements
  went out fails the step (`malformed_body`).

  Any other setting (`:whole`) gathers the body and maps it at the finish
  (`Mapper.run/2`); such a step always holds (`Plugins.Map.stream_hold/1`).
  """

  @behaviour AlterneraProxy.Plugin.BodyFilter

  alias AlterneraProxy.Plugin.JsonArrayStream, as: ArrayStream
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugins.Map.Mapper

  @doc "The filter's state for compiled `opts`."
  @spec new(map()) :: map()
  def new(%{each: []} = opts),
    do: %{opts: opts, mode: :scan, scan: ArrayStream.new(), items: 0, opened?: false}

  def new(opts), do: %{opts: opts, mode: :whole, body: []}

  @impl true
  def chunk(bytes, %{mode: :whole} = state), do: {:ok, [], %{state | body: [state.body, bytes]}}

  def chunk(bytes, %{mode: :pass} = state), do: {:ok, bytes, state}

  def chunk(bytes, %{mode: :scan} = state) do
    case ArrayStream.feed(state.scan, bytes) do
      {:ok, elements, scan} ->
        opening = if not state.opened? and ArrayStream.opened?(scan), do: "[", else: []
        mapped(elements, %{state | scan: scan, opened?: ArrayStream.opened?(scan)}, [opening])

      {:not_array, seen} ->
        {:ok, seen, Map.merge(state, %{mode: :pass, skipped: :each_not_an_array})}

      {:error, reason} ->
        malformed(reason)
    end
  end

  @impl true
  def finish(%{mode: :whole, body: body, opts: opts}) do
    body = IO.iodata_to_binary(body)

    case Mapper.run(body, opts) do
      {:ok, mapped, summary} -> {:ok, mapped, summary}
      {:skip, reason} -> {:skip, body, reason}
    end
  end

  def finish(%{mode: :pass} = state), do: {:skip, [], state.skipped}

  def finish(state) do
    case ArrayStream.finish(state.scan) do
      :ok -> {:ok, "]", %{items: state.items}}
      :not_array -> {:skip, ArrayStream.pending(state.scan), :not_json}
      {:error, reason} -> malformed(reason)
    end
  end

  # Bytes the step cannot read once elements went out are the body's
  # failure, not the step's (`Pipelines.Runner.stream_body_failure?/1`).
  defp malformed(reason),
    do: {:error, :malformed_body, "the body stopped being a JSON array (#{reason})"}

  defp mapped([], state, out), do: {:ok, out, state}

  defp mapped([text | rest], state, out) do
    case JsonPath.decode(text) do
      {:ok, json} ->
        separator = if state.items > 0, do: ",", else: []

        mapped(rest, %{state | items: state.items + 1}, [
          out,
          separator,
          Mapper.element(json, state.opts)
        ])

      {:error, _reason} ->
        malformed(:element_not_json)
    end
  end
end
