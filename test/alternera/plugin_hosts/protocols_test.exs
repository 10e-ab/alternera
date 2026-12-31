defmodule Alternera.PluginHosts.ProtocolsTest do
  @moduledoc """
  A host's `protocol` setting: one real Camel host (the Camel package's plugin_host, built
  with `mvn package`; skipped when it is not) per protocol, called by the
  pipeline runner.

  async: false — the hosts are configured through the application env, and
  the rows are written by the application's recorder in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import Alternera.TestHelpers

  alias Alternera.CamelHostRun
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Result
  alias Alternera.PluginHosts
  alias Alternera.PluginHosts.{Endpoint, Frame}
  alias Alternera.Plugins.Camel
  alias Alternera.Plugins.Camel.HostSpec
  alias Alternera.TrafficRepo

  @root Alternera.Plugins.Camel.HostSpec.default_root()
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  describe "without a host" do
    setup do
      previous = Application.get_env(:alternera_plugin_camel, :hosts)

      entries = [
        %{name: "plain", tenant: "tenant-1", pool: %{min: 0}},
        %{name: "binary", protocol: :msgpack, tenant: "tenant-1", pool: %{min: 0}},
        %{name: "web", protocol: :https2, tenant: "tenant-1", pool: %{min: 0}}
      ]

      Application.put_env(:alternera_plugin_camel, :hosts, entries)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
          else: Application.delete_env(:alternera_plugin_camel, :hosts)
      end)

      %{entries: entries}
    end

    test "a host says its protocol and whether calls are recorded", %{entries: entries} do
      # A host is its tenant's once its pool runs as that tenant's: pools
      # that start nothing (`min: 0`), each under its own id.
      for entry <- entries do
        child = CamelHostRun.unstartable(PluginHosts.pool_child(Camel, entry, "tenant-1"))
        start_supervised!(Supervisor.child_spec(child, id: {:pool, entry.name}))
      end

      assert PluginHosts.protocol(Camel, "plain", "tenant-1") == :frames
      assert PluginHosts.describe(Camel, "plain", "tenant-1").recorded? == false
      assert PluginHosts.describe(Camel, "binary", "tenant-1").recorded? == false

      assert %{label: "HTTPS (HTTP/2)", recorded?: true} =
               PluginHosts.describe(Camel, "web", "tenant-1")

      assert PluginHosts.describe(Camel, "nope", "tenant-1") == nil
      assert PluginHosts.describe(Camel, "plain", "tenant-2") == nil
    end

    test "only a protocol on the list starts" do
      assert PluginHosts.valid_protocol?(%{})
      refute PluginHosts.valid_protocol?(%{protocol: :carrier_pigeon})
    end

    test "an entry with an unknown protocol is no host" do
      Application.put_env(:alternera_plugin_camel, :hosts, [
        %{name: "typo", protocol: :http3, tenant: "tenant-1"},
        %{name: "fine", tenant: "tenant-1"},
        %{name: "nobody's"},
        %{name: "shared", tenants: :all}
      ])

      assert Enum.map(PluginHosts.hosts(Camel), & &1.name) == ["fine"]

      assert [{%{name: "typo"}, _}, {%{name: "nobody's"}, _}, {%{name: "shared"}, _}] =
               PluginHosts.invalid_hosts(Camel)

      assert PluginHosts.describe(Camel, "typo", "tenant-1") == nil
    end

    test "a host whose pool has not started belongs to no tenant yet" do
      # The registry drops a stopped pool a moment after it ended, so another
      # test's may still be there.
      await_no_pools(100)
      refute PluginHosts.allowed?(Camel, "plain", "tenant-1")
      assert PluginHosts.names_for(Camel, "tenant-1") == []
    end

    defp await_no_pools(0), do: :ok

    defp await_no_pools(attempts) do
      if PluginHosts.names_for(Camel, "tenant-1") != [] do
        Process.sleep(20)
        await_no_pools(attempts - 1)
      end
    end

    test "no ready member means no TLS options or dial" do
      assert Endpoint.tls(Camel, "web.camel.internal") == {:error, :not_listening}
      assert Endpoint.dial(Camel, "web.camel.internal", 4000) == {:error, :not_listening}
    end
  end

  test "MessagePack carries bytes JSON cannot" do
    term = %{"text" => "Åsa", "bytes" => <<0, 255, 1>>, "list" => [1, nil, true]}

    assert term |> Frame.pack(:msgpack) |> Frame.unpack(:msgpack) ==
             {:ok, %{term | "bytes" => <<0, 255, 1>>}}

    assert_raise ErlangError, fn -> Frame.pack(term, :json) end
  end

  describe "with a host" do
    if not HostSpec.built?(@root) do
      @describetag skip: "the Camel package's plugin_host is not built (mvn package)"
    end

    if reason = CamelHostRun.skip_reason(@root), do: @describetag(skip: reason)

    @describetag :tmp_dir
    @describetag timeout: 120_000

    setup ctx do
      checkout_proxy_repos!()

      tenant =
        create_tenant(Map.merge(%{body_transformations_enabled: false}, ctx[:tenant] || %{}))

      previous = Application.get_env(:alternera_plugin_camel, :hosts)

      entry = %{
        name: "camel-protocol",
        pool: %{min: 1, max: 1},
        root: @root,
        routes: [@routes],
        protocol: ctx.protocol,
        log_path: Path.join(ctx.tmp_dir, "host.log"),
        tenant: tenant.slug,
        written_routes: %{components: ["log"], calls: [], max_definitions: 2}
      }

      Application.put_env(:alternera_plugin_camel, :hosts, [entry])
      start_supervised!(PluginHosts.pool_child(Camel, CamelHostRun.entry(entry), tenant.id))
      assert ready?(System.monotonic_time(:millisecond) + 60_000)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
          else: Application.delete_env(:alternera_plugin_camel, :hosts)
      end)

      %{tenant: tenant}
    end

    for {protocol, scheme, wire} <- [
          {:http1, "http", "HTTP/1.1"},
          {:http2, "http", "HTTP/2"},
          {:https1, "https", "HTTP/1.1"},
          {:https2, "https", "HTTP/2"}
        ] do
      @tag protocol: protocol
      test "#{protocol}: the call is recorded over #{wire}", ctx do
        result = greet(ctx.tenant)

        assert result.status == :cont, inspect(result.error)
        assert result.exchange.vars["answer"] == "Hello Ada"

        assert [[url, 200, recorded_wire]] = rows(ctx.tenant)

        assert url =~
                 ~r{\A#{unquote(scheme)}://camel-protocol\.[0-9a-f-]+\.camel\.internal:\d+/ops/greet\z}

        assert recorded_wire == unquote(wire)
      end
    end

    @tag protocol: :http1
    @tag tenant: %{streaming_bridge_h1_to_h2: :force_on}
    test "a tenant that forces the H2 bridge does not change an HTTP/1.1 host", ctx do
      result = greet(ctx.tenant)

      assert result.status == :cont, inspect(result.error)
      assert [[_url, 200, "HTTP/1.1"]] = rows(ctx.tenant)
    end

    @tag protocol: :https2
    @tag tenant: %{streaming_bridge_h1_to_h2: :disabled}
    test "a tenant that disables the bridge does not change an HTTP/2 host", ctx do
      result = greet(ctx.tenant)

      assert result.status == :cont, inspect(result.error)
      assert [[_url, 200, "HTTP/2"]] = rows(ctx.tenant)
    end

    @tag protocol: :https2
    @tag tenant: %{allowed_outbound_protocols: [:http1]}
    test "a tenant's outbound protocols do not change an HTTP/2 host", ctx do
      result = greet(ctx.tenant)

      assert result.status == :cont, inspect(result.error)
      assert [[_url, 200, "HTTP/2"]] = rows(ctx.tenant)
    end

    for protocol <- [:frames, :msgpack] do
      @tag protocol: protocol
      test "#{protocol}: the call is answered and leaves no exchange", ctx do
        result = greet(ctx.tenant)

        assert result.status == :cont, inspect(result.error)
        assert result.exchange.vars["answer"] == "Hello Ada"
        assert rows(ctx.tenant, 10) == []
      end
    end

    for protocol <- [:frames, :msgpack, :http1, :http2, :https1, :https2] do
      @tag protocol: protocol
      test "#{protocol}: each input goes where its row says", ctx do
        result =
          greet(ctx.tenant, %{
            "route" => "tag",
            "inputs" => [
              %{"name" => "name", "value" => "Ada"},
              %{"name" => "who", "value" => "${var.who}", "as" => "header"},
              %{"name" => "role", "value" => "admin", "as" => "property"}
            ]
          })

        assert result.status == :cont, inspect(result.error)
        assert result.exchange.vars["answer"] == "Ada by Ada as admin"
      end

      @tag protocol: protocol
      test "#{protocol}: the answer's headers are the headers output", ctx do
        result =
          greet(ctx.tenant, %{
            "route" => "tag",
            "inputs" => [%{"name" => "name", "value" => "Ada"}],
            "targets" => [
              %{"output" => "headers", "key" => "Tagged-By", "to" => vars("tagged")},
              %{"output" => "headers", "to" => vars("all")}
            ]
          })

        assert result.status == :cont, inspect(result.error)
        assert result.exchange.vars["tagged"] == "tag"
        assert %{"tagged-by" => "tag"} = all = result.exchange.vars["all"]
        refute Enum.any?(Map.keys(all), &String.starts_with?(&1, "camel"))
      end
    end

    for protocol <- [:frames, :msgpack, :http1, :http2, :https1, :https2] do
      @tag protocol: protocol
      test "#{protocol}: the route's trace, an exception and a failure on purpose", ctx do
        number = fn text ->
          greet(ctx.tenant, %{
            "route" => "number",
            "inputs" => [%{"name" => "text", "value" => text}]
          })
        end

        result = number.("42")
        assert result.status == :cont, inspect(result.error)
        assert result.exchange.vars["answer"] == 42
        assert Enum.map(step_summary(result).trace, & &1["step"]) == ["text", "parse"]

        assert %Result{status: :error, error: error} = result = number.("x")
        assert error.type == "operation_failed"
        assert error.message =~ "NumberFormatException at route number, step parse"
        assert step_summary(result).exception == "java.lang.NumberFormatException"
        assert Enum.map(step_summary(result).trace, & &1["step"]) == ["text", "parse"]

        assert %Result{status: :error, error: error} =
                 greet(ctx.tenant, %{
                   "route" => "find",
                   "inputs" => [%{"name" => "name", "value" => "Cy"}]
                 })

        assert {error.type, error.message, error.status, error.on_purpose} ==
                 {"not_found", "no one called Cy", 404, true}
      end
    end

    # The answer's trace rides in the 8000-byte Alternera-Trace header: a
    # long label comes whole while it fits, and long labels are cut to 120,
    # the shortest first, before any step is left out.
    @tag protocol: :http1
    test "http1: long trace labels in the header, cut before steps are dropped", ctx do
      logged = fn labels ->
        steps = Enum.map_join(labels, "", &~s(\n        - log: "#{&1}"))

        greet(ctx.tenant, %{
          "route" => "main",
          "inputs" => [],
          "definition" => """
          - route:
              from:
                uri: direct:main
                steps:#{steps}
                  - setBody:
                      constant: done
          """
        })
      end

      text = String.duplicate("word ", 100)
      result = logged.([text])
      assert result.status == :cont, inspect(result.error)
      assert Enum.any?(step_summary(result).trace, &(&1["label"] == "log[#{text}]"))

      # Under the 8000-character label budget, but over the header's 8000
      # bytes: each "é" goes as a six-byte \u escape. The shorter label is
      # cut, at a cut that would have split the emoji's surrogate pair.
      accented = String.duplicate("é", 114) <> "😀" <> String.duplicate("é", 1_000)
      query = String.duplicate("q", 2_000)
      result = logged.([accented, query])
      assert result.status == :cont, inspect(result.error)
      labels = Enum.map(step_summary(result).trace, & &1["label"])
      refute Map.has_key?(step_summary(result), :trace_omitted)

      assert "log[#{query}]" in labels
      assert ("log[" <> String.duplicate("é", 114) <> "…") in labels
    end

    @tag protocol: :http2
    test "with a source, rows default to headers and a property row goes beside them", ctx do
      result =
        greet(ctx.tenant, %{
          "route" => "shout",
          "source" => %{"in" => "vars", "name" => "who"},
          "inputs" => [
            %{"name" => "label", "value" => "x"},
            %{"name" => "role", "value" => "admin", "as" => "property"}
          ]
        })

      assert result.status == :cont, inspect(result.error)
      assert result.exchange.vars["answer"] == "x: ADA"
    end

    @tag protocol: :frames
    test "a source on a host over the port fails the step", ctx do
      assert %Result{status: :error} =
               greet(ctx.tenant, %{"source" => %{"in" => "vars", "name" => "who"}})
    end
  end

  defp vars(name), do: %{"in" => "vars", "name" => name}

  defp step_summary(%Result{outcomes: outcomes}) do
    %{summary: summary} = Enum.find(outcomes, &(&1.plugin == "camel"))
    summary
  end

  defp ready?(deadline) do
    cond do
      match?({:ok, [%{status: :ready}]}, CamelHostRun.status(Camel, "camel-protocol")) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(25)
        ready?(deadline)
    end
  end

  defp greet(tenant, settings \\ %{}) do
    step = %{
      "plugin" => "camel",
      "id" => "ext",
      "settings" =>
        Map.merge(
          %{
            "host" => "camel-protocol",
            "route" => "greet",
            "inputs" => [%{"name" => "name", "value" => "Ada"}],
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "answer"}}]
          },
          settings
        )
    }

    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: tenant.id},
        Runner.prepare(%{on_receive: [step]}, %{tenant_id: tenant.id})
      )

    Runner.run_request(pipeline, %{
      id: Uniq.UUID.uuid7(),
      method: "GET",
      url: "http://h/x",
      path: "/x",
      headers: %{},
      pipeline_vars: %{"who" => "Ada"},
      tenant_id: tenant.id
    })
  end

  defp rows(tenant, attempts \\ 150) do
    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT url, status_code, upstream_protocol FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND url LIKE '%/ops/greet'",
        [Ecto.UUID.dump!(tenant.id)]
      )

    if rows == [] and attempts > 0 do
      Process.sleep(20)
      rows(tenant, attempts - 1)
    else
      rows
    end
  end
end
