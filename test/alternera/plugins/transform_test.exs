defmodule Alternera.Plugins.TransformTest do
  @moduledoc """
  The Rewrite and Transform plugins, split by what they change: Rewrite the
  head (typed `rewrites`), Transform the body (untyped `actions`),
  each on the side its required `direction` picks. Settings are validated
  on write with the direction and the entry's position in the message, an
  entry the plugin does not take on that direction is refused, each runs in the one phase of its direction, and
  asks for a phase only when it has work for it.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.{Rewrite, Transform}
  alias Alternera.Plugins.Transform.Body

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "transform",
    step: 0,
    phase: :request
  }

  @header %{"type" => "headers", "add" => %{"X-Env" => "staging"}}
  @path %{"type" => "rewrite", "new_path" => "/v2"}
  @response_header %{"type" => "headers", "remove" => ["Server"]}
  @request_body %{"action" => "append", "value" => "!"}
  @response_body %{"action" => "replace", "value" => "new"}

  # One step of `settings` in a pipeline's `section`, as the runner runs it.
  defp pipeline(section, settings) do
    step = %{"plugin" => "rewrite", "settings" => Map.delete(settings, "direction")}
    Map.merge(%{id: "p", name: "t", tenant_id: nil}, Runner.prepare(%{section => [step]}))
  end

  defp request(list), do: %{"direction" => "request", "rewrites" => list}
  defp response(list), do: %{"direction" => "response", "rewrites" => list}
  defp request_actions(list), do: %{"direction" => "request", "actions" => list}
  defp response_actions(list), do: %{"direction" => "response", "actions" => list}

  # A Transform step's phase follows from its signature (`Plugin.CallAdapter`).
  defp transform_phase(settings) do
    {:ok, opts} = Transform.init(settings)
    CallAdapter.requirements(Transform, opts, CallAdapter.extras(Transform, settings))
  end

  # A body phase run as the runner runs a held body (`Plugin.CallAdapter`).
  defp run_body(settings, phase, body),
    do: PluginTest.run_step(PluginTest.step!(Transform, settings), phase, body)

  describe "settings shared by both plugins" do
    test "accept the stored list form; a missing list is empty" do
      assert {:ok, %{direction: :request, rewrites: [@header, @path]}} =
               Rewrite.init(request([@header, @path]))

      assert {:ok, %{direction: :response, actions: []}} =
               Transform.init(%{"direction" => "response"})
    end

    test "need a direction" do
      assert {:error, ["direction is required"]} = Rewrite.init(%{"rewrites" => [@header]})

      assert {:error, ["direction is required"]} = Transform.init(%{})

      assert {:error, [message]} = Rewrite.init(%{"direction" => "both"})
      assert message =~ "direction must be"
    end

    test "refuse an unknown setting, the old shapes among them" do
      assert {:error, ["request is not a setting"]} =
               Rewrite.init(%{"direction" => "request", "request" => [@header]})

      assert {:error, ["settings must be an object"]} = Transform.init([])

      assert {:error, ["transformations is not a setting"]} =
               Transform.init(%{"direction" => "request", "transformations" => []})
    end

    test "refuse a list that is not a list and an entry without a type, naming the position" do
      assert {:error, ["rewrites must be a list"]} =
               Rewrite.init(%{"direction" => "request", "rewrites" => "nope"})

      assert {:error, [message]} = Rewrite.init(request([@header, %{"add" => %{}}]))
      assert message =~ "rewrite 2: type must be"
    end
  end

  describe "Rewrite types" do
    test "on the request: every head type it applies" do
      for type <- ~w(rewrite_host headers rewrite query) do
        assert {:ok, _} = Rewrite.init(request([%{"type" => type}])), type
      end

      protocol = %{"type" => "protocol", "target_protocol" => "https"}
      path = %{"type" => "path", "action" => "prefix", "value" => "/api"}
      assert {:ok, _} = Rewrite.init(request([protocol, path]))

      url = %{"type" => "rewrite_url", "target_url" => "https://staging.example.com/v2"}
      assert {:ok, _} = Rewrite.init(request([url]))

      assert {:error, [message]} = Rewrite.init(request([%{"type" => "url"}]))
      assert message =~ "rewrite 1: type must be protocol, rewrite_host, rewrite_url"
    end

    test "a URL rewrite needs an absolute http(s) URL with a host" do
      for {target, expected} <- [
            {nil, "rewrite 1: target_url is required"},
            {"/v2/orders", "rewrite 1: target_url must match"},
            {"ftp://files.example.com/x", "rewrite 1: target_url must match"},
            {"https://example.com/a b", "rewrite 1: target_url must match"}
          ] do
        rewrite = %{"type" => "rewrite_url", "target_url" => target}
        assert {:error, [message]} = Rewrite.init(request([rewrite])), inspect(target)
        assert message =~ expected
      end
    end

    test "on the response: headers only" do
      assert {:ok, _} = Rewrite.init(response([@response_header]))

      assert {:error, [message]} = Rewrite.init(response([@response_header, @path]))

      assert message == "rewrite 2: type rewrite is only for a direction of request or answer"

      # An Implementation's own step changes the request, every type.
      assert {:ok, _} = Rewrite.init(Map.put(request([@path]), "direction", "answer"))
    end

    test "refuses a body transformation" do
      body = %{"type" => "body", "action" => "append", "value" => "!"}
      assert {:error, [message]} = Rewrite.init(request([body]))
      assert message =~ "rewrite 1: type must be protocol"

      assert {:error, [message]} = Rewrite.init(request([@request_body]))
      assert message =~ "rewrite 1: type must be"
    end

    test "refuses a type it does not know, listing the ones it takes" do
      assert {:error, [message]} = Rewrite.init(request([%{"type" => "add_header"}]))
      assert message =~ "rewrite 1: type must be"
      assert message =~ "headers, path"
    end

    test "refuses a protocol or path rewrite that would do nothing" do
      assert {:error, [message]} =
               Rewrite.init(request([%{"type" => "protocol", "target_protocol" => "ftp"}]))

      assert message =~ "rewrite 1: target_protocol must be http or https"

      assert {:error, [message]} = Rewrite.init(request([%{"type" => "protocol"}]))
      assert message =~ "rewrite 1: target_protocol is required"

      assert {:error, [message]} =
               Rewrite.init(request([%{"type" => "path", "action" => "suffix", "value" => "/x"}]))

      assert message =~ "rewrite 1: action must be prefix, strip_prefix or rewrite"
    end

    test "keeps main's head grammar checks" do
      bad_name = %{"type" => "headers", "add" => %{"X Bad" => "1"}}
      bad_path = %{"type" => "path", "action" => "prefix", "value" => "/a b"}

      assert {:error, [message]} = Rewrite.init(request([bad_name]))
      assert message =~ ~s{rewrite 1: add: "X Bad" is not a valid header name}

      assert {:error, [message]} = Rewrite.init(request([bad_path]))
      assert message =~ "rewrite 1: value must match"
    end
  end

  describe "Transform actions" do
    test "takes body actions, without a type, on either side" do
      assert {:ok, %{actions: [@request_body]}} = Transform.init(request_actions([@request_body]))
      assert {:ok, _} = Transform.init(response_actions([@response_body]))
    end

    test "refuses a head transformation, pointing at Rewrite" do
      assert {:error, [message]} = Transform.init(request_actions([@request_body, @header]))

      assert message ==
               "action 2: action must be replace, append, prepend, regex_replace, json_set, json_remove, json_rename or json_merge"
    end

    test "refuses an action carrying a type" do
      typed = %{"type" => "body", "action" => "append", "value" => "!"}
      assert {:error, [message]} = Transform.init(request_actions([typed]))

      assert message == "action 1: type is not a setting"
    end

    test "refuses an action that would always be skipped, or none" do
      bad = %{"action" => "regex_replace", "pattern" => "("}
      assert {:error, [message]} = Transform.init(response_actions([bad]))
      assert message =~ "action 1: regex_replace pattern does not compile"

      assert {:error, [message]} = Transform.init(response_actions([%{"value" => "x"}]))
      assert message =~ "action 1: action must be replace"

      assert {:error, ["actions must be a list"]} =
               Transform.init(%{"direction" => "response", "actions" => "append"})
    end

    test "refuses a regex replacement the replacement syntax cannot take" do
      for replacement <- ["\\g{x}", "\\g{1", "<\\g{}>"] do
        bad = %{"action" => "regex_replace", "pattern" => "(a)", "replacement" => replacement}
        assert {:error, [message]} = Transform.init(response_actions([bad]))
        assert message =~ "action 1: regex_replace the replacement"
      end

      good = %{"action" => "regex_replace", "pattern" => "(a)", "replacement" => "<\\g{1}>"}
      assert {:ok, _opts} = Transform.init(response_actions([good]))
    end

    test "a replacement resolved to bad syntax as it runs skips the action, never raises" do
      bad = %{"action" => "regex_replace", "pattern" => "(a)", "replacement" => "\\g{x}"}
      assert {"abc", [%{action: "regex_replace", reason: reason}]} = Body.apply("abc", [bad])
      assert reason =~ "group reference"
    end

    test "refuses a text action whose value or replacement is not text" do
      for {action, key} <- [
            {"replace", "value"},
            {"append", "value"},
            {"prepend", "value"},
            {"regex_replace", "replacement"},
            {"json_merge", "value"}
          ],
          value <- [%{"a" => 1}, [1]] do
        pattern = if action == "regex_replace", do: %{"pattern" => "a"}, else: %{}
        bad = Map.merge(pattern, %{"action" => action, key => value})
        assert {:error, [message]} = Transform.init(response_actions([bad]))
        assert message =~ "action 1: #{action} #{key} must be text"
      end

      assert {:ok, _opts} =
               Transform.init(response_actions([%{"action" => "append", "value" => 1}]))
    end
  end

  describe "head phases" do
    test "a request Rewrite adds a header, the client's header case kept" do
      request = %{method: "GET", host: "api.example.com", headers: %{"Accept" => "*/*"}}

      %Runner.Result{status: :cont, message: message} =
        Runner.run_request(pipeline(:on_receive, request([@header])), request)

      assert message.headers == %{"Accept" => "*/*", "X-Env" => "staging"}
    end

    test "a response Rewrite removes a header" do
      response = %{status: 200, headers: %{"Server" => "nginx", "Content-Type" => "text/plain"}}

      %Runner.Result{status: :cont, message: message} =
        Runner.run_response(
          [pipeline(:on_send, response([@response_header]))],
          response,
          Runner.exchange(%{headers: %{}})
        )

      assert message.headers == %{"Content-Type" => "text/plain"}
    end

    test "init keeps the rewrites as stored, each with its place in the list" do
      {:ok, opts} = Rewrite.init(request([@header, @path]))

      assert opts.rewrites == [@header, @path]
      assert opts.indexed == [{@header, 0}, {@path, 1}]
    end

    test "a response struct keeps list-valued headers" do
      response = %Alternera.Proxy.Response{
        status: 200,
        headers: %{"Server" => ["nginx"]},
        body: ""
      }

      add = %{"type" => "headers", "add" => %{"X-Seen" => "${method}"}, "remove" => ["Server"]}

      %Runner.Result{status: :cont, message: %Alternera.Proxy.Response{headers: headers}} =
        Runner.run_response(
          [pipeline(:on_send, response([add]))],
          response,
          Runner.exchange(%{method: "GET", headers: %{}})
        )

      assert headers == %{"X-Seen" => ["GET"]}
    end

    test "Rewrite has no body phase; Transform runs on a head only when it names no body" do
      # Loaded first: `function_exported?/3` is false for a module not loaded
      # yet, which would pass these refutes whatever Rewrite defines.
      Code.ensure_loaded!(Rewrite)
      refute function_exported?(Rewrite, :request_body, 3)
      refute function_exported?(Rewrite, :response_body, 3)

      assert transform_phase(%{"direction" => "request", "actions" => [@request_body]}) ==
               [:request_body]

      assert transform_phase(%{
               "direction" => "request",
               "source" => %{"in" => "request_headers", "name" => "X-A"},
               "target" => %{"in" => "vars", "name" => "a"}
             }) == [:request]
    end
  end

  describe "requirements/1: one phase, by direction" do
    # A call/3 step's phase comes from its signature (`Plugin.CallAdapter`): the
    # head of its side, with rewrites or without.
    test "Rewrite: the head of its side" do
      for {settings, phase} <- [
            {request([]), :request},
            {response([]), :response},
            {response([@response_header]), :response}
          ] do
        {:ok, opts} = Rewrite.init(settings)

        assert CallAdapter.requirements(Rewrite, opts, CallAdapter.extras(Rewrite, settings)) == [
                 phase
               ]
      end
    end

    # A step with no work touches nothing: it runs in its side's head phase,
    # holding no body, and writes nothing.
    test "Transform: the body of its side, only when it has work" do
      assert transform_phase(request_actions([])) == [:request]
      assert transform_phase(request_actions([@request_body])) == [:request_body]
      assert transform_phase(response_actions([@response_body])) == [:response_body]

      assert {:cont, %{}, %{writes: []}} =
               PluginTest.run_step(
                 PluginTest.step!(Transform, request_actions([])),
                 :request,
                 %{headers: %{}}
               )
    end
  end

  describe "body phases" do
    test "apply Transform.Body" do
      assert {:ok, "hello!", %{}} =
               run_body(request_actions([@request_body]), :request_body, "hello")

      assert {:ok, "new", %{}} =
               run_body(response_actions([@response_body]), :response_body, "old")
    end

    test "a transformation the body cannot take is reported, the body kept" do
      json_set = %{"action" => "json_set", "field" => "a", "value" => "1"}

      assert {:ok, "not json", %{skipped: [%{reason: "body is not JSON"}]}, _extras} =
               run_body(request_actions([json_set]), :request_body, "not json")

      assert {:ok, "", %{skipped: [%{reason: "body is not JSON"}]}, _extras} =
               run_body(request_actions([json_set]), :request_body, "")
    end

    # JSON actions alone edit the body through its document
    # (`Inputs.edit_json/3`): the edit is the scratch's body, the rest of
    # the text as it was.
    test "JSON actions edit the body through its document" do
      set = %{"action" => "json_set", "field" => "a.b", "value" => "2"}
      remove = %{"action" => "json_remove", "field" => "c"}
      missing = %{"action" => "json_rename", "field" => "nope", "to" => "x"}

      assert {:ok, _body, %{skipped: [%{action: "json_rename"}]}, %{scratch: {view, _log}}} =
               run_body(
                 request_actions([set, remove, missing]),
                 :request_body,
                 ~s({"a": {"b": 1},  "c": 3, "d": [1, 2]})
               )

      assert view.request_body == ~s({"a": {"b": 2}, "d": [1, 2]})
    end
  end

  # A step on its own body whose actions are all append, prepend and replace
  # is a filter: the body passes, the values go before and after it.
  describe "streaming" do
    @streamable ["append", "prepend", "replace"]

    defp filter_run(opts, chunks) do
      context = %{@context | phase: :request_body}

      {first, state} =
        case CallAdapter.stream_init(Transform, opts, context) do
          {:ok, first, state} -> {first, state}
          {:ok, first, state, _extras} -> {first, state}
        end

      {middle, state} =
        Enum.map_reduce(chunks, state, fn chunk, state ->
          {:ok, out, state} = CallAdapter.stream_chunk(chunk, state)
          {out, state}
        end)

      {:ok, last, summary} = CallAdapter.stream_finish(state)
      {IO.iodata_to_binary([first, middle, last]), summary}
    end

    test "streams an in-place step of append, prepend and replace, with or without a content type" do
      {:ok, opts} = Transform.init(request_actions([@request_body, @response_body]))
      assert Plugin.streams(Transform, opts) == true

      {:ok, typed} =
        Transform.init(Map.put(request_actions([@request_body]), "content_type", "text/csv"))

      assert Plugin.streams(Transform, typed) == true

      assert {:ok, _first, _state, %{content_type: "text/csv"}} =
               CallAdapter.stream_init(Transform, typed, %{@context | phase: :request_body})
    end

    test "holds for another action, a From or To, or a secret in a value" do
      regex = %{"action" => "regex_replace", "pattern" => "a", "replacement" => "b"}
      {:ok, opts} = Transform.init(request_actions([@request_body, regex]))
      assert {:holds, reason} = Plugin.streams(Transform, opts)
      assert reason =~ "regex_replace"

      {:ok, sourced} =
        Transform.init(
          Map.put(request_actions([@request_body]), "target", %{"in" => "vars", "name" => "v"})
        )

      assert {:holds, "a From or To needs the whole body"} = Plugin.streams(Transform, sourced)

      secret = %{"action" => "append", "value" => "{{secret.KEY}}"}
      {:ok, secreted} = Transform.init(request_actions([secret]))
      assert {:holds, "a value names a secret"} = Plugin.streams(Transform, secreted)

      # Without actions a step on its own body passes it on as it streams.
      {:ok, empty} = Transform.init(request_actions([]))
      assert Plugin.streams(Transform, empty) == true

      # An atom-keyed action is read the same way.
      atom_keyed = %{secreted | actions: [%{action: "append", value: "{{secret.KEY}}"}]}
      assert {:holds, "a value names a secret"} = Plugin.streams(Transform, atom_keyed)
    end

    test "gives what the whole-body path gives, for every order and cut" do
      values = %{"append" => "A", "prepend" => "P", "replace" => "R"}

      lists =
        for a <- @streamable,
            b <- @streamable,
            c <- [nil | @streamable],
            do: Enum.reject([a, b, c], &is_nil/1)

      for list <- lists, cut <- [["body"], ["bo", "dy"], ["", "b", "ody", ""]] do
        actions = Enum.map(list, &%{"action" => &1, "value" => values[&1]})
        {:ok, opts} = Transform.init(request_actions(actions))
        {:ok, whole, _summary} = run_body(request_actions(actions), :request_body, "body")

        {streamed, summary} = filter_run(opts, cut)
        assert streamed == whole, "#{inspect(list)} over #{inspect(cut)}"
        assert summary == %{skipped: []}
      end
    end
  end

  describe "a Transform step's content type" do
    defp typed(settings, type), do: Map.put(settings, "content_type", type)

    test "is prepared when it is one header value, nil when empty, refused otherwise" do
      assert {:ok, %{content_type: "application/json"}} =
               Transform.init(typed(response_actions([@response_body]), "application/json"))

      assert {:ok, %{content_type: nil}} = Transform.init(typed(request_actions([]), ""))
      assert {:ok, %{content_type: nil}} = Transform.init(request_actions([]))

      assert {:error, ["content_type: the content type holds a control" <> _]} =
               Transform.init(typed(request_actions([]), "text/plain\r\n"))

      # A stored step with a bad one is refused too: the codec cannot send it.
      assert {:error, ["content_type: " <> _]} =
               Transform.load(typed(request_actions([]), " text/plain"))
    end

    test "goes with the body the step writes" do
      assert {:ok, "new", %{skipped: []}, %{content_type: "text/plain"}} =
               run_body(
                 typed(response_actions([@response_body]), "text/plain"),
                 :response_body,
                 "old"
               )

      assert {:ok, "new", %{skipped: []}} =
               run_body(response_actions([@response_body]), :response_body, "old")
    end

    test "describe/1 names it" do
      assert Transform.describe(typed(response_actions([@response_body]), "text/csv")) ==
               "Transform (response): 1 action, as text/csv"
    end
  end

  test "describe/1 names the plugin, the direction and the count" do
    assert Rewrite.describe(request([@header])) == "Rewrite (request): 1 rewrite"

    assert Rewrite.describe(response([@response_header, @path])) ==
             "Rewrite (response): 2 rewrites"

    assert Transform.describe(response_actions([@request_body, @response_body])) ==
             "Transform (response): 2 actions"

    assert Transform.describe(request_actions([])) == "Transform (request): none"
    assert Transform.describe(%{}) == "Transform (no direction): none"

    # An Implementation's own step.
    assert Transform.describe(%{"direction" => "answer"}) == "Transform (answer): none"
    assert Rewrite.describe(%{"direction" => "answer"}) == "Rewrite (answer): none"
  end

  # The generated reference documents `settings_schema/0`; these hold it to
  # what `init/1` takes. A sample of each field the schema lists, by the
  # entry kind and key where the value must be well-formed.
  defp sample(_kind, %{type: :enum, values: [value | _]}), do: value
  defp sample(_kind, %{type: :map}), do: %{"X-Sample" => "1"}
  defp sample(_kind, %{type: :list, item: :string}), do: ["X-Sample"]
  defp sample(_kind, %{key: "target_url"}), do: "https://staging.example.com/v2"
  defp sample(_kind, %{key: "target_host"}), do: "staging.example.com:8443"
  defp sample(_kind, %{key: "pattern"}), do: "a+"
  defp sample(_kind, %{key: "field"}), do: "user.name"
  defp sample("json_merge", %{key: "value"}), do: ~s({"debug": true})
  defp sample(_kind, %{type: type}) when type in [:string, :json], do: "/sample"

  defp entry(tag, %{value: kind, fields: fields}, keep) do
    for field <- fields, keep.(field), into: %{tag => kind}, do: {field.key, sample(kind, field)}
  end

  defp schema_field(plugin, key), do: Enum.find(plugin.settings_schema(), &(&1.key == key))

  defp check_list_schema(plugin, list_key) do
    %{item: %{tag: tag, variants: variants}} = schema_field(plugin, list_key)
    # An Implementation's step (answer) changes the request: it takes what a
    # request step takes, so the request and response sides are the ones to
    # tell apart.
    directions =
      case schema_field(plugin, "direction") do
        %{allows: allows} -> for d <- allows, d != :answer, do: Atom.to_string(d)
        %{values: values} -> values
      end

    settings = &%{"direction" => &1, list_key => [&2]}

    for variant <- variants do
      allowed = get_in(variant, [:only, "direction"]) || directions
      full = entry(tag, variant, fn _ -> true end)
      minimal = entry(tag, variant, & &1.required)

      for direction <- directions do
        if direction in allowed do
          assert {:ok, _} = plugin.init(settings.(direction, full)),
                 "#{variant.value} #{direction}"

          assert {:ok, _} = plugin.init(settings.(direction, minimal)), "#{variant.value} minimal"
        else
          assert {:error, _} = plugin.init(settings.(direction, full)),
                 "#{variant.value} #{direction}"
        end
      end

      direction = hd(allowed)

      for %{required: true, key: key} <- variant.fields do
        assert {:error, _} = plugin.init(settings.(direction, Map.delete(full, key))),
               "#{variant.value} without #{key}"
      end

      for %{type: :enum, key: key} <- variant.fields do
        assert {:error, _} = plugin.init(settings.(direction, Map.put(full, key, "bogus"))),
               "#{variant.value} #{key} bogus"
      end
    end

    assert {:error, _} = plugin.init(%{"direction" => "sideways"})
    assert {:error, _} = plugin.init(%{list_key => []}), "direction is required"
    assert {:error, _} = plugin.init(settings.(hd(directions), %{tag => "bogus"}))
    variants
  end

  describe "settings_schema/0" do
    test "Rewrite: lists every type init/1 takes, on the directions it takes them" do
      assert Enum.map(Rewrite.settings_schema(), & &1.key) == ["direction", "rewrites"]
      variants = check_list_schema(Rewrite, "rewrites")

      assert Enum.map(variants, & &1.value) == Rewrite.types("request")

      assert for(v <- variants, not Map.has_key?(v, :only), do: v.value) ==
               Rewrite.types("response")
    end

    test "Transform: lists every body action init/1 takes" do
      assert Enum.map(Transform.settings_schema(), & &1.key) ==
               ["direction", "source", "target", "targets", "actions", "content_type"]

      variants = check_list_schema(Transform, "actions")

      assert Enum.map(variants, & &1.value) ==
               Body.actions()
    end
  end
end
