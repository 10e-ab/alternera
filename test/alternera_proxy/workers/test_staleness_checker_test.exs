defmodule AlterneraProxy.Workers.TestStalenessCheckerTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.CandidateSweeper
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestUpdateCandidate
  alias AlterneraProxy.Workers.TestStalenessChecker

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

    AlterneraProxy.Proxy.HttpExchange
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
    # fan-out named an Oban instance (`AlterneraProxy.Oban`) that is not
    # registered - the supervisor uses Oban's default name - so every scheduled
    # scan raised here instead of enqueueing anything.
    test "queues individual jobs for each tenant when no tenant_id given", %{tenant: tenant} do
      _mock = create_mock_test(tenant)

      assert :ok = TestStalenessChecker.perform(%Oban.Job{args: %{}})
    end
  end

  describe "perform/1 - single tenant" do
    # The tenant scan finds its own tests, so a wrong field name in that query
    # is invisible from the single-test path: `get_tests_to_check` selected
    # `:url` and `:method`, which the Test resource has not had since the
    # request definition moved into `:conditions`. Every scan failed with
    # `NoSuchAttribute`, checked zero tests, and logged an error each tick.
    test "processes staleness check for a specific tenant", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      # Create an exchange with a different response (to trigger staleness detection)
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id}}

      assert {:ok, %{tests_checked: 1, candidates_created: 1, errors: 0}} =
               TestStalenessChecker.perform(job)

      assert [candidate] = pending_candidates(tenant, mock)
      assert candidate.response_diff =~ "Bob"

      # The scan owns the timestamp that paces it - leaving it nil would make
      # every tick re-check the same tests forever.
      reloaded = Ash.get!(Test, mock.id, tenant: tenant.id, authorize?: false)
      assert %DateTime{} = reloaded.last_staleness_check_at
    end

    test "checks every due mock, one batch of rows at a time", %{tenant: tenant} do
      mocks =
        for n <- 1..3 do
          url = "https://api.example.com/users/#{n}"

          mock =
            create_mock_test(tenant, %{
              conditions: %{
                "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
                "1" => %{
                  "type" => "url",
                  "operator" => "equals_without_query",
                  "pattern" => url
                }
              }
            })

          create_exchange(tenant, %{
            url: url,
            response_text_body: ~s({"name":"Bob"}),
            requested_at: DateTime.utc_now()
          })

          mock
        end

      job = %Oban.Job{args: %{"tenant_id" => tenant.id}}

      assert {:ok, %{tests_checked: 3, candidates_created: 3, errors: 0}} =
               TestStalenessChecker.perform(job)

      # The rows are read per batch rather than all at once, so each one must
      # still arrive complete enough to diff - a partially selected row would
      # silently compare nothing.
      for mock <- mocks do
        assert [candidate] = pending_candidates(tenant, mock)
        assert candidate.response_diff =~ "Bob"
      end
    end

    # `@batch_size` is 50, so this is the first size that produces more than
    # one chunk - the boundary where an off-by-one in the chunk/load/map loop
    # would drop or double-count a batch. No matching exchanges, so each check
    # is cheap.
    test "loads and checks every batch when the tenant has more than one",
         %{tenant: tenant} do
      for n <- 1..51 do
        create_mock_test(tenant, %{
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://api.example.com/batch/#{n}"
            }
          }
        })
      end

      assert {:ok, %{tests_checked: 51, candidates_created: 0, errors: 0}} =
               TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})
    end

    # Both queries the scan runs - the ID list and the batch read - carry this
    # predicate, so a disabled mock cannot be checked from either. (The batch
    # read's copy also covers a mock disabled WHILE the run walks a long ID
    # list; that interleaving has no injection point to test against, so this
    # asserts the outcome the two filters share.)
    test "a disabled mock is never scanned", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      mock
      |> Ash.Changeset.for_update(:update, %{enabled: false})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      assert {:ok, %{tests_checked: 0, candidates_created: 0, errors: 0}} =
               TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      assert pending_candidates(tenant, mock) == []
    end

    # The sweep at the top of a run can clear the badge from under the struct
    # the run is holding: it re-reads the row, retires what the rules now
    # cover, and writes `update_available: false`. Ash then DROPS a write whose
    # value already matches the loaded struct, so the run's own
    # "candidates pending, badge on" write - computed from a fresh count - was
    # silently skipped, leaving a pending candidate with the badge off.
    test "a candidate raised after the sweep cleared the badge turns it back on",
         %{tenant: tenant} do
      mock = create_mock_test(tenant)

      # Retired by the sweep: another status class is never an update source.
      stale_exchange =
        create_exchange(tenant, %{
          status_code: 500,
          response_text_body: ~s({"error":"boom"}),
          requested_at: DateTime.utc_now()
        })

      AlterneraProxy.Testing.TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: mock.id,
          exchange_id: stale_exchange.id,
          similarity_score: 0.95,
          diff_summary: %{"fields_changed" => 1},
          response_diff: "- boom",
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, mock} =
        Test.record_staleness_state(mock, %{update_available: true},
          tenant: tenant.id,
          actor: AlterneraProxy.SystemActor.new()
        )

      assert mock.update_available

      # And this one is a genuine new candidate for the same mock.
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{tests_checked: 1, candidates_created: 1}} =
               TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      assert [_new_candidate] = pending_candidates(tenant, mock)
      assert Ash.get!(Test, mock.id, tenant: tenant.id, authorize?: false).update_available
    end

    # The scan writes `last_staleness_check_at` on every test it touches and
    # `update_available` whenever the count moves. Both attributes are
    # paper-trail-ignored, so routing them through the `:update` action left a
    # version row per write with an EMPTY `changes` map - contentless history
    # that the version UI and the `test-versions` route then show, growing by
    # tenant-mock-count on every tick.
    test "housekeeping writes leave no empty version rows", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      before_count = version_count(mock)

      assert {:ok, %{tests_checked: 1, candidates_created: 1}} =
               TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # The flag was flipped and the timestamp stamped, so the write happened.
      reloaded = Ash.get!(Test, mock.id, tenant: tenant.id, authorize?: false)
      assert reloaded.update_available
      assert %DateTime{} = reloaded.last_staleness_check_at

      assert version_count(mock) == before_count
    end

    defp version_count(test) do
      %{rows: [[count]]} =
        AlterneraProxy.Repo.query!(
          "SELECT count(*) FROM tests_versions WHERE version_source_id = $1",
          [Ecto.UUID.dump!(test.id)]
        )

      count
    end

    test "a test checked within the tenant's interval is skipped", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob"}),
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id}}
      assert {:ok, %{tests_checked: 1}} = TestStalenessChecker.perform(job)

      # Second tick, same hour: the interval filter must exclude it.
      assert {:ok, %{tests_checked: 0, candidates_created: 0}} =
               TestStalenessChecker.perform(job)

      assert [_one] = pending_candidates(tenant, mock)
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

      # Spy tests should not generate candidates
      assert {:ok, %{candidates_created: 0}} = TestStalenessChecker.perform(job)
    end
  end

  describe "the tenant's mock switch (mock_staleness_enabled)" do
    setup %{tenant: tenant} do
      mock = create_mock_test(tenant)
      create_exchange(tenant, %{response_text_body: ~s({"name":"Bob"})})
      tenant = update_tenant_staleness!(tenant, %{mock_staleness_enabled: false})
      %{tenant: tenant, mock: mock}
    end

    test "off, the tenant scan checks no mock", %{tenant: tenant, mock: mock} do
      assert {:ok, %{tests_checked: 0, candidates_created: 0}} =
               TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      assert pending_candidates(tenant, mock) == []
    end

    test "off, an on-demand check reports it is off and checks nothing",
         %{tenant: tenant, mock: mock} do
      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, %{disabled: true, candidates_created: 0}} = TestStalenessChecker.perform(job)
      assert pending_candidates(tenant, mock) == []

      reloaded = Ash.get!(Test, mock.id, tenant: tenant.id, authorize?: false)
      assert reloaded.last_staleness_check_at == nil
    end

    test "on again, the mock is checked", %{tenant: tenant, mock: mock} do
      update_tenant_staleness!(tenant, %{mock_staleness_enabled: true})

      assert {:ok, %{tests_checked: 1, candidates_created: 1}} =
               TestStalenessChecker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      assert [_candidate] = pending_candidates(tenant, mock)
    end
  end

  describe "status class and status findings" do
    defp pending_candidates(tenant, test) do
      import Ecto.Query

      AlterneraProxy.Repo.all(
        from(c in AlterneraProxy.Testing.TestUpdateCandidate,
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

  describe "relevance gate, body drift findings and volatility (feature 032)" do
    defp pending(tenant, test) do
      import Ecto.Query

      AlterneraProxy.Repo.all(
        from(c in AlterneraProxy.Testing.TestUpdateCandidate,
          where:
            c.test_id == ^test.id and c.tenant_id == ^tenant.id and
              is_nil(c.applied_at) and is_nil(c.dismissed_at),
          order_by: [asc: c.detected_at]
        )
      )
    end

    defp run_check(tenant, test) do
      TestStalenessChecker.perform(%Oban.Job{
        args: %{"tenant_id" => tenant.id, "test_id" => test.id}
      })
    end

    defp drift_findings(tenant, test) do
      Enum.filter(pending(tenant, test), &(&1.diff_summary["comparison"] == "body_drift"))
    end

    defp body_asserted_mock(tenant, attrs) do
      create_mock_test(
        tenant,
        Map.merge(
          %{
            request_text_body: ~s({"type":"order"}),
            request_content_type: "application/json",
            response_text_body: ~s({"status":"ok"}),
            conditions: %{
              "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"},
              "1" => %{
                "type" => "url",
                "operator" => "equals_without_query",
                "pattern" => "https://api.example.com/orders"
              },
              "2" => %{
                "type" => "request_body_json",
                "operator" => "json_path",
                "json_path" => "$.type",
                "expected_value" => "order"
              }
            }
          },
          attrs
        )
      )
    end

    test "traffic failing the mock's own conditions never becomes an adoptable candidate",
         %{tenant: tenant} do
      mock = body_asserted_mock(tenant, %{})

      # Same URL and method, but a request body the mock would never have
      # answered — its different response is a different interaction, not a
      # newer version of this mock's response.
      create_exchange(tenant, %{
        method: "POST",
        url: "https://api.example.com/orders",
        request_text_body: ~s({"type":"refund"}),
        response_text_body: ~s({"status":"totally-different-value"}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)
      assert pending(tenant, mock) == []
    end

    test "consistent sibling-endpoint drift creates exactly one body_drift finding that refreshes",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice"})})

      for _ <- 1..3 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)

      assert [finding] = pending(tenant, mock)
      assert finding.diff_summary["comparison"] == "body_drift"
      assert finding.diff_summary["paths_added"]["$.vat_id"] == 3
      assert finding.diff_summary["sampled"] == 3
      assert finding.diff_summary["window_hours"] == 24
      assert finding.diff_summary["recorded_paths"] == 1
      assert finding.response_diff == nil
      assert finding.similarity_score == Decimal.new("1.0") or finding.similarity_score == 1.0

      # More evidence arrives; a re-run refreshes the counts on the SAME
      # finding without inflating the created count.
      for _ <- 1..2 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)

      assert [refreshed] = drift_findings(tenant, mock)
      assert refreshed.id == finding.id
      assert refreshed.diff_summary["paths_added"]["$.vat_id"] == 5
      assert refreshed.diff_summary["sampled"] == 5
    end

    test "a below-threshold path is not reported", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice"})})

      # 2 of 10 sampled bodies carry the new path — under the >= 3 floor.
      for i <- 1..10 do
        body =
          if i <= 2,
            do: ~s({"name":"Sib","vat_id":"SE1"}),
            else: ~s({"name":"Sib"})

        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: body,
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert drift_findings(tenant, mock) == []
    end

    test "an optional field absent from some samples is never reported as removed",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","legacy_ref":"L"})
        })

      # Present in one sample, absent from nine: optionality, not removal.
      for i <- 1..10 do
        body =
          if i == 1,
            do: ~s({"name":"Sib","legacy_ref":"L"}),
            else: ~s({"name":"Sib"})

        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: body,
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert drift_findings(tenant, mock) == []
    end

    test "a field absent from ALL of >= 5 samples is reported as removed", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","legacy_ref":"L"})
        })

      for _ <- 1..5 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)

      assert [finding] = drift_findings(tenant, mock)
      assert finding.diff_summary["paths_removed"]["$.legacy_ref"] == 5
    end

    test "sibling lookups that come back as empty collections are not removal evidence",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"value":[{"id":"1","name":"Alice"}]})
        })

      for _ <- 1..7 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"value":[]}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)
      assert drift_findings(tenant, mock) == []
    end

    test "removed element paths report the number of samples that carried elements",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"value":[{"id":"1","legacy":"L"}]})
        })

      for i <- 1..5 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"value":[{"id":"#{i}"}]}),
          requested_at: DateTime.utc_now()
        })
      end

      for _ <- 1..2 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"value":[]}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
      assert [finding] = drift_findings(tenant, mock)
      assert finding.diff_summary["sampled"] == 7
      assert finding.diff_summary["paths_removed"] == %{"$.value[].legacy" => 5}
      assert finding.diff_summary["paths_observed"] == %{"$.value[].legacy" => 5}
    end

    test "a candidate whose every differing path is volatile is not created", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","ts":"1"})
        })

      # The live samples disagree with EACH OTHER on $.ts — that is churn,
      # not staleness.
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Alice","ts":"2"}),
        requested_at: DateTime.utc_now()
      })

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Alice","ts":"3"}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)
      assert pending(tenant, mock) == []
    end

    test "a newly added path is reported even when its value churns", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"status":"ok"})})

      # $.trace_id is ADDED by the upstream and its value differs between live
      # samples. Only the VALUE churns; its presence is stable and is real
      # drift. Suppressing it here would hide it completely - the body-drift
      # finding reads the drift pool, and these are identity matches.
      for trace <- ~w(a1 b2 c3) do
        create_exchange(tenant, %{
          response_text_body: ~s({"status":"ok","trace_id":"#{trace}"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: created}} = run_check(tenant, mock)
      assert created >= 1

      candidates = Enum.filter(pending(tenant, mock), &is_nil(&1.diff_summary["comparison"]))
      assert candidates != []

      # Presence differences are not values, so they are not offered as
      # volatile chips either.
      for candidate <- candidates do
        refute Map.has_key?(candidate.diff_summary, "volatile_paths")
      end
    end

    test "the finding records why its representative sample was not an update source",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice"})})

      for _ <- 1..3 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert [finding] = drift_findings(tenant, mock)

      # Sibling-id traffic: the endpoint template matched, the URL did not.
      # The review modal names this next to the "update from this response"
      # override, so the operator can see what they are overriding.
      assert finding.diff_summary["representative_reason"] == "template_only"
      # And why it is this endpoint's traffic at all: the sibling URL, without
      # its query, and that it shares the mock's URL shape.
      assert finding.diff_summary["representative_via"] == "url_template"

      assert finding.diff_summary["representative_endpoint"] ==
               "https://api.example.com/users/456"
    end

    test "a host and path mock takes drift only from its own host and path, and says so",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"latitude":1,"longitude":2}),
          host_pattern: "localhost",
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "2" => %{"type" => "path", "operator" => "equals", "pattern" => "/v1/forecast"},
            "3" => %{
              "type" => "query",
              "operator" => "equals",
              "name" => "city",
              "value" => "lund"
            }
          }
        })

      # Unrelated traffic through the same proxy, which used to be the
      # whole drift pool of a mock like this.
      for _ <- 1..5 do
        create_exchange(tenant, %{
          url: "https://cdn.jsdelivr.net/npm/lodash@4.17.21/package.json",
          response_text_body: ~s({"name":"lodash","version":"4.17.21"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert drift_findings(tenant, mock) == []

      # The same endpoint, another city: that is drift evidence.
      for _ <- 1..3 do
        create_exchange(tenant, %{
          url: "http://localhost:8091/v1/forecast?city=malmo",
          request_headers: %{"host" => "localhost:8091"},
          query_params: %{"city" => "malmo"},
          response_text_body: ~s({"latitude":1,"longitude":2,"elevation":3}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert [finding] = drift_findings(tenant, mock)
      assert finding.diff_summary["representative_via"] == "host_path"

      assert finding.diff_summary["representative_endpoint"] ==
               "http://localhost:8091/v1/forecast"

      assert Map.has_key?(finding.diff_summary["paths_added"], "$.elevation")
    end

    test "a refresh keeps the representative reason, which describes the stored exchange",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice"})})

      for _ <- 1..3 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert [finding] = drift_findings(tenant, mock)

      create_exchange(tenant, %{
        url: "https://api.example.com/users/456",
        response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)
      assert [refreshed] = drift_findings(tenant, mock)

      # A refresh recomputes counts but keeps the same exchange_id, so the
      # reason must survive it — the recomputed summary carries none.
      assert refreshed.id == finding.id
      assert refreshed.exchange_id == finding.exchange_id
      assert refreshed.diff_summary["representative_reason"] == "template_only"
      assert refreshed.diff_summary["representative_via"] == "url_template"
    end

    test "a cross-class sibling response never feeds the drift finding, even when a rule allows the status change",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice"}),
          # The blanket rule makes any status change "comparable" — it must
          # still not promote a 500 incident payload into shape evidence.
          ignored_diff_patterns: %{"status_code" => %{"ignore_changes" => true}}
        })

      for _ <- 1..5 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          status_code: 500,
          response_text_body: ~s({"error":"boom","trace":"t1"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert drift_findings(tenant, mock) == []
    end

    test "a same-class sibling response still feeds the drift finding", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice"})})

      for _ <- 1..5 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          status_code: 200,
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, _} = run_check(tenant, mock)
      assert [finding] = drift_findings(tenant, mock)
      assert finding.diff_summary["paths_added"]["$.vat_id"] == 5
    end

    test "a partially-volatile candidate is created with its volatile subset annotated",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice","ts":"1"})
        })

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","ts":"2"}),
        requested_at: DateTime.utc_now()
      })

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","ts":"3"}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: created}} = run_check(tenant, mock)
      assert created >= 1

      candidates =
        Enum.filter(pending(tenant, mock), &is_nil(&1.diff_summary["comparison"]))

      assert candidates != []

      for candidate <- candidates do
        assert candidate.diff_summary["volatile_paths"] == ["$.ts"]
        assert is_map(candidate.diff_summary["match"])
        assert candidate.diff_summary["match"]["query_identity"] == "no_params"
      end
    end

    test "ignore-rule-covered paths are excluded from the drift finding before thresholds",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Alice"}),
          ignored_diff_patterns: %{
            "body" => %{
              "ignored_field_patterns" => [%{"path" => "$.vat_id", "reason" => "noise"}]
            }
          }
        })

      for _ <- 1..3 do
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)
      assert drift_findings(tenant, mock) == []
    end
  end

  describe "traffic from before the mock's answer" do
    # `created_at` is what the window and the answer's time are read from.
    defp recorded_ago(exchange, seconds) do
      import Ecto.Query

      AlterneraProxy.Repo.update_all(
        from(e in AlterneraProxy.Proxy.HttpExchange, where: e.id == ^exchange.id),
        set: [created_at: DateTime.add(DateTime.utc_now(), -seconds, :second)]
      )

      exchange
    end

    test "an exchange older than the one the mock was updated from is no update",
         %{tenant: tenant} do
      tenant
      |> create_exchange(%{response_text_body: ~s({"name":"Alice"})})
      |> recorded_ago(7_200)

      taken =
        tenant
        |> create_exchange(%{response_text_body: ~s({"name":"Bob"})})
        |> recorded_ago(3_600)

      mock =
        create_mock_test(tenant, %{
          response_text_body: ~s({"name":"Bob"}),
          last_updated_from_exchange_id: taken.id
        })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}
      assert {:ok, %{candidates_created: 0}} = TestStalenessChecker.perform(job)

      # Newer traffic is compared as always.
      create_exchange(tenant, %{response_text_body: ~s({"name":"Carol"})})
      assert {:ok, %{candidates_created: 1}} = TestStalenessChecker.perform(job)
    end
  end

  describe "staleness detection with candidates" do
    test "does not create candidate when responses are identical", %{tenant: tenant} do
      body = ~s({"name":"Alice"})

      mock = create_mock_test(tenant, %{response_text_body: body})

      # Create exchange with same response
      create_exchange(tenant, %{
        response_text_body: body,
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, %{candidates_created: 0}} = TestStalenessChecker.perform(job)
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
        actor: AlterneraProxy.SystemActor.new()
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

      assert {:ok, %{candidates_created: count}} = TestStalenessChecker.perform(job)

      # Should only create 1 candidate, not 5, since all diffs are identical
      assert count == 1, "Expected 1 candidate (deduped), got #{count}"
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
      AlterneraProxy.Testing.TestUpdateCandidate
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
        actor: AlterneraProxy.SystemActor.new()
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
        actor: AlterneraProxy.SystemActor.new()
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
        actor: AlterneraProxy.SystemActor.new()
      )

      # Create exchanges with DIFFERENT response bodies — each produces a
      # unique diff. The differences are structural (a path added in one, a
      # path removed in the other): value differences between the two live
      # samples would be live-vs-live volatility and are suppressed by design
      # since feature 032 (contract §4.2).
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Alice","version":1,"extra":"x"}),
        requested_at: DateTime.utc_now()
      })

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Alice"}),
        requested_at: DateTime.utc_now()
      })

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "test_id" => mock.id}}

      assert {:ok, %{candidates_created: count}} = TestStalenessChecker.perform(job)

      # Should create 2 candidates since the diffs are different
      assert count == 2, "Expected 2 candidates (distinct diffs), got #{count}"
    end
  end

  describe "dismissed changes are not offered again" do
    defp insert_pending_candidate!(tenant, mock) do
      AlterneraProxy.Testing.TestUpdateCandidate
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        test_id: mock.id,
        exchange_id: Uniq.UUID.uuid7(),
        similarity_score: 0.9,
        diff_summary: %{"content_type" => "json", "n" => System.unique_integer([:positive])},
        response_diff: "  {\n- \"z\": 1\n+ \"z\": 2\n  }",
        headers_diff: %{},
        status_code_changed: false,
        detected_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp delete_exchange!(exchange) do
      AlterneraProxy.Repo.query!("DELETE FROM http_exchanges WHERE id = $1", [
        Ecto.UUID.dump!(exchange.id)
      ])
    end

    defp dismiss!(tenant, candidate, reason \\ "User dismissed") do
      TestUpdateCandidate.dismiss_update!(
        candidate,
        %{dismissed_reason: reason},
        tenant: tenant.id,
        authorize?: false
      )
    end

    test "the same change from a newer exchange stays dismissed", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})
      changed = ~s({"name":"Bob","version":1})

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
      assert [candidate] = pending_candidates(tenant, mock)
      dismiss!(tenant, candidate)

      # Every press of "Check" sees another exchange carrying the same change.
      for _ <- 1..3 do
        create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
        assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)
        assert pending_candidates(tenant, mock) == []
      end
    end

    test "a volatile field's next value stays dismissed, and the check says so",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","ts":1})})

      # `ts` differs between the live responses themselves: volatile.
      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","ts":2}),
        requested_at: DateTime.utc_now()
      })

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","ts":3}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)
      [candidate] = pending_candidates(tenant, mock)
      dismiss!(tenant, candidate)

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","ts":4}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 0, hidden_by_dismissal: hidden}} = check(tenant, mock)
      assert hidden >= 1
      assert pending_candidates(tenant, mock) == []
    end

    test "a new value on a stable field comes back", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})

      first =
        create_exchange(tenant, %{
          response_text_body: ~s({"name":"Alice","version":2}),
          requested_at: DateTime.utc_now()
        })

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)
      [candidate] = pending_candidates(tenant, mock)
      dismiss!(tenant, candidate)

      # The `version: 2` traffic ages out; only `version: 3` is left, so the
      # field is not volatile and its new value is a new answer.
      delete_exchange!(first)

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Alice","version":3}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)
    end

    test "a mock near its pending cap still judges volatility on a full sample",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","ts":1})})

      # Nine pending candidates leave one slot: the sample used to shrink to
      # one exchange, too few to call `ts` volatile, so each new timestamp
      # brought the dismissed change straight back.
      for _ <- 1..9, do: insert_pending_candidate!(tenant, mock)

      for ts <- [2, 3] do
        create_exchange(tenant, %{
          response_text_body: ~s({"name":"Bob","ts":#{ts}}),
          requested_at: DateTime.utc_now()
        })
      end

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)

      [candidate] =
        tenant
        |> pending_candidates(mock)
        |> Enum.filter(&(&1.diff_summary["fingerprint"] != nil))

      dismiss!(tenant, candidate)

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","ts":4}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 0, hidden_by_dismissal: hidden}} = check(tenant, mock)
      assert hidden >= 1
    end

    test "a change touching something new is offered again", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","version":1}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
      [candidate] = pending_candidates(tenant, mock)
      dismiss!(tenant, candidate)

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","version":1,"extra":true}),
        requested_at: DateTime.utc_now()
      })

      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
      assert [_] = pending_candidates(tenant, mock)
    end

    test "editing the mock brings a dismissed change back", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})
      changed = ~s({"name":"Bob","version":1})

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
      [candidate] = pending_candidates(tenant, mock)
      dismiss!(tenant, candidate)

      # Same JSON, different stored bytes: the dismissal was a decision about
      # the mock as it was then.
      {:ok, mock} =
        Test.update(mock, %{response_text_body: ~s({"name": "Alice", "version": 1})},
          tenant: tenant.id,
          actor: AlterneraProxy.SystemActor.new()
        )

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
    end

    test "a dismissal by the ignore-rule sweeper does not count", %{tenant: tenant} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})
      changed = ~s({"name":"Bob","version":1})

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
      [candidate] = pending_candidates(tenant, mock)
      dismiss!(tenant, candidate, CandidateSweeper.dismissed_reason())

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
    end

    test "a dismissed status finding returns once its share becomes the majority",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{status_code: 200})

      for _ <- 1..3, do: create_exchange(tenant, %{requested_at: DateTime.utc_now()})
      create_exchange(tenant, %{status_code: 201, requested_at: DateTime.utc_now()})

      # 1 of 4.
      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)
      [finding] = pending_candidates(tenant, mock)
      dismiss!(tenant, finding)

      # 1 of 5: the same answer.
      create_exchange(tenant, %{requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 0}} = check(tenant, mock)

      # 6 of 10: the endpoint has moved, which is a different question.
      for _ <- 1..5,
          do: create_exchange(tenant, %{status_code: 201, requested_at: DateTime.utc_now()})

      assert {:ok, %{candidates_created: 1}} = check(tenant, mock)

      assert [%{diff_summary: %{"comparison" => "status_only"}}] =
               pending_candidates(tenant, mock)
    end

    test "a dismissed status finding stays dismissed until a new status shows up",
         %{tenant: tenant} do
      mock = create_mock_test(tenant, %{status_code: 200})

      create_exchange(tenant, %{status_code: 201, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)
      [finding] = pending_candidates(tenant, mock)
      assert finding.diff_summary["comparison"] == "status_only"
      dismiss!(tenant, finding)

      create_exchange(tenant, %{status_code: 201, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 0}} = run_check(tenant, mock)
      assert pending_candidates(tenant, mock) == []

      create_exchange(tenant, %{status_code: 202, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 1}} = run_check(tenant, mock)

      assert [%{diff_summary: %{"comparison" => "status_only"}}] =
               pending_candidates(tenant, mock)
    end
  end

  describe "restoring a dismissal" do
    alias AlterneraProxy.Testing.Review

    setup %{tenant: tenant} do
      user =
        create_user(%{
          email: "restore-#{System.unique_integer([:positive])}@test.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      {:ok, opts: [actor: user, tenant: tenant.id]}
    end

    defp dismissed_change(tenant, opts) do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})
      changed = ~s({"name":"Bob","version":1})

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      {:ok, %{candidates_created: 1}} = check(tenant, mock)
      [candidate] = pending_candidates(tenant, mock)
      {:ok, _} = Review.dismiss_candidate(candidate.id, "User dismissed", opts)

      {mock, candidate, changed}
    end

    test "lists a dismissal from before fingerprints, and it restores", %{
      tenant: tenant,
      opts: opts
    } do
      mock = create_mock_test(tenant)
      candidate = insert_pending_candidate!(tenant, mock)
      {:ok, _} = Review.dismiss_candidate(candidate.id, "User dismissed", opts)

      assert {:ok, [%{id: id}]} = Review.dismissed_candidates(mock.id, opts)
      assert id == candidate.id
      assert {:ok, %{dismissed_at: nil}} = Review.restore_candidate(candidate.id, opts)
    end

    test "a candidate from before fingerprints is listed only for its test, once dismissed", %{
      tenant: tenant,
      opts: opts
    } do
      mock = create_mock_test(tenant)
      pending = insert_pending_candidate!(tenant, mock)

      other = create_mock_test(tenant)
      elsewhere = insert_pending_candidate!(tenant, other)
      {:ok, _} = Review.dismiss_candidate(elsewhere.id, "User dismissed", opts)

      assert pending.diff_summary["fingerprint"] == nil
      assert {:ok, []} = Review.dismissed_candidates(mock.id, opts)
    end

    test "lists the dismissals that hide changes, and restoring brings the change back",
         %{tenant: tenant, opts: opts} do
      {mock, candidate, changed} = dismissed_change(tenant, opts)

      assert {:ok, [listed]} = Review.dismissed_candidates(mock.id, opts)
      assert listed.id == candidate.id

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 0, hidden_by_dismissal: 1}} = check(tenant, mock)

      assert {:ok, restored} = Review.restore_candidate(candidate.id, opts)
      assert is_nil(restored.dismissed_at)
      assert is_nil(restored.dismissed_reason)
      assert [%{id: id}] = pending_candidates(tenant, mock)
      assert id == candidate.id
      assert {:ok, []} = Review.dismissed_candidates(mock.id, opts)

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.update_available

      # Dismissed again, the change is hidden again - and only once.
      {:ok, _} = Review.dismiss_candidate(candidate.id, "User dismissed", opts)
      assert {:ok, %{candidates_created: 0}} = check(tenant, mock)
    end

    test "dismissals against an earlier mock never crowd a current one out", %{
      tenant: tenant,
      opts: opts
    } do
      {mock, candidate, changed} = dismissed_change(tenant, opts)

      # More newer dismissals against an older version of the mock than either
      # reader's limit (200) takes.
      stale = %{"kind" => "exchange", "mock" => "an-earlier-mock", "paths" => []}

      Ash.bulk_create!(
        for _ <- 1..201 do
          %{
            tenant_id: tenant.id,
            test_id: mock.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.9,
            diff_summary: %{"fingerprint" => stale},
            detected_at: DateTime.utc_now()
          }
        end,
        TestUpdateCandidate,
        :create,
        tenant: tenant.id,
        authorize?: false,
        return_records?: true
      ).records
      |> Enum.each(
        &TestUpdateCandidate.dismiss_update!(&1, %{dismissed_reason: "User dismissed"},
          tenant: tenant.id,
          authorize?: false
        )
      )

      assert {:ok, [listed]} = Review.dismissed_candidates(mock.id, opts)
      assert listed.id == candidate.id

      create_exchange(tenant, %{response_text_body: changed, requested_at: DateTime.utc_now()})
      assert {:ok, %{candidates_created: 0, hidden_by_dismissal: 1}} = check(tenant, mock)
    end

    test "another tenant's admin cannot restore a dismissal, from either tenant",
         %{tenant: tenant, opts: opts} do
      {_mock, candidate, _changed} = dismissed_change(tenant, opts)

      other_tenant = create_tenant()

      outsider =
        create_user(%{
          email: "outsider-#{System.unique_integer([:positive])}@test.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: other_tenant.id
        })

      # `current_tenant_id` makes them an admin of the other tenant.
      # In their own tenant the candidate does not exist; in the candidate's
      # tenant they hold no membership. Listing is scoped the same way.
      for tenant_id <- [other_tenant.id, tenant.id] do
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, _} =
                   Review.restore_candidate(candidate.id, actor: outsider, tenant: tenant_id)

          refute match?(
                   {:ok, [_ | _]},
                   Review.dismissed_candidates(candidate.test_id,
                     actor: outsider,
                     tenant: tenant_id
                   )
                 )
        end)
      end

      reloaded = Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
      refute is_nil(reloaded.dismissed_at)
    end

    test "a candidate ignore rules dismissed is not restored: the sweeper would dismiss it again",
         %{tenant: tenant, opts: opts} do
      mock = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Bob","version":1}),
        requested_at: DateTime.utc_now()
      })

      {:ok, %{candidates_created: 1}} = check(tenant, mock)
      [candidate] = pending_candidates(tenant, mock)
      dismiss!(tenant, candidate, CandidateSweeper.dismissed_reason())

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :covered_by_rules} = Review.restore_candidate(candidate.id, opts)
      end)

      reloaded = Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
      assert reloaded.dismissed_reason == CandidateSweeper.dismissed_reason()
    end

    test "a candidate that is not dismissed cannot be restored", %{tenant: tenant, opts: opts} do
      {_mock, candidate, _changed} = dismissed_change(tenant, opts)

      assert {:ok, _} = Review.restore_candidate(candidate.id, opts)
      assert {:error, :not_dismissed} = Review.restore_candidate(candidate.id, opts)
    end

    test "dismissals against an earlier mock, or by the sweeper, are not listed",
         %{tenant: tenant, opts: opts} do
      {mock, _candidate, _changed} = dismissed_change(tenant, opts)

      {:ok, mock} =
        Test.update(mock, %{response_text_body: ~s({"name":"Alice","version":2})},
          tenant: tenant.id,
          actor: AlterneraProxy.SystemActor.new()
        )

      assert {:ok, []} = Review.dismissed_candidates(mock.id, opts)

      other = create_mock_test(tenant, %{response_text_body: ~s({"name":"Alice","version":1})})

      create_exchange(tenant, %{
        response_text_body: ~s({"name":"Carol","version":1}),
        requested_at: DateTime.utc_now()
      })

      {:ok, _} = check(tenant, other)

      for c <- pending_candidates(tenant, other) do
        TestUpdateCandidate.dismiss_update!(
          c,
          %{dismissed_reason: CandidateSweeper.dismissed_reason()},
          tenant: tenant.id,
          authorize?: false
        )
      end

      assert {:ok, []} = Review.dismissed_candidates(other.id, opts)
    end
  end
end
