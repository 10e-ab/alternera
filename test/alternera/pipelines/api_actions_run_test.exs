defmodule Alternera.Pipelines.ApiActionsRunTest do
  @moduledoc """
  Running a pipeline step that reaches outside (`ApiActions.run_step/2`,
  `forget_step_output/2`, `use_recorded_call/2`), the MCP tool
  `run_pipeline_step` and the JSON:API route `POST …/pipelines/run-step`:
  the one step runs for real against a recorded exchange, its output is
  saved on the pipeline (`step_outputs`), and later previews feed it to the
  steps after it.

  async: false — the forward side is stubbed through the application env.
  """
  use AlterneraWeb.ConnCase, async: false

  require Ash.Query

  alias Alternera.Mcp.PipelinesTools
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.TestHelpers
  alias AlterneraWeb.PipelinesLive.PreviewSetup

  @url "https://service.example/check"

  defmodule StubCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})

      {status, body} =
        Agent.get_and_update(__MODULE__, fn
          [next | rest] -> {next, rest}
          [] -> {{200, ~s({"ok":"ran"})}, []}
        end)

      {:ok,
       %{
         status: status,
         headers: [{"content-type", "application/json"}],
         body: body,
         exchange_id: "child-exchange-1"
       }}
    end
  end

  setup do
    previous = Application.get_env(:alternera, :forward_call)
    Application.put_env(:alternera, :forward_call, StubCall)

    start_supervised!(%{
      id: StubCall,
      start: {Agent, :start_link, [fn -> [] end, [name: StubCall]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera, :forward_call, previous),
        else: Application.delete_env(:alternera, :forward_call)
    end)

    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.member_with_key(tenant, :tenant_admin)

    client =
      TestHelpers.create_client(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    exchange = exchange(tenant, "https://runs.example.test/orders/7", ~s({"ok":true}))
    pipeline = create_pipeline(tenant, client, exchange)

    {:ok,
     tenant: tenant,
     admin: admin,
     client: client,
     exchange: exchange,
     pipeline: pipeline,
     context: %{actor: admin, tenant: tenant.id}}
  end

  defp exchange(tenant, url, response_body, extra \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: url,
          status_code: 200,
          request_headers: %{},
          response_headers: %{"content-type" => "application/json"},
          response_text_body: response_body,
          response_content_type: "application/json",
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        },
        extra
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp request_step(client, url \\ @url) do
    %{
      "id" => "call-1",
      "plugin" => "request",
      "settings" => %{
        "url" => url,
        "target" => %{"in" => "vars", "name" => "checked"},
        "as_client_id" => client.id
      }
    }
  end

  # The pivot that sends the request on to the upstream.
  @upstream %{"id" => "upstream", "type" => "upstream"}

  @rewrite %{
    "id" => "rewrite-1",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  defp create_pipeline(tenant, client, exchange) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "run #{System.unique_integer([:positive])}",
      host_pattern: "runs.example.test",
      source_exchange_id: exchange.id,
      before: [request_step(client), @rewrite],
      implementation: [@upstream]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp outputs(pipeline, tenant) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline.id)
    |> Ash.Query.ensure_selected([:step_outputs])
    |> Ash.read_one!(authorize?: false, tenant: tenant.id)
    |> Map.fetch!(:step_outputs)
  end

  defp step_outcome(result, id),
    do: Enum.find(result.request_outcomes, &(Map.get(&1, :id) == id))

  # A refusal: `Ash.Error.Forbidden` or one of its kinds (a policy's).
  defp forbidden?(%Ash.Error.Forbidden{}), do: true
  defp forbidden?(%Ash.Error.Forbidden.Policy{}), do: true
  defp forbidden?(_other), do: false

  defp script(entries), do: Agent.update(StubCall, fn _ -> entries end)

  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()

  describe "run_step/2" do
    test "a tenant admin runs the step: one call, output saved, the preview reuses it",
         %{pipeline: pipeline, tenant: tenant, exchange: exchange, context: context} do
      assert {:ok, result} =
               ApiActions.run_step(%{pipeline_id: pipeline.id, step_id: "call-1"}, context)

      assert_received {:called, %{url: @url}}
      refute_received {:called, _}

      assert result.run == %{
               step_id: "call-1",
               writes_kept: true,
               exchange_id: "child-exchange-1"
             }

      assert result.exchange == %{id: exchange.id}
      assert result |> Jason.encode!() |> is_binary()

      saved = step_outcome(result, "call-1").summary.saved_output
      assert saved.stale? == false
      assert saved.source == "run"
      assert saved.status == 200
      assert saved.writes_kept? == true

      assert %{"call-1" => entry} = outputs(pipeline, tenant)
      assert "hmac-sha256:" <> _ = entry["fingerprint"]
      assert entry["source"] == "run"
      assert entry["plugin"] == "request"
      assert entry["exchange_id"] == "child-exchange-1"
      assert entry["preview_exchange_id"] == exchange.id
      assert entry["ran_by_user_id"] == to_string(context.actor.id)
      assert %{"request" => %{"url" => @url}, "response" => %{"status" => 200}} = entry["record"]
      assert [[%{"in" => "vars", "name" => "checked"}, value]] = entry["writes"]
      assert plain(value) == %{"ok" => "ran"}
    end

    test "refused for a member who may not edit the pipeline, before anything is sent",
         %{pipeline: pipeline, tenant: tenant} do
      viewer = TestHelpers.member_with_key(tenant, :log_viewer)

      assert {:error, error} =
               ApiActions.run_step(
                 %{pipeline_id: pipeline.id, step_id: "call-1"},
                 %{actor: viewer, tenant: tenant.id}
               )

      assert forbidden?(error)

      refute_received {:called, _}
      assert outputs(pipeline, tenant) == %{}
    end

    test "a step the pipeline does not have, or one that does not reach outside",
         %{pipeline: pipeline, tenant: tenant, context: context} do
      assert {:error, %Ash.Error.Action.InvalidArgument{field: :step_id}} =
               ApiActions.run_step(%{pipeline_id: pipeline.id, step_id: "nope"}, context)

      assert {:error, %Ash.Error.Action.InvalidArgument{field: :step_id} = error} =
               ApiActions.run_step(%{pipeline_id: pipeline.id, step_id: "rewrite-1"}, context)

      assert Exception.message(error) =~ "does not reach outside"
      refute_received {:called, _}
      assert outputs(pipeline, tenant) == %{}
    end

    test "without a stored pipeline: an invalid argument", %{context: context} do
      assert {:error, %Ash.Error.Action.InvalidArgument{field: :pipeline_id}} =
               ApiActions.run_step(%{step_id: "call-1"}, context)

      refute_received {:called, _}
    end

    test "a failed run saves nothing and answers run nil",
         %{pipeline: pipeline, tenant: tenant, context: context} do
      script([{500, "boom"}])

      assert {:ok, result} =
               ApiActions.run_step(%{pipeline_id: pipeline.id, step_id: "call-1"}, context)

      assert_received {:called, _}
      assert result.run == nil
      assert step_outcome(result, "call-1").outcome == "failed"
      assert outputs(pipeline, tenant) == %{}
    end
  end

  describe "preview/2 after a run" do
    test "reuses the saved output, and marks it stale once the call changes",
         %{pipeline: pipeline, tenant: tenant, client: client, context: context} do
      assert {:ok, %{run: %{step_id: "call-1"}}} =
               ApiActions.run_step(%{pipeline_id: pipeline.id, step_id: "call-1"}, context)

      assert_received {:called, _}

      assert {:ok, result} = ApiActions.preview(%{pipeline_id: pipeline.id}, context)
      refute_received {:called, _}
      saved = step_outcome(result, "call-1").summary.saved_output
      assert saved.stale? == false

      pipeline
      |> Ash.Changeset.for_update(:update, %{
        before: [request_step(client, "https://service.example/other"), @rewrite]
      })
      |> Ash.update!(actor: context.actor, tenant: tenant.id)

      # The step id is unchanged: the prune keeps the entry.
      assert %{"call-1" => _} = outputs(pipeline, tenant)

      assert {:ok, result} = ApiActions.preview(%{pipeline_id: pipeline.id}, context)
      refute_received {:called, _}
      assert step_outcome(result, "call-1").summary.saved_output.stale? == true
    end

    test "a step removed by an update loses its saved output",
         %{pipeline: pipeline, tenant: tenant, context: context} do
      assert {:ok, _} =
               ApiActions.run_step(%{pipeline_id: pipeline.id, step_id: "call-1"}, context)

      pipeline
      |> Ash.Changeset.for_update(:update, %{before: [@rewrite]})
      |> Ash.update!(actor: context.actor, tenant: tenant.id)

      assert outputs(pipeline, tenant) == %{}
    end
  end

  describe "forget_step_output/2" do
    test "drops the entry; a second call has nothing to forget",
         %{pipeline: pipeline, tenant: tenant, context: context} do
      assert {:ok, _} =
               ApiActions.run_step(%{pipeline_id: pipeline.id, step_id: "call-1"}, context)

      args = %{pipeline_id: pipeline.id, step_id: "call-1"}

      assert {:ok, %{step_id: "call-1", forgotten: true}} =
               ApiActions.forget_step_output(args, context)

      assert outputs(pipeline, tenant) == %{}

      assert {:ok, %{step_id: "call-1", forgotten: false}} =
               ApiActions.forget_step_output(args, context)
    end

    test "refused for a log viewer", %{pipeline: pipeline, tenant: tenant} do
      viewer = TestHelpers.member_with_key(tenant, :log_viewer)

      assert {:error, error} =
               ApiActions.forget_step_output(
                 %{pipeline_id: pipeline.id, step_id: "call-1"},
                 %{actor: viewer, tenant: tenant.id}
               )

      assert forbidden?(error)
    end
  end

  describe "use_recorded_call/2" do
    test "saves the call live traffic recorded, sending nothing",
         %{pipeline: pipeline, tenant: tenant, exchange: exchange, context: context} do
      call =
        exchange(tenant, @url, ~s({"ok":"recorded"}), %{
          status_code: 201,
          response_storage_type: :inline_text
        })

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [%{id: "call-1", summary: %{calls: [%{exchange_id: call.id}]}}]
        }
      })

      assert ApiActions.recorded_calls(pipeline.id, exchange.id, context.actor, tenant.id) ==
               %{"call-1" => call.id}

      assert {:ok, result} =
               ApiActions.use_recorded_call(
                 %{pipeline_id: pipeline.id, step_id: "call-1"},
                 context
               )

      refute_received {:called, _}
      assert %{step_id: "call-1", exchange_id: call_id} = result.run
      assert call_id == call.id

      assert %{"call-1" => entry} = outputs(pipeline, tenant)
      assert entry["source"] == "recorded"
      assert entry["exchange_id"] == call.id
      assert entry["writes_kept"] == true
      assert [[%{"in" => "vars", "name" => "checked"}, value]] = entry["writes"]
      assert plain(value) == %{"ok" => "recorded"}

      # Saved under the fingerprint the preview resolves now: current.
      saved = step_outcome(result, "call-1").summary.saved_output
      assert saved.stale? == false
      assert saved.source == "recorded"
      assert saved.status == 201
    end

    test "an Implementation's own step that writes the response it makes",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      # Its settings are valid only in the answer direction the runner
      # prepares them with; as stored they would be a request step that
      # writes a response that does not exist yet.
      step =
        client
        |> request_step()
        |> put_in(["settings", "target"], %{"in" => "response_body"})

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "answers #{System.unique_integer([:positive])}",
          host_pattern: "runs.example.test",
          source_exchange_id: exchange.id,
          implementation: [step]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      call = exchange(tenant, @url, ~s({"ok":"recorded"}), %{response_storage_type: :inline_text})

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        summary: %{steps: [%{id: "call-1", summary: %{calls: [%{exchange_id: call.id}]}}]}
      })

      assert {:ok, %{run: %{step_id: "call-1"}}} =
               ApiActions.use_recorded_call(
                 %{pipeline_id: pipeline.id, step_id: "call-1"},
                 context
               )

      refute_received {:called, _}
      assert %{"call-1" => %{"source" => "recorded"}} = outputs(pipeline, tenant)
    end

    test "without an execution for the exchange: an invalid argument",
         %{pipeline: pipeline, tenant: tenant, context: context} do
      assert {:error, %Ash.Error.Action.InvalidArgument{field: :step_id}} =
               ApiActions.use_recorded_call(
                 %{pipeline_id: pipeline.id, step_id: "call-1"},
                 context
               )

      refute_received {:called, _}
      assert outputs(pipeline, tenant) == %{}
    end
  end

  # A pipeline whose one step, `call-1`, is a Request step.
  defp recorded_callee(tenant, client, name) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "#{name} #{System.unique_integer([:positive])}",
      host_pattern: "callee.example.test",
      implementation: [request_step(client)]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "preview/2 against an exchange whose calls were recorded" do
    test "a step with no saved output takes the call it made there, sending and saving nothing",
         %{pipeline: pipeline, tenant: tenant, exchange: exchange, context: context} do
      call = exchange(tenant, @url, ~s({"ok":"recorded"}), %{response_storage_type: :inline_text})

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        summary: %{steps: [%{id: "call-1", summary: %{calls: [%{exchange_id: call.id}]}}]}
      })

      assert {:ok, result} = ApiActions.preview(%{pipeline_id: pipeline.id}, context)
      refute_received {:called, _}

      saved = step_outcome(result, "call-1").summary.saved_output
      assert saved.source == "recorded"
      assert Jason.decode!(result.variables.vars["checked"]) == %{"ok" => "recorded"}
      assert outputs(pipeline, tenant) == %{}
    end

    # A preview shows what the recorded exchange did with the call it made,
    # whatever its status: only a pipeline test's stub fails the step.
    test "a recorded call the step would not take is replayed all the same",
         %{pipeline: pipeline, tenant: tenant, exchange: exchange, context: context} do
      call =
        exchange(tenant, @url, ~s({"ok":"refused"}), %{
          response_storage_type: :inline_text,
          status_code: 500
        })

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        summary: %{steps: [%{id: "call-1", summary: %{calls: [%{exchange_id: call.id}]}}]}
      })

      assert {:ok, result} = ApiActions.preview(%{pipeline_id: pipeline.id}, context)
      refute_received {:called, _}

      outcome = step_outcome(result, "call-1")
      assert to_string(outcome.outcome) == "applied"
      assert outcome.summary.saved_output.status == 500
      refute Map.has_key?(outcome.summary, :attempts)
      assert Jason.decode!(result.variables.vars["checked"]) == %{"ok" => "refused"}
    end

    test "a called pipeline's step takes the call it made inside the Call",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      call = exchange(tenant, @url, ~s({"ok":"inside"}), %{response_storage_type: :inline_text})

      callee =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "callee #{System.unique_integer([:positive])}",
          host_pattern: "callee.example.test",
          implementation: [
            put_in(request_step(client), ["settings", "target"], %{
              "in" => "vars",
              "name" => "found"
            })
          ]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      caller =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "caller #{System.unique_integer([:positive])}",
          host_pattern: "runs.example.test",
          source_exchange_id: exchange.id,
          before: [
            %{
              "id" => "get",
              "plugin" => "call",
              "settings" => %{
                "pipeline_id" => callee.id,
                "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "got"}}]
              }
            }
          ],
          implementation: [@upstream]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: caller.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "get",
              plugin: "call",
              calls: [
                %{id: "call-1", plugin: "request", summary: %{calls: [%{exchange_id: call.id}]}}
              ]
            }
          ]
        }
      })

      outputs =
        ApiActions.recorded_outputs(
          %{id: caller.id, before: caller.before, implementation: caller.implementation},
          exchange.id,
          context.actor,
          tenant.id
        )

      assert %{"call-1" => %{"source" => "recorded"}} = outputs[callee.id]

      assert {:ok, result} = ApiActions.preview(%{pipeline_id: caller.id}, context)
      refute_received {:called, _}
      assert Jason.decode!(result.variables.vars["got"]) == %{"ok" => "inside"}
    end

    # The callee's editor, opened from its caller's on the same exchange: the
    # callee has no execution of its own, the caller's Call step recorded
    # the calls it made.
    test "a callee previewed on its own takes the calls it made inside the caller's Call",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      call = exchange(tenant, @url, ~s({"ok":"inside"}), %{response_storage_type: :inline_text})
      callee = recorded_callee(tenant, client, "callee alone")
      other = recorded_callee(tenant, client, "not called")

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: Ecto.UUID.generate(),
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "get",
              plugin: "call",
              summary: %{pipeline_id: callee.id},
              calls: [
                %{id: "call-1", plugin: "request", summary: %{calls: [%{exchange_id: call.id}]}}
              ]
            }
          ]
        }
      })

      assert ApiActions.recorded_calls(callee.id, exchange.id, context.actor, tenant.id) ==
               %{"call-1" => call.id}

      outputs = ApiActions.recorded_outputs(callee, exchange.id, context.actor, tenant.id)
      assert %{"call-1" => %{"source" => "recorded"}} = outputs[callee.id]

      assert ApiActions.recorded_calls(other.id, exchange.id, context.actor, tenant.id) == %{}
      assert ApiActions.recorded_outputs(other, exchange.id, context.actor, tenant.id) == %{}
    end

    # The flow view's and the editor's dry run of a called pipeline on its
    # own (`PreviewSetup`): it has no execution of its own on the exchange,
    # its calls are under its caller's Call step. Found broken in use: the
    # preview ran no step at all.
    test "a called pipeline previewed on its own takes the calls its caller's Call recorded",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      call = exchange(tenant, @url, ~s({"ok":"inside"}), %{response_storage_type: :inline_text})
      callee = recorded_callee(tenant, client, "called alone")

      caller =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "caller #{System.unique_integer([:positive])}",
          host_pattern: "runs.example.test",
          before: [
            %{"id" => "get", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
          ],
          implementation: [@upstream]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: caller.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "get",
              plugin: "call",
              summary: %{pipeline_id: callee.id},
              calls: [
                %{id: "call-1", plugin: "request", summary: %{calls: [%{exchange_id: call.id}]}}
              ]
            }
          ]
        }
      })

      pipeline = PreviewSetup.pipeline(callee, callee)

      outputs =
        PreviewSetup.load_recorded_outputs(pipeline, exchange.id, context.actor, tenant.id)

      assert %{"call-1" => %{"source" => "recorded"}} = outputs[callee.id]

      # The dry run of it alone then runs its Request on that call: nothing is sent.
      setup = PreviewSetup.load(exchange.id, pipeline, context.actor, tenant.id)
      assert {:ok, result} = PreviewSetup.run(pipeline, setup, context.actor, tenant.id)
      refute_received {:called, _}

      assert %{outcome: :applied} =
               Enum.find(PreviewSetup.outcomes(result), &(Map.get(&1, :id) == "call-1"))
    end

    test "a Call step pointed elsewhere since keeps its calls under the pipeline it called",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      call = exchange(tenant, @url, ~s({"ok":"then"}), %{response_storage_type: :inline_text})
      called = recorded_callee(tenant, client, "called then")
      now = recorded_callee(tenant, client, "called now")

      # The step calls `now` today; the exchange went through `called`.
      caller = %{
        id: Ecto.UUID.generate(),
        before: [%{"id" => "get", "plugin" => "call", "settings" => %{"pipeline_id" => now.id}}],
        implementation: [@upstream]
      }

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: caller.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "get",
              plugin: "call",
              summary: %{pipeline_id: called.id},
              calls: [
                %{id: "call-1", plugin: "request", summary: %{calls: [%{exchange_id: call.id}]}}
              ]
            }
          ]
        }
      })

      outputs = ApiActions.recorded_outputs(caller, exchange.id, context.actor, tenant.id)

      assert %{"call-1" => %{"source" => "recorded"}} = outputs[called.id]
      refute Map.has_key?(outputs, now.id)
    end

    # A Script's `pipeline.call` records as the runner writes it: the
    # script's entry is no call, its `calls` hold one entry per call it
    # made (outcome `called`, the callee in the summary), each with the
    # callee's steps under its own `calls`. Found broken in use: the walk
    # only went into Call and For each entries, so every Request step a
    # script's callee held ran dry ("would call") and the script after it
    # read nil.
    defp script_call_entry(step_id, callee_id, callee_steps),
      do: %{
        id: step_id,
        plugin: "script",
        outcome: "called",
        summary: %{pipeline_id: callee_id},
        calls: callee_steps
      }

    defp recorded_request(call),
      do: %{id: "call-1", plugin: "request", summary: %{calls: [%{exchange_id: call.id}]}}

    test "a pipeline a Script called takes the calls it made inside the script's pipeline.call",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      call = exchange(tenant, @url, ~s({"ok":"scripted"}), %{response_storage_type: :inline_text})
      callee = recorded_callee(tenant, client, "script callee")

      caller =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "script caller #{System.unique_integer([:positive])}",
          host_pattern: "runs.example.test",
          source_exchange_id: exchange.id,
          before: [
            %{
              "id" => "rows",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => ~s|return pipeline.call("#{callee.id}")|,
                "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "r"}}]
              }
            }
          ],
          implementation: [@upstream]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: caller.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "rows",
              plugin: "script",
              outcome: "applied",
              calls: [script_call_entry("rows", callee.id, [recorded_request(call)])]
            }
          ]
        }
      })

      outputs =
        ApiActions.recorded_outputs(
          %{id: caller.id, before: caller.before, implementation: caller.implementation},
          exchange.id,
          context.actor,
          tenant.id
        )

      assert %{"call-1" => %{"source" => "recorded"}} = outputs[callee.id]

      # The preview runs the callee's Request on that call, sending nothing.
      assert {:ok, result} = ApiActions.preview(%{pipeline_id: caller.id}, context)
      refute_received {:called, _}

      assert [%{calls: [request]}] = step_outcome(result, "rows").calls
      assert request.id == "call-1"
      assert request.summary.saved_output.source == "recorded"
    end

    # A script that calls the same pipeline more than once: each of its
    # calls took its own response, and the preview replays them in that
    # order; a call past the recorded ones takes the last.
    test "a pipeline a Script called several times takes each call's own response, in order",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      first = exchange(tenant, @url, ~s({"n":1}), %{response_storage_type: :inline_text})
      second = exchange(tenant, @url, ~s({"n":2}), %{response_storage_type: :inline_text})
      callee = recorded_callee(tenant, client, "called twice")

      caller =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "loop caller #{System.unique_integer([:positive])}",
          host_pattern: "runs.example.test",
          source_exchange_id: exchange.id,
          before: [
            %{
              "id" => "rows",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => """
                local seen = {}
                for i = 1, 3 do
                  local r = pipeline.call("#{callee.id}")
                  seen[i] = r
                end
                return seen
                """,
                "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "seen"}}]
              }
            }
          ],
          implementation: [@upstream]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: caller.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "rows",
              plugin: "script",
              outcome: "applied",
              calls: [
                script_call_entry("rows", callee.id, [recorded_request(first)]),
                script_call_entry("rows", callee.id, [recorded_request(second)])
              ]
            }
          ]
        }
      })

      outputs = ApiActions.recorded_outputs(caller, exchange.id, context.actor, tenant.id)
      assert [%{"source" => "recorded"}, %{"source" => "recorded"}] = outputs[callee.id]["call-1"]

      assert {:ok, result} = ApiActions.preview(%{pipeline_id: caller.id}, context)
      refute_received {:called, _}
      # The first two calls take the two recorded responses; the third,
      # past them, takes the last again.
      assert Jason.decode!(result.variables.vars["seen"]) == [
               %{"n" => 1},
               %{"n" => 2},
               %{"n" => 2}
             ]
    end

    test "a pipeline a For each called takes each element's own response, in order",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      first = exchange(tenant, @url, ~s({"n":1}), %{response_storage_type: :inline_text})
      second = exchange(tenant, @url, ~s({"n":2}), %{response_storage_type: :inline_text})
      callee = recorded_callee(tenant, client, "each element")

      caller = %{
        id: Ecto.UUID.generate(),
        before: [
          %{
            "id" => "loop",
            "type" => "for_each",
            "settings" => %{
              "pipeline_id" => callee.id,
              "each" => %{"in" => "vars", "name" => "list"}
            }
          }
        ],
        implementation: [@upstream]
      }

      item = fn index, call ->
        %{
          id: "loop",
          plugin: "for_each",
          outcome: "called",
          summary: %{pipeline_id: callee.id, item: index},
          calls: [recorded_request(call)]
        }
      end

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: caller.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "loop",
              plugin: "for_each",
              outcome: "called",
              summary: %{pipeline_id: callee.id},
              calls: [item.(0, first), item.(1, second)]
            }
          ]
        }
      })

      outputs = ApiActions.recorded_outputs(caller, exchange.id, context.actor, tenant.id)

      assert [one, two] = outputs[callee.id]["call-1"]
      assert one["source"] == "recorded" and two["source"] == "recorded"
      refute one == two
    end

    test "a callee reached through a Call and then a Script finds the calls it made",
         %{tenant: tenant, client: client, exchange: exchange, context: context} do
      call = exchange(tenant, @url, ~s({"ok":"deep"}), %{response_storage_type: :inline_text})
      line = recorded_callee(tenant, client, "line")

      rows =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "rows #{System.unique_integer([:positive])}",
          host_pattern: "callee.example.test",
          implementation: [
            %{
              "id" => "rows",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => ~s|pipeline.call("#{line.id}")\nreturn nil|
              }
            }
          ]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # POST → Call `create-rows` → rows pipeline → Script `rows` →
      # pipeline.call → line pipeline → Request `call-1`.
      caller = %{
        id: Ecto.UUID.generate(),
        before: [
          %{"id" => "create-rows", "plugin" => "call", "settings" => %{"pipeline_id" => rows.id}}
        ],
        implementation: [@upstream]
      }

      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: caller.id,
        exchange_id: exchange.id,
        summary: %{
          steps: [
            %{
              id: "create-rows",
              plugin: "call",
              outcome: "called",
              summary: %{pipeline_id: rows.id},
              calls: [
                %{
                  id: "rows",
                  plugin: "script",
                  outcome: "applied",
                  calls: [script_call_entry("rows", line.id, [recorded_request(call)])]
                }
              ]
            }
          ]
        }
      })

      # The outer pipeline's preview replays it under the line pipeline.
      outputs = ApiActions.recorded_outputs(caller, exchange.id, context.actor, tenant.id)
      assert %{"call-1" => %{"source" => "recorded"}} = outputs[line.id]
      refute Map.has_key?(outputs, rows.id)

      # The line pipeline's editor, connected to the exchange: it has no
      # execution of its own there.
      assert ApiActions.recorded_calls(line.id, exchange.id, context.actor, tenant.id) ==
               %{"call-1" => call.id}

      outputs = ApiActions.recorded_outputs(line, exchange.id, context.actor, tenant.id)
      assert %{"call-1" => %{"source" => "recorded"}} = outputs[line.id]

      # "Use the recorded call" saves it as the step's output.
      assert {:ok, %{run: %{step_id: "call-1", exchange_id: call_id}}} =
               ApiActions.use_recorded_call(
                 %{pipeline_id: line.id, step_id: "call-1", exchange_id: exchange.id},
                 context
               )

      assert call_id == call.id
      refute_received {:called, _}
    end
  end

  describe "the MCP tool run_pipeline_step" do
    test "runs the step for a tenant admin, refuses a log viewer",
         %{pipeline: pipeline, tenant: tenant} do
      run = fn role ->
        actor = TestHelpers.member_with_key(tenant, role)

        PipelinesTools
        |> Ash.ActionInput.for_action(
          :run_pipeline_step,
          %{pipeline_id: pipeline.id, step_id: "call-1"},
          actor: actor,
          tenant: tenant.id
        )
        |> Ash.run_action()
      end

      assert {:error, error} = run.(:log_viewer)
      assert forbidden?(error)
      refute_received {:called, _}

      assert {:ok, %{run: %{step_id: "call-1", writes_kept: true}}} = run.(:tenant_admin)
      assert_received {:called, %{url: @url}}
      assert %{"call-1" => _} = outputs(pipeline, tenant)
    end

    test "the new tools are MCP tools" do
      names = Alternera.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)

      for tool <-
            ~w(run_pipeline_step forget_pipeline_step_output use_recorded_pipeline_call)a do
        assert tool in names
      end
    end
  end

  describe "POST /api/tenants/:tenant_id/pipelines/run-step" do
    defp key(tenant, role) do
      user = TestHelpers.create_user()
      TestHelpers.create_membership(user, tenant, Atom.to_string(role))

      {:ok, key} =
        Alternera.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: user.id,
            name: "run",
            role: role,
            expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
          },
          authorize?: false
        )
        |> Ash.create()

      key.__metadata__[:plaintext_api_key]
    end

    defp post_run(conn, key, tenant_id, data) do
      conn
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/vnd.api+json")
      |> post("/api/tenants/#{tenant_id}/pipelines/run-step", Jason.encode!(%{data: data}))
    end

    test "runs the step and answers plain JSON", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant
    } do
      conn =
        post_run(conn, key(tenant, :tenant_admin), tenant.id, %{
          pipeline_id: pipeline.id,
          step_id: "call-1"
        })

      assert %{"run" => %{"step_id" => "call-1", "writes_kept" => true}} =
               json_response(conn, 201)

      assert_received {:called, %{url: @url}}
      assert %{"call-1" => _} = outputs(pipeline, tenant)
    end

    test "a log viewer is refused and nothing is sent", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant
    } do
      conn =
        post_run(conn, key(tenant, :log_viewer), tenant.id, %{
          pipeline_id: pipeline.id,
          step_id: "call-1"
        })

      assert conn.status == 403
      refute_received {:called, _}
      assert outputs(pipeline, tenant) == %{}
    end
  end
end
