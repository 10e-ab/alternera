defmodule Alternera.Pipelines.SecretPartsTest do
  @moduledoc """
  The parts of an exchange a step can leave a stamped secret reference in
  (`Pipelines.SecretParts`), decided from its plugin, settings and
  direction when the step is prepared, and noted by the runner as the step
  runs (`ExchangeMetadata`'s `secrets`).
  """
  use Alternera.DataCase, async: true

  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers, only: [create_tenant: 0]

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.SecretParts
  alias Alternera.Pipelines.WireSecrets

  @secret %{plain: [], secret: ["TOKEN"]}
  @none %{plain: [], secret: []}

  defp rewrite(type, key, value),
    do: %{"rewrites" => [%{"type" => type, key => %{"X-Key" => value}}]}

  describe "of/4" do
    test "a Rewrite's header value with a secret writes the request headers" do
      settings = rewrite("headers", "set", "{{secret.TOKEN}}")

      assert SecretParts.of("rewrite", settings, "request", @secret) ==
               %{secret: [:request_headers], writes: [:request_headers]}
    end

    test "a Rewrite's query value with a secret writes the URL" do
      settings = rewrite("query", "add", "{{secret.TOKEN}}")
      assert SecretParts.of("rewrite", settings, "request", @secret).secret == [:url]
    end

    test "a Rewrite with no secret stamps nothing, but writes what it rewrites" do
      settings = rewrite("headers", "set", "{{PLAIN}}")
      assert SecretParts.of("rewrite", settings, "request", @none).secret == []
      assert SecretParts.of("rewrite", settings, "request", @none).writes == [:request_headers]
    end

    test "a response Rewrite never stamps (it keeps secrets from the client)" do
      settings = rewrite("headers", "set", "{{secret.TOKEN}}")

      assert SecretParts.of("rewrite", settings, "response", @secret) ==
               %{secret: [], writes: [:response_headers]}
    end

    test "a Transform writes its target, or its own body" do
      on_body = %{"actions" => [%{"action" => "json_set", "value" => "{{secret.TOKEN}}"}]}

      assert SecretParts.of("transform", on_body, "response", @secret).secret ==
               [:response_body, :variables]

      to_header = Map.put(on_body, "target", %{"in" => "request_headers", "name" => "X"})

      assert SecretParts.of("transform", to_header, "request", @secret).secret ==
               [:request_headers, :variables]
    end

    test "a Script stamps where its target is, when it reads a secret, even by a computed name" do
      literal = %{"source" => ~s[return tenant.secret("TOKEN")]}
      dynamic = %{"source" => ~s[return tenant.secret(name)], "target" => %{"in" => "query"}}
      plain = %{"source" => ~s[return "x"]}

      assert SecretParts.of("script", literal, "request", @none).secret ==
               [:request_body, :variables]

      assert SecretParts.of("script", dynamic, "request", @none).secret == [:url, :variables]
      assert SecretParts.of("script", plain, "request", @none).secret == []
    end

    test "Respond, Fail and a Request step stamp nothing in this exchange" do
      for id <- ["respond", "fail", "request"] do
        assert SecretParts.of(id, %{}, "request", @secret).secret == []
      end
    end

    # Its outputs go only through its To rows (`call/3`), as a Call step's do.
    test "a Validate JSON step answers its parts itself: its To rows" do
      settings = %{
        "schema" => %{"type" => "object"},
        "targets" => [
          %{"output" => "valid", "to" => %{"in" => "response_headers", "name" => "X"}}
        ]
      }

      writes = [:response_headers]
      refute "validate" in SecretParts.known_plugins()

      assert SecretParts.of("validate", settings, "request", @none) == %{
               secret: [],
               writes: writes
             }

      assert SecretParts.of("validate", settings, "request", @secret).secret == writes
      assert SecretParts.of("validate", settings, "request", :unknown).secret == writes
    end

    test "an Amazon SQS step's revealed key lands nowhere; its To rows are what it writes" do
      settings = %{
        "operation" => "receive",
        "queue_url" => "https://sqs.eu-north-1.amazonaws.com/1/orders",
        "access_key_id" => "AKIDEXAMPLE",
        "secret_access_key" => "{{secret.TOKEN}}",
        "as_client_id" => "00000000-0000-0000-0000-000000000003",
        "targets" => [%{"output" => "messages", "to" => %{"in" => "vars", "name" => "m"}}]
      }

      refs = Runner.var_refs(Alternera.Plugins.Sqs, settings)
      assert refs.secret == ["TOKEN"]

      # The key is read to sign the call, a `reveal: true` field, and is
      # written into no part of this exchange.
      assert SecretParts.of("sqs", settings, "request", refs) == %{
               secret: [],
               writes: [:variables]
             }

      # A Configuration step may fill a field (`:unknown`): its To rows.
      assert SecretParts.of("sqs", settings, "request", :unknown).secret == [:variables]
    end

    test "settings whose references cannot be read count as writing a secret" do
      settings = %{"actions" => []}
      assert SecretParts.of("transform", settings, "request", :unknown).secret != []
    end

    test "a plugin this module does not know writes every part of its direction" do
      # With no secret in its settings too: it may reach one without a template.
      assert SecretParts.of("future", %{}, "response", @none) ==
               SecretParts.of("future", %{}, "response", @secret)

      assert SecretParts.of("future", %{}, "response", @secret) == %{
               secret: [:response_headers, :response_body, :variables],
               writes: [:response_headers, :response_body, :variables]
             }
    end
  end

  describe "every plugin" do
    # A step can only stamp a part it reports: an exchange that names no
    # part is never searched for a token (`WireSecrets`). These two guard
    # against a plugin that writes a secret without saying where.

    test "has a rule of its own" do
      for module <- PluginRegistry.all() do
        id = module.__plugin__().id

        # A plugin from another project answers `writes/2` instead.
        assert id in SecretParts.known_plugins() or function_exported?(module, :writes, 2),
               "plugin #{id} has no rule in Pipelines.SecretParts and answers no writes/2: " <>
                 "decide which parts it can write a secret into (`secret`) and which it " <>
                 "writes (`writes`)"
      end
    end

    # Settings that put a secret reference wherever each plugin takes a
    # template, so its own `templates/1` says whether it takes a secret.
    @secret_settings %{
      "rewrite" => %{
        "rewrites" => [
          %{"type" => "headers", "set" => %{"X-Key" => "{{secret.TOKEN}}"}},
          %{"type" => "query", "add" => %{"k" => "{{secret.TOKEN}}"}}
        ]
      },
      "transform" => %{
        "actions" => [%{"action" => "json_set", "field" => "t", "value" => "{{secret.TOKEN}}"}]
      },
      "set" => %{
        "values" => [
          %{"to" => %{"in" => "vars", "name" => "t"}, "value" => "{{secret.TOKEN}}"}
        ]
      },
      "script" => %{"source" => ~s[return tenant.secret("TOKEN")]},
      "map" => %{},
      "validate" => %{},
      "validate_api" => %{"api_definition" => "Shop"},
      "serve_api" => %{"api_definition" => "Shop"},
      "api_docs" => %{},
      "request" => %{
        "url" => "http://svc/{{secret.TOKEN}}",
        "headers" => [%{"name" => "X", "value" => "{{secret.TOKEN}}"}]
      },
      "respond" => %{"status" => 200, "body" => "{{secret.TOKEN}}"},
      "fail" => %{"type" => "x", "message" => "{{secret.TOKEN}}"},
      "configuration" => %{},
      # Authorize takes no settings.
      "authorize" => %{},
      # Pass client identity's audience is no template: a secret reference in it
      # is sent as written, never resolved.
      "pass_client_identity" => %{"audience" => "{{secret.TOKEN}}"},
      "call" => %{},
      "for_each" => %{},
      # Their input templates take plain variables only.
      "camel" => %{},
      "command" => %{},
      "javascript" => %{"source" => ~s[return tenant.secret("TOKEN")]},
      "lua54" => %{"source" => ~s[return tenant.secret("TOKEN")]},
      # A bound secret is read through a host call, as JavaScript's
      # tenant.secret is: a reference, never a template.
      "wasm_module" => %{"bindings" => %{"secrets" => %{"api_key" => "TOKEN"}}},
      "return" => %{"value" => "{{secret.TOKEN}}"},
      # Refuses a secret in its templates (`Plugins.Store`).
      "store" => %{
        "operation" => "put",
        "store" => "s",
        "key" => "k",
        "value" => "{{secret.TOKEN}}"
      },
      # Its key is a plain template: a secret there is not resolved.
      "resource_lookup" => %{
        "resource" => "finance.vat_code",
        "key" => "{{secret.TOKEN}}",
        "target" => %{"in" => "vars", "name" => "vat"}
      },
      # The exchange guards, Close and the pivots read no template.
      "throttle" => %{"max_concurrent" => 1},
      # Its key resolves with no secret (`allow_secret?: false`).
      "rate_limit" => %{"requests" => 1, "per_seconds" => 1, "key" => "{{secret.TOKEN}}"},
      "circuit_breaker" => %{},
      "response_cache" => %{},
      "close" => %{"of" => "t"},
      # Its title and summary become an alert's text, never a secret's place.
      "raise_alert" => %{"system" => "erp", "title" => "Orders are not reaching the ERP"},
      "continue" => %{},
      "upstream" => %{},
      # Its templates are plain: the broker's token comes from an auth
      # profile, and the call is a child exchange (`SecretParts.of_call/4`).
      "anypoint_mq" => %{
        "operation" => "publish",
        "destination" => "orders",
        "as_client_id" => "00000000-0000-0000-0000-000000000003",
        "properties" => [%{"name" => "p", "value" => "${header.x-id}"}]
      },
      # Its secret access key is revealed to sign the call, a child
      # exchange, and is never sent; its other templates are plain.
      "sqs" => %{
        "operation" => "send",
        "queue_url" => "https://sqs.eu-north-1.amazonaws.com/1/orders",
        "access_key_id" => "AKIDEXAMPLE",
        "secret_access_key" => "{{secret.TOKEN}}",
        "as_client_id" => "00000000-0000-0000-0000-000000000003",
        "attributes" => [%{"name" => "p", "value" => "${header.x-id}"}],
        "targets" => [%{"output" => "message_id", "to" => %{"in" => "vars", "name" => "m"}}]
      }
    }

    test "that takes a secret in a template names a part it lands in" do
      checked =
        for module <- PluginRegistry.all(), direction <- ["request", "response"] do
          id = module.__plugin__().id
          settings = Map.fetch!(@secret_settings, id) |> Map.put("direction", direction)

          # A `reveal: true` field's secret is read in-process (a signing
          # key) and never written anywhere: it lands in no part, which
          # `SecretParts` knows (the Amazon SQS test above).
          revealed = for %{reveal: true, key: key} <- module.settings_schema(), do: settings[key]

          takes_secret? =
            function_exported?(module, :templates, 1) and
              Enum.any?(module.templates(settings), fn {text, kind} ->
                kind == :secret and text =~ "{{secret." and text not in revealed
              end)

          refs = Runner.var_refs(module, settings)
          parts = SecretParts.of(id, settings, direction, refs)

          # A Request step's secret goes into its call, a child exchange that
          # starts with the parts (`of_call/4`), never into this one.
          if takes_secret? and id != "request" do
            assert parts.secret != [],
                   "#{id} (#{direction}) takes a secret in a template but SecretParts names no part"

            {id, direction}
          end
        end

      # The settings above do reach the plugins that write secrets.
      for expected <- [
            {"rewrite", "request"},
            {"transform", "request"},
            {"transform", "response"},
            {"script", "request"},
            {"script", "response"}
          ] do
        assert expected in checked, "#{inspect(expected)} was not checked: #{inspect(checked)}"
      end
    end
  end

  describe "the runner's exchange" do
    test "takes the parts of the request phase's state and of the request both" do
      request = %{
        method: "GET",
        url: "http://x/",
        headers: %{},
        secrets: [:url],
        pipeline_state: %{decisions: %{}, budgets: %{}, secrets: []}
      }

      assert Runner.exchange(request).secrets == [:url]

      both = put_in(request, [:pipeline_state, :secrets], [:request_headers])
      assert Runner.exchange(both).secrets == [:request_headers, :url]
      assert Runner.exchange(nil).secrets == []
    end
  end

  describe "of_call/4" do
    test "a call carries its own secret parts" do
      assert SecretParts.of_call("http://x/{{secret.TOKEN}}", ["plain"], nil, []) == [:url]

      assert SecretParts.of_call("http://x/a", ["Bearer {{secret.TOKEN}}"], nil, []) == [
               :request_headers
             ]

      assert SecretParts.of_call("http://x/a", [], nil, []) == []

      # Nothing in the exchange to carry: a body or a template carries none.
      assert SecretParts.of_call("http://x/${var.a}", ["${var.b}"], %{in: :request_body}, []) ==
               []
    end

    test "a URL or header template carries the caller's references once the caller holds one" do
      assert SecretParts.of_call("http://x/${var.id}", ["plain"], nil, [:request_headers]) ==
               [:url]

      assert SecretParts.of_call("http://x/a", ["v=${steps.s.body}"], nil, [:variables]) ==
               [:variables, :request_headers]

      # Without a template the URL and headers are the settings' own text.
      assert SecretParts.of_call("http://x/a", ["plain"], nil, [:request_headers]) == []
    end

    test "the body carries a reference only when its source reads a part that holds one" do
      source = %{in: :request_body, path: nil}

      assert SecretParts.of_call("http://x/a", [], source, [:request_body]) == [:request_body]
      assert SecretParts.of_call("http://x/a", [], source, [:request_headers]) == []

      assert SecretParts.of_call("http://x/a", [], %{in: :vars, name: "v"}, [:variables]) ==
               [:variables, :request_body]

      assert SecretParts.of_call("http://x/a", [], %{in: :vars, name: "v"}, [:url]) == []

      assert SecretParts.of_call("http://x/a", [], %{in: :query, name: nil}, [:url]) ==
               [:request_body]

      assert SecretParts.of_call("http://x/a", [], %{in: :response_body}, [:response_body]) ==
               [:response_body, :request_body]

      assert SecretParts.of_call("http://x/a", [], %{in: :response_status}, [:response_body]) ==
               [:response_body]
    end

    test "a body from a place with no part of its own carries the caller's references once it holds one" do
      for kind <- [:steps, :input, :context, :error] do
        assert SecretParts.of_call("http://x/a", [], %{in: kind}, [:request_headers]) ==
                 [:request_body]

        assert SecretParts.of_call("http://x/a", [], %{in: kind}, []) == []
      end
    end

    test "the caller's request parts go on only through what the call is built from, its others as they are" do
      assert SecretParts.of_call("http://x/a", [], nil, [:url, :request_headers, :request_body]) ==
               []

      assert SecretParts.of_call("http://x/a", [], nil, [:variables, :response_headers]) ==
               [:variables, :response_headers]
    end
  end

  describe "the runner" do
    setup do
      tenant = create_tenant()
      create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
      %{tenant: tenant}
    end

    defp pipeline(tenant, sections) do
      Map.merge(
        %{id: "p", name: "parts", tenant_id: tenant.id},
        Runner.prepare(sections, %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "parts"})
      )
    end

    defp request(tenant, token),
      do: %{
        method: "GET",
        url: "http://api.example.com/x",
        path: "/x",
        query_string: "",
        host: "api.example.com",
        headers: %{"x-in" => "x"},
        tenant_id: tenant.id,
        secret_token: token
      }

    defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

    defp secrets_after(tenant, steps, token \\ WireSecrets.new_token()) do
      %{exchange: exchange} =
        Runner.run_request(pipeline(tenant, %{on_receive: steps}), request(tenant, token))

      exchange.secrets
    end

    test "a step that writes a secret into a header says so", %{tenant: tenant} do
      header = step("rewrite", rewrite("headers", "set", "{{secret.TOKEN}}"))
      assert secrets_after(tenant, [header]) == [:request_headers]
    end

    test "an exchange no step wrote a secret into holds none", %{tenant: tenant} do
      assert secrets_after(tenant, [step("rewrite", rewrite("headers", "set", "plain"))]) == []
    end

    test "without the exchange's token a secret reference is not stamped, and not counted", %{
      tenant: tenant
    } do
      header = step("rewrite", rewrite("headers", "set", "{{secret.TOKEN}}"))
      assert secrets_after(tenant, [header], nil) == []
    end

    test "a value copied from a variable holding a secret is followed", %{tenant: tenant} do
      to_var =
        step("transform", %{
          "direction" => "request",
          "source" => %{"in" => "request_headers", "name" => "X-In"},
          "target" => %{"in" => "vars", "name" => "tok"},
          "actions" => [%{"action" => "replace", "value" => "{{secret.TOKEN}}"}]
        })

      copy = step("rewrite", rewrite("headers", "set", "${var.tok}"))

      assert secrets_after(tenant, [to_var, copy]) == [:variables, :request_headers]
    end

    test "the parts ride the request phase's state across a cascade", %{tenant: tenant} do
      token = WireSecrets.new_token()

      first =
        pipeline(tenant, %{
          on_receive: [step("rewrite", rewrite("query", "add", "{{secret.TOKEN}}"))]
        })

      %{message: request} = Runner.run_request(first, request(tenant, token))
      assert Runner.exchange(request).secrets == [:url]

      second =
        pipeline(tenant, %{on_receive: [step("rewrite", rewrite("headers", "set", "plain"))]})

      %{exchange: exchange} = Runner.run_request(second, request)

      # The second pipeline writes the headers while the exchange holds a
      # secret: what it writes could carry one, so the headers count too.
      assert exchange.secrets == [:url, :request_headers]
    end

    # Whatever a step stamps, wherever it lands, the exchange names that
    # part: an exchange that names no part is never searched for a token
    # (`WireSecrets`), so an unnamed part would be recorded with one. Every
    # Rewrite type, with the secret in every string field it takes; a key
    # that does not resolve secrets stamps nothing, and the test still holds
    # the day it starts to.
    @stamp ~r/secret\.TOKEN(\.|%2E)[A-Za-z0-9_-]{22}/
    @rewrites [
      %{"type" => "headers", "set" => %{"X-A" => "{{secret.TOKEN}}"}},
      %{"type" => "headers", "add" => %{"X-B" => "{{secret.TOKEN}}"}},
      %{"type" => "headers", "modify" => %{"X-In" => "{{secret.TOKEN}}"}},
      %{"type" => "query", "add" => %{"k" => "{{secret.TOKEN}}"}},
      %{"type" => "query", "modify" => %{"k" => "{{secret.TOKEN}}"}},
      %{"type" => "path", "action" => "prefix", "value" => "/{{secret.TOKEN}}"},
      %{"type" => "prefix", "add" => "/{{secret.TOKEN}}"},
      %{"type" => "rewrite", "new_path" => "/{{secret.TOKEN}}"},
      %{"type" => "rewrite_host", "target_host" => "{{secret.TOKEN}}.example.com"},
      %{"type" => "rewrite_url", "target_url" => "http://up.example.com/{{secret.TOKEN}}"}
    ]

    defp stamped_parts(message) do
      url = [
        message[:url],
        message[:path],
        message[:query_string],
        message[:host],
        message[:query_params]
      ]

      [url: url, request_headers: [message[:headers]]]
      |> Enum.filter(fn {_part, values} ->
        inspect(values, limit: :infinity, printable_limit: :infinity) =~ @stamp
      end)
      |> Enum.map(&elem(&1, 0))
    end

    for rewrite <- @rewrites do
      @rewrite rewrite
      test "a Rewrite #{rewrite["type"]} (#{rewrite |> Map.drop(["type"]) |> Map.keys() |> Enum.join(",")}) names every part it stamps",
           %{tenant: tenant} do
        p = pipeline(tenant, %{on_receive: [step("rewrite", %{"rewrites" => [@rewrite]})]})

        %{message: message, exchange: exchange} =
          Runner.run_request(p, request(tenant, WireSecrets.new_token()))

        for part <- stamped_parts(message) do
          assert part in exchange.secrets,
                 "#{inspect(@rewrite)} stamped the #{part} but the exchange names #{inspect(exchange.secrets)}"
        end

        # Header and query values resolve secrets today: they must stamp, so
        # this is not a test that passes by stamping nothing.
        if @rewrite["type"] in ["headers", "query"] do
          assert stamped_parts(message) != [], "#{inspect(@rewrite)} stamped nothing"
        end
      end
    end

    test "a Script's tenant.secret is stamped and named; without the exchange's token, neither",
         %{tenant: tenant} do
      script =
        step("script", %{
          "language" => "lua",
          "source" => ~s[return tenant.secret("TOKEN")],
          "target" => %{"in" => "request_headers", "name" => "X-Script"}
        })

      p = pipeline(tenant, %{on_receive: [script]})

      %{message: message, exchange: exchange} =
        Runner.run_request(p, request(tenant, WireSecrets.new_token()))

      assert stamped_parts(message) == [:request_headers]
      assert :request_headers in exchange.secrets

      # The token a step stamps with is the one its scope carries, and only
      # the runner puts one there: with none, nothing is stamped or named.
      %{message: message, exchange: exchange} = Runner.run_request(p, request(tenant, nil))
      assert stamped_parts(message) == []
      assert exchange.secrets == []
    end

    test "a step prepared before the parts existed counts as writing every part", %{
      tenant: tenant
    } do
      header = step("rewrite", rewrite("headers", "set", "{{secret.TOKEN}}"))
      p = pipeline(tenant, %{on_receive: [header]})

      assert :url in secrets_after_prepared(tenant, drop_parts(p))
    end

    # The prepared pipeline as a build from before the lists embeds it.
    defp drop_parts(%_{} = struct), do: struct

    defp drop_parts(%{} = map),
      do: map |> Map.delete(:secret_parts) |> Map.new(fn {k, v} -> {k, drop_parts(v)} end)

    defp drop_parts(list) when is_list(list), do: Enum.map(list, &drop_parts/1)
    defp drop_parts(other), do: other

    defp secrets_after_prepared(tenant, pipeline) do
      %{exchange: exchange} =
        Runner.run_request(pipeline, request(tenant, WireSecrets.new_token()))

      exchange.secrets
    end
  end
end
