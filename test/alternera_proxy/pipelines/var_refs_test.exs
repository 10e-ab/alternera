defmodule AlterneraProxy.Pipelines.VarRefsTest do
  @moduledoc """
  `VarRefs`: the exchange variables a pipeline's stored steps read
  (`vars.x` and `vars["x"]` in a script, `${var.x}` in a template) and
  write (a `target` or To row `to` in `vars`), anywhere in the tree.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.VarRefs

  defp script(id, source, extra \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  test "a script's vars.x and vars[\"x\"] are reads; a template's ${var.x} too" do
    sections = %{
      "before" => [script("a", ~s|local h = vars.health\nreturn vars["request-id"] .. vars.ts|)],
      "after" => [
        %{
          "id" => "r",
          "plugin" => "respond",
          "settings" => %{"body" => "${var.order.id} ${path}", "status" => 200}
        }
      ]
    }

    assert VarRefs.reads(sections) == ["health", "order", "request-id", "ts"]
  end

  test "reads inside a Try, its catches and On error count" do
    sections = %{
      "implementation" => [
        %{
          "id" => "t",
          "type" => "try",
          "steps" => [script("in-try", "return vars.a")],
          "catches" => [%{"steps" => [script("in-catch", "return vars.b")]}]
        }
      ],
      "on_error" => [script("oe", "return vars.c")]
    }

    assert VarRefs.reads(sections) == ["a", "b", "c"]
  end

  test "a target or a To row in vars is a write; other locations are not" do
    sections = %{
      "before" => [
        script("a", "return 1", %{"target" => %{"in" => "vars", "name" => "one"}}),
        script("b", "outputs.x = 1", %{
          "targets" => [
            %{"output" => "outputs", "key" => "x", "to" => %{"in" => "vars", "name" => "two"}},
            %{"output" => "outputs", "key" => "s", "to" => %{"in" => "response_status"}}
          ]
        }),
        script("c", "return 1", %{"target" => %{"in" => "request_headers", "name" => "x-h"}})
      ]
    }

    assert VarRefs.writes(sections) == ["one", "two"]
  end

  test "nothing read, nothing written" do
    assert VarRefs.reads(%{"before" => []}) == []
    assert VarRefs.writes(nil) == []
  end

  describe "reads/1, spec 063 S3" do
    test "a vars location a step reads and a var condition are reads; a write is not" do
      sections = %{
        "before" => [
          %{
            "id" => "t",
            "plugin" => "transform",
            "settings" => %{
              "source" => %{"in" => "vars", "name" => "from_var"},
              "target" => %{"in" => "vars", "name" => "written"}
            }
          },
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{
                "when" => [%{"type" => "var", "name" => "cond_var", "operator" => "exists"}],
                "steps" => []
              }
            ]
          }
        ]
      }

      assert VarRefs.reads(sections) == ["cond_var", "from_var"]
      assert VarRefs.writes(sections) == ["written"]
    end

    test "a Lua comment names no read; a string holding -- is no comment" do
      source = ~S"""
      -- vars.commented is never read
      --[[ vars.block too ]]
      --[==[ vars.levelled ]] still a comment ]==]
      local quoted = "say \"--\" " .. vars.after_escape
      local s = "a -- b" .. vars.real
      local long = [[ -- not a comment ]] .. vars.after_long
      local level = [==[ ]] -- ]==] .. vars.after_level
      return s .. vars["indexed"]
      """

      assert VarRefs.reads(%{"before" => [script("s", source)]}) ==
               ["after_escape", "after_level", "after_long", "indexed", "real"]
    end
  end

  describe "step_reads/1" do
    test "locations, templates, step conditions and a script's steps table" do
      sections = %{
        "before" => [
          %{"id" => "langs", "plugin" => "request", "settings" => %{"url" => "https://x"}},
          %{
            "id" => "pick",
            "plugin" => "transform",
            "settings" => %{
              "source" => %{"in" => "steps", "id" => "langs", "output" => "body", "path" => "a"}
            }
          }
        ],
        "implementation" => [
          %{
            "id" => "c",
            "type" => "choice",
            "branches" => [
              %{
                "when" => [%{"type" => "step", "id" => "langs", "output" => "status"}],
                "steps" => [
                  %{
                    "id" => "r",
                    "plugin" => "respond",
                    "settings" => %{"body" => "${steps.pick.body}"}
                  }
                ]
              }
            ]
          }
        ],
        "after" => [script("s", ~s|return steps.langs.headers["etag"]|)]
      }

      assert VarRefs.step_reads(sections) == %{
               reads: ["langs.body", "langs.headers", "langs.status", "pick.body"],
               any?: false
             }
    end

    test "a script reaching steps by a computed name may read any step" do
      sections = %{"before" => [script("s", ~s|local k = "a"\nreturn steps[k].body|)]}
      assert VarRefs.step_reads(sections).any?
      assert VarRefs.step_reads(%{"before" => []}) == %{reads: [], any?: false}
    end
  end
end
