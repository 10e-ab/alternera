defmodule Alternera.Plugins.StoreTest do
  @moduledoc """
  The Store step (spec 062, contracts/store-step.md): get, put, update,
  delete against a tenant-wide store, run through the runner, with its
  outputs, its named errors (catchable by a try) and the dry-run rule.

  Each test has a tenant of its own, so the shared store tables need no
  reset; the database is only read for the tenant's limits (none set:
  the defaults apply).
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.StepVars
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.TestHelpers

  @request %{method: "GET", host: "h", url: "http://h/", path: "/orders", headers: %{}}

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  defp pipeline(tenant, on_receive) do
    %{id: "p", name: "p", tenant_id: tenant}
    |> Map.merge(
      Runner.prepare(%{on_receive: on_receive}, %{tenant_id: tenant, pipeline_id: "p"})
    )
  end

  defp run(tenant, steps, request \\ @request) do
    {result, _log} = with_log(fn -> Runner.run_request(pipeline(tenant, steps), request) end)
    result
  end

  defp step(id, settings), do: %{"id" => id, "plugin" => "store", "settings" => settings}

  defp to_var(settings, name), do: Map.put(settings, "target", %{"in" => "vars", "name" => name})

  defp vars(result), do: result.message.pipeline_vars || %{}

  defp outcome(result, id), do: Enum.find(result.outcomes, &(&1[:id] == id))

  defp rows(settings, pairs),
    do:
      Map.put(
        settings,
        "targets",
        Enum.map(pairs, fn {output, var} ->
          %{"output" => output, "to" => %{"in" => "vars", "name" => var}}
        end)
      )

  defp init(settings) do
    {:ok, plugin} = PluginRegistry.fetch("store")
    plugin.init(settings)
  end

  describe "settings" do
    test "the plugin is shipped, with id store" do
      {:ok, plugin} = PluginRegistry.fetch("store")
      assert plugin.__plugin__().id == "store"
    end

    test "each operation takes its own fields" do
      assert {:ok, _} = init(%{"operation" => "get", "store" => "s", "key" => "k"})

      assert {:ok, _} =
               init(%{"operation" => "get", "store" => "s", "key" => "k", "default" => "d"})

      assert {:ok, _} =
               init(%{
                 "operation" => "put",
                 "store" => "s",
                 "key" => "k",
                 "value" => "v",
                 "ttl" => 60
               })

      assert {:ok, _} =
               init(%{
                 "operation" => "put",
                 "store" => "s",
                 "key" => "k",
                 "from" => %{"in" => "vars", "name" => "x"}
               })

      assert {:ok, _} =
               init(%{
                 "operation" => "update",
                 "store" => "s",
                 "key" => "k",
                 "mode" => "increment",
                 "by" => 2
               })

      assert {:ok, _} =
               init(%{
                 "operation" => "update",
                 "store" => "s",
                 "key" => "k",
                 "mode" => "merge",
                 "value" => %{"a" => 1}
               })

      assert {:ok, _} = init(%{"operation" => "delete", "store" => "s", "key" => "k"})
    end

    test "bad settings are refused" do
      assert {:error, [_ | _]} = init(%{"operation" => "explode", "store" => "s", "key" => "k"})

      assert {:error, [_ | _]} =
               init(%{"operation" => "get", "store" => "bad name", "key" => "k"})

      assert {:error, [_ | _]} = init(%{"operation" => "get", "store" => "s"})
      assert {:error, [_ | _]} = init(%{"operation" => "put", "store" => "s", "key" => "k"})

      assert {:error, [_ | _]} =
               init(%{
                 "operation" => "put",
                 "store" => "s",
                 "key" => "k",
                 "value" => "v",
                 "mode" => "merge"
               })

      assert {:error, [_ | _]} =
               init(%{"operation" => "update", "store" => "s", "key" => "k", "mode" => "double"})

      assert {:error, [_ | _]} =
               init(%{
                 "operation" => "update",
                 "store" => "s",
                 "key" => "k",
                 "mode" => "increment",
                 "by" => "1"
               })

      assert {:error, [_ | _]} =
               init(%{"operation" => "get", "store" => "s", "key" => "k", "ttl" => -1})

      assert {:error, ["initial must be text or JSON"]} =
               init(%{
                 "operation" => "update",
                 "store" => "s",
                 "key" => "k",
                 "mode" => "increment",
                 "create_if_missing" => true,
                 "initial" => {:not, :json}
               })
    end
  end

  describe "its signature" do
    alias Alternera.Plugin.CallAdapter
    alias Alternera.Plugins.Store, as: StorePlugin

    test "its templates are plain, labelled by field, an invalidate's inputs by name" do
      settings = %{
        "operation" => "put",
        "store" => "s",
        "key" => "${path}",
        "value" => "seen ${method}"
      }

      assert StorePlugin.templates(settings) == [{"${path}", :plain}, {"seen ${method}", :plain}]

      assert StorePlugin.exchange_templates(settings) == [
               {"key", "${path}"},
               {"value", "seen ${method}"}
             ]

      invalidate = %{
        "operation" => "invalidate",
        "cache" => "c",
        "inputs" => %{"path" => "/x/${var.id}"}
      }

      assert StorePlugin.exchange_templates(invalidate) == [{"input path", "/x/${var.id}"}]

      # A JSON value is no template.
      assert StorePlugin.templates(%{settings | "value" => %{"a" => 1}}) == [{"${path}", :plain}]
    end

    test "from is a read, and a single target a write, as a To row's is" do
      settings = %{
        "operation" => "put",
        "store" => "s",
        "key" => "k",
        "from" => %{"in" => "request_body"},
        "direction" => "request"
      }

      %{signature: signature} = CallAdapter.extras(StorePlugin, settings)
      assert [%{location: %{in: :request_body}, at: ["from"]}] = signature.reads
      assert {:ok, opts} = StorePlugin.init(settings)

      assert CallAdapter.requirements(
               StorePlugin,
               opts,
               CallAdapter.extras(StorePlugin, settings)
             ) == [
               :request_body
             ]

      get = %{
        "operation" => "get",
        "store" => "s",
        "key" => "k",
        "target" => %{"in" => "vars", "name" => "got"}
      }

      %{signature: signature} = CallAdapter.extras(StorePlugin, get)
      assert [%{location: %{in: :vars, name: "got"}, at: ["target"]}] = signature.writes

      assert CallAdapter.requirements(
               StorePlugin,
               elem(StorePlugin.init(get), 1),
               CallAdapter.extras(StorePlugin, get)
             ) == [:request]
    end

    @tag :tmp_dir
    test "a get of a cached response shows its file body as nil with its size, never the path",
         %{tenant: t, tmp_dir: dir} do
      path = Path.join(dir, "body")
      File.write!(path, "hello")

      :ok =
        Store.put(t, {:named, "x"}, "$cache/c/k", %{"status" => 200, "body" => {:file, path, 5}},
          kind: :response
        )

      get =
        step("get", to_var(%{"operation" => "get", "store" => "x", "key" => "$cache/c/k"}, "got"))

      result = run(t, [get])
      assert result.status == :cont
      assert %{"body" => nil, "body_bytes" => 5, "status" => 200} = vars(result)["got"]
    end

    test "a cache target the host cannot use fails store_invalid_value, not a crash" do
      alias Alternera.Plugin.Inputs

      {:ok, opts} = StorePlugin.init(%{"operation" => "invalidate", "cache" => "c"})
      opts = Map.put(opts, :cache_target, %{not: :a_target})

      %{signature: signature} =
        CallAdapter.extras(StorePlugin, %{"operation" => "invalidate", "cache" => "c"})

      assert {:error, "store_invalid_value", message} =
               StorePlugin.call(Inputs.new(nil, signature), opts, %{tenant_id: "t"})

      assert message =~ "is not a cache container of this pipeline"
    end

    test "a secret reference in a key is refused: a store outlives the exchange", %{tenant: t} do
      put =
        step("put", %{
          "operation" => "put",
          "store" => "s",
          "key" => "{{secret.TOKEN}}",
          "value" => "v"
        })

      result = run(t, [put])

      assert result.status == :error
      assert outcome(result, "put").outcome == :failed
      assert outcome(result, "put").error =~ "secret"
      assert :miss = Store.get(t, {:named, "s"}, "{{secret.TOKEN}}")
    end
  end

  describe "put and get" do
    test "a put then a get in a later request", %{tenant: t} do
      put =
        step("put", %{
          "operation" => "put",
          "store" => "s",
          "key" => "${path}",
          "value" => "seen ${method}"
        })

      assert run(t, [put]).status == :cont

      get =
        step("get", to_var(%{"operation" => "get", "store" => "s", "key" => "/orders"}, "got"))

      result = run(t, [get])

      assert result.status == :cont
      assert vars(result)["got"] == "seen GET"
    end

    test "a JSON value and a value read from a variable keep their shape", %{tenant: t} do
      run(t, [
        step("put", %{
          "operation" => "put",
          "store" => "s",
          "key" => "j",
          "value" => %{"a" => [1, 2]}
        })
      ])

      assert {:ok, %{"a" => [1, 2]}, _} = Store.get(t, {:named, "s"}, "j")

      request = Map.put(@request, :pipeline_vars, %{"order" => %{"id" => 7}})

      run(
        t,
        [
          step("put", %{
            "operation" => "put",
            "store" => "s",
            "key" => "o",
            "from" => %{"in" => "vars", "name" => "order"}
          })
        ],
        request
      )

      assert {:ok, %{"id" => 7}, _} = Store.get(t, {:named, "s"}, "o")
    end

    test "a get with a default returns it and writes nothing", %{tenant: t} do
      get =
        step(
          "get",
          to_var(
            %{"operation" => "get", "store" => "s", "key" => "nope", "default" => "none"},
            "got"
          )
        )

      result = run(t, [get])

      assert vars(result)["got"] == "none"
      assert :miss = Store.get(t, {:named, "s"}, "nope")
    end

    test "a get of a missing key without a default fails with store_key_not_found", %{tenant: t} do
      result = run(t, [step("get", %{"operation" => "get", "store" => "s", "key" => "nope"})])

      assert result.status == :error
      assert result.error.type == "store_key_not_found"
    end

    test "a default of null is none: the get misses and says it may", %{tenant: t} do
      settings = %{"operation" => "get", "store" => "s", "key" => "nope", "default" => nil}
      result = run(t, [step("get", settings)])

      assert result.error.type == "store_key_not_found"
      assert "store_key_not_found" in Alternera.Plugins.Store.raises(settings)

      refute "store_key_not_found" in Alternera.Plugins.Store.raises(
               Map.put(settings, "default", "none")
             )
    end

    test "a try catches store_key_not_found by name", %{tenant: t} do
      try_node = %{
        "id" => "try-1",
        "type" => "try",
        "steps" => [step("get", %{"operation" => "get", "store" => "s", "key" => "nope"})],
        "catches" => [
          %{
            "errors" => ["store_key_not_found"],
            "then" => "continue",
            "steps" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "rewrites" => [%{"type" => "headers", "set" => %{"X-Missing" => "1"}}]
                }
              }
            ]
          }
        ]
      }

      result = run(t, [try_node])
      assert result.status == :cont
      assert result.message.headers["X-Missing"] == "1"
    end

    test "the step's outputs: value, found and age", %{tenant: t} do
      :ok = Store.put(t, {:named, "s"}, "k", "v", limits: Store.Limits.new(%{}))

      get =
        step(
          "get",
          rows(%{"operation" => "get", "store" => "s", "key" => "k"}, [
            {"value", "v"},
            {"found", "f"},
            {"age", "a"}
          ])
        )

      assert %{"v" => "v", "f" => true, "a" => 0} = vars(run(t, [get]))

      miss =
        step(
          "get",
          rows(%{"operation" => "get", "store" => "s", "key" => "x", "default" => "d"}, [
            {"found", "f"}
          ])
        )

      assert %{"f" => false} = vars(run(t, [miss]))
    end

    test "if_absent fails with store_key_exists the second time", %{tenant: t} do
      put =
        step("put", %{
          "operation" => "put",
          "store" => "s",
          "key" => "lock",
          "value" => "x",
          "if_absent" => true
        })

      assert run(t, [put]).status == :cont

      result = run(t, [put])
      assert result.status == :error
      assert result.error.type == "store_key_exists"
    end
  end

  describe "update and delete" do
    test "increment with create_if_missing writes the new value to the target", %{tenant: t} do
      inc =
        step(
          "inc",
          to_var(
            %{
              "operation" => "update",
              "store" => "c",
              "key" => "hits",
              "mode" => "increment",
              "by" => 1,
              "create_if_missing" => true
            },
            "hits"
          )
        )

      assert vars(run(t, [inc]))["hits"] == 1
      assert vars(run(t, [inc]))["hits"] == 2
    end

    test "replace on a missing key fails with store_key_not_found", %{tenant: t} do
      result =
        run(t, [
          step("u", %{
            "operation" => "update",
            "store" => "c",
            "key" => "x",
            "mode" => "replace",
            "value" => "2"
          })
        ])

      assert result.error.type == "store_key_not_found"
    end

    test "increment on text fails with store_type_mismatch", %{tenant: t} do
      :ok = Store.put(t, {:named, "c"}, "x", "text", limits: Store.Limits.new(%{}))

      result =
        run(t, [
          step("u", %{
            "operation" => "update",
            "store" => "c",
            "key" => "x",
            "mode" => "increment",
            "by" => 1
          })
        ])

      assert result.error.type == "store_type_mismatch"
    end

    test "a put or an update of a key under $cache/ is refused; a get and a delete are not",
         %{tenant: t} do
      key = "$cache/rates/GET /orders"
      :ok = Store.put(t, {:named, "c"}, key, 1, limits: Store.Limits.new(%{}))

      put =
        run(t, [step("p", %{"operation" => "put", "store" => "c", "key" => key, "value" => "2"})])

      assert put.error.type == "store_invalid_value"
      assert put.error.message =~ "$cache/"

      update =
        run(t, [
          step("u", %{
            "operation" => "update",
            "store" => "c",
            "key" => key,
            "mode" => "increment",
            "by" => 1
          })
        ])

      assert update.error.type == "store_invalid_value"
      assert {:ok, 1, _meta} = Store.get(t, {:named, "c"}, key)

      get =
        run(t, [step("g", to_var(%{"operation" => "get", "store" => "c", "key" => key}, "v"))])

      assert vars(get)["v"] == 1

      delete = run(t, [step("d", %{"operation" => "delete", "store" => "c", "key" => key})])
      assert delete.status == :cont
      assert :miss = Store.get(t, {:named, "c"}, key)
    end

    test "delete of a missing key succeeds with deleted false", %{tenant: t} do
      result =
        run(t, [
          step(
            "d",
            rows(%{"operation" => "delete", "store" => "s", "key" => "nope"}, [
              {"deleted", "deleted"}
            ])
          )
        ])

      assert result.status == :cont
      assert vars(result)["deleted"] == false
    end
  end

  describe "dry run" do
    test "writes are skipped and say so; a get reads real data", %{tenant: t} do
      :ok = Store.put(t, {:named, "s"}, "k", "real", limits: Store.Limits.new(%{}))
      request = Map.put(@request, :pipeline_dry_run, true)

      result =
        run(
          t,
          [
            step("put", %{"operation" => "put", "store" => "s", "key" => "new", "value" => "x"}),
            step("del", %{"operation" => "delete", "store" => "s", "key" => "k"}),
            step("get", to_var(%{"operation" => "get", "store" => "s", "key" => "k"}, "got"))
          ],
          request
        )

      assert result.status == :cont
      assert :miss = Store.get(t, {:named, "s"}, "new")
      assert {:ok, "real", _} = Store.get(t, {:named, "s"}, "k")
      assert vars(result)["got"] == "real"
      assert outcome(result, "put").summary.skipped == "dry_run"
      assert outcome(result, "del").summary.skipped == "dry_run"
    end
  end

  describe "secret stores" do
    test "a get from a secret store marks its variables and output", %{tenant: _t} do
      tenant = TestHelpers.create_tenant()

      {:ok, _} =
        StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
          authorize?: false,
          tenant: tenant.id
        )

      :ok =
        Store.put(tenant.id, {:named, "tokens"}, "partner", "s3cr3t",
          limits: Store.Limits.new(%{})
        )

      result =
        run(tenant.id, [
          step(
            "get",
            to_var(%{"operation" => "get", "store" => "tokens", "key" => "partner"}, "tok")
          )
        ])

      # The step still gets the value...
      assert vars(result)["tok"] == "s3cr3t"
      # ...and its record says it is a secret.
      summary = outcome(result, "get").summary
      assert summary.secret_outputs
      assert summary.header_vars == %{"tok" => StepVars.secret_mark()}
    end

    test "an update on a secret store and a To row to a context name are masked too" do
      tenant = TestHelpers.create_tenant()

      {:ok, _} =
        StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
          authorize?: false,
          tenant: tenant.id
        )

      :ok =
        Store.put(tenant.id, {:named, "tokens"}, "partner", %{"token" => "s3cr3t"},
          limits: Store.Limits.new(%{})
        )

      steps = [
        step("get", %{
          "operation" => "get",
          "store" => "tokens",
          "key" => "partner",
          "targets" => [
            %{"output" => "value", "to" => %{"in" => "context", "name" => "partner_token"}}
          ]
        }),
        step("upd", %{
          "operation" => "update",
          "store" => "tokens",
          "key" => "partner",
          "mode" => "merge",
          "value" => %{"rotated" => true},
          "create_if_missing" => false,
          "targets" => [
            %{"output" => "value", "to" => %{"in" => "vars", "name" => "updated"}}
          ]
        })
      ]

      pipeline =
        %{id: "p", name: "p", tenant_id: tenant.id, context: [%{"name" => "partner_token"}]}
        |> Map.merge(
          Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant.id, pipeline_id: "p"})
        )

      {result, _log} = with_log(fn -> Runner.run_request(pipeline, @request) end)

      mark = StepVars.secret_mark()
      assert outcome(result, "get").summary.header_vars == %{"context.partner_token" => mark}
      assert outcome(result, "upd").summary.header_vars == %{"updated" => mark}

      recorded = StepVars.redact_summary(%{steps: result.outcomes}, tenant.id)
      refute inspect(recorded, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"
    end

    test "the record keeps a placeholder for marked variables and outputs" do
      entry = %{
        summary: %{
          secret_outputs: true,
          header_vars: %{"tok" => StepVars.secret_mark()}
        },
        vars: %{"tok" => "s3cr3t", "other" => "plain"},
        outputs: %{"value" => "s3cr3t", "found" => true}
      }

      %{steps: [redacted]} =
        StepVars.redact_summary(%{steps: [entry]}, nil)

      secret = StepVars.secret_placeholder()
      assert redacted.vars == %{"tok" => secret, "other" => "plain"}
      assert redacted.outputs == %{"value" => secret, "found" => true}
    end
  end

  describe "list" do
    test "writes the entries, count and truncated", %{tenant: t} do
      for k <- ["a:1", "a:2", "b:1"],
          do: :ok = Store.put(t, {:named, "s"}, k, k, limits: Store.Limits.new(%{}))

      list =
        step(
          "list",
          rows(%{"operation" => "list", "store" => "s", "prefix" => "a:", "limit" => 1}, [
            {"value", "entries"},
            {"count", "n"},
            {"truncated", "more"}
          ])
        )

      assert %{
               "entries" => [%{"key" => "a:1", "value" => "a:1", "age" => 0}],
               "n" => 1,
               "more" => true
             } =
               vars(run(t, [list]))
    end

    test "takes no key, and refuses a bad limit" do
      assert {:ok, _} = init(%{"operation" => "list", "store" => "s"})
      assert {:error, [_ | _]} = init(%{"operation" => "list", "store" => "s", "limit" => 0})
      assert {:error, [_ | _]} = init(%{"operation" => "list", "store" => "s", "ttl" => 5})
    end
  end

  describe "invalidate" do
    defp cached(extra \\ %{}) do
      Map.merge(
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{"key" => "${method} ${path}"},
          "id" => "rates",
          "steps" => [
            step("count", %{
              "operation" => "update",
              "store" => "runs",
              "key" => "n",
              "mode" => "increment",
              "create_if_missing" => true
            })
          ]
        },
        extra
      )
    end

    # One pipeline: the invalidate runs when the request asks for it, then
    # the container.
    defp invalidating(tenant, inputs, cache) do
      drop =
        step(
          "drop",
          rows(%{"operation" => "invalidate", "cache" => "rates", "inputs" => inputs}, [
            {"deleted", "gone"},
            {"key", "key"}
          ])
        )

      when_dropping = %{
        "type" => "choice",
        "id" => "dropping",
        "branches" => [
          %{
            "when" => [%{"type" => "header", "name" => "x-drop", "operator" => "exists"}],
            "steps" => [drop]
          }
        ]
      }

      pipeline(tenant, [when_dropping, cache])
    end

    defp go(pipeline, request \\ @request) do
      {result, _log} = with_log(fn -> Runner.run_request(pipeline, request) end)
      result
    end

    defp dropping(request \\ @request), do: %{request | headers: %{"x-drop" => "1"}}

    defp runs(t), do: Store.get(t, {:named, "runs"}, "n") |> elem(1)

    test "drops the entry the container would use, keyed with its inputs", %{tenant: t} do
      p = invalidating(t, %{"method" => "GET"}, cached())
      go(p)
      go(p)
      assert runs(t) == 1

      result = go(p, dropping())
      assert %{"gone" => true, "key" => "GET /orders"} = vars(result)
      # The container after it missed and filled again.
      assert runs(t) == 2
    end

    test "a key the inputs change drops nothing", %{tenant: t} do
      p = invalidating(t, %{"path" => "/other"}, cached())
      go(p)
      assert %{"gone" => false, "key" => "GET /other"} = vars(go(p, dropping()))
      assert runs(t) == 1
    end

    test "works on a named store too, where the entry is under the container's id",
         %{tenant: t} do
      p = invalidating(t, %{}, cached(%{"store" => "rates"}))
      go(p)
      assert %{keys: [%{key: "$cache/rates/GET /orders"}]} = Store.list_keys(t, {:named, "rates"})
      assert %{"gone" => true, "key" => "GET /orders"} = vars(go(p, dropping()))
      assert runs(t) == 2
    end

    test "a dry run deletes nothing", %{tenant: t} do
      p = invalidating(t, %{}, cached())
      go(p)
      result = go(p, dropping() |> Map.put(:pipeline_dry_run, true))
      assert %{deleted: true, skipped: "dry_run"} = outcome(result, "drop").summary
      go(p)
      assert runs(t) == 1
    end

    test "settings: a cache id, no store, no key" do
      assert {:ok, %{operation: :invalidate, cache: "c"}} =
               init(%{"operation" => "invalidate", "cache" => "c"})

      assert {:error, [_]} = init(%{"operation" => "invalidate"})
      assert {:error, [_]} = init(%{"operation" => "invalidate", "cache" => "c", "store" => "s"})
      assert {:error, [_]} = init(%{"operation" => "invalidate", "cache" => "c", "key" => "k"})
      assert {:error, [_]} = init(%{"operation" => "invalidate", "cache" => "c", "inputs" => [1]})
    end
  end
end
