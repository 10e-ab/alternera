defmodule AlterneraProxy.Pipelines.SavedStepOutputRedactionTest do
  @moduledoc """
  A kept output's copy is redacted for its tenant (`SavedStepOutputs.entry/2`),
  so the request a stale output is compared with is redacted the same way:
  a redacted header or query value never reads as changed in the "what
  differs" list, for the upstream call and for a step's call alike.

  async: false — the upstream sender is stubbed through the application env.
  """
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.SavedStepOutputs

  defmodule StubSender do
    @moduledoc false
    def replay(_attrs, _opts),
      do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: "{}"}}
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :upstream_play)
    Application.put_env(:alternera_proxy, :upstream_play, StubSender)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :upstream_play, previous),
        else: Application.delete_env(:alternera_proxy, :upstream_play)
    end)

    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_headers: ["authorization"],
        redact_query_params: ["sig"],
        redact_body_patterns: ["secret=[a-z0-9]+"]
      })

    %{tenant: tenant}
  end

  defp exchange(tenant, attrs \\ %{}) do
    Map.merge(
      %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: tenant.id,
        direction: :forward,
        method: "GET",
        url: "https://api.example.com/orders?sig=s3cret",
        request_headers: %{"authorization" => "Bearer t0ken", "accept" => "application/json"},
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true})
      },
      attrs
    )
  end

  defp pipeline(tenant, rewrites, attrs \\ %{}) do
    Map.merge(
      %{
        id: "p",
        name: "orders",
        tenant_id: tenant.id,
        host_pattern: "api.example.com",
        conditions: []
      },
      rewrites
      |> then(&PipelineFactory.side_steps("request", &1))
      |> PipelineFactory.sections_from()
    )
    |> Map.merge(attrs)
  end

  defp run(pipeline, exchange, opts \\ []),
    do:
      Preview.run(
        pipeline,
        exchange,
        Keyword.merge([body_transformations_enabled: true, body_cap: 100_000], opts)
      )

  test "a called upstream response compares a redacted request with a redacted copy", %{
    tenant: tenant
  } do
    called = run(pipeline(tenant, []), exchange(tenant), play: PreviewUpstream.key())
    entry = SavedStepOutputs.entry(called.played.played, %{tenant_id: tenant.id, source: "run"})

    assert ["authorization", _] =
             Enum.find(entry["record"]["request"]["headers"], &(hd(&1) == "authorization"))

    # Only the path changes; the redacted Authorization and sig stay as sent.
    moved =
      run(
        pipeline(tenant, [%{"type" => "path", "action" => "prefix", "value" => "/v2"}], %{
          step_outputs: %{PreviewUpstream.key() => entry}
        }),
        exchange(tenant)
      )

    assert moved.upstream.stale?
    assert moved.upstream.changed == ["URL"]
  end

  test "writes are kept as the recording would store them", %{tenant: tenant} do
    played = %{
      plugin: "request",
      fingerprint: "sha256:x",
      summary: %{status: 200},
      record: nil,
      writes: [
        {%{in: :vars, name: "authorization"}, "Bearer t0ken"},
        {%{in: :vars, name: "result"}, %{"ok" => true}},
        {%{in: :request_headers, name: "Authorization"}, "Bearer t0ken"},
        {%{in: :query, name: "sig"}, "s3cret"},
        {%{in: :response_body, path: nil}, ~s({"token":"x","secret=abc123":1})},
        {%{in: :response_body, path: ["data"]}, %{"note" => "secret=abc123"}}
      ]
    }

    entry = SavedStepOutputs.entry(played, %{tenant_id: tenant.id})
    assert entry["writes_kept"]

    [auth_var, result_var, auth_header, sig, body, at_path] =
      Enum.map(entry["writes"], &List.last/1)

    assert auth_var == "[REDACTED]"
    assert result_var == %{"ok" => true}
    assert auth_header == "[REDACTED]"
    assert sig == "[REDACTED]"
    refute body =~ "abc123"
    refute Jason.encode!(at_path) =~ "abc123"
    assert entry["writes_bytes"] > 0
  end

  test "the URLs in the kept summary have their query redacted", %{tenant: tenant} do
    played = %{
      plugin: "request",
      fingerprint: "sha256:x",
      writes: [],
      record: nil,
      summary: %{
        status: 200,
        calls: [%{url: "https://api.example.com/x?sig=s3cret&page=2", status: 200, attempt: 1}]
      }
    }

    entry = SavedStepOutputs.entry(played, %{tenant_id: tenant.id})
    [call] = entry["summary"]["calls"]

    refute call["url"] =~ "s3cret"
    assert call["url"] =~ "page=2"
  end

  test "a write with no name to judge it by is kept as the marker", %{tenant: tenant} do
    played = %{
      plugin: "request",
      fingerprint: "sha256:x",
      summary: %{},
      record: nil,
      writes: [{%{in: :vars, name: nil}, "a value that is not a map"}]
    }

    assert [[_location, "[REDACTED]"]] =
             SavedStepOutputs.entry(played, %{tenant_id: tenant.id})["writes"]
  end

  test "redacting a copy adds no keys the message did not have", %{tenant: tenant} do
    record = %{"response" => %{"status" => 204}}
    assert SavedStepOutputs.redact_record(record, tenant.id) == record
  end

  test "a binary request body that changed is named as the change", %{tenant: tenant} do
    upstream = fn body ->
      exchange(tenant, %{
        method: "POST",
        request_storage_type: "inline_binary",
        request_binary_body: body,
        request_body_size: byte_size(body)
      })
    end

    called = run(pipeline(tenant, []), upstream.(<<0xFF, 1, 2>>), play: PreviewUpstream.key())
    entry = SavedStepOutputs.entry(called.played.played, %{tenant_id: tenant.id, source: "run"})

    later =
      run(
        pipeline(tenant, [], %{step_outputs: %{PreviewUpstream.key() => entry}}),
        upstream.(<<0xFF, 9, 9>>)
      )

    assert later.upstream.stale?
    assert later.upstream.changed == ["body"]
  end

  test "the fingerprint is keyed" do
    assert "hmac-sha256:" <> _ = SavedStepOutputs.fingerprint(["GET"])
  end

  test "the fingerprint depends on the values and their boundaries only" do
    assert SavedStepOutputs.fingerprint(["GET", "u", [{"a", "1"}], nil]) ==
             SavedStepOutputs.fingerprint(["GET", "u", [{"a", "1"}], nil])

    refute SavedStepOutputs.fingerprint(["ab", "c"]) == SavedStepOutputs.fingerprint(["a", "bc"])
    refute SavedStepOutputs.fingerprint([nil]) == SavedStepOutputs.fingerprint([""])

    refute SavedStepOutputs.fingerprint([[{"a", "b"}]]) ==
             SavedStepOutputs.fingerprint([[{"ab", ""}]])
  end

  test "a body kept as base64 is redacted by its bytes", %{tenant: tenant} do
    bytes = <<0xFF, 0xFE, "token secret=abc123 end">>
    refute String.valid?(bytes)

    record = %{
      "response" => %{
        "status" => 200,
        "headers" => [],
        "body" => %{"base64" => Base.encode64(bytes)}
      }
    }

    %{"response" => %{"body" => %{"base64" => kept}}} =
      SavedStepOutputs.redact_record(record, tenant.id)

    decoded = Base.decode64!(kept)

    refute decoded =~ "abc123"
    assert decoded =~ "[REDACTED]"
  end

  test "a step's saved call compares URLs with the query redacted alike", %{tenant: tenant} do
    entry = %{
      "fingerprint" => "sha256:old",
      "source" => "run",
      "record" => %{
        "request" => %{"method" => "GET", "url" => "https://api.example.com/x?sig=[REDACTED]"}
      }
    }

    shown =
      SavedStepOutputs.shown(
        entry,
        %{
          fingerprint: "sha256:new",
          call: %{method: "GET", url: "https://api.example.com/x?sig=s3cret"}
        },
        tenant.id
      )

    assert shown.stale?
    assert shown.changed == ["headers, body or proxy user"]
  end

  describe "a step whose To list writes several values" do
    defp played(writes, summary),
      do: %{plugin: "request", fingerprint: nil, writes: writes, summary: summary, record: nil}

    test "a variable a header row wrote is kept redacted as that header", %{tenant: tenant} do
      entry =
        SavedStepOutputs.entry(
          played(
            [
              {%{in: :vars, name: "auth_var"}, "Bearer t0ken"},
              {%{in: :vars, name: "status"}, 200}
            ],
            %{header_vars: %{"auth_var" => "authorization"}}
          ),
          %{tenant_id: tenant.id}
        )

      redacted = AlterneraProxy.DataRedactor.redacted_value()

      assert entry["writes"] == [
               [%{"in" => "vars", "name" => "auth_var"}, redacted],
               [%{"in" => "vars", "name" => "status"}, 200]
             ]

      assert entry["writes_kept"]
      refute entry["writes_partial"]
    end

    test "a context name and an outer parameter a header wrote are kept redacted as it",
         %{tenant: tenant} do
      entry =
        SavedStepOutputs.entry(
          played(
            [
              {%{in: :context, name: "auth"}, "Bearer t0ken"},
              {%{in: :outer, name: "auth"}, "Bearer t0ken"}
            ],
            %{
              header_vars: %{"context.auth" => "authorization", "outer.auth" => "authorization"}
            }
          ),
          %{tenant_id: tenant.id}
        )

      redacted = AlterneraProxy.DataRedactor.redacted_value()

      assert entry["writes"] == [
               [%{"in" => "context", "name" => "auth"}, redacted],
               [%{"in" => "outer", "name" => "auth"}, redacted]
             ]
    end

    test "each write is kept on its own: a small status stays when the body is too large",
         %{tenant: tenant} do
      big = String.duplicate("y", 70_000)

      entry =
        SavedStepOutputs.entry(
          played(
            [{%{in: :vars, name: "body"}, big}, {%{in: :vars, name: "status"}, 200}],
            %{}
          ),
          %{tenant_id: tenant.id}
        )

      refute entry["writes_kept"]
      assert entry["writes_partial"]
      assert entry["writes"] == [[%{"in" => "vars", "name" => "status"}, 200]]
      assert {:ok, [{%{in: :vars, name: "status"}, 200}]} = SavedStepOutputs.writes(entry)
      assert SavedStepOutputs.shown(entry, %{}).writes_partial?
    end
  end
end
