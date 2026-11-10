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

  @doc """
  The filter's state for compiled `opts`. A body held whole (`held?`, the
  context's `body_held?`) is scanned with no cap on an element and skips as
  `Mapper.run/2` would on the whole body: `not_json` for a body that is no
  JSON or breaks off, `each_not_an_array` for JSON that is no array.
  """
  @spec new(map(), boolean()) :: map()
  def new(opts, held? \\ false)

  def new(%{each: []} = opts, held?) do
    scan = if held?, do: ArrayStream.new(max_element_bytes: :infinity), else: ArrayStream.new()
    %{opts: opts, mode: :scan, scan: scan, items: 0, opened?: false, held?: held?}
  end

  def new(opts, _held?), do: %{opts: opts, mode: :whole, body: []}

  @impl true
  def chunk(bytes, %{mode: :whole} = state), do: {:ok, [], %{state | body: [state.body, bytes]}}

  def chunk(bytes, %{mode: :pass} = state), do: {:ok, bytes, state}

  # A held body that is no array is gathered, to tell JSON from not at
  # the finish; one that broke off is skipped whole there.
  def chunk(bytes, %{mode: :held_rest} = state),
    do: {:ok, [], %{state | body: [state.body, bytes]}}

  def chunk(_bytes, %{mode: :held_broken} = state), do: {:ok, [], state}

  def chunk(bytes, %{mode: :scan} = state) do
    case ArrayStream.feed(state.scan, bytes) do
      {:ok, elements, scan} ->
        opening = if not state.opened? and ArrayStream.opened?(scan), do: "[", else: []
        mapped(elements, %{state | scan: scan, opened?: ArrayStream.opened?(scan)}, [opening])

      {:not_array, seen} when state.held? ->
        {:ok, [], Map.merge(state, %{mode: :held_rest, body: [seen]})}

      {:not_array, seen} ->
        {:ok, seen, Map.merge(state, %{mode: :pass, skipped: :each_not_an_array})}

      {:error, reason} ->
        malformed(reason, state)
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

  def finish(%{mode: :held_rest, body: body}) do
    case JsonPath.decode(IO.iodata_to_binary(body)) do
      {:ok, _json} -> {:skip, [], :each_not_an_array}
      {:error, _reason} -> {:skip, [], :not_json}
    end
  end

  def finish(%{mode: :held_broken}), do: {:skip, [], :not_json}

  def finish(state) do
    case ArrayStream.finish(state.scan) do
      :ok -> {:ok, "]", %{items: state.items}}
      :not_array -> {:skip, ArrayStream.pending(state.scan), :not_json}
      {:error, _reason} when state.held? -> {:skip, [], :not_json}
      {:error, reason} -> malformed(reason, state)
    end
  end

  # Bytes the step cannot read once elements went out are the body's
  # failure, not the step's (`Pipelines.Runner.stream_body_failure?/1`).
  # A held body is not out yet: it skips at the finish, as a whole body
  # that is no JSON does.
  defp malformed(_reason, %{held?: true} = state), do: {:ok, [], %{state | mode: :held_broken}}

  defp malformed(reason, _state),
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
        malformed(:element_not_json, state)
    end
  end
end
