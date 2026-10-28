defmodule AlterneraProxy.Testing.ReviewTest do
  @moduledoc """
  The guarded writes of the test review (`Testing.Review`): candidates settle
  once, copied values are written against the test that was looked at, mergeable
  edits are re-based on the fresh test, and every write is announced.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.AssertionHelpers
  alias AlterneraProxy.Testing.Review
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestUpdateCandidate

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "review-#{System.unique_integer([:positive])}@test.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, opts: [actor: user, tenant: tenant.id]}
  end

  defp create_exchange(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/1",
      status_code: 201,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json", "x-new" => "1"},
      response_text_body: ~s({"name":"Bob"}),
      response_content_type: "application/json",
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_mock(tenant, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          update_available: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json", "x-old" => "1"},
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_candidate(tenant, test, exchange, summary \\ %{}) do
    TestUpdateCandidate
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        exchange_id: exchange.id,
        similarity_score: 0.95,
        diff_summary: summary,
        response_diff: "- Alice\n+ Bob",
        headers_diff: %{
          "x-new" => %{"change" => "added", "value" => "1"},
          "x-skip" => %{"change" => "added", "value" => "2"}
        },
        status_code_changed: true,
        detected_at: DateTime.utc_now()
      },
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp reload_candidate(c, tenant),
    do: Ash.get!(TestUpdateCandidate, c.id, authorize?: false, tenant: tenant.id)

  defp reload_test(t, tenant), do: Ash.get!(Test, t.id, authorize?: false, tenant: tenant.id)

  defp bump(test, tenant, attrs) do
    Test.update!(test, attrs, authorize?: false, tenant: tenant.id)
  end

  defp with_assertions(tenant) do
    create_mock(tenant, %{
      assertions: %{
        "assertions" => [
          %{"id" => "a1", "type" => "response_body", "operator" => "equals", "value" => "one"},
          %{"id" => "a2", "type" => "response_body", "operator" => "equals", "value" => "two"}
        ],
        "groups" => []
      }
    })
  end

  defp value_of(test, id) do
    test.assertions["assertions"] |> Enum.find(&(&1["id"] == id)) |> Map.get("value")
  end

  describe "settle_candidate/3" do
    setup %{tenant: tenant} do
      mock = create_mock(tenant)
      {:ok, mock: mock, candidate: create_candidate(tenant, mock, create_exchange(tenant))}
    end

    test "apply then dismiss: the second loses, only one stamp", ctx do
      %{candidate: c, opts: opts, tenant: tenant} = ctx
      assert {:ok, applied} = Review.settle_candidate(c, :applied, opts)
      assert applied.applied_at

      assert {:error, {:already_settled, fresh}} =
               Review.settle_candidate(c, {:dismissed, "late"}, opts)

      assert fresh.applied_at
      settled = reload_candidate(c, tenant)
      assert settled.applied_at && is_nil(settled.dismissed_at)
    end

    test "dismiss then apply: the second loses, only one stamp", ctx do
      %{candidate: c, opts: opts, tenant: tenant} = ctx
      assert {:ok, dismissed} = Review.settle_candidate(c, {:dismissed, "no"}, opts)
      assert dismissed.dismissed_at

      assert {:error, {:already_settled, fresh}} = Review.settle_candidate(c, :applied, opts)
      assert fresh.dismissed_at
      settled = reload_candidate(c, tenant)
      assert settled.dismissed_at && is_nil(settled.applied_at)
    end

    test "refreshes update_available", ctx do
      %{candidate: c, opts: opts, tenant: tenant, mock: mock} = ctx
      assert reload_test(mock, tenant).update_available
      {:ok, _} = Review.settle_candidate(c, :applied, opts)
      refute reload_test(mock, tenant).update_available
    end
  end

  describe "write_test/3" do
    test "a stale base is refused with the fresh test", %{tenant: tenant, opts: opts} do
      mock = create_mock(tenant)
      bump(mock, tenant, %{name: "changed by someone else"})

      assert {:error, {:stale, fresh, by}} = Review.write_test(mock, %{status_code: 404}, opts)
      assert fresh.name == "changed by someone else"
      assert is_binary(by)
      assert reload_test(mock, tenant).status_code == 200
    end

    test "bookkeeping-only changes are not a conflict", %{tenant: tenant, opts: opts} do
      mock = create_mock(tenant)

      Test.record_staleness_state!(mock, %{update_available: false},
        authorize?: false,
        tenant: tenant.id
      )

      assert {:ok, %{status_code: 404}} = Review.write_test(mock, %{status_code: 404}, opts)
    end
  end

  describe "edit_test/3" do
    test "retries on a concurrent change and keeps the other writer's edit", ctx do
      %{tenant: tenant, opts: opts} = ctx
      mock = with_assertions(tenant)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      result =
        Review.edit_assertions(
          mock.id,
          fn assertions ->
            n = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})

            # The other reviewer accepts a2 while this edit is being built.
            if n == 1 do
              {:ok, _} =
                Review.edit_assertions(
                  mock.id,
                  &AssertionHelpers.update_assertion_value(
                    &1,
                    "a2",
                    "TWO"
                  ),
                  opts
                )
            end

            AssertionHelpers.update_assertion_value(
              assertions,
              "a1",
              "ONE"
            )
          end,
          opts
        )

      assert {:ok, test} = result
      assert Agent.get(calls, & &1) == 2
      assert value_of(test, "a1") == "ONE"
      assert value_of(test, "a2") == "TWO"
      assert value_of(reload_test(mock, tenant), "a2") == "TWO"
    end

    test "gives up as busy when the test never settles", %{tenant: tenant, opts: opts} do
      mock = create_mock(tenant)

      assert {:error, :busy} =
               Review.edit_test(
                 mock.id,
                 fn test ->
                   bump(test, tenant, %{name: "n#{System.unique_integer([:positive])}"})
                   {:ok, %{description: "mine"}}
                 end,
                 opts
               )
    end

    test "an unknown assertion is reported", %{tenant: tenant, opts: opts} do
      mock = with_assertions(tenant)

      assert {:error, :assertion_not_found} =
               Review.edit_assertions(
                 mock.id,
                 &AssertionHelpers.update_assertion_value(&1, "nope", "x"),
                 opts
               )
    end
  end

  describe "ignore rules" do
    test "ignore_body_path and ignore_header write the rule to the fresh test", ctx do
      %{tenant: tenant, opts: opts} = ctx
      mock = create_mock(tenant)
      bump(mock, tenant, %{name: "renamed meanwhile"})

      assert {:ok, test} = Review.ignore_body_path(mock.id, "$.ts", opts)
      assert test.name == "renamed meanwhile"
      assert inspect(test.ignored_diff_patterns) =~ "$.ts"

      assert {:ok, test} = Review.ignore_header(mock.id, "x-request-id", opts)
      assert inspect(test.ignored_diff_patterns) =~ "x-request-id"
      assert inspect(test.ignored_diff_patterns) =~ "$.ts"
    end
  end

  describe "accept_candidate/3" do
    setup %{tenant: tenant} do
      mock = create_mock(tenant)
      exchange = create_exchange(tenant)
      {:ok, mock: mock, exchange: exchange, candidate: create_candidate(tenant, mock, exchange)}
    end

    test ":all copies status, headers and body and settles the candidate", ctx do
      %{candidate: c, opts: opts, tenant: tenant, exchange: ex} = ctx
      assert {:ok, %{test: test, candidate: settled}} = Review.accept_candidate(c.id, :all, opts)
      assert test.status_code == 201
      assert test.response_headers == ex.response_headers
      assert test.response_text_body == ~s({"name":"Bob"})
      assert test.last_updated_from_exchange_id == ex.id
      assert settled.applied_at
      assert reload_candidate(c, tenant).applied_at
    end

    test ":body leaves the candidate pending and the headers alone", ctx do
      %{candidate: c, opts: opts, tenant: tenant} = ctx
      assert {:ok, %{test: test}} = Review.accept_candidate(c.id, :body, opts)
      assert test.response_text_body == ~s({"name":"Bob"})
      assert test.status_code == 200
      assert test.response_headers["x-old"] == "1"
      assert Review.pending?(reload_candidate(c, tenant))
    end

    test ":headers applies the header diff minus skipped names", ctx do
      %{candidate: c, opts: opts, tenant: tenant} = ctx

      assert {:ok, %{test: test}} =
               Review.accept_candidate(c.id, :headers, opts ++ [skip_headers: ["x-skip"]])

      assert test.response_headers["x-new"] == "1"
      refute Map.has_key?(test.response_headers, "x-skip")
      assert test.response_headers["x-old"] == "1"
      assert test.response_text_body == ~s({"name":"Alice"})
      assert Review.pending?(reload_candidate(c, tenant))
    end

    test ":status copies only the status code", ctx do
      %{candidate: c, opts: opts} = ctx
      assert {:ok, %{test: test}} = Review.accept_candidate(c.id, :status, opts)
      assert test.status_code == 201
      assert test.response_text_body == ~s({"name":"Alice"})
    end

    test "a base the test moved past is refused and nothing is written", ctx do
      %{candidate: c, opts: opts, mock: mock, tenant: tenant} = ctx
      bump(mock, tenant, %{name: "other"})

      assert {:error, {:stale, fresh, _by}} =
               Review.accept_candidate(c.id, :body, opts ++ [base: mock])

      assert fresh.name == "other"
      assert reload_test(mock, tenant).response_text_body == ~s({"name":"Alice"})
    end

    test "a settled candidate is refused before any write", ctx do
      %{candidate: c, opts: opts, tenant: tenant, mock: mock} = ctx
      {:ok, _} = Review.dismiss_candidate(c.id, "nope", opts)

      assert {:error, {:already_settled, _}} = Review.accept_candidate(c.id, :all, opts)
      assert reload_test(mock, tenant).status_code == 200
    end

    test ":all is refused for a drift finding and a status-only comparison", ctx do
      %{tenant: tenant, opts: opts, mock: mock, exchange: ex} = ctx

      for comparison <- ["body_drift", "status_only"] do
        c = create_candidate(tenant, mock, ex, %{"comparison" => comparison})
        assert {:error, {:not_allowed, message}} = Review.accept_candidate(c.id, :all, opts)
        assert message =~ "drift"
        assert Review.pending?(reload_candidate(c, tenant))
      end
    end

    test "is refused without the staleness feature", ctx do
      %{candidate: c, opts: opts} = ctx
      features = Map.new(AlterneraProxy.Licensing.configured_features())

      AlterneraProxy.Licensing.put_test_override(
        :features,
        Map.put(features, :test_staleness, false)
      )

      assert {:error, :not_licensed} = Review.accept_candidate(c.id, :all, opts)
      assert {:error, :not_licensed} = Review.dismiss_candidate(c.id, "x", opts)
      assert {:error, :not_licensed} = Review.mark_applied(c.id, opts)
    end

    test "mark_applied settles after partial accepts", ctx do
      %{candidate: c, opts: opts} = ctx
      {:ok, _} = Review.accept_candidate(c.id, :body, opts)
      assert {:ok, settled} = Review.mark_applied(c.id, opts)
      assert settled.applied_at
    end
  end

  describe "accept_assertions/4" do
    test "an assertion pair is applied to the fresh test", %{tenant: tenant, opts: opts} do
      mock = with_assertions(tenant)

      {:ok, pairs_test} =
        Review.edit_assertions(
          mock.id,
          &AssertionHelpers.update_assertion_value(&1, "a2", "TWO"),
          opts
        )

      assert value_of(pairs_test, "a2") == "TWO"

      assert {:ok, %{test: test, accepted: ["a1"]}} =
               Review.accept_assertion_pairs(mock.id, [{"a1", {:value, "ONE"}}], opts)

      assert value_of(test, "a1") == "ONE"
      assert value_of(test, "a2") == "TWO"
    end
  end

  describe "notify/2" do
    test "every successful write broadcasts the decision", %{tenant: tenant, opts: opts} do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "tenant:#{tenant.id}:tests")
      mock = create_mock(tenant)
      candidate = create_candidate(tenant, mock, create_exchange(tenant))

      {:ok, _} = Review.dismiss_candidate(candidate.id, "x", opts)

      assert_receive {:review_decided,
                      %{
                        test_id: test_id,
                        item: item,
                        verdict: :dismissed,
                        by: by,
                        at: %DateTime{}
                      }}

      assert test_id == to_string(mock.id)
      assert item == "candidate:#{candidate.id}"
      assert by == Review.actor_name(opts[:actor])

      {:ok, _} = Review.ignore_header(mock.id, "date", opts)
      assert_receive {:review_decided, %{verdict: :ignore_rule, item: "failure:" <> _}}
    end

    test "actor_name falls back to email then someone" do
      assert Review.actor_name(%{name: "Anna", email: "a@x"}) == "Anna"
      assert Review.actor_name(%{email: "a@x"}) == "a@x"
      assert Review.actor_name(nil) == "someone"
    end
  end
end
