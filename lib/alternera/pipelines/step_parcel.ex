defmodule Alternera.Pipelines.StepParcel do
  @moduledoc """
  What a step's own task is sent, and what it sends back, with each part in
  it once.

  A message between processes loses sharing: a term the sender holds in
  three places arrives as three copies. A step's arguments hold the request
  as the message, in the view and as `exchange_request`, and the variables
  on the request and in the view; its result holds the message it was given
  and, when it wrote through its inputs (`Plugin.Inputs`), the whole view
  before each write.

  `pack/1` puts a marker where a part repeats, `unpack/1` puts the part
  back, and `pack_result/2` and `unpack_result/2` do the same for the
  result, whose views become the parts each write changed. Both ways are exact:
  what comes out is equal to what went in, so neither the step nor the
  runner can tell. A part is left out only when it is equal to the one it
  is taken from, and terms that are the same in memory, the usual case,
  compare at once.
  """

  @again :"$alternera_step_parcel_again"

  @type args :: [term()]

  @doc "The arguments with each repeated part sent once; `unpack/1` in the task."
  @spec pack(args()) :: args()
  def pack([message, opts, %{} = context]) do
    request = Map.get(context, :exchange_request)
    context = pack_view(context, message, request)

    if is_map(request) and message === request,
      do: [@again, opts, context],
      else: [message, opts, context]
  end

  def pack(args), do: args

  @doc "The arguments `pack/1` was given."
  @spec unpack(args()) :: args()
  def unpack([message, opts, %{} = context]) do
    request = Map.get(context, :exchange_request)
    message = if message === @again, do: request, else: message
    [message, opts, unpack_view(context, message, request)]
  end

  def unpack(args), do: args

  defp pack_view(%{view: %{} = view} = context, message, request) do
    view =
      view
      |> leave_out(:vars, request_vars(request))
      |> leave_out(:request, request)
      |> leave_out(:response, message)

    %{context | view: view}
  end

  defp pack_view(context, _message, _request), do: context

  defp unpack_view(%{view: %{} = view} = context, message, request) do
    view =
      view
      |> put_back(:vars, request_vars(request))
      |> put_back(:request, request)
      |> put_back(:response, message)

    %{context | view: view}
  end

  defp unpack_view(context, _message, _request), do: context

  defp request_vars(%{pipeline_vars: vars}), do: vars
  defp request_vars(_request), do: nil

  defp leave_out(view, key, part) when is_map(part) do
    case view do
      %{^key => ^part} -> %{view | key => @again}
      _other -> view
    end
  end

  defp leave_out(view, _key, _part), do: view

  defp put_back(view, key, part) do
    case view do
      %{^key => @again} -> %{view | key => part}
      _other -> view
    end
  end

  @doc """
  A step's result without what `args`, the arguments it was given, already
  hold: the message handed back as it came, and the views of a scratch as
  the parts each write changed. `unpack_result/2` in the process that holds the
  same arguments.
  """
  @spec pack_result(term(), args()) :: term()
  def pack_result(result, [message | _] = args) when is_tuple(result) do
    map_result(result, fn
      ^message when is_map(message) -> @again
      %{scratch: {%{} = view, log}} = extras -> %{extras | scratch: pack_scratch(view, log, args)}
      other -> other
    end)
  end

  def pack_result(result, _args), do: result

  @doc "The result `pack_result/2` was given."
  @spec unpack_result(term(), args()) :: term()
  def unpack_result(result, [message | _] = args) when is_tuple(result) do
    map_result(result, fn
      @again -> message
      %{scratch: {@again, packed}} = extras -> %{extras | scratch: unpack_scratch(packed, args)}
      other -> other
    end)
  end

  def unpack_result(result, _args), do: result

  defp map_result(result, fun),
    do: result |> Tuple.to_list() |> Enum.map(fun) |> List.to_tuple()

  # The views in order, the one before each write and the one after the
  # last, each as its difference from the one before it. The first is
  # compared with the view the step was given.
  defp pack_scratch(view, log, args) do
    {log, last} =
      Enum.map_reduce(log, given_view(args), fn {location, value, before}, previous ->
        {{location, value, difference(previous, before)}, before}
      end)

    {@again, {difference(last, view), log}}
  end

  defp unpack_scratch({view, log}, args) do
    {log, last} =
      Enum.map_reduce(log, given_view(args), fn {location, value, before}, previous ->
        before = changed(previous, before)
        {{location, value, before}, before}
      end)

    {changed(last, view), log}
  end

  defp given_view([_message, _opts, %{view: %{} = view}]), do: view
  defp given_view(_args), do: %{}

  # `{put, dropped}`: the parts of `new` (the request, the variables, a body)
  # that `old` has not or has otherwise, whole, and the ones `new` lost. A
  # part is not compared key by key: a step with many writes would compare
  # every variable once per write, which costs more than sending them.
  defp difference(old, new) do
    put = :maps.filter(fn key, value -> not match?(%{^key => ^value}, old) end, new)
    {put, for(key <- Map.keys(old), not is_map_key(new, key), do: key)}
  end

  defp changed(old, {put, dropped}), do: old |> Map.drop(dropped) |> Map.merge(put)
end
