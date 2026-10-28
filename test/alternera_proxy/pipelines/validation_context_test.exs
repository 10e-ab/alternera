defmodule AlterneraProxy.Pipelines.ValidationContextTest do
  @moduledoc """
  The save checks for context (spec 063 FR-020 to FR-024, contract C1 to
  C3, C6 to C9 and C25 to C29), through `Pipelines.Validation` as the
  editor, the JSON:API and the MCP tools reach them.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Validation

  @host "ctx.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}
  @request_id [%{"name" => "request_id", "type" => "text"}]

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp path(operator, pattern),
    do: %{"type" => "path", "operator" => operator, "pattern" => pattern}

  defp respond(id, body),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => body}}

  # A Script whose result goes to context `<name>`.
  defp write(name, id \\ nil, source \\ ~s|return req.headers["x-id"]|),
    do: %{
      "id" => id || "write-#{String.replace(name, "_", "-")}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => name}}]
      }
    }

  defp wrapper_attrs(extra) do
    Map.merge(
      %{
        name: "request context",
        host_pattern: @host,
        priority: 10,
        conditions: [],
        context: @request_id,
        before: [write("request_id")],
        implementation: [@continue],
        after: []
      },
      extra
    )
  end

  defp wrapper(t, extra \\ %{}), do: insert_pipeline(Map.put(wrapper_attrs(extra), :tenant_id, t))

  defp endpoint_attrs(name, path, after_steps) do
    %{
      name: name,
      host_pattern: @host,
      priority: 100,
      conditions: [path("equals", path)],
      before: [],
      implementation: [respond("answer", "id=${context.request_id}")],
      after: after_steps
    }
  end

  defp validate(t, attrs, opts \\ []),
    do: Validation.validate(attrs, Keyword.merge([tenant_id: t], opts))

  defp message?(result, pattern), do: Enum.any?(result.errors, &(&1.message =~ pattern))

  describe "the declaration (C1 to C3)" do
    test "is stored normalized", %{tenant_id: t} do
      assert [%{"name" => "request_id", "type" => "text", "description" => ""}] =
               wrapper(t, %{context: [%{"name" => "request_id"}]}).context
    end

    test "a bad entry is refused, naming it", %{tenant_id: t} do
      result = validate(t, wrapper_attrs(%{context: [%{"name" => "x", "required" => true}]}))

      refute result.valid
      assert Enum.any?(result.errors, &(&1.field == "context" and &1.message =~ "context 1 (x)"))
    end

    test "a name that is also a parameter is refused", %{tenant_id: t} do
      result = validate(t, wrapper_attrs(%{parameters: [%{"name" => "request_id"}]}))
      refute result.valid
      assert message?(result, "context request_id is also a parameter")
    end
  end

  describe "writing (C6 to C9)" do
    test "a Before step on the head writes a declared name: saves (C5)", %{tenant_id: t} do
      assert validate(t, wrapper_attrs(%{})).valid
    end

    test "an undeclared name is refused (C6)", %{tenant_id: t} do
      result = validate(t, wrapper_attrs(%{before: [write("other")]}))
      refute result.valid
      assert message?(result, "writes context other, which this pipeline does not declare")
    end

    test "a write outside Before is refused, naming the section (C7)", %{tenant_id: t} do
      for {section, attrs} <- [
            after: %{before: [], after: [write("request_id")]},
            on_error: %{before: [], on_error: [write("request_id")]}
          ] do
        result = validate(t, wrapper_attrs(attrs))
        refute result.valid

        assert Enum.any?(
                 result.errors,
                 &(&1.section == to_string(section) and &1.message =~ "written by a Before step")
               )
      end
    end

    test "a Before step that reads the request body is refused (C8)", %{tenant_id: t} do
      result =
        validate(t, wrapper_attrs(%{before: [write("request_id", "w", "return req.body")]}))

      refute result.valid
      assert message?(result, "reads the request body")
    end

    test "two steps writing one name are refused; two branches of one choice save (C9)", %{
      tenant_id: t
    } do
      twice =
        validate(
          t,
          wrapper_attrs(%{before: [write("request_id", "a"), write("request_id", "b")]})
        )

      refute twice.valid
      assert message?(twice, "context request_id is written by step a and step b")

      choice = %{
        "id" => "pick",
        "type" => "choice",
        "branches" => [
          %{
            "id" => "has-id",
            "when" => [%{"type" => "header", "pattern" => "x-id", "operator" => "exists"}],
            "steps" => [write("request_id", "from-header")]
          }
        ],
        "otherwise" => [write("request_id", "made", ~s|return "made"|)]
      }

      assert %{valid: true} = validate(t, wrapper_attrs(%{before: [choice]}))
    end
  end

  describe "across the tenant (C25 to C29)" do
    test "a read of a name no pipeline declares is refused (C25)", %{tenant_id: t} do
      wrapper(t)

      attrs =
        endpoint_attrs("not found", "/a", [])
        |> Map.put(:implementation, [respond("answer", "${context.reqid}")])

      result = validate(t, attrs)
      refute result.valid
      assert message?(result, "reads context reqid, which no pipeline of this tenant declares")
    end

    test "a name a matching wrapper declares saves without a warning (C15, C27)", %{tenant_id: t} do
      wrapper(t)
      result = validate(t, endpoint_attrs("not found", "/a", []))
      assert result.valid
      assert result.warnings == []
    end

    test "a name only a wrapper that never matches declares warns (C26)", %{tenant_id: t} do
      wrapper(t, %{conditions: [path("equals", "/elsewhere")]})
      result = validate(t, endpoint_attrs("not found", "/a", []))

      assert result.valid

      assert Enum.any?(
               result.warnings,
               &(&1 =~ "reads context request_id, which no pipeline around this one")
             )
    end

    test "a callee reads a name a wrapper around its caller declares: no warning (C28)", %{
      tenant_id: t
    } do
      wrapper(t)

      callee =
        insert_pipeline(%{
          tenant_id: t,
          name: "helper",
          host_pattern: "other.example.com",
          conditions: [],
          before: [],
          implementation: [respond("answer", "${context.request_id}")],
          after: []
        })

      call = %{
        "id" => "help",
        "plugin" => "call",
        "settings" => %{"pipeline_id" => callee.id, "inputs" => [], "targets" => []}
      }

      insert_pipeline(
        Map.merge(endpoint_attrs("caller", "/a", []), %{tenant_id: t, before: [call]})
      )

      result =
        validate(t, %{implementation: [respond("answer", "${context.request_id}")]},
          pipeline: callee
        )

      assert result.valid
      assert result.warnings == []
    end

    test "a wrapper inside W declaring W's name is refused, in either save order (C29)", %{
      tenant_id: t
    } do
      w = wrapper(t)

      inner =
        wrapper_attrs(%{
          name: "inner wrapper",
          priority: 50,
          conditions: [path("equals", "/a")]
        })

      result = validate(t, inner)
      refute result.valid

      assert message?(
               result,
               "context request_id is also declared by request context (#{w.id}), which wraps this pipeline"
             )

      inner_stored =
        insert_pipeline(Map.merge(inner, %{tenant_id: t, context: [], before: []}))

      result =
        validate(t, %{context: @request_id, before: [write("request_id")]},
          pipeline: inner_stored
        )

      refute result.valid

      result = validate(t, %{priority: 11}, pipeline: w)
      assert result.valid

      result =
        validate(t, %{context: [%{"name" => "request_id"}]},
          pipeline:
            insert_pipeline(
              Map.merge(inner, %{tenant_id: t, name: "inner two", context: [], before: []})
            )
        )

      refute result.valid
    end
  end
end
