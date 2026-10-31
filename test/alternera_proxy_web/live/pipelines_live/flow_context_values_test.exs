defmodule AlterneraProxyWeb.PipelinesLive.FlowContextValuesTest do
  @moduledoc """
  The context values a dry run gives the flow's chips: what a step wrote
  and could read, masked, and nothing for a step that did not run.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxyWeb.PipelinesLive.FlowContextValues

  @mask DataMasker.mask_value()

  setup do
    tenant = create_tenant(%{mask_headers: ["client_secret"]})
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    exchange = %{
      id: "019a0000-0000-7000-8000-000000000002",
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/orders",
      request_headers: %{"x-id" => "7f3a"},
      status_code: 200,
      response_headers: %{"content-type" => "text/plain"},
      response_text_body: "ok"
    }

    {:ok, tenant: tenant, exchange: exchange}
  end

  defp writer(id, name, source),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => name}}]
      }
    }

  defp reader(id, name),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return context.#{name}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "seen_#{id}"}}]
      }
    }

  defp values(ctx, steps, opts \\ [], scope \\ nil) do
    pipeline = %{
      id: "p",
      name: "orders",
      tenant_id: ctx.tenant.id,
      host_pattern: "api.example.com",
      conditions: [],
      context: [
        %{"name" => "request_id", "type" => "text"},
        %{"name" => "client_secret", "type" => "text"}
      ],
      on_receive: steps
    }

    pipeline
    |> Preview.run(ctx.exchange, opts)
    |> Preview.mask(scope || :unmasked)
    |> FlowContextValues.build(%{})
  end

  defp on_receive(index), do: "on_receive/#{index}"

  test "a step's write, and a later step reading it; an earlier one reads nothing", ctx do
    values =
      values(ctx, [
        reader("early", "request_id"),
        writer("take", "request_id", ~s|return req.headers["x-id"]|),
        reader("late", "request_id")
      ])

    refute values[on_receive(0)][:saw]["request_id"]
    assert values[on_receive(1)].wrote == %{"request_id" => "7f3a"}
    assert values[on_receive(2)].saw == %{"request_id" => "7f3a"}
  end

  test "a step in the branch not taken has no entry", ctx do
    choice = %{
      "id" => "pick",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [%{"type" => "method", "value" => "POST"}],
          "steps" => [writer("no", "request_id", ~s|return "unrun"|)]
        }
      ],
      "otherwise" => [writer("yes", "request_id", ~s|return "taken"|)]
    }

    values = values(ctx, [choice, reader("after", "request_id")])

    refute Map.has_key?(values, "on_receive/0/branch:0/0")
    assert values["on_receive/0/otherwise/0"].wrote == %{"request_id" => "taken"}
    assert values[on_receive(1)].saw == %{"request_id" => "taken"}
  end

  test "the given context is there from the first step", ctx do
    values =
      values(ctx, [reader("read", "request_id")], inputs: %{context: %{"request_id" => "given"}})

    assert values[on_receive(0)].saw == %{"request_id" => "given"}
  end

  test "a masked name is masked, written and given alike", ctx do
    secret = "hunter2-secret"

    values =
      values(
        ctx,
        [
          writer("take", "client_secret", ~s|return "#{secret}"|),
          reader("read", "client_secret")
        ],
        [],
        ctx.tenant.id
      )

    assert values[on_receive(0)].wrote == %{"client_secret" => @mask}
    assert values[on_receive(1)].saw == %{"client_secret" => @mask}

    given =
      values(
        ctx,
        [reader("read", "client_secret")],
        [inputs: %{context: %{"client_secret" => secret}}],
        ctx.tenant.id
      )

    assert given[on_receive(0)].saw == %{"client_secret" => @mask}
    refute inspect(values) =~ secret
    refute inspect(given) =~ secret
  end

  test "a called pipeline sees its caller's values and keeps its own writes", _ctx do
    result = %{
      given_context: %{"given" => "g"},
      request_outcomes: [
        %{path: "a", outcome: :ok, context: %{"mine" => "1"}},
        %{
          path: "b",
          outcome: :ok,
          calls: [
            %{path: "x", outcome: :ok, context: %{"theirs" => "2"}},
            %{path: "y", outcome: :ok}
          ]
        },
        %{path: "c", outcome: :skipped},
        %{path: "d", outcome: :ok}
      ]
    }

    values = FlowContextValues.build(result, %{"b" => %{scope: "c0"}})

    assert values["c0:y"].saw == %{"given" => "g", "mine" => "1", "theirs" => "2"}
    assert values["d"].saw == %{"given" => "g", "mine" => "1"}
    refute Map.has_key?(values, "c")
  end
end
