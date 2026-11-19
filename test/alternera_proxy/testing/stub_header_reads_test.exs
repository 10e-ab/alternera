defmodule AlterneraProxy.Testing.StubHeaderReadsTest do
  @moduledoc """
  Which response headers of a stub's answer the pipeline reads
  (`Testing.StubHeaderReads`), the headers a structure-only staleness
  comparison watches.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.StubHeaderReads

  defp request(id, settings \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "request",
      "settings" => Map.merge(%{"url" => "http://erp.example/"}, settings)
    }

  defp step(id, settings), do: %{"id" => id, "plugin" => "set_header", "settings" => settings}

  test "a template naming a header of the step's output" do
    pipeline = %{
      implementation: [
        request("fetch"),
        step("tag", %{"value" => "${steps.fetch.headers.ETag} and ${steps.other.headers.x-a}"})
      ]
    }

    assert %{headers: ["etag"], sources: [%{header: "etag", step_id: "tag", form: :template}]} =
             StubHeaderReads.reads(pipeline, :call, "fetch")
  end

  test "a location and a step condition with a key" do
    pipeline = %{
      implementation: [
        request("fetch"),
        step("copy", %{
          "from" => %{"in" => "steps", "id" => "fetch", "output" => "headers", "key" => "x-total"}
        }),
        %{
          "type" => "choice",
          "branches" => [
            %{
              "when" => [
                %{"type" => "step", "id" => "fetch", "output" => "headers", "key" => "x-more"}
              ],
              "steps" => [step("more", %{})]
            }
          ]
        }
      ]
    }

    assert %{headers: ["x-more", "x-total"]} = StubHeaderReads.reads(pipeline, :call, "fetch")
  end

  test "the step's own To rows of its headers" do
    pipeline = %{
      implementation: [
        request("fetch", %{
          "targets" => [
            %{
              "output" => "headers",
              "key" => "Location",
              "to" => %{"in" => "vars", "name" => "loc"}
            },
            %{"output" => "body", "to" => %{"in" => "vars", "name" => "order"}}
          ]
        })
      ]
    }

    assert %{headers: ["location"], sources: [%{form: :target, step_id: "fetch"}]} =
             StubHeaderReads.reads(pipeline, :call, "fetch")
  end

  test "On error reading the failed response's headers" do
    pipeline = %{
      implementation: [request("fetch")],
      on_error: [step("why", %{"value" => "${error.response.headers.x-reason}"})]
    }

    assert %{headers: ["x-reason"], sources: [%{form: :error}]} =
             StubHeaderReads.reads(pipeline, :call, "fetch")
  end

  test "a Lua script reading the step's headers is a read without a name" do
    pipeline = %{
      implementation: [
        request("fetch"),
        %{
          "id" => "lua",
          "plugin" => "script",
          "settings" => %{"source" => "local h = steps.fetch.headers\nreturn {body = h['etag']}"}
        }
      ]
    }

    assert %{headers: [], lua_unknown?: true} = StubHeaderReads.reads(pipeline, :call, "fetch")
  end

  test "another step's reads are not this step's" do
    pipeline = %{
      implementation: [request("fetch"), step("tag", %{"v" => "${steps.other.headers.etag}"})]
    }

    assert StubHeaderReads.reads(pipeline, :call, "fetch") == StubHeaderReads.none()
  end

  test "the upstream's answer: response header locations and conditions, not writes" do
    pipeline = %{
      after: [
        step("copy", %{
          "from" => %{"in" => "response_headers", "name" => "X-Version"},
          "to" => %{"in" => "response_headers", "name" => "x-written"}
        }),
        %{
          "type" => "choice",
          "branches" => [
            %{
              "when" => [%{"type" => "response_header", "name" => "etag", "operator" => "exists"}],
              "steps" => []
            }
          ]
        }
      ]
    }

    assert %{headers: ["etag", "x-version"], lua_unknown?: false} =
             StubHeaderReads.reads(pipeline, :upstream, nil)
  end

  test "the upstream's answer: a script reading res.headers" do
    pipeline = %{
      after: [
        %{
          "id" => "lua",
          "plugin" => "script",
          "settings" => %{"source" => "local h = res.headers\nreturn nil"}
        }
      ]
    }

    assert %{headers: [], lua_unknown?: true} = StubHeaderReads.reads(pipeline, :upstream, nil)
  end
end
