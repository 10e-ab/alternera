defmodule AlterneraProxy.Testing.CandidateSweeperTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{CandidateSweeper, Test, TestUpdateCandidate}

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice","version":1}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_mock_test(tenant, attrs \\ %{}) do
    defaults = %{
      name: "Mock #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      tenant_id: tenant.id,
      conditions: %{
        "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}
      },
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice","version":1}),
      response_content_type: "application/json"
    }

    Test
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A pending candidate as the staleness checker would have left it, plus the
  # `update_available` flag it sets on the test.
  defp create_candidate(tenant, test, exchange) do
    candidate =
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          exchange_id: exchange.id,
          similarity_score: 0.95,
          diff_summary: %{"fields_changed" => 1, "content_type" => "json"},
          response_diff: "- \"version\": 1\n+ \"version\": 2",
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, _} =
      Test.update(test, %{update_available: true},
        tenant: tenant.id,
        actor: AlterneraProxy.SystemActor.new()
      )

    candidate
  end

  defp reload(candidate, tenant) do
    Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
  end

  defp reload_test(test, tenant) do
    Ash.get!(Test, test.id, authorize?: false, tenant: tenant.id)
  end

  describe "sweep_test/3" do
    test "dismisses a candidate the test's rules now cover", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          ignored_diff_patterns: %{"body" => %{"ignore_value_changes" => true}}
        })

      exchange = create_exchange(tenant, %{response_text_body: ~s({"name":"Alice","version":2})})
      candidate = create_candidate(tenant, mock, exchange)

      assert {:ok, 1} = CandidateSweeper.sweep_test(mock, tenant.id)

      swept = reload(candidate, tenant)
      assert swept.dismissed_at
      assert swept.dismissed_reason == CandidateSweeper.dismissed_reason()

      refute reload_test(mock, tenant).update_available
    end

    test "leaves a candidate the rules do not cover", %{tenant: tenant} do
      mock = create_mock_test(tenant)
      exchange = create_exchange(tenant, %{response_text_body: ~s({"name":"Bob","version":2})})
      candidate = create_candidate(tenant, mock, exchange)

      assert {:ok, 0} = CandidateSweeper.sweep_test(mock, tenant.id)

      assert is_nil(reload(candidate, tenant).dismissed_at)
      assert reload_test(mock, tenant).update_available
    end

    test "dismisses a candidate whose exchange no longer differs from the test",
         %{tenant: tenant} do
      mock = create_mock_test(tenant)
      # Same body and headers: nothing to review, rules or no rules.
      exchange = create_exchange(tenant, %{})
      candidate = create_candidate(tenant, mock, exchange)

      assert {:ok, 1} = CandidateSweeper.sweep_test(mock, tenant.id)
      assert reload(candidate, tenant).dismissed_at
    end

    test "honours tenant-wide rules when sweeping a single test" do
      tenant =
        create_tenant(%{ignored_diff_patterns: %{"body" => %{"ignore_value_changes" => true}}})

      mock = create_mock_test(tenant)
      exchange = create_exchange(tenant, %{response_text_body: ~s({"name":"Alice","version":2})})
      candidate = create_candidate(tenant, mock, exchange)

      assert {:ok, 1} = CandidateSweeper.sweep_test(mock, tenant.id, tenant)
      assert reload(candidate, tenant).dismissed_at
    end

    test "retires a candidate whose exchange is in another status class", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      # The shape a pre-gate run could leave behind: a 500 recorded as an
      # update to a 200 mock.
      exchange =
        create_exchange(tenant, %{
          status_code: 500,
          response_text_body: ~s({"error":"boom"})
        })

      candidate = create_candidate(tenant, mock, exchange)

      assert {:ok, 1} = CandidateSweeper.sweep_test(mock, tenant.id)

      swept = reload(candidate, tenant)
      assert swept.dismissed_reason == CandidateSweeper.cross_class_reason()
      refute reload_test(mock, tenant).update_available
    end

    test "keeps a status finding open until the operator answers it", %{tenant: tenant} do
      mock = create_mock_test(tenant)
      exchange = create_exchange(tenant, %{status_code: 201})
      candidate = create_candidate(tenant, mock, exchange)

      assert {:ok, 0} = CandidateSweeper.sweep_test(mock, tenant.id)
      assert is_nil(reload(candidate, tenant).dismissed_at)
    end
  end

  # A pending body-drift finding as the staleness checker records it
  # (feature 032): evidence-only, no diff, paths in the summary.
  defp create_drift_finding(tenant, test, exchange, paths) do
    finding =
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          exchange_id: exchange.id,
          similarity_score: 1.0,
          diff_summary: %{
            "comparison" => "body_drift",
            "recorded_paths" => 2,
            "sampled" => 5,
            "window_hours" => 24,
            "paths_added" => Map.get(paths, :added, %{}),
            "paths_removed" => Map.get(paths, :removed, %{}),
            "map_guarded" => []
          },
          response_diff: nil,
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, _} =
      Test.update(test, %{update_available: true},
        tenant: tenant.id,
        actor: AlterneraProxy.SystemActor.new()
      )

    finding
  end

  describe "body drift findings (feature 032)" do
    test "a finding whose every reported path is covered by rules is dismissed",
         %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          ignored_diff_patterns: %{
            "body" => %{"ignored_field_patterns" => [%{"path" => "$.vat_id"}]}
          }
        })

      # The representative exchange also differs in VALUES the rules do not
      # cover — the finding must still retire, because the finding is only
      # about its reported paths.
      exchange =
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"})
        })

      finding =
        create_drift_finding(tenant, mock, exchange, %{added: %{"$.vat_id" => 5}})

      assert {:ok, 1} = CandidateSweeper.sweep_test(mock, tenant.id)

      swept = reload(finding, tenant)
      assert swept.dismissed_at
      assert swept.dismissed_reason == CandidateSweeper.dismissed_reason()
      refute reload_test(mock, tenant).update_available
    end

    test "a finding with one uncovered path survives the sweep", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          ignored_diff_patterns: %{
            "body" => %{"ignored_field_patterns" => [%{"path" => "$.vat_id"}]}
          }
        })

      exchange =
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1","tier":"gold"})
        })

      finding =
        create_drift_finding(tenant, mock, exchange, %{
          added: %{"$.vat_id" => 5, "$.tier" => 4}
        })

      assert {:ok, 0} = CandidateSweeper.sweep_test(mock, tenant.id)
      assert is_nil(reload(finding, tenant).dismissed_at)
      assert reload_test(mock, tenant).update_available
    end

    test "removed paths count as reported paths too", %{tenant: tenant} do
      mock =
        create_mock_test(tenant, %{
          ignored_diff_patterns: %{
            "body" => %{"ignored_field_patterns" => [%{"path" => "$.legacy_ref"}]}
          }
        })

      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/456"})

      finding =
        create_drift_finding(tenant, mock, exchange, %{removed: %{"$.legacy_ref" => 5}})

      assert {:ok, 1} = CandidateSweeper.sweep_test(mock, tenant.id)
      assert reload(finding, tenant).dismissed_at
    end

    test "the ignored_diff_patterns write hook sweeps covered findings", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      exchange =
        create_exchange(tenant, %{
          url: "https://api.example.com/users/456",
          response_text_body: ~s({"name":"Sib","vat_id":"SE1"})
        })

      finding =
        create_drift_finding(tenant, mock, exchange, %{added: %{"$.vat_id" => 5}})

      {:ok, _} =
        Test.update(
          mock,
          %{
            ignored_diff_patterns: %{
              "body" => %{"ignored_field_patterns" => [%{"path" => "$.vat_id"}]}
            }
          },
          tenant: tenant.id,
          actor: AlterneraProxy.SystemActor.new()
        )

      assert reload(finding, tenant).dismissed_at
      refute reload_test(mock, tenant).update_available
    end
  end

  describe "sweep_tenant/1" do
    test "sweeps every test that still advertises an update" do
      # Value changes only — covers the version bump, not the added field.
      tenant =
        create_tenant(%{ignored_diff_patterns: %{"body" => %{"ignore_value_changes" => true}}})

      covered = create_mock_test(tenant)
      open = create_mock_test(tenant)

      covered_exchange =
        create_exchange(tenant, %{response_text_body: ~s({"name":"Alice","version":2})})

      open_exchange =
        create_exchange(tenant, %{response_text_body: ~s({"name":"Bob","extra":true})})

      covered_candidate = create_candidate(tenant, covered, covered_exchange)
      open_candidate = create_candidate(tenant, open, open_exchange)

      assert {:ok, 1} = CandidateSweeper.sweep_tenant(tenant.id)

      assert reload(covered_candidate, tenant).dismissed_at
      refute reload_test(covered, tenant).update_available

      assert is_nil(reload(open_candidate, tenant).dismissed_at)
      assert reload_test(open, tenant).update_available
    end
  end

  describe "write hooks" do
    test "adding a rule to a test sweeps that test's candidates", %{tenant: tenant} do
      mock = create_mock_test(tenant)
      exchange = create_exchange(tenant, %{response_text_body: ~s({"name":"Alice","version":2})})
      candidate = create_candidate(tenant, mock, exchange)

      {:ok, _} =
        Test.update(mock, %{ignored_diff_patterns: %{"body" => %{"ignore_all" => true}}},
          tenant: tenant.id,
          actor: AlterneraProxy.SystemActor.new()
        )

      assert reload(candidate, tenant).dismissed_at
      refute reload_test(mock, tenant).update_available
    end

    test "adding a tenant-wide rule sweeps candidates across tests", %{tenant: tenant} do
      mock = create_mock_test(tenant)
      exchange = create_exchange(tenant, %{response_text_body: ~s({"name":"Alice","version":2})})
      candidate = create_candidate(tenant, mock, exchange)

      {:ok, _} =
        tenant
        |> Ash.Changeset.for_update(:update_testing, %{
          ignored_diff_patterns: %{"body" => %{"ignore_value_changes" => true}}
        })
        |> Ash.update(authorize?: false)

      assert reload(candidate, tenant).dismissed_at
      refute reload_test(mock, tenant).update_available
    end

    test "an unrelated test update leaves candidates alone", %{tenant: tenant} do
      mock = create_mock_test(tenant)
      exchange = create_exchange(tenant, %{response_text_body: ~s({"name":"Bob","version":2})})
      candidate = create_candidate(tenant, mock, exchange)

      {:ok, _} =
        Test.update(mock, %{description: "unrelated"},
          tenant: tenant.id,
          actor: AlterneraProxy.SystemActor.new()
        )

      assert is_nil(reload(candidate, tenant).dismissed_at)
    end
  end
end
