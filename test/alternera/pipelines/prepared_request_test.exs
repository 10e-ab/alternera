defmodule Alternera.Pipelines.PreparedRequestTest do
  @moduledoc """
  A stored request prepared by a private pipeline just before it is sent
  (`Pipelines.PreparedRequest`): what its steps change, what they leave as
  stored, when nothing may be sent, what a preview uses up, and where a
  secret shows.
  """
  use Alternera.DataCase, async: true

  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PreparedRequest
  alias Alternera.TenantFeatures

  setup do
    {:ok, tenant: simulating_tenant()}
  end

  # The simulator is off until a tenant turns it on.
  defp simulating_tenant do
    {:ok, tenant} = TenantFeatures.put(create_tenant(), :simulator, true, system())
    tenant
  end

  @continue %{"id" => "go", "type" => "continue"}

  defp set(id, location, value),
    do: %{
      "id" => id,
      "plugin" => "set",
      "settings" => %{"values" => [%{"to" => location, "value" => value}]}
    }

  defp script(id, source, target) do
    %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source, "target" => target}
    }
  end

  defp header(name), do: %{"in" => "request_headers", "name" => name}

  defp respond(id),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => "no"}}

  defp pipeline(tenant, attrs) do
    %{before: [], implementation: [@continue], after: [], private: true, name: "Prepare order"}
    |> Map.merge(attrs)
    |> Map.merge(%{tenant_id: tenant.id, host_pattern: "api.example.com"})
    |> then(
      &Ash.Changeset.for_create(Pipeline, :create, &1, authorize?: false, tenant: tenant.id)
    )
    |> Ash.create!()
    |> Map.fetch!(:id)
  end

  defp request(attrs \\ %{}) do
    Map.merge(
      %{
        method: "POST",
        url: "https://api.example.com:443/orders?b=2&a=1",
        headers: [
          {"Host", "api.example.com"},
          {"X-Order", "stored"},
          {"Accept", "text/plain"},
          {"Accept", "application/json"},
          {"Content-Type", "application/json"}
        ],
        body: ~s({"number":1})
      },
      attrs
    )
  end

  defp prepare(tenant, id, opts \\ [], request \\ request()),
    do:
      PreparedRequest.prepare(
        request,
        id,
        Keyword.merge([tenant_id: tenant.id, actor: system()], opts)
      )

  defp system, do: %{system: true}

  test "a pipeline with no steps sends the request as stored", %{tenant: tenant} do
    assert {:ok, prepared} = prepare(tenant, pipeline(tenant, %{}))
    assert prepared.request == request()
    assert prepared.shown == request()
    assert prepared.secret_token == nil
  end

  test "Before changes the head: a changed header keeps its place and spelling", %{tenant: tenant} do
    id =
      pipeline(tenant, %{
        before: [
          script("a", ~s|return "fresh"|, header("x-order")),
          script("b", ~s|return "added"|, header("X-New"))
        ]
      })

    assert {:ok, %{request: sent, steps: steps}} = prepare(tenant, id)

    assert sent.headers == [
             {"Host", "api.example.com"},
             {"X-Order", "fresh"},
             {"Accept", "text/plain"},
             {"Accept", "application/json"},
             {"Content-Type", "application/json"},
             {"X-New", "added"}
           ]

    assert sent.url == request().url
    assert Enum.map(steps, & &1.id) == ["a", "b"]
  end

  test "a step reads and writes the body", %{tenant: tenant} do
    id =
      pipeline(tenant, %{
        before: [
          script("n", ~s|return '{"number":' .. (#req.body) .. '}'|, %{"in" => "request_body"})
        ]
      })

    assert {:ok, %{request: sent, steps: [%{id: "n"}]}} = prepare(tenant, id)
    assert sent.body == ~s({"number":12})
  end

  test "without a Continue the Implementation's own steps prepare it too", %{tenant: tenant} do
    id =
      pipeline(tenant, %{
        before: [script("a", ~s|return "1"|, header("X-Before"))],
        implementation: [script("b", ~s|return "2"|, header("X-Own"))]
      })

    assert {:ok, %{request: sent}} = prepare(tenant, id)
    assert {"X-Before", "1"} in sent.headers
    assert {"X-Own", "2"} in sent.headers
  end

  test "After does not run", %{tenant: tenant} do
    id =
      pipeline(tenant, %{
        after: [
          script("late", ~s|error("ran")|, %{"in" => "response_headers", "name" => "X-Late"})
        ]
      })

    assert {:ok, %{steps: []}} = prepare(tenant, id)
  end

  test "a pipeline that fails prepares nothing and says why", %{tenant: tenant} do
    id = pipeline(tenant, %{before: [script("bad", ~s|error("no number")|, header("X-Order"))]})

    assert {:error, %{reason: :failed, message: message, steps: [%{id: "bad"}]}} =
             prepare(tenant, id)

    assert message =~ "Prepare order failed"
    assert message =~ "no number"
  end

  test "a pipeline that answers prepares nothing", %{tenant: tenant} do
    assert {:error, %{reason: :answered}} =
             prepare(tenant, pipeline(tenant, %{before: [respond("r")]}))
  end

  test "an On error that answers prepares nothing", %{tenant: tenant} do
    id =
      pipeline(tenant, %{
        before: [script("bad", ~s|error("x")|, header("X-Order"))],
        on_error: [respond("r")]
      })

    assert {:error, %{reason: :answered}} = prepare(tenant, id)
  end

  test "only an enabled private pipeline of the tenant prepares", %{tenant: tenant} do
    public = pipeline(tenant, %{private: false, name: "Public"})
    assert {:error, %{reason: :not_private}} = prepare(tenant, public)

    off = pipeline(tenant, %{enabled: false, name: "Off"})
    assert {:error, %{reason: :disabled}} = prepare(tenant, off)

    private = pipeline(tenant, %{})
    assert {:error, %{reason: :not_found}} = prepare(simulating_tenant(), private)

    stranger = create_user(%{name: "Stranger"})
    assert {:error, %{reason: :not_found}} = prepare(tenant, private, actor: stranger)
  end

  test "nothing is prepared while the simulator or Pipelines is off", %{tenant: tenant} do
    id = pipeline(tenant, %{})

    for feature <- [:simulator, :pipelines] do
      {:ok, _} = TenantFeatures.put(tenant, feature, false, system())
      assert {:error, %{reason: :off}} = prepare(tenant, id)
      {:ok, _} = TenantFeatures.put(tenant, feature, true, system())
    end

    assert {:ok, _prepared} = prepare(tenant, id)
  end

  test "a preview shows a counter's next number and does not use it up", %{tenant: tenant} do
    step = %{
      "id" => "count",
      "plugin" => "store",
      "settings" => %{
        "operation" => "update",
        "store" => "counters",
        "key" => "order",
        "mode" => "increment",
        "by" => 1,
        "create_if_missing" => true,
        "targets" => [%{"output" => "value", "to" => header("X-Number")}]
      }
    }

    id = pipeline(tenant, %{before: [step]})
    number = fn {:ok, %{request: sent}} -> List.keyfind(sent.headers, "X-Number", 0) end

    assert number.(prepare(tenant, id, dry_run: true)) == {"X-Number", "1"}
    assert number.(prepare(tenant, id, dry_run: true)) == {"X-Number", "1"}
    assert number.(prepare(tenant, id)) == {"X-Number", "1"}
    assert number.(prepare(tenant, id, dry_run: true)) == {"X-Number", "2"}
  end

  test "a secret is a reference until it is resolved", %{tenant: tenant} do
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)

    id =
      pipeline(tenant, %{
        before: [set("auth", header("Authorization"), "Bearer {{secret.TOKEN}}")]
      })

    assert {:ok, prepared} = prepare(tenant, id)
    assert is_binary(prepared.secret_token)
    refute inspect(prepared) =~ "s3cr3t-value"
    assert {"Authorization", "Bearer {{secret.TOKEN}}"} in prepared.shown.headers
    refute inspect(prepared.shown) =~ prepared.secret_token

    assert {:ok, resolved} = PreparedRequest.resolve(prepared, tenant.id, nil)
    assert {"Authorization", "Bearer s3cr3t-value"} in resolved.headers
  end

  test "a reference the stored request holds as text stays text", %{tenant: tenant} do
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    stored = request(%{headers: [{"X-Key", "{{secret.TOKEN}}"}]})

    assert {:ok, prepared} = prepare(tenant, pipeline(tenant, %{}), [], stored)
    assert prepared.secret_token == nil
    assert {:ok, ^stored} = PreparedRequest.resolve(prepared, tenant.id, nil)
  end

  # The turn belongs to this process, which lives on: only giving it back
  # frees it.
  test "a turn a step holds until After is given back when the run ends", %{tenant: tenant} do
    turn = %{
      "id" => "turn",
      "plugin" => "throttle",
      "settings" => %{"name" => "partner", "max_concurrent" => 1, "max_wait_ms" => 20}
    }

    close = %{"id" => "turn-close", "plugin" => "close", "settings" => %{"of" => "turn"}}
    body = %{"in" => "request_body"}

    pipelines =
      for {name, steps} <- [
            {"Head", []},
            {"Body", [script("n", ~s|return "new"|, body)]},
            {"Fails in the head", [script("bad", ~s|error("x")|, header("X-Order"))]},
            {"Fails on the body", [script("bad", ~s|error(req.body)|, body)]},
            {"Answers", [respond("r")]}
          ] do
        pipeline(tenant, %{name: name, before: [turn | steps], after: [close]})
      end

    for id <- pipelines, _twice <- 1..2 do
      case prepare(tenant, id) do
        {:ok, _prepared} -> :ok
        {:error, %{message: message}} -> refute message =~ "throttled"
      end
    end
  end

  describe "a body larger than the proxy holds" do
    setup %{tenant: tenant} do
      number = script("n", ~s|return "new"|, %{"in" => "request_body"})
      cap = Alternera.Settings.get_body_inspect_max_bytes(tenant.id)
      {:ok, number: number, large: request(%{body: String.duplicate("a", cap + 1)})}
    end

    test "is not sent when a step takes the body, whatever the pipeline says", ctx do
      for {name, attrs} <- [
            {"Refuses", %{before: [ctx.number]}},
            {"Bypasses", %{before: [ctx.number], over_limit: "bypass"}},
            {"Continues", %{before: [Map.put(ctx.number, "on_error", "continue")]}}
          ] do
        id = pipeline(ctx.tenant, Map.put(attrs, :name, name))

        for dry_run <- [true, false] do
          assert {:error, %{reason: :body_too_large, message: message, steps: []}} =
                   prepare(ctx.tenant, id, [dry_run: dry_run], ctx.large)

          assert message =~ "#{name} cannot prepare it"
        end
      end
    end

    test "goes out as stored when no step takes it", ctx do
      id = pipeline(ctx.tenant, %{before: [script("a", ~s|return "x"|, header("X-Order"))]})
      assert {:ok, %{request: sent}} = prepare(ctx.tenant, id, [], ctx.large)
      assert sent.body == ctx.large.body
      assert {"X-Order", "x"} in sent.headers
    end

    test "is prepared by a pipeline whose own limit holds it", ctx do
      id = pipeline(ctx.tenant, %{before: [ctx.number], body_max_bytes: 4_194_304})
      assert {:ok, %{request: %{body: "new"}}} = prepare(ctx.tenant, id, [], ctx.large)
    end
  end
end
