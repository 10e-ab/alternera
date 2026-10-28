defmodule AlterneraProxy.Plugins.TransformTest do
  @moduledoc """
  The Rewrite and Transform plugins, split by what they change: Rewrite the
  head (typed `rewrites`), Transform the body (untyped `actions`),
  each on the side its required `direction` picks. Settings are validated
  on write with the direction and the entry's position in the message, an
  entry the plugin does not take on that direction is refused, each runs in the one phase of its direction, and
  asks for a phase only when it has work for it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.{Rewrite, Transform}
  alias AlterneraProxy.Plugins.Transform.Body
  alias AlterneraProxy.Plugins.Transform.Head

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

  defp request(list), do: %{"direction" => "request", "rewrites" => list}
  defp response(list), do: %{"direction" => "response", "rewrites" => list}
  defp request_actions(list), do: %{"direction" => "request", "actions" => list}
  defp response_actions(list), do: %{"direction" => "response", "actions" => list}

  describe "settings shared by both plugins" do
    test "accept the stored list form; a missing list is empty" do
      assert {:ok, %{direction: :request, rewrites: [@header, @path]}} =
               Rewrite.init(request([@header, @path]))

      assert {:ok, %{direction: :response, actions: []}} =
               Transform.init(%{"direction" => "response"})
    end

    test "need a direction" do
      assert {:error, ["Rewrite needs a direction: request or response"]} =
               Rewrite.init(%{"rewrites" => [@header]})

      assert {:error, ["Transform needs a direction: request or response"]} =
               Transform.init(%{})

      assert {:error, [message]} = Rewrite.init(%{"direction" => "both"})
      assert message == ~s{Rewrite direction must be request or response, got "both"}
    end

    test "refuse an unknown setting, the old shapes among them" do
      assert {:error, ["Unknown Rewrite setting(s): request"]} =
               Rewrite.init(%{"direction" => "request", "request" => [@header]})

      assert {:error, ["Transform settings must be an object"]} = Transform.init([])

      assert {:error, ["Unknown Transform setting(s): transformations"]} =
               Transform.init(%{"direction" => "request", "transformations" => []})
    end

    test "refuse a list that is not a list and an entry without a type, naming the position" do
      assert {:error, ["request rewrites must be a list"]} =
               Rewrite.init(%{"direction" => "request", "rewrites" => "nope"})

      assert {:error, [message]} = Rewrite.init(request([@header, %{"add" => %{}}]))
      assert message =~ "request rewrite 2:"
      assert message =~ "type"
    end
  end

  describe "Rewrite types" do
    test "on the request: every head type Transform.Head applies" do
      for type <- ~w(rewrite_host headers rewrite query) do
        assert {:ok, _} = Rewrite.init(request([%{"type" => type}])), type
      end

      protocol = %{"type" => "protocol", "target_protocol" => "https"}
      path = %{"type" => "path", "action" => "prefix", "value" => "/api"}
      assert {:ok, _} = Rewrite.init(request([protocol, path]))

      url = %{"type" => "rewrite_url", "target_url" => "https://staging.example.com/v2"}
      assert {:ok, _} = Rewrite.init(request([url]))

      assert {:error, [message]} = Rewrite.init(request([%{"type" => "url"}]))
      assert message =~ ~s{"url" is not a rewrite on the request}
    end

    test "a URL rewrite needs an absolute http(s) URL with a host" do
      for {target, expected} <- [
            {nil, "a URL rewrite needs a target_url"},
            {"/v2/orders", "is not an absolute http or https URL with a host"},
            {"ftp://files.example.com/x", "is not an absolute http or https URL with a host"},
            {"https://example.com/a b", "carries a space or a control character"}
          ] do
        rewrite = %{"type" => "rewrite_url", "target_url" => target}
        assert {:error, [message]} = Rewrite.init(request([rewrite])), inspect(target)
        assert message =~ expected
      end
    end

    test "on the response: headers only" do
      assert {:ok, _} = Rewrite.init(response([@response_header]))

      assert {:error, [message]} = Rewrite.init(response([@response_header, @path]))

      assert message ==
               ~s{response rewrite 2: a Rewrite step on the response changes headers only, not "rewrite"}
    end

    test "refuses a body transformation, pointing at Transform" do
      body = %{"type" => "body", "action" => "append", "value" => "!"}
      assert {:error, [message]} = Rewrite.init(request([body]))

      assert message ==
               ~s{request rewrite 1: "body" belongs in a Transform step; a Rewrite step changes the head}

      assert {:error, [message]} = Rewrite.init(request([@request_body]))
      assert message =~ "request rewrite 1: a rewrite needs a type"
    end

    test "refuses a type it does not know, listing the ones it takes" do
      assert {:error, [message]} = Rewrite.init(request([%{"type" => "add_header"}]))
      assert message =~ ~s{request rewrite 1: "add_header" is not a rewrite on the request}
      assert message =~ "headers, path"
    end

    test "refuses a protocol or path rewrite that would do nothing" do
      assert {:error, [message]} =
               Rewrite.init(request([%{"type" => "protocol", "target_protocol" => "ftp"}]))

      assert message =~ ~s{target_protocol must be http or https, got "ftp"}

      assert {:error, [message]} = Rewrite.init(request([%{"type" => "protocol"}]))
      assert message =~ "target_protocol must be http or https, got nil"

      assert {:error, [message]} =
               Rewrite.init(request([%{"type" => "path", "action" => "suffix", "value" => "/x"}]))

      assert message =~ "a path rewrite's action must be one of prefix, strip_prefix, rewrite"
    end

    test "keeps main's head grammar checks" do
      bad_name = %{"type" => "headers", "add" => %{"X Bad" => "1"}}
      bad_path = %{"type" => "path", "action" => "prefix", "value" => "/a b"}

      assert {:error, [message]} = Rewrite.init(request([bad_name]))
      assert message =~ ~s{"X Bad" is not a valid header name}

      assert {:error, [message]} = Rewrite.init(request([bad_path]))
      assert message =~ "carries a space or a control character"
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
               ~s{request action 2: "headers" belongs in a Rewrite step; a Transform step changes the body}
    end

    test "refuses an action carrying a type" do
      typed = %{"type" => "body", "action" => "append", "value" => "!"}
      assert {:error, [message]} = Transform.init(request_actions([typed]))

      assert message ==
               ~s{request action 1: a Transform action has no "type"; drop "type": "body"}
    end

    test "refuses an action that would always be skipped, or none" do
      bad = %{"action" => "regex_replace", "pattern" => "("}
      assert {:error, [message]} = Transform.init(response_actions([bad]))
      assert message =~ "response action 1: regex_replace pattern does not compile"

      assert {:error, [message]} = Transform.init(response_actions([%{"value" => "x"}]))
      assert message =~ "response action 1: unknown body action nil"

      assert {:error, ["response actions must be a list"]} =
               Transform.init(%{"direction" => "response", "actions" => "append"})
    end
  end

  describe "head phases" do
    test "a request Rewrite does what Transform.Head does, header case kept" do
      request = %{method: "GET", host: "api.example.com", headers: %{"Accept" => "*/*"}}
      {:ok, opts} = Rewrite.init(request([@header]))

      expected = Head.apply_request(request, Head.prepare([@header]))

      assert {:cont, ^expected, %{summary: summary}} = Rewrite.request(request, opts, @context)
      assert expected.headers["X-Env"] == "staging"
      assert summary.rewrites == [@header]
    end

    test "a response Rewrite does what Transform.Head does" do
      response = %{status: 200, headers: %{"Server" => "nginx", "Content-Type" => "text/plain"}}
      {:ok, opts} = Rewrite.init(response([@response_header]))

      expected = Head.apply_response(response, Head.prepare([@response_header]))

      assert {:cont, ^expected, _} =
               Rewrite.response(response, opts, %{@context | phase: :response})

      refute Map.has_key?(expected.headers, "Server")
    end

    test "init prepares the rewrites once; the stored ones stay for the summary" do
      {:ok, opts} = Rewrite.init(request([@header, @path]))

      assert opts.rewrites == [@header, @path]

      assert [{:headers, %{"X-Env" => "staging"}, nil, nil, nil}, {:other, "rewrite", @path}] =
               opts.prepared
    end

    test "settings prepared before :prepared existed still apply" do
      request = %{method: "GET", host: "api.example.com", headers: %{"Accept" => "*/*"}}
      {:ok, opts} = Rewrite.init(request([@header]))

      assert Rewrite.request(request, Map.delete(opts, :prepared), @context) ==
               Rewrite.request(request, opts, @context)
    end

    test "a response struct keeps list-valued headers" do
      response = %AlterneraProxy.Proxy.Response{
        status: 200,
        headers: %{"Server" => ["nginx"]},
        body: ""
      }

      add = %{"type" => "headers", "add" => %{"X-Seen" => "${method}"}, "remove" => ["Server"]}
      {:ok, opts} = Rewrite.init(response([add]))

      assert {:cont, %AlterneraProxy.Proxy.Response{headers: headers}, _} =
               Rewrite.response(response, opts, %{@context | phase: :response})

      assert headers == %{"X-Seen" => ["GET"]}
    end

    test "Rewrite has no body phase; Transform runs on a head only when it names no body" do
      refute function_exported?(Rewrite, :request_body, 3)
      refute function_exported?(Rewrite, :response_body, 3)

      {:ok, in_body} = Transform.init(%{"direction" => "request", "actions" => [@request_body]})
      assert Transform.requirements(in_body) == [:request_body]

      {:ok, head_only} =
        Transform.init(%{
          "direction" => "request",
          "source" => %{"in" => "request_headers", "name" => "X-A"},
          "target" => %{"in" => "vars", "name" => "a"}
        })

      assert Transform.requirements(head_only) == [:request]
    end
  end

  describe "requirements/1: one phase, by direction" do
    test "Rewrite: the request head always, the response head when it has work" do
      {:ok, request_empty} = Rewrite.init(request([]))
      {:ok, response_empty} = Rewrite.init(response([]))
      {:ok, response_head} = Rewrite.init(response([@response_header]))

      assert Rewrite.requirements(request_empty) == [:request]
      assert Rewrite.requirements(response_empty) == []
      assert Rewrite.requirements(response_head) == [:response]
    end

    test "Transform: the body of its side, only when it has work" do
      {:ok, none} = Transform.init(request_actions([]))
      {:ok, request_body} = Transform.init(request_actions([@request_body]))
      {:ok, response_body} = Transform.init(response_actions([@response_body]))

      assert Transform.requirements(none) == []
      assert Transform.requirements(request_body) == [:request_body]
      assert Transform.requirements(response_body) == [:response_body]
    end
  end

  describe "body phases" do
    test "apply Transform.Body" do
      {:ok, request_opts} = Transform.init(request_actions([@request_body]))
      {:ok, response_opts} = Transform.init(response_actions([@response_body]))

      assert {:ok, "hello!", %{}} =
               Transform.request_body("hello", request_opts, %{@context | phase: :request_body})

      assert {:ok, "new", %{}} =
               Transform.response_body("old", response_opts, %{@context | phase: :response_body})
    end

    test "a transformation the body cannot take is reported, the body kept" do
      json_set = %{"action" => "json_set", "field" => "a", "value" => "1"}
      {:ok, opts} = Transform.init(request_actions([json_set]))

      assert {:ok, "not json", %{skipped: [_ | _]}} =
               Transform.request_body("not json", opts, %{@context | phase: :request_body})
    end
  end

  # A step on its own body whose actions are all append, prepend and replace
  # is a filter: the body passes, the values go before and after it.
  describe "streaming" do
    @streamable ["append", "prepend", "replace"]

    defp filter_run(opts, chunks) do
      context = %{@context | phase: :request_body}

      {first, state} =
        case Transform.stream_init(opts, context) do
          {:ok, first, state} -> {first, state}
          {:ok, first, state, _extras} -> {first, state}
        end

      {middle, state} =
        Enum.map_reduce(chunks, state, fn chunk, state ->
          {:ok, out, state} = Transform.stream_chunk(chunk, state)
          {out, state}
        end)

      {:ok, last, summary} = Transform.stream_finish(state)
      {IO.iodata_to_binary([first, middle, last]), summary}
    end

    test "streams an in-place step of append, prepend and replace, with or without a content type" do
      {:ok, opts} = Transform.init(request_actions([@request_body, @response_body]))
      assert Transform.streams?(opts) == true

      {:ok, typed} =
        Transform.init(Map.put(request_actions([@request_body]), "content_type", "text/csv"))

      assert Transform.streams?(typed) == true

      assert {:ok, _first, _state, %{content_type: "text/csv"}} =
               Transform.stream_init(typed, %{@context | phase: :request_body})
    end

    test "holds for another action, a From or To, a secret in a value, or no actions" do
      regex = %{"action" => "regex_replace", "pattern" => "a", "replacement" => "b"}
      {:ok, opts} = Transform.init(request_actions([@request_body, regex]))
      assert {:holds, reason} = Transform.streams?(opts)
      assert reason =~ "regex_replace"

      {:ok, sourced} =
        Transform.init(
          Map.put(request_actions([@request_body]), "target", %{"in" => "vars", "name" => "v"})
        )

      assert {:holds, "a From or To needs the whole body"} = Transform.streams?(sourced)

      secret = %{"action" => "append", "value" => "{{secret.KEY}}"}
      {:ok, secreted} = Transform.init(request_actions([secret]))
      assert {:holds, "a value names a secret"} = Transform.streams?(secreted)

      {:ok, empty} = Transform.init(request_actions([]))
      assert {:holds, "no actions"} = Transform.streams?(empty)

      # An atom-keyed action is read the same way.
      atom_keyed = %{secreted | actions: [%{action: "append", value: "{{secret.KEY}}"}]}
      assert {:holds, "a value names a secret"} = Transform.streams?(atom_keyed)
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

        {:ok, whole, _summary} =
          Transform.request_body("body", opts, %{@context | phase: :request_body})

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

      assert {:error, ["Transform content_type: the content type holds a control" <> _]} =
               Transform.init(typed(request_actions([]), "text/plain\r\n"))

      # A stored step with a bad one is refused too: the codec cannot send it.
      assert {:error, ["Transform content_type: " <> _]} =
               Transform.load(typed(request_actions([]), " text/plain"))
    end

    test "goes with the body the step writes" do
      {:ok, opts} = Transform.init(typed(response_actions([@response_body]), "text/plain"))

      assert {:ok, "new", %{skipped: []}, %{content_type: "text/plain"}} =
               Transform.response_body("old", opts, %{@context | phase: :response_body})

      {:ok, plain} = Transform.init(response_actions([@response_body]))

      assert {:ok, "new", %{skipped: []}} =
               Transform.response_body("old", plain, %{@context | phase: :response_body})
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
  defp sample(_kind, %{type: :string}), do: "/sample"

  defp entry(tag, %{value: kind, fields: fields}, keep) do
    for field <- fields, keep.(field), into: %{tag => kind}, do: {field.key, sample(kind, field)}
  end

  defp schema_field(plugin, key), do: Enum.find(plugin.settings_schema(), &(&1.key == key))

  defp check_list_schema(plugin, list_key) do
    %{item: %{tag: tag, variants: variants}} = schema_field(plugin, list_key)
    directions = schema_field(plugin, "direction").values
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
