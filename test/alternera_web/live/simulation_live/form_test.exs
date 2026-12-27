defmodule AlterneraWeb.SimulationLive.FormTest do
  @moduledoc """
  A simulation as its page edits it: from what is stored and back, what is
  typed, what is wrong with it, and what a run of it would meet.
  """
  use ExUnit.Case, async: true

  alias Alternera.HostPattern
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulation.Rows
  alias AlterneraWeb.SimulationLive.Form

  @known %{environments: [], pipelines: [], steps: []}

  defp uuid, do: Ecto.UUID.generate()

  defp stored(attrs \\ %{}) do
    struct!(
      Simulation,
      Map.merge(
        %{
          name: "Orders",
          environment_id: uuid(),
          duration_seconds: 100,
          stop_at_failed_percent: 35,
          send_rows: [
            %{
              "id" => "one",
              "saved_request_id" => uuid(),
              "rate" => 0.5,
              "per" => "hour",
              "volume" => 10,
              "pipeline_id" => uuid()
            },
            %{
              "id" => "two",
              "saved_request_id" => uuid(),
              "rate" => 120,
              "per" => "minute",
              "volume" => 0,
              "pipeline_id" => nil
            }
          ],
          answer_rules: [
            %{
              "id" => "a",
              "host_pattern" => "*.example.com",
              "conditions" => [
                %{"type" => "method", "value" => "POST"},
                %{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}
              ],
              "answer" => "mock",
              "mock_ids" => [uuid(), uuid()]
            },
            %{
              "id" => "b",
              "host_pattern" => nil,
              "conditions" => [],
              "answer" => "real",
              "pipeline_id" => uuid(),
              "allow_writes" => true
            }
          ],
          rest_mock_ids: [uuid()],
          allowed_steps: ["p/one", "p/gone"]
        },
        attrs
      )
    )
  end

  defp row(form, attrs), do: %{form | sends: Enum.map(form.sends, &Map.merge(&1, attrs))}

  describe "what is stored" do
    test "comes back as it was" do
      simulation = stored()
      assert {:ok, attrs} = simulation |> Form.of() |> Form.attrs(:unread)

      for field <- Map.keys(attrs),
          do: assert({field, attrs[field]} == {field, Map.fetch!(simulation, field)})

      assert Rows.check(:send_rows, attrs.send_rows) == :ok
      assert Rows.check(:answer_rules, attrs.answer_rules) == :ok
    end

    test "every length comes back, whole minutes or not" do
      for seconds <- [1, 2, 7, 30, 59, 61, 90, 100, 3_601, 86_399, 86_400] do
        form = Form.of(stored(%{duration_seconds: seconds}))
        assert {seconds, Form.seconds(form)} == {seconds, seconds}
      end

      assert Form.of(stored(%{duration_seconds: 90})).minutes == "1.5"
      assert Form.of(stored(%{duration_seconds: 600})).minutes == "10"
    end

    test "a step that is gone is left out" do
      assert {:ok, %{allowed_steps: ["p/one"]}} =
               stored() |> Form.of() |> Form.attrs(["p/one", "p/two"])
    end

    test "the Saved environment by its id is the same as none" do
      simulation = stored()
      assert Form.of(simulation, simulation.environment_id).environment_id == ""
    end

    test "a rule keeps only what its answer uses" do
      form = Form.of(stored())
      form = Form.put(form, %{"rule" => %{"r1" => %{"answer" => "real"}}}, @known)
      assert {:ok, %{answer_rules: [rule, _]}} = Form.attrs(form, :unread)
      refute Map.has_key?(rule, "mock_ids")
      assert rule["allow_writes"] == false

      # Changed back it is what it was: the mocks were not forgotten.
      back = Form.put(form, %{"rule" => %{"r1" => %{"answer" => "mock"}}}, @known)
      refute Form.same?(form, Form.of(stored()))
      assert length(Form.mock_ids(back, "r1")) == 2
    end
  end

  describe "what is typed" do
    test "is kept, and said to be wrong" do
      form = Form.of(stored())

      form =
        Form.put(
          form,
          %{
            "simulation" => %{"minutes" => "1x", "stop" => "0", "name" => " "},
            "send" => %{"s1" => %{"rate" => "0", "volume" => "-1"}}
          },
          @known
        )

      assert %{minutes: "1x", stop: "0"} = form
      errors = Form.errors(form)

      assert Map.keys(errors) |> Enum.sort() ==
               Enum.sort([:minutes, :name, :stop, {"s1", :rate}, {"s1", :volume}])

      assert Form.typing_errors(errors) |> Map.keys() |> Enum.sort() ==
               Enum.sort([:minutes, :stop, {"s1", :rate}, {"s1", :volume}])

      assert {:error, ^errors} = Form.attrs(form, :unread)
    end

    test "only what is offered is taken" do
      form = Form.of(stored())
      [row, _] = form.sends

      put =
        Form.put(
          form,
          %{
            "simulation" => %{"environment_id" => uuid(), "name" => %{"a" => "b"}},
            "send" => %{
              "s1" => %{"per" => "day", "pipeline_id" => uuid()},
              "s9" => %{"rate" => "1"}
            },
            "rule" => %{"r1" => %{"answer" => "none"}, "r2" => "x"},
            "rest" => "x",
            "steps" => ["p/other"]
          },
          %{@known | steps: ["p/one"]}
        )

      assert put.environment_id == form.environment_id
      assert put.name == form.name
      assert hd(put.sends) == row
      assert put.rules == form.rules
      # A step that is not listed is not the page's to untick.
      assert put.steps == ["p/gone"]
    end

    test "a number is written the way the page writes one" do
      assert Form.number(" 0.5 ") == {:ok, 0.5}
      assert Form.number("0,5") == {:ok, 0.5}
      assert Form.number(".5") == {:ok, 0.5}
      assert Form.number("1,000") == {:ok, 1000}
      assert Form.number("12") == {:ok, 12}

      for text <- ["", "-1", "1.", "1e3", "ten", "1 000", String.duplicate("9", 60)],
          do: assert({text, Form.number(text)} == {text, :error})
    end

    test "the length ends at a day" do
      form = Form.new()
      assert Form.seconds(%{form | minutes: "0.5"}) == 30
      assert Form.seconds(%{form | minutes: "1440"}) == 86_400

      for minutes <- ["1441", "0", "0.001", ""],
          do: assert(Form.seconds(%{form | minutes: minutes}) == nil)
    end
  end

  test "sums what is sent, without what is not a number" do
    form = Form.new() |> Form.add_request(uuid()) |> Form.add_request(uuid())
    form = row(form, %{rate: "120", per: "minute", volume: "0.5"})
    assert Form.total_per_second(form) == 2.0
    [a, b] = form.sends
    form = %{form | sends: [a, %{b | rate: ""}]}
    assert Form.total_per_second(form) == 1.0
    assert Form.effective(b) == 60.0
    assert Form.per_second(%{b | rate: ""}) == nil
  end

  test "rules move, and stay at the ends" do
    {form, a} = Form.add_rule(Form.new())
    {form, b} = Form.add_rule(form)
    keys = fn form -> Enum.map(form.rules, & &1.key) end

    assert keys.(Form.move_rule(form, b, :up)) == [b, a]
    assert keys.(Form.move_rule(form, a, :down)) == [b, a]
    assert keys.(Form.move_rule(form, a, :up)) == [a, b]
    assert keys.(Form.move_rule(form, b, :down)) == [a, b]
    assert keys.(Form.move_rule(form, "r99", :up)) == [a, b]
    refute Form.same?(form, Form.move_rule(form, b, :up))
  end

  test "conditions on the body are not offered" do
    types = Enum.map(Form.condition_types(), &elem(&1, 1))
    assert "method" in types and "path" in types
    refute Enum.any?(types, &String.starts_with?(&1, "request_body"))
  end

  describe "what no rule covers" do
    setup do
      id = uuid()
      form = Form.new() |> Form.add_request(id) |> Form.add_request(id)
      %{form: form, requests: %{id => %{name: "A", method: "POST", host: "orders.example.com"}}}
    end

    defp with_rule(form, host, conditions) do
      {form, key} = Form.add_rule(form)

      Form.update_rule(form, key, fn rule ->
        Enum.reduce(conditions, %{rule | host: host}, fn {type, field, value}, rule ->
          rule = Form.add_condition(rule, type)
          last = rule.conditions |> Map.keys() |> Enum.max()
          Form.put_condition(rule, last, field, value)
        end)
      end)
    end

    test "is said once for a host", %{form: form, requests: requests} do
      assert Form.uncovered(form, requests) == [
               %{host: "orders.example.com", method: nil, count: 2}
             ]

      assert Form.uncovered(row(form, %{volume: "0"}), requests) == []
      assert Form.uncovered(form, %{}) == []
    end

    test "is nothing with a rule for the host", %{form: form, requests: requests} do
      for host <- ["orders.example.com", "ORDERS.example.com", "*.example.com"],
          do: assert(form |> with_rule(host, []) |> Form.uncovered(requests) == [])

      assert [_] = form |> with_rule("other.example.com", []) |> Form.uncovered(requests)
      assert [_] = form |> with_rule("", []) |> Form.uncovered(requests)
    end

    test "takes a condition it cannot judge as holding", %{form: form, requests: requests} do
      form = with_rule(form, "orders.example.com", [{"path", "pattern", "/nowhere"}])
      assert Form.uncovered(form, requests) == []
    end

    test "counts a rule for another method out", %{form: form, requests: requests} do
      form = with_rule(form, "orders.example.com", [{"method", "value", "GET"}])

      assert Form.uncovered(form, requests) == [
               %{host: "orders.example.com", method: "POST", count: 2}
             ]
    end
  end

  describe "what a real system rule reaches" do
    defp host(pattern, max \\ nil) do
      {:ok, parsed} = HostPattern.parse(pattern)
      %{id: pattern, pattern: parsed, max_per_second: max}
    end

    defp reach(host, hosts), do: Form.reach(%{any_host: host == nil, host: host}, hosts)

    test "is an allowed host, or not" do
      hosts = [host("orders.example.com", 6), host("*.pay.example.com")]
      assert reach("orders.example.com", hosts) == {:allowed, 6}
      assert reach("a.pay.example.com", hosts) == {:allowed, nil}
      assert reach("pay.example.com", hosts) == :not_allowed
      assert reach("*.pay.example.com", hosts) == {:allowed, nil}
      assert reach("*.eu.pay.example.com", hosts) == {:allowed, nil}
      assert reach("*.example.com", hosts) == :some
      assert reach("*.example.org", hosts) == :not_allowed
      assert reach(nil, hosts) == :some
      assert reach("", hosts) == nil
    end
  end
end
