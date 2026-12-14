defmodule Alternera.PluginContractTest do
  @moduledoc """
  Every installed plugin keeps the `Alternera.Plugin` contract: metadata
  the registry and the picker read, settings that prepare once into plain
  data the compiler can embed, and phases that return the declared shapes.
  The checks themselves are the SDK's (`Alternera.Plugin.Test.Contract`),
  the same ones a plugin in another Mix project runs over itself; this file
  runs them over the registry, so a new built-in plugin is checked by being
  registered, and adds what only the registry knows.
  """
  use ExUnit.Case, async: true
  use Alternera.Plugin.Test.Contract

  alias Alternera.Pipelines.PluginRegistry

  # A plugin that needs one setting to mean anything gets it here, by
  # plugin id: a Call names the pipeline it runs, a Return its value, a
  # Validate its schema, a Request what it calls, as whom and where the
  # answer goes, a Rate limit its rate, a Camel step the host and route it
  # calls, a Command step the host and operation.
  @fixtures %{
    "raise_alert" => [
      %{"system" => "erp", "title" => "Orders are not reaching the ERP"},
      %{
        "system" => "erp",
        "title" => "Orders are not reaching the ERP",
        "summary" => "Order ${var.id} failed.",
        "action" => "end"
      }
    ],
    "camel" => [
      %{"direction" => "request", "host" => "erp", "route" => "customer.lookup"},
      %{
        "direction" => "request",
        "host" => "erp",
        "route" => "customer.lookup",
        "source" => %{"in" => "request_body"},
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]
      }
    ],
    "command" => [
      %{"direction" => "request", "host" => "pricing", "operation" => "quote"},
      %{
        "direction" => "request",
        "host" => "pricing",
        "operation" => "quote",
        "source" => %{"in" => "request_body"},
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "quote"}}]
      }
    ],
    "call" => [%{"pipeline_id" => "00000000-0000-0000-0000-000000000002"}],
    "pass_client_identity" => [%{"audience" => "orders-service"}],
    "for_each" => [
      %{
        "pipeline_id" => "00000000-0000-0000-0000-000000000002",
        "each" => %{"in" => "vars", "name" => "list"}
      }
    ],
    "return" => [%{"value" => "x"}, %{"direction" => "response", "value" => "x"}],
    "throttle" => [
      %{"max_concurrent" => 1},
      %{"calls" => 2, "per_ms" => 1000, "on_refusal" => "skip_to_after"}
    ],
    "rate_limit" => [
      %{"requests" => 10, "per_seconds" => 1},
      %{"requests" => 10, "per_seconds" => 60, "burst" => 20, "key" => "${header.x-api-key}"}
    ],
    "circuit_breaker" => [%{}, %{"failures" => 2, "on_refusal" => "skip_to_after"}],
    "response_cache" => [%{}, %{"key" => "${path}", "ttl" => 60, "on_miss" => "fail"}],
    "close" => [%{"of" => "throttle-1"}],
    "store" => [
      %{"operation" => "get", "store" => "s", "key" => "k"},
      %{
        "direction" => "response",
        "operation" => "put",
        "store" => "s",
        "key" => "k",
        "value" => "v"
      }
    ],
    "resource_lookup" => [
      %{
        "resource" => "finance.vat_code",
        "key" => "${var.code}",
        "target" => %{"in" => "vars", "name" => "vat"}
      },
      %{
        "direction" => "response",
        "resource" => "finance.currency",
        "key" => "SEK",
        "default" => nil,
        "targets" => [%{"output" => "found", "to" => %{"in" => "vars", "name" => "found"}}]
      }
    ],
    "validate" => [
      %{"direction" => "request", "schema" => %{"type" => "object"}},
      %{"direction" => "response", "schema" => %{"type" => "object"}}
    ],
    "validate_api" => [
      %{"direction" => "request", "api_definition" => "Shop", "query" => false},
      %{"direction" => "response", "api_definition" => "Shop", "on_invalid" => "continue"}
    ],
    "serve_api" => [
      %{"api_definition" => "Shop"},
      %{"api_definition" => "Shop", "format" => "yaml"}
    ],
    "api_docs" => [
      %{},
      %{
        "api_definitions" => ["Shop"],
        "api_definitions_version" => "draft",
        "try_it_out" => false
      }
    ],
    "anypoint_mq" => [
      %{
        "direction" => "request",
        "operation" => "publish",
        "destination" => "orders",
        "as_client_id" => "00000000-0000-0000-0000-000000000003"
      },
      %{
        "direction" => "request",
        "operation" => "consume",
        "destination" => "orders",
        "as_client_id" => "00000000-0000-0000-0000-000000000003",
        "batch_size" => 5
      }
    ],
    "sqs" => [
      %{
        "direction" => "request",
        "operation" => "send",
        "queue_url" => "https://sqs.eu-north-1.amazonaws.com/123456789012/orders",
        "access_key_id" => "{{AWS_ACCESS_KEY_ID}}",
        "secret_access_key" => "{{secret.AWS_SECRET_ACCESS_KEY}}",
        "as_client_id" => "00000000-0000-0000-0000-000000000003"
      },
      %{
        "direction" => "request",
        "operation" => "receive",
        "queue_url" => "https://sqs.eu-north-1.amazonaws.com/123456789012/orders",
        "as_client_id" => "00000000-0000-0000-0000-000000000003",
        "max_messages" => 5
      }
    ],
    "request" => [
      %{
        "url" => "https://service.example/x",
        "target" => %{"in" => "vars", "name" => "x"},
        "as_client_id" => "00000000-0000-0000-0000-000000000003"
      }
    ]
  }

  # A WebAssembly module step pins a file its tenant stored, which only a
  # host with files can answer: its package runs the same contract over its
  # example and test modules (`alternera_plugin_wasm_module/test` in
  # github.com/10e-ab/alternera-wasm).
  @own_contract ["wasm_module"]

  for plugin <- PluginRegistry.all(), plugin.__plugin__().id not in @own_contract do
    plugin_contract(plugin, settings: Map.get(@fixtures, plugin.__plugin__().id, []))
  end

  test "the registry lists the built-in plugins" do
    ids = Enum.map(PluginRegistry.all(), & &1.__plugin__().id)
    assert "rewrite" in ids
    assert "transform" in ids
    assert "map" in ids
    assert "script" in ids
    assert "configuration" in ids
    assert "validate" in ids
    refute "request_transform" in ids
    refute "response_transform" in ids
  end

  test "Configuration, Authorize, Pass client identity, Rate limit, Serve API definition and Serve API docs stand on the request side only, the pivots at the pivot, the paired steps on their sides; every other plugin anywhere" do
    for plugin <- PluginRegistry.all() do
      expected =
        case plugin.__plugin__().id do
          id
          when id in [
                 "configuration",
                 "authorize",
                 "pass_client_identity",
                 "rate_limit",
                 "serve_api",
                 "api_docs"
               ] ->
            [:request]

          pivot when pivot in ["continue", "upstream"] ->
            [:pivot]

          # A Throttle, Circuit breaker or Response cache step opens in
          # Before, its Close closes in After (`Pipelines.FlowCheck`).
          opener when opener in ["throttle", "circuit_breaker", "response_cache"] ->
            [:request]

          "close" ->
            [:response]

          _other ->
            [:request, :response, :on_error]
        end

      assert plugin.sides() == expected, inspect(plugin)
    end
  end

  test "plugin ids are unique" do
    ids = Enum.map(PluginRegistry.all(), & &1.__plugin__().id)
    assert ids == Enum.uniq(ids)
  end

  # Bare settings prepare into something `inspect/2` writes and
  # `Code.eval_string/1` reads back unchanged: what the compiler embeds.
  test "bare settings survive a round trip through source" do
    for plugin <- PluginRegistry.all(),
        settings <- [%{}, %{"direction" => "request"}, %{"direction" => "response"}],
        {:ok, opts, _skipped} <- [plugin.load(settings)] do
      source = inspect(opts, limit: :infinity, printable_limit: :infinity)
      {read, _binding} = Code.eval_string(source)
      assert read == opts, "#{inspect(plugin)}: #{source}"
    end
  end

  defmodule Silent do
    @moduledoc false
    use Alternera.Plugin, id: "contract_silent", name: "Silent", description: "Says nothing."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "silent"
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  test "a plugin that does not say whether it streams holds the body" do
    assert Alternera.Plugin.streams(Silent, %{}) == {:holds, "not streamable"}
  end

  test "fetch/1 finds each plugin by id and refuses an unknown one" do
    for plugin <- PluginRegistry.all() do
      assert {:ok, ^plugin} = PluginRegistry.fetch(plugin.__plugin__().id)
    end

    assert :error = PluginRegistry.fetch("no_such_plugin")
    assert :error = PluginRegistry.fetch(nil)
  end
end
