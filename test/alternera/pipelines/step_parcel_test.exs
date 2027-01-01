defmodule Alternera.Pipelines.StepParcelTest do
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.StepParcel
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Signature

  defp request(vars \\ %{"token" => "abc", "count" => 3}) do
    %{
      id: "exchange",
      method: "GET",
      path: "/orders",
      headers: Map.new(1..10, &{"x-header-#{&1}", "value-#{&1}"}),
      pipeline_vars: vars
    }
  end

  defp args(message, request, view) do
    view = Map.merge(Location.empty_view(), view)
    [message, %{"url" => "u"}, %{exchange_request: request, view: view, owner: self()}]
  end

  defp request_args do
    request = request()
    args(request, request, %{request: request, vars: request.pipeline_vars})
  end

  defp response_args do
    response = %{status: 200, headers: [{"etag", "1"}]}
    args(response, request(), %{request: request(), response: response, vars: %{"a" => 1}})
  end

  # What a send of the term takes, each place a part is in counted.
  defp words(term), do: :erts_debug.flat_size(term)

  defp place("vars." <> name), do: parsed(%{"in" => "vars", "name" => name})

  defp place("request.headers." <> name),
    do: parsed(%{"in" => "request_headers", "name" => name})

  defp parsed(settings) do
    {:ok, place} = Location.parse(settings)
    place
  end

  # As a step that wrote through its inputs hands them back
  # (`Plugin.CallAdapter`).
  defp scratch(args, writes) do
    [_message, _opts, %{view: view}] = args
    places = for {at, _value} <- writes, do: place(at)
    inputs = Inputs.new(view, %Signature{writes: for(place <- places, do: %{location: place})})

    inputs =
      for {{_at, value}, place} <- Enum.zip(writes, places), reduce: inputs do
        inputs ->
          {:ok, inputs} = Inputs.with_write(inputs, place, value)
          inputs
      end

    {:adopt, view, log} = Inputs.scratch(inputs)
    {view, log}
  end

  describe "the arguments" do
    test "a request step gets the request and the variables in every place, sent once" do
      args = request_args()
      packed = StepParcel.pack(args)

      assert StepParcel.unpack(packed) === args
      assert words(packed) < words(args) - 2 * words(request())
    end

    test "a response step gets the request and the response in every place, sent once" do
      args = response_args()
      packed = StepParcel.pack(args)

      assert StepParcel.unpack(packed) === args
      assert words(packed) < words(args) - words(request())
    end

    test "parts that differ go as they are" do
      request = request()
      other = %{request | path: "/other"}
      args = args(other, request, %{request: other, vars: %{"only" => "here"}})

      assert StepParcel.pack(args) === args
      assert StepParcel.unpack(args) === args
    end

    test "a step without a view, an exchange or variables gets what it was given" do
      request = Map.delete(request(), :pipeline_vars)

      for args <- [
            [request, %{}, %{exchange_request: request}],
            [request, %{}, %{}],
            [nil, %{}, %{exchange_request: nil, view: %{}}],
            [{:inline, "body"}, %{}, %{exchange_request: request}],
            args(request, request, %{request: request, vars: %{}})
          ] do
        assert args |> StepParcel.pack() |> StepParcel.unpack() === args
      end
    end
  end

  describe "the result" do
    test "a message handed back as it came is not sent" do
      [message | _] = args = request_args()
      result = {:cont, message, %{summary: %{status: 200}}}
      packed = StepParcel.pack_result(result, args)

      assert StepParcel.unpack_result(packed, args) === result
      assert words(packed) < words(message)
    end

    test "a changed message, an answer and an error go as they are" do
      [message | _] = args = request_args()

      for result <- [
            {:cont, %{message | path: "/new"}},
            {:respond, %{status: 200, headers: [], body: "x"}},
            {:error, "type", "message"},
            :cont
          ] do
        assert StepParcel.pack_result(result, args) === result
        assert StepParcel.unpack_result(result, args) === result
      end
    end

    test "a scratch comes back with the view before each write, sent as the parts that changed" do
      args = request_args()

      writes =
        for(n <- 1..20, do: {"vars.row_#{n}", "value #{n}"}) ++
          [
            {"vars.token", "written again"},
            {"request.headers.x-new", "1"},
            {"request.headers.x-header-3", :remove}
          ]

      {view, log} = scratch(args, writes)
      result = {:cont, hd(args), %{scratch: {view, log}, summary: %{}}}
      packed = StepParcel.pack_result(result, args)

      assert StepParcel.unpack_result(packed, args) === result
      assert words(packed) * 2 < words(result)
    end

    test "a view that lost a key, gained one or holds a struct comes back whole" do
      [message, opts, context] = request_args()
      given = Map.put(context.view, :at, ~D[2027-01-01])
      args = [message, opts, %{context | view: given}]
      before = given |> Map.delete(:request_body) |> Map.put(:at, ~D[2027-01-02])
      view = before |> Map.put(:added, %{"k" => 1}) |> Map.put(:at, %{day: 3})
      result = {:cont, message, %{scratch: {view, [{:place, 1, before}]}}}

      assert result |> StepParcel.pack_result(args) |> StepParcel.unpack_result(args) === result
    end

    test "an empty log leaves the view the step was given" do
      args = request_args()
      result = {:cont, hd(args), %{scratch: {Enum.at(args, 2).view, []}}}

      assert result |> StepParcel.pack_result(args) |> StepParcel.unpack_result(args) === result
    end
  end
end
