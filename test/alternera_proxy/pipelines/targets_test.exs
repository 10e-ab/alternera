defmodule AlterneraProxy.Plugin.TargetsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Targets

  @outputs [
    %{name: "body", label: "Body", description: "", kind: :body, keyed?: false, default?: true},
    %{
      name: "status",
      label: "Status",
      description: "",
      kind: :status,
      keyed?: false,
      default?: false
    },
    %{
      name: "headers",
      label: "Headers",
      description: "",
      kind: :headers,
      keyed?: true,
      default?: false
    }
  ]

  defp var(name), do: %{"in" => "vars", "name" => name}
  defp row(output, to), do: %{"output" => output, "to" => to}
  defp row(output, key, to), do: %{"output" => output, "key" => key, "to" => to}

  defp parse(settings, direction \\ :response), do: Targets.parse(settings, @outputs, direction)

  describe "parse/3" do
    test "reads the rows in order" do
      assert {:ok,
              [
                %{output: "body", key: nil, kind: :body, to: %{in: :response_body, path: nil}},
                %{output: "status", kind: :status, to: %{in: :vars, name: "st"}},
                %{output: "headers", key: "etag", kind: :headers, to: %{in: :vars, name: "etag"}}
              ]} =
               parse(%{
                 "targets" => [
                   row("body", %{"in" => "response_body"}),
                   row("status", var("st")),
                   row("headers", "ETag", var("etag"))
                 ]
               })
    end

    test "a single target is one row of the default output" do
      assert {:ok, [%{output: "body", to: %{in: :vars, name: "r"}}]} =
               parse(%{"target" => var("r")})
    end

    test "neither: the default location when given, else no row" do
      body = %{in: :response_body, path: nil}

      assert {:ok, [%{output: "body", to: ^body}]} =
               Targets.parse(%{}, @outputs, :response, default: body)

      assert {:ok, []} = parse(%{})
    end

    test "both targets and target are refused" do
      assert {:error, message} = parse(%{"targets" => [], "target" => var("r")})
      assert message =~ "not both"
    end

    test "an unregistered output, and a key on an unkeyed output, name the row" do
      assert {:error, "To row 1 (size): no output \"size\" (one of body, status, headers)"} =
               parse(%{"targets" => [row("size", var("s"))]})

      assert {:error, "To row 2 (status · x): status takes no key"} =
               parse(%{"targets" => [row("body", var("b")), row("status", "x", var("s"))]})
    end

    test "kind fits location" do
      assert {:error, message} =
               parse(%{"targets" => [row("status", %{"in" => "response_body"})]})

      assert message =~ "a status goes to a variable or the response status"

      assert {:ok, _} = parse(%{"targets" => [row("status", %{"in" => "response_status"})]})

      assert {:ok, _} =
               parse(%{
                 "targets" => [
                   row("headers", "etag", %{"in" => "response_headers", "name" => "ETag"})
                 ]
               })

      assert {:error, message} =
               parse(%{"targets" => [row("headers", "etag", %{"in" => "response_headers"})]})

      assert message =~ "one header"

      assert {:error, message} =
               parse(%{"targets" => [row("headers", %{"in" => "response_headers"})]})

      assert message =~ "the headers as a whole go to a variable"
      assert {:ok, _} = parse(%{"targets" => [row("headers", var("all"))]})
    end

    test "the direction bounds every row" do
      assert {:error, message} =
               parse(%{"targets" => [row("body", %{"in" => "response_body"})]}, :request)

      assert message =~ "To row 1 (body)"
    end

    test "one write per body, per variable and per header" do
      assert {:error, message} =
               parse(%{
                 "targets" => [
                   row("body", %{"in" => "response_body"}),
                   row("body", %{"in" => "response_body", "path" => "a"})
                 ]
               })

      assert message =~ "To row 2 (body): writes where row 1 writes"

      assert {:ok, _} =
               parse(%{
                 "targets" => [
                   row("body", %{"in" => "response_body", "path" => "a"}),
                   row("status", var("s"))
                 ]
               })

      assert {:error, _} =
               parse(%{"targets" => [row("status", var("x")), row("headers", "etag", var("x"))]})

      assert {:error, _} =
               parse(%{
                 "targets" => [
                   row("headers", "etag", %{"in" => "response_headers", "name" => "ETag"}),
                   row("headers", "ETAG", %{"in" => "response_headers", "name" => "etag"})
                 ]
               })

      # One output may go to several places.
      assert {:ok, [_, _]} =
               parse(%{"targets" => [row("status", var("a")), row("status", var("b"))]})
    end

    test "paths inside one variable: a path clashes with the whole and with a path into it" do
      at = fn path -> %{"in" => "vars", "name" => "ctx", "path" => path} end

      assert {:ok, [_, _]} =
               parse(%{"targets" => [row("status", at.("a")), row("body", at.("b"))]})

      assert {:error, message} =
               parse(%{"targets" => [row("status", var("ctx")), row("body", at.("b"))]})

      assert message =~ "To row 2 (body): writes where row 1 writes"

      assert {:error, _} =
               parse(%{"targets" => [row("status", at.("a.b")), row("body", at.("a"))]})

      # A header goes to a whole variable only: its masking marks the variable.
      assert {:error,
              "To row 1 (headers · etag): a header goes to a whole variable, not to a path inside one"} =
               parse(%{"targets" => [row("headers", "etag", at.("etag"))]})
    end

    test "malformed rows" do
      assert {:error, "\"targets\" must be a list"} = parse(%{"targets" => %{}})
      assert {:error, "To row 1: a row must be an object"} = parse(%{"targets" => ["body"]})

      assert {:error, "To row 1 (body): a row needs a location (to)"} =
               parse(%{"targets" => [%{"output" => "body"}]})

      assert {:error, message} =
               parse(%{"targets" => [%{"output" => "body", "to" => var("b"), "as" => 1}]})

      assert message =~ "unknown key(s) as"
    end
  end

  describe "writes/2 and selected/2" do
    setup do
      {:ok, rows} =
        parse(%{
          "targets" => [
            row("status", var("st")),
            row("headers", "etag", var("etag")),
            row("headers", "x-missing", var("missing")),
            row("status", %{"in" => "response_status"}),
            row("body", %{"in" => "response_body"})
          ]
        })

      values = %{"status" => 304, "headers" => %{"etag" => "\"v1\""}, "body" => nil}
      %{rows: rows, values: values}
    end

    test "rows become writes in order; an absent key or a nil value writes nothing", %{
      rows: rows,
      values: values
    } do
      assert [
               {%{in: :vars, name: "st"}, 304},
               {%{in: :vars, name: "etag"}, "\"v1\""},
               {%{in: :response_status}, 304}
             ] = Targets.writes(rows, values)
    end

    test "selected is keyed by the variable, else by the output", %{rows: rows, values: values} do
      assert Targets.selected(rows, values) == %{
               "st" => 304,
               "etag" => "\"v1\"",
               "status" => 304
             }
    end
  end

  describe "row_error/1" do
    doctest Targets, only: [row_error: 1]

    test "reads back every refusal of a row parse/4 writes" do
      {:error, message} = parse(%{"targets" => [row("body", var("a")), row("body", var("a"))]})

      assert {1, "writes where row 1 writes" <> _} = Targets.row_error(message)
    end

    test "takes the row with or without its output and key, after any one prefix" do
      assert {0, "a row must be an object"} =
               Targets.row_error("To row 1: a row must be an object")

      assert {2, "status takes no key"} =
               Targets.row_error("To row 3 (status · x): status takes no key")

      assert {1, "x"} = Targets.row_error("Store: To row 2 (body): x")
      assert {0, "x"} = Targets.row_error("For each: To row 1: x")
      assert {0, "x"} = Targets.row_error("Call: To row 1: x")
      assert {0, "spans\nlines"} = Targets.row_error("Script: To row 1: spans\nlines")
    end

    test "is nil for a message about no row" do
      assert Targets.row_error("Store: this step takes one To row") == nil
      assert Targets.row_error("Request: targets: the response body goes to one place") == nil
      assert Targets.row_error("a: b: To row 1: two prefixes") == nil
      assert Targets.row_error("To row 0: rows count from 1") == nil
      assert Targets.row_error("To row 1 no colon") == nil
      assert Targets.row_error(nil) == nil
    end
  end
end
