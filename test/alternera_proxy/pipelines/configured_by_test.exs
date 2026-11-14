defmodule AlterneraProxy.Pipelines.ConfiguredByTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ConfiguredBy

  defp config(id, plugins, extra \\ %{}),
    do:
      Map.merge(
        %{"id" => id, "plugin" => "configuration", "settings" => %{"plugins" => plugins}},
        extra
      )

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
             step: "c1"
           }

    assert partner.pipeline == "partner"
    assert partner_message.step == "c2"
  end

  test "for_plugin/3 puts this pipeline's own steps first, sorted by key" do
    elsewhere =
      ConfiguredBy.by_plugin([
        pipeline("p1", "api", [config("c1", %{"fail" => %{"status" => 503}})])
      ])

    here = [
      {"fail", "status", "mine"},
      {"fail", "message", "mine"},
      {"request", "method", "mine"}
    ]

    assert [{"message", [own_message]}, {"status", [own, other]}] =
             ConfiguredBy.for_plugin(elsewhere, "fail", here)

    assert own_message == %{
             pipeline_id: nil,
             pipeline: nil,
             host_pattern: nil,
             conditions: [],
             step: "mine"
           }

    assert own.pipeline_id == nil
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

    assert ConfiguredBy.before(walk, "deny") == [{"fail", "status", "first"}]

    assert ConfiguredBy.before(walk, "after-fail") == [
             {"fail", "status", "first"},
             {"fail", "message", "later"}
           ]

    # A step not in the walk (no id yet) may be filled by any of them.
    assert length(ConfiguredBy.before(walk, nil)) == 2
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
end
