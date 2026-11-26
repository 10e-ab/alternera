defmodule AlterneraProxy.Pipelines.ConfiguredByTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ConfiguredBy

  defp config(id, plugins, extra \\ %{}),
    do:
      Map.merge(
        %{"id" => id, "plugin" => "configuration", "settings" => %{"plugins" => plugins}},
        extra
      )

  defp call_by_id(target),
    do: %{"id" => "call-" <> target, "plugin" => "call", "settings" => %{"pipeline_id" => target}}

  defp pipeline(id, name, steps, extra \\ %{}) do
    Map.merge(
      %{id: id, name: name, host_pattern: "#{name}.example.com", enabled: true, before: steps},
      extra
    )
  end

  test "in_lists/1 lists what enabled Configuration steps set, leaving out step defaults and empty values" do
    lists = %{
      "before" => [
        config("a", %{
          "fail" => %{"status" => 418, "message" => "", "step_defaults" => %{"timeout_ms" => 10}}
        }),
        config("off", %{"fail" => %{"message" => "never"}}, %{"enabled" => false}),
        %{"id" => "f", "plugin" => "fail", "settings" => %{}}
      ]
    }

    assert ConfiguredBy.in_lists(lists) == [{"fail", "status", "a"}]
  end

  test "by_plugin/1 groups by plugin and key, and skips a disabled pipeline" do
    pipelines = [
      pipeline("p1", "api", [config("c1", %{"fail" => %{"status" => 503}})]),
      pipeline("p2", "partner", [config("c2", %{"fail" => %{"status" => 502, "message" => "x"}})]),
      pipeline("p3", "off", [config("c3", %{"fail" => %{"status" => 500}})], %{enabled: false})
    ]

    assert %{"fail" => %{"status" => [api, partner], "message" => [partner_message]}} =
             ConfiguredBy.by_plugin(pipelines)

    assert api == %{
             pipeline_id: "p1",
             pipeline: "api",
             host_pattern: "api.example.com",
             conditions: [],
             step: "c1",
             value: 503,
             certain?: false,
             order: {100, "api"},
             private: false,
             called_by: MapSet.new(),
             override?: false
           }

    assert partner.pipeline == "partner"
    assert partner_message.step == "c2"
  end

  test "for_plugin/4 puts this pipeline's own steps first, sorted by key" do
    elsewhere =
      ConfiguredBy.by_plugin([
        pipeline("p1", "api", [config("c1", %{"fail" => %{"status" => 503}})])
      ])

    here = [
      {"fail", "status", "mine", %{value: 404, certain?: true}},
      {"fail", "message", "mine", %{value: "gone", certain?: false}},
      {"request", "method", "mine", %{value: "POST", certain?: true}}
    ]

    assert [{"message", [own_message]}, {"status", [own, other]}] =
             ConfiguredBy.for_plugin(elsewhere, "fail", here)

    assert own_message == %{
             pipeline_id: nil,
             pipeline: nil,
             host_pattern: nil,
             conditions: [],
             step: "mine",
             value: "gone",
             certain?: false,
             order: nil,
             private: false,
             called_by: MapSet.new(),
             override?: false
           }

    assert own.pipeline_id == nil
    assert %{value: 404, certain?: true} = own
    assert other.pipeline == "api"
    assert ConfiguredBy.for_plugin(elsewhere, "throttle", here) == []
    assert ConfiguredBy.for_plugin(elsewhere, nil, here) == []
  end

  test "before/2 keeps the Configuration steps before the step in walk order" do
    lists = %{
      "before" => [
        config("first", %{"fail" => %{"status" => 503}}),
        %{"id" => "deny", "plugin" => "fail", "settings" => %{}},
        config("later", %{"fail" => %{"message" => "too late"}})
      ],
      "after" => [%{"id" => "after-fail", "plugin" => "fail", "settings" => %{}}]
    }

    walk = ConfiguredBy.walk(lists)

    assert ConfiguredBy.before(walk, "deny") == [
             {"fail", "status", "first", %{value: 503, certain?: true, override?: false}}
           ]

    assert ConfiguredBy.before(walk, "after-fail") == [
             {"fail", "status", "first", %{value: 503, certain?: true, override?: false}},
             {"fail", "message", "later", %{value: "too late", certain?: true, override?: false}}
           ]

    # A step not in the walk (no id yet) may be filled by any of them, and
    # may run before any of them: none is certain.
    assert [%{certain?: false}, %{certain?: false}] =
             walk |> ConfiguredBy.before(nil) |> Enum.map(&elem(&1, 3))
  end

  test "before/2 is certain only of a step at the top of a section" do
    lists = %{
      "before" => [
        %{
          "id" => "branch",
          "type" => "choice",
          "branches" => [
            %{"when" => [], "steps" => [config("nested", %{"fail" => %{"status" => 502}})]}
          ]
        },
        config("top", %{"fail" => %{"message" => "top"}}),
        %{"id" => "deny", "plugin" => "fail", "settings" => %{}}
      ],
      "on_error" => [
        config("on-error", %{"fail" => %{"type" => "x"}}),
        %{"id" => "recover", "plugin" => "fail", "settings" => %{}}
      ]
    }

    walk = ConfiguredBy.walk(lists)

    certain =
      for {_plugin, key, _step, %{certain?: certain?}} <- ConfiguredBy.before(walk, "deny"),
          into: %{},
          do: {key, certain?}

    assert certain["message"] == true
    refute certain["status"]

    # A step in On error may run after a failure before any of them.
    refute walk |> ConfiguredBy.before("recover") |> Enum.any?(&elem(&1, 3).certain?)
  end

  test "by_plugin/1 keeps a pipeline's conditions for the editor to word" do
    condition = %{"type" => "path", "operator" => "starts_with", "value" => "/admin"}

    assert %{"fail" => %{"status" => [%{conditions: [^condition]}]}} =
             ConfiguredBy.by_plugin([
               pipeline("p1", "admin", [config("c1", %{"fail" => %{"status" => 403}})], %{
                 conditions: [condition]
               })
             ])
  end

  test "for_plugin/4 cuts the pipelines after this one, but for private and called ones" do
    elsewhere =
      ConfiguredBy.by_plugin([
        pipeline("outer", "outer", [config("outer-config", %{"fail" => %{"status" => 503}})], %{
          priority: 10
        }),
        pipeline("inner", "inner", [config("inner-config", %{"fail" => %{"message" => "no"}})], %{
          priority: 30
        }),
        # The same priority: the name decides, "alpha" before "edited".
        pipeline("tie", "alpha", [config("tie-config", %{"fail" => %{"error_target" => "t"}})], %{
          priority: 20
        }),
        pipeline("helper", "helper", [config("helper-config", %{"fail" => %{"type" => "x"}})], %{
          private: true
        }),
        pipeline("callee", "callee", [config("callee-config", %{"fail" => %{"code" => "c"}})], %{
          priority: 90
        }),
        pipeline("named", "by name", [config("named-config", %{"fail" => %{"detail" => "d"}})], %{
          priority: 95
        }),
        # Called through "via", which the edited pipeline may call.
        pipeline("via", "via", [call_by_id("deep")], %{priority: 96}),
        pipeline("deep", "deep", [config("deep-config", %{"fail" => %{"reason" => "r"}})], %{
          priority: 97
        })
      ])

    edited = %{
      priority: 20,
      name: "edited",
      before: [
        %{"id" => "call", "plugin" => "call", "settings" => %{"pipeline_id" => "callee"}},
        %{"id" => "deny", "plugin" => "fail", "settings" => %{}}
      ]
    }

    keys = fn cut ->
      elsewhere |> ConfiguredBy.for_plugin("fail", [], cut) |> Enum.map(&elem(&1, 0))
    end

    # On the request head: inner and "by name" have not run; the private
    # helper and the callee run where they are called.
    assert keys.(ConfiguredBy.cut(true, edited)) == ["code", "error_target", "status", "type"]

    # A Script that calls "by name" keeps it too.
    script = %{
      "id" => "script",
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => ~s|pipeline.call("by name", {})|}
    }

    assert "detail" in keys.(ConfiguredBy.cut(true, Map.update!(edited, :before, &[script | &1])))

    # A pipeline called through one this pipeline calls stays as well.
    via = %{"id" => "via", "plugin" => "call", "settings" => %{"pipeline_id" => "via"}}

    assert "reason" in keys.(ConfiguredBy.cut(true, Map.update!(edited, :before, &[via | &1])))
    refute "reason" in keys.(ConfiguredBy.cut(true, edited))

    # Off the request head every pipeline may have run.
    assert keys.(ConfiguredBy.cut(false, edited)) ==
             ["code", "detail", "error_target", "message", "reason", "status", "type"]

    refute ConfiguredBy.cut(false, edited).head?

    # The pipeline's own steps before the step stay whatever the cut.
    assert {"message", [%{step: "own", pipeline_id: nil}]} =
             elsewhere
             |> ConfiguredBy.for_plugin(
               "fail",
               [{"fail", "message", "own", %{value: "own", certain?: true}}],
               ConfiguredBy.cut(true, edited)
             )
             |> List.keyfind("message", 0)
  end

  # An own step certain to run before the step overrides what ran before
  # it: earlier own steps and the pipelines before this one in the cascade.
  # Pipelines after it, a private one and a called one may run later.
  test "for_plugin/4 leaves out what an own step certain to run overrides" do
    elsewhere =
      ConfiguredBy.by_plugin([
        pipeline("outer", "outer", [config("outer-config", %{"fail" => %{"status" => 418}})], %{
          priority: 10
        }),
        pipeline("inner", "inner", [config("inner-config", %{"fail" => %{"status" => 409}})], %{
          priority: 90
        }),
        pipeline(
          "helper",
          "helper",
          [config("helper-config", %{"fail" => %{"status" => 401}})],
          %{
            private: true
          }
        ),
        pipeline(
          "callee",
          "callee",
          [config("callee-config", %{"fail" => %{"status" => 402}})],
          %{
            priority: 5
          }
        )
      ])

    edited = %{priority: 50, name: "edited", before: [call_by_id("callee")]}

    here = [
      {"fail", "status", "maybe", %{value: 500, certain?: false}},
      {"fail", "status", "sure", %{value: 503, certain?: true}},
      {"fail", "message", "maybe", %{value: "x", certain?: false}}
    ]

    values = fn here, cut ->
      elsewhere
      |> ConfiguredBy.for_plugin("fail", here, cut)
      |> Map.new(fn {key, entries} -> {key, Enum.map(entries, & &1.value)} end)
    end

    assert values.(here, ConfiguredBy.cut(false, edited)) == %{
             "status" => [503, 409, 401, 402],
             "message" => ["x"]
           }

    # Without a certain own step, everything that may run stays.
    maybe = Enum.take(here, 1)

    assert values.(maybe, ConfiguredBy.cut(false, edited)) == %{
             "status" => [500, 418, 409, 401, 402]
           }

    # Without the pipeline's place, other pipelines are not judged.
    assert values.(here, nil) == %{"status" => [503, 418, 409, 401, 402], "message" => ["x"]}
  end

  test "a Configuration step's Pipeline call traceparent is listed as Request's trace_context, weaker than a setting" do
    traceparent = fn id, value, plugins ->
      %{
        "id" => id,
        "plugin" => "configuration",
        "settings" => %{"pipeline_calls_send_traceparent" => value, "plugins" => plugins}
      }
    end

    # An override alone lists as the value it decides; it is not a setting
    # the step is filled with.
    lists = %{"before" => [traceparent.("off", false, %{})]}
    assert ConfiguredBy.in_lists(lists) == []

    assert [{"off", [{"request", "trace_context", "off", true}], :before, true}] =
             ConfiguredBy.walk(lists)

    elsewhere =
      ConfiguredBy.by_plugin([
        pipeline("outer", "outer", [traceparent.("outer-on", true, %{})], %{priority: 10}),
        pipeline(
          "wrapper",
          "wrapper",
          [config("wrapper-send", %{"request" => %{"trace_context" => "off"}})],
          %{priority: 20}
        )
      ])

    edited = %{priority: 50, name: "edited", before: []}

    values = fn here ->
      elsewhere
      |> ConfiguredBy.for_plugin("request", here, ConfiguredBy.cut(false, edited))
      |> Map.new(fn {key, entries} -> {key, Enum.map(entries, &{&1.step, &1.value})} end)
    end

    assert values.([]) == %{
             "trace_context" => [{"outer-on", "send"}, {"wrapper-send", "off"}]
           }

    # An own override certain to run replaces an earlier override, but not
    # a setting, which fills the step and so wins.
    own_off = [
      {"request", "trace_context", "cfg", %{value: "off", certain?: true, override?: true}}
    ]

    assert values.(own_off) == %{"trace_context" => [{"cfg", "off"}, {"wrapper-send", "off"}]}

    # An own setting certain to run replaces both.
    own_set = [
      {"request", "trace_context", "cfg", %{value: "off", certain?: true, override?: true}},
      {"request", "trace_context", "set", %{value: "send", certain?: true, override?: false}}
    ]

    assert values.(own_set) == %{"trace_context" => [{"set", "send"}]}
  end
end
