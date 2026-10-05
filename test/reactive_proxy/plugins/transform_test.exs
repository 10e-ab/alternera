defmodule ReactiveProxy.Plugins.TransformTest do
  @moduledoc """
  The Request Transform and Response Transform plugins: one side's
  transformations each, validated on write with the side named in the
  message, the same effect as `Transform.Head` / `Transform.Body`, and a
  phase asked for only when the list has work for it.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins.{RequestTransform, ResponseTransform}
  alias ReactiveProxy.Plugins.Transform.Head

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "transform",
    step: 0,
    phase: :request
  }

  @header %{"type" => "headers", "add" => %{"X-Env" => "staging"}}
  @response_header %{"type" => "headers", "remove" => ["Server"]}
  @request_body %{"type" => "body", "action" => "append", "value" => "!"}
  @response_body %{"type" => "body", "action" => "replace", "value" => "new"}

  defp settings(list), do: %{"transformations" => list}

  describe "init/1" do
    test "accepts the stored list form; a missing list is empty" do
      assert {:ok, %{transformations: [@header, @request_body]}} =
               RequestTransform.init(settings([@header, @request_body]))

      assert {:ok, %{transformations: []}} = ResponseTransform.init(%{})
    end

    test "refuses a transformation without a type, naming the side" do
      assert {:error, [message]} = RequestTransform.init(settings([%{"add" => %{}}]))
      assert message =~ "Invalid request transformation"
      assert message =~ "type"
    end

    test "refuses a body transformation that would always be skipped" do
      bad = %{"type" => "body", "action" => "regex_replace", "pattern" => "("}
      assert {:error, [message]} = ResponseTransform.init(settings([bad]))
      assert message =~ "Invalid response transformation"
    end

    test "refuses a list that is not a list, an unknown setting and the old two-sided form" do
      assert {:error, [_]} = RequestTransform.init(%{"transformations" => "nope"})
      assert {:error, [message]} = RequestTransform.init(%{"request" => [@header]})
      assert message =~ "request"
    end
  end

  describe "head phases" do
    test "Request Transform does what Transform.Head does, header case kept" do
      request = %{method: "GET", host: "api.example.com", headers: %{"Accept" => "*/*"}}
      {:ok, opts} = RequestTransform.init(settings([@header]))

      expected =
        Head.apply_request_transformations(request, [%{request_transformations: [@header]}])

      assert {:cont, ^expected, %{summary: summary}} =
               RequestTransform.request(request, opts, @context)

      assert expected.headers["X-Env"] == "staging"
      assert summary.transformations == [@header]
    end

    test "Response Transform does what Transform.Head does" do
      response = %{status: 200, headers: %{"Server" => "nginx", "Content-Type" => "text/plain"}}
      {:ok, opts} = ResponseTransform.init(settings([@response_header]))

      expected =
        Head.apply_response_transformations(response, [
          %{response_transformations: [@response_header]}
        ])

      assert {:cont, ^expected, _} =
               ResponseTransform.response(response, opts, %{@context | phase: :response})

      refute Map.has_key?(expected.headers, "Server")
    end

    test "each plugin exports only its own side's phases" do
      refute function_exported?(RequestTransform, :response, 3)
      refute function_exported?(RequestTransform, :response_body, 3)
      refute function_exported?(ResponseTransform, :request, 3)
      refute function_exported?(ResponseTransform, :request_body, 3)
    end
  end

  describe "requirements/1" do
    test "Request Transform asks for the body only with a body transformation" do
      {:ok, head} = RequestTransform.init(settings([@header]))
      {:ok, body} = RequestTransform.init(settings([@header, @request_body]))

      assert RequestTransform.requirements(head) == []
      assert RequestTransform.requirements(body) == [:request_body]
    end

    test "Response Transform asks for the head and the body only when it has work for them" do
      {:ok, none} = ResponseTransform.init(settings([]))
      {:ok, head} = ResponseTransform.init(settings([@response_header]))
      {:ok, body} = ResponseTransform.init(settings([@response_body]))
      {:ok, both} = ResponseTransform.init(settings([@response_header, @response_body]))

      assert ResponseTransform.requirements(none) == []
      assert ResponseTransform.requirements(head) == [:response]
      assert ResponseTransform.requirements(body) == [:response_body]
      assert ResponseTransform.requirements(both) == [:response, :response_body]
    end
  end

  describe "body phases" do
    test "apply Transform.Body" do
      {:ok, request_opts} = RequestTransform.init(settings([@request_body]))
      {:ok, response_opts} = ResponseTransform.init(settings([@response_body]))

      assert {:ok, "hello!", %{}} =
               RequestTransform.request_body("hello", request_opts, %{
                 @context
                 | phase: :request_body
               })

      assert {:ok, "new", %{}} =
               ResponseTransform.response_body("old", response_opts, %{
                 @context
                 | phase: :response_body
               })
    end

    test "a transformation the body cannot take is reported, the body kept" do
      json_set = %{"type" => "body", "action" => "json_set", "field" => "a", "value" => "1"}
      {:ok, opts} = RequestTransform.init(settings([json_set]))

      assert {:ok, "not json", %{skipped: [_ | _]}} =
               RequestTransform.request_body("not json", opts, %{@context | phase: :request_body})
    end
  end

  test "describe/1 counts the transformations" do
    assert RequestTransform.describe(settings([@header])) == "1 request transformation"

    assert ResponseTransform.describe(settings([@response_header, @response_body])) ==
             "2 response transformations"

    assert RequestTransform.describe(%{}) == "No transformations"
  end
end
