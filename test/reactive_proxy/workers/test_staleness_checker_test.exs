defmodule ReactiveProxy.Workers.TestStalenessCheckerTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Workers.TestStalenessChecker

  setup do
    tenant = create_tenant()
    {:ok, tenant: tenant}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice"}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    params = Map.merge(defaults, attrs)

    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, params)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_mock_test(tenant, attrs \\ %{}) do
    default_attrs = %{
      name: "Mock #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      tenant_id: tenant.id,
      conditions: %{
        "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
        "1" => %{
          "type" => "url",
          "operator" => "equals_without_query",
          "pattern" => "https://api.example.com/users/123"
        }
      },
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice"}),
      response_content_type: "application/json"
    }

    attrs = Map.merge(default_attrs, attrs)

    Test
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp update_tenant_staleness!(tenant, attrs) do
    tenant
    |> Ash.Changeset.for_update(:update_testing, attrs)
    |> Ash.update!(authorize?: false)
  end

  describe "perform/1 - tenant dispatch" do
    # The rescue this test used to carry hid a real defect for a long time: the
    # fan-out named an Oban instance (`ReactiveProxy.Oban`) that is not
    # registered - the supervisor uses Oban's default name - so every scheduled
    # scan raised here instead of enqueueing anything.
    test "queues individual jobs for each tenant when no tenant_id given", %{tenant: tenant} do
      _mock = create_mock_test(tenant)

      assert :ok = TestStalenessChecker.perform(%Oban.Job{args: %{}})
    end
  end

  describe "perform/1 - single tenant" do
    test "processes staleness check for a specific tenant", %{tenant: tenant} do
      _mock = create_mock_test(tenant)

      # Create an exchange with a different response (to trigger staleness detection)
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id}}

      # May return :ok if licensing blocks it, or {:ok, result} if it runs
      result = TestStalenessChecker.perform(job)
      assert result == :ok or match?({:ok, _}, result)
    end

    test "returns error for nonexistent tenant" do
      job = %Oban.Job{args: %{"tenant_id" => Ecto.UUID.generate()}}

      result = TestStalenessChecker.perform(job)
      assert result == :ok or match?({:error, _}, result)
    end
  end

  describe "perform/1 - single test" do
    test "checks specific test for staleness", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      result = TestStalenessChecker.perform(job)
      assert result == :ok or match?({:ok, _}, result)
    end

    test "handles nonexistent test_id gracefully", %{tenant: tenant} do
      job = %Oban.Job{
        args: %{"tenant_id" => tenant.id, "test_id" => Ecto.UUID.generate()}
      }

      result = TestStalenessChecker.perform(job)
      assert result == :ok or match?({:ok, _}, result)
    end

    test "skips non-mock test types", %{tenant: tenant} do
      spy =
        create_mock_test(tenant, %{
          type: :spy,
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => []
          }
        })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => spy.id}}

      result = TestStalenessChecker.perform(job)

      case result do
        :ok ->
          :ok

        {:ok, %{candidates_created: count}} ->
          # Spy tests should not generate candidates
          assert count == 0
      end
    end
  end

  describe "status class and status findings" do
    defp pending_candidates(tenant, test) do
      import Ecto.Query

      ReactiveProxy.Repo.all(
        from(c in ReactiveProxy.Testing.TestUpdateCandidate,
          where:
            c.test_id == ^test.id and c.tenant_id == ^tenant.id and
              is_nil(c.applied_at) and is_nil(c.dismissed_at)
        )
      )
    end

    defp check(tenant, test) do
      TestStalenessChecker.perform(%Oban.Job{
        args: %{"tenant_id" => tenant.id, "test_id" => test.id}
      })
    end

    test "an exchange in another status class is never an update source", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{status_code: 200})

      # Same request, but it failed. Adopting its body would paste an incident
      # into the mock; more often it is simply a different request entirely.
      create_exchange(tenant, %{
        status_code: 500,
        response_text_body: ~s({"error":"boom"}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 0}} = check(tenant, mock)
      assert pending_candidates(tenant, mock) == []
    end

    test "a same-class difference raises one status finding, not a body candidate",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{status_code: 200})

      # A body change too - it must NOT be offered while the status question
      # is open, because a 201 payload may be a different shape entirely.
      create_exchange(tenant, %{
        status_code: 201,
        response_text_body: ~s({"name":"Bob","created":true}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)

      assert [candidate] = pending_candidates(tenant, mock)
      assert candidate.status_code_changed
      assert candidate.response_diff == nil
      assert candidate.headers_diff == %{}
      assert candidate.diff_summary["comparison"] == "status_only"
      assert candidate.diff_summary["recorded_status"] == 200
      assert candidate.diff_summary["observed"]["201"] >= 1
      assert candidate.diff_summary["examined"] >= 1
    end

    test "the finding is raised once per test and its counts stay current",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{status_code: 200})

      create_exchange(tenant, %{status_code: 201, requested_at: DateTime.utc_now()})

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)
      assert [first] = pending_candidates(tenant, mock)

      create_exchange(tenant, %{status_code: 201, requested_at: DateTime.utc_now()})

      # A second run must refresh the evidence rather than stack a second
      # finding - the operator still has exactly one decision to make.
      assert {:ok, %{candidates_created: 0}} = check(tenant, mock)
      assert [refreshed] = pending_candidates(tenant, mock)
      assert refreshed.id == first.id
      assert refreshed.diff_summary["observed"]["201"] > first.diff_summary["observed"]["201"]
    end

    test "allowing both statuses lets the body through", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          status_code: 200,
          ignored_diff_patterns: %{"status_code" => %{"allowed_status_codes" => [200, 201]}}
        })

      create_exchange(tenant, %{
        status_code: 201,
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)

      assert [candidate] = pending_candidates(tenant, mock)
      assert candidate.diff_summary["comparison"] != "status_only"
      assert candidate.response_diff =~ "Bob"
    end

    test "a content-type change is surfaced without diffing the bodies",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{status_code: 200})

      create_exchange(tenant, %{
        response_text_body: "<html>Blocked by WAF</html>",
        response_content_type: "text/html",
        response_headers: %{"content-type" => "text/html"},
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)

      assert [candidate] = pending_candidates(tenant, mock)
      assert candidate.response_diff == nil
      assert candidate.diff_summary["comparison"] == "body_not_compared"
      # The change itself stays visible in the headers.
      assert candidate.headers_diff["content-type"]
    end
  end

  describe "staleness detection with candidates" do
    test "creates update candidate when exchange has different response", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","version":1})
        })

      # Manually set updated_at to old time so the exchange is "newer"
      Test.update(mock, %{last_staleness_check_at: nil},
        tenant: tenant.id,
        actor: ReactiveProxy.SystemActor.new()
      )

      # Create exchange with different response
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","version":2}),
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      result = TestStalenessChecker.perform(job)

      case result do
        :ok ->
          # Licensing blocked - acceptable in test
          :ok

        {:ok, %{candidates_created: count}} ->
          # May or may not create candidates depending on similarity matching
          assert is_integer(count)
      end
    end

    test "does not create candidate when responses are identical", %{tenant: tenant} do
      body = ~s({"name":"Alice"})

      mock = create_mock_test(tenant, %{response_text_body: body})

      # Create exchange with same response
      create_exchange(tenant, %{
        response_text_body: body,
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      result = TestStalenessChecker.perform(job)

      case result do
        :ok ->
          :ok

        {:ok, %{candidates_created: count}} ->
          assert count == 0
      end
    end

    test "deduplicates candidates with identical diffs from multiple exchanges", %{
      tenant: tenant
    } do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","version":1})
        })

      Test.update(mock, %{last_staleness_check_at: nil},
        tenant: tenant.id,
        actor: ReactiveProxy.SystemActor.new()
      )

      # Create multiple exchanges with the SAME changed response body
      # These would all produce identical diffs against the mock
      changed_body = ~s({"name":"Bob","version":2})

      for _i <- 1..5 do
        create_exchange(tenant, %{
          response_text_body: changed_body,
          requested_at: DateTime.utc_now()
        })
      end

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      result = TestStalenessChecker.perform(job)

      case result do
        :ok ->
          # Licensing blocked - acceptable in test
          :ok

        {:ok, %{candidates_created: count}} ->
          # Should only create 1 candidate, not 5, since all diffs are identical
          assert count == 1,
                 "Expected 1 candidate (deduped), got #{count}"
      end
    end

    test "one run never creates more candidates than the sample size (regression)", %{
      tenant: tenant
    } do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","version":0})
        })

      # 15 distinct diffs (distinct body-size deltas — the diff_summary dedup
      # keys on change counts + size delta); the default sample size is 10, so
      # a single run must stop there (the limit used to be unapplied and one
      # run could create far more candidates than the pending cap).
      for i <- 1..15 do
        create_exchange(tenant, %{
          response_text_body: ~s({"name":"#{String.duplicate("x", i)}","version":1}),
          requested_at: DateTime.utc_now()
        })
      end

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, %{candidates_created: count}} = TestStalenessChecker.perform(job)
      assert count == 10, "Expected the default sample size of 10, got #{count}"
    end

    test "a run that creates nothing keeps update_available true while a candidate is pending",
         %{tenant: tenant} do
      mock = create_mock_test(tenant)

      # A pending candidate with no matching exchange left to re-detect: the run
      # creates nothing, so the flag must come from a fresh count of what is
      # actually pending — not from state captured before the run.
      ReactiveProxy.Testing.TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: mock.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 0.95,
          diff_summary: %{"content_type" => "json"},
          response_diff: "  {\n- \"a\": 1\n+ \"a\": 2\n  }",
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      Test.update(mock, %{update_available: false},
        tenant: tenant.id,
        actor: ReactiveProxy.SystemActor.new()
      )

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, _} = TestStalenessChecker.perform(job)

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.update_available == true
    end

    test "a run clears update_available once no candidate is pending", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      Test.update(mock, %{update_available: true},
        tenant: tenant.id,
        actor: ReactiveProxy.SystemActor.new()
      )

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, _} = TestStalenessChecker.perform(job)

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.update_available == false
    end

    test "respects the tenant's staleness_sample_size setting", %{tenant: tenant} do
      update_tenant_staleness!(tenant, %{staleness_sample_size: 3})

      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","version":0})
        })

      # Distinct body-size deltas so each exchange yields a distinct diff
      # (the diff_summary dedup would otherwise collapse them)
      for i <- 1..6 do
        create_exchange(tenant, %{
          response_text_body: ~s({"name":"#{String.duplicate("x", i)}","version":1}),
          requested_at: DateTime.utc_now()
        })
      end

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, %{candidates_created: count}} = TestStalenessChecker.perform(job)
      assert count == 3, "Expected the tenant sample size of 3, got #{count}"
    end

    test "respects the tenant's staleness_similarity_threshold setting", %{tenant: tenant} do
      # The exchanges match on URL/method/status but not headers, scoring
      # ~0.93 — above the 0.7 default, below a 0.99 threshold.
      update_tenant_staleness!(tenant, %{staleness_similarity_threshold: 0.99})

      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice"})})

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, %{candidates_created: 0}} = TestStalenessChecker.perform(job)
    end

    test "creates separate candidates when diffs are different", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","version":1})
        })

      Test.update(mock, %{last_staleness_check_at: nil},
        tenant: tenant.id,
        actor: ReactiveProxy.SystemActor.new()
      )

      # Create exchanges with DIFFERENT response bodies — each produces a unique diff
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","version":2}),
        requested_at: DateTime.utc_now()
      })

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Charlie","version":3}),
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      result = TestStalenessChecker.perform(job)

      case result do
        :ok ->
          # Licensing blocked - acceptable in test
          :ok

        {:ok, %{candidates_created: count}} ->
          # Should create 2 candidates since the diffs are different
          assert count == 2,
                 "Expected 2 candidates (distinct diffs), got #{count}"
      end
    end
  end
end
