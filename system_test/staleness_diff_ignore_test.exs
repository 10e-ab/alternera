# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StalenessDiffIgnoreTest do
  @moduledoc """
  System tests for the staleness diff ignore rules feature.

  Tests that per-test and per-tenant ignore rules correctly prevent
  update candidates from being created when diffs match ignore patterns.

  Covers:
  - Per-test header ignore rules
  - Per-test body field ignore rules
  - Tenant-wide header ignore rules
  - Tenant-wide body field ignore rules
  - Merged rules (test + tenant) working together
  - No-change detection (identical responses don't create candidates)

  Run with: ./system_test/run_system_test.sh system_test/staleness_diff_ignore_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger
  require Ash.Query

  @moduletag :system_test

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.Testing.{IgnoreRuleMatcher, ResponseDiffer, Test}

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests_aggressive(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    _proxy_user = SystemTestHelper.get_system_test_proxy_user()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing tests and reset tenant ignore rules
    cleanup_all_tests(tenant.id, api_key)
    reset_tenant_ignore_rules(tenant.id)

    on_exit(fn ->
      cleanup_all_tests(tenant.id, api_key)
      reset_tenant_ignore_rules(tenant.id)
    end)

    %{
      tenant: tenant,
      api_key: api_key
    }
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{
          tenant_id: tenant_id,
          type: "mock",
          enabled: true,
          priority: 1,
          status_code: 200
        },
        attrs
      )

    body =
      Jason.encode!(%{
        data: %{
          type: "test",
          attributes: attrs_with_defaults
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        test_id = get_in(response_body, ["data", "id"])
        wait_for_test_propagation()
        {:ok, %{id: test_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  defp update_test_via_api(tenant_id, test_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    body =
      Jason.encode!(%{
        data: %{
          type: "test",
          id: test_id,
          attributes: attrs
        }
      })

    case Req.patch(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        wait_for_test_propagation()
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to update test: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to update test: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      {:ok, %{status: status, body: body}} ->
        Logger.warning("Failed to delete test #{test_id}: status=#{status}, body=#{inspect(body)}")
        {:error, body}
      {:error, error} ->
        Logger.warning("Failed to delete test #{test_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp list_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        tests = get_in(body, ["data"]) || []
        {:ok, tests}
      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, body: body}}
      {:error, error} ->
        {:error, error}
    end
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        tests
        |> Enum.filter(fn test ->
          name = get_in(test, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn test ->
          delete_test(tenant_id, test["id"], api_key)
        end)
      {:error, _} -> :ok
    end
  end

  defp cleanup_all_tests_aggressive(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        Enum.each(tests, fn test ->
          delete_test(tenant_id, test["id"], api_key)
        end)
      {:error, _} -> :ok
    end
  end

  defp wait_for_test_propagation, do: Process.sleep(500)

  defp reset_tenant_ignore_rules(tenant_id) do
    SystemTestHelper.update_tenant_via_api(tenant_id, %{ignored_diff_patterns: %{}})
  end

  # Load a test from DB (to get full struct for staleness checker)
  defp load_test(test_id, tenant_id) do
    Ash.get!(Test, test_id, tenant: tenant_id, actor: ReactiveProxy.SystemActor.new())
  end

  # Load tenant from DB
  defp load_tenant(tenant_id) do
    Ash.get!(Tenant, tenant_id, actor: ReactiveProxy.SystemActor.new())
  end

  # Create a fake exchange that looks like it came from the same endpoint
  # but with different response data, to simulate staleness
  defp create_fake_exchange(tenant_id, opts) do
    alias ReactiveProxy.Proxy.HttpExchange

    attrs = build_fake_exchange_attrs(tenant_id, opts)

    case Ash.create(HttpExchange, attrs, tenant: tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, exchange} ->
        exchange

      {:error, error} ->
        Logger.error("Failed to create fake exchange: #{inspect(error)}")
        raise "Failed to create fake exchange"
    end
  end

  defp build_fake_exchange_attrs(tenant_id, opts) do
    now = DateTime.utc_now()

    %{
      tenant_id: tenant_id,
      url: opt(opts, :url, "http://example.com/api/data"),
      method: opt(opts, :method, "GET"),
      status_code: opt(opts, :status_code, 200),
      request_headers: opt(opts, :request_headers, %{}),
      response_headers: opt(opts, :response_headers, %{"content-type" => "application/json"}),
      response_text_body: opt(opts, :response_body, ~s({"key": "value"})),
      response_content_type: opt(opts, :content_type, "application/json"),
      requested_at: opt(opts, :requested_at, now),
      responded_at: opt(opts, :responded_at, now),
      query_params: opt(opts, :query_params, %{})
    }
  end

  defp opt(opts, key, default), do: opts[key] || default

  # Count pending update candidates for a test
  defp count_pending_candidates(test_id, tenant_id) do
    import Ecto.Query

    ReactiveProxy.Repo.aggregate(
      from(c in ReactiveProxy.Testing.TestUpdateCandidate,
        where:
          c.test_id == ^test_id and
            c.tenant_id == ^tenant_id and
            is_nil(c.applied_at) and
            is_nil(c.dismissed_at)
      ),
      :count
    )
  end

  # Clean up update candidates for a test
  defp cleanup_candidates(test_id, tenant_id) do
    import Ecto.Query

    ReactiveProxy.Repo.delete_all(
      from(c in ReactiveProxy.Testing.TestUpdateCandidate,
        where: c.test_id == ^test_id and c.tenant_id == ^tenant_id
      )
    )
  end

  # ── IgnoreRuleMatcher unit-level tests ──────────────────────────────

  describe "IgnoreRuleMatcher.should_ignore_candidate?/3 - per-test rules" do
    test "ignores header changes when header is in test ignore list" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
        },
        status_code_changed: false
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result) == true
    end

    test "does not ignore header changes when header is not in test ignore list" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-correlation-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
        },
        status_code_changed: false
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result) == false
    end

    test "ignores header changes matching wildcard pattern" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored_patterns" => [
              %{"pattern" => "x-trace-*", "reason" => "Dynamic trace headers"}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-trace-id" => %{"change" => "changed", "old" => "abc", "new" => "def"},
          "x-trace-span" => %{"change" => "added", "new" => "span-123"}
        },
        status_code_changed: false
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result) == true
    end

    test "does not ignore when body has unignored changes" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: "  same line\n- old value\n+ new value\n  same line",
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
        },
        status_code_changed: false,
        diff_summary: %{content_type: "text", fields_changed: 1}
      }

      # Headers are ignored but body has changes -> should NOT ignore
      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result) == false
    end

    test "ignores when body ignore_all is true" do
      test_struct = %{
        ignored_diff_patterns: %{
          "body" => %{"ignore_all" => true},
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: "- old body\n+ new body",
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
        },
        status_code_changed: false,
        diff_summary: %{content_type: "text", fields_changed: 1}
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result) == true
    end
  end

  describe "IgnoreRuleMatcher.should_ignore_candidate?/3 - tenant-level rules" do
    test "ignores header changes from tenant-level ignore list" do
      test_struct = %{ignored_diff_patterns: %{}}

      tenant_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
        },
        status_code_changed: false
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct) ==
               true
    end

    test "ignores headers matching tenant-level wildcard patterns" do
      test_struct = %{ignored_diff_patterns: %{}}

      tenant_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored_patterns" => [
              %{"pattern" => "x-amz-*", "reason" => "AWS headers"}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-amz-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"},
          "x-amz-trace-id" => %{"change" => "added", "new" => "trace-123"}
        },
        status_code_changed: false
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct) ==
               true
    end

    test "does not ignore when tenant rules don't cover all changes" do
      test_struct = %{ignored_diff_patterns: %{}}

      tenant_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"},
          "x-custom-header" => %{"change" => "added", "new" => "new-value"}
        },
        status_code_changed: false
      }

      # x-request-id is ignored but x-custom-header is not
      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct) ==
               false
    end
  end

  describe "IgnoreRuleMatcher.should_ignore_candidate?/3 - merged rules" do
    test "merges test and tenant header ignore lists" do
      # Test ignores x-request-id, tenant ignores x-trace-id
      # Together they should cover both
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      tenant_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-trace-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"},
          "x-trace-id" => %{"change" => "changed", "old" => "123", "new" => "456"}
        },
        status_code_changed: false
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct) ==
               true
    end

    test "merges test header names with tenant wildcard patterns" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      tenant_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored_patterns" => [
              %{"pattern" => "x-amz-*", "reason" => "AWS headers"}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: nil,
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"},
          "x-amz-request-id" => %{"change" => "added", "new" => "amz-123"}
        },
        status_code_changed: false
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct) ==
               true
    end

    test "merges test and tenant body ignore rules" do
      test_struct = %{
        ignored_diff_patterns: %{
          "body" => %{"ignore_value_changes" => true}
        }
      }

      tenant_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      diff_result = %{
        response_diff: "- old value\n+ new value",
        headers_diff: %{
          "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
        },
        status_code_changed: false,
        diff_summary: %{content_type: "text", fields_changed: 1, fields_added: 0, fields_removed: 0}
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct) ==
               true
    end

    test "tenant ignore_all body overrides test-level body rules" do
      test_struct = %{ignored_diff_patterns: %{}}

      tenant_struct = %{
        ignored_diff_patterns: %{
          "body" => %{"ignore_all" => true}
        }
      }

      diff_result = %{
        response_diff: "- completely different\n+ body content",
        headers_diff: %{},
        status_code_changed: false,
        diff_summary: %{content_type: "text", fields_changed: 1}
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct) ==
               true
    end
  end

  describe "IgnoreRuleMatcher.merge_ignore_rules/2" do
    test "returns test rules when tenant is nil" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [%{"name" => "x-request-id"}]
          }
        }
      }

      result = IgnoreRuleMatcher.merge_ignore_rules(test_struct, nil)

      assert result == test_struct.ignored_diff_patterns
    end

    test "returns test rules when tenant has no ignore rules" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [%{"name" => "x-request-id"}]
          }
        }
      }

      tenant_struct = %{ignored_diff_patterns: %{}}

      result = IgnoreRuleMatcher.merge_ignore_rules(test_struct, tenant_struct)

      assert result == test_struct.ignored_diff_patterns
    end

    test "deduplicates headers by name" do
      test_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["changed"]}
            ]
          }
        }
      }

      tenant_struct = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]},
              %{"name" => "x-trace-id", "change_types" => ["added", "removed", "changed"]}
            ]
          }
        }
      }

      result = IgnoreRuleMatcher.merge_ignore_rules(test_struct, tenant_struct)
      ignored = get_in(result, ["headers", "ignored"])

      # Should have 2 entries (deduped x-request-id, plus x-trace-id)
      assert length(ignored) == 2

      names = Enum.map(ignored, & &1["name"])
      assert "x-request-id" in names
      assert "x-trace-id" in names
    end

    test "merges boolean flags with OR" do
      test_struct = %{
        ignored_diff_patterns: %{
          "body" => %{"ignore_value_changes" => true}
        }
      }

      tenant_struct = %{
        ignored_diff_patterns: %{
          "body" => %{"ignore_structural_changes" => true}
        }
      }

      result = IgnoreRuleMatcher.merge_ignore_rules(test_struct, tenant_struct)

      assert get_in(result, ["body", "ignore_value_changes"]) == true
      assert get_in(result, ["body", "ignore_structural_changes"]) == true
    end
  end

  describe "end-to-end: staleness checker with per-test ignore rules" do
    test "creates update candidate when no ignore rules match", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Create a mock with a known response body
      {:ok, mock} =
        create_mock(tenant.id, %{
          name: "Test: Staleness No Ignore",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "contains", "value" => "/staleness-test-1"}
          },
          response_text_body: ~s({"status": "ok", "timestamp": "2026-01-01"}),
          response_content_type: "application/json"
        }, api_key)

      # Create a fake exchange with a different response body
      exchange =
        create_fake_exchange(tenant.id, %{
          url: "http://example.com/staleness-test-1",
          response_body: ~s({"status": "ok", "timestamp": "2026-03-28"}),
          content_type: "application/json",
          response_headers: %{"content-type" => "application/json"}
        })

      test_struct = load_test(mock.id, tenant.id)
      tenant_struct = load_tenant(tenant.id)

      # Generate diff and check if it would be ignored
      diff_result = ResponseDiffer.generate_diff(test_struct, exchange)
      ignored = IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct)

      assert ignored == false, "Expected candidate NOT to be ignored (no ignore rules configured)"

      # Cleanup
      cleanup_candidates(mock.id, tenant.id)
    end

    test "skips update candidate when per-test ignore rule covers all header changes", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Create a mock
      {:ok, mock} =
        create_mock(tenant.id, %{
          name: "Test: Staleness Test Ignore Headers",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "contains", "value" => "/staleness-test-2"}
          },
          response_text_body: ~s({"status": "ok"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json", "x-request-id" => "old-id"}
        }, api_key)

      # Add per-test ignore rule for x-request-id
      :ok =
        update_test_via_api(tenant.id, mock.id, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [
                %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
              ]
            }
          }
        }, api_key)

      # Create a fake exchange with same body but different x-request-id header
      exchange =
        create_fake_exchange(tenant.id, %{
          url: "http://example.com/staleness-test-2",
          response_body: ~s({"status": "ok"}),
          content_type: "application/json",
          response_headers: %{"content-type" => "application/json", "x-request-id" => "new-id"}
        })

      test_struct = load_test(mock.id, tenant.id)
      tenant_struct = load_tenant(tenant.id)

      diff_result = ResponseDiffer.generate_diff(test_struct, exchange)
      ignored = IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct)

      assert ignored == true,
             "Expected candidate to be ignored (x-request-id is in per-test ignore list)"

      # Cleanup
      cleanup_candidates(mock.id, tenant.id)
    end
  end

  describe "end-to-end: staleness checker with tenant-level ignore rules" do
    test "skips update candidate when tenant-level ignore rule covers header changes", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Set tenant-level ignore rules
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [
                %{
                  "name" => "x-request-id",
                  "change_types" => ["added", "removed", "changed"],
                  "reason" => "Tenant-level ignore"
                }
              ]
            }
          }
        })

      # Create a mock WITHOUT per-test ignore rules
      {:ok, mock} =
        create_mock(tenant.id, %{
          name: "Test: Staleness Tenant Ignore Headers",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "contains", "value" => "/staleness-test-3"}
          },
          response_text_body: ~s({"status": "ok"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json", "x-request-id" => "old-id"}
        }, api_key)

      # Create exchange with different x-request-id
      exchange =
        create_fake_exchange(tenant.id, %{
          url: "http://example.com/staleness-test-3",
          response_body: ~s({"status": "ok"}),
          content_type: "application/json",
          response_headers: %{"content-type" => "application/json", "x-request-id" => "new-id"}
        })

      test_struct = load_test(mock.id, tenant.id)
      tenant_struct = load_tenant(tenant.id)

      diff_result = ResponseDiffer.generate_diff(test_struct, exchange)
      ignored = IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct)

      assert ignored == true,
             "Expected candidate to be ignored (x-request-id is in tenant-level ignore list)"

      # Cleanup
      cleanup_candidates(mock.id, tenant.id)
    end

    test "skips update candidate when tenant-level wildcard pattern matches headers", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Set tenant-level wildcard pattern
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored_patterns" => [
                %{"pattern" => "x-amz-*", "reason" => "AWS infra headers"}
              ]
            }
          }
        })

      {:ok, mock} =
        create_mock(tenant.id, %{
          name: "Test: Staleness Tenant Wildcard",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "contains", "value" => "/staleness-test-4"}
          },
          response_text_body: ~s({"status": "ok"}),
          response_content_type: "application/json",
          response_headers: %{
            "content-type" => "application/json",
            "x-amz-request-id" => "old",
            "x-amz-trace-id" => "old-trace"
          }
        }, api_key)

      exchange =
        create_fake_exchange(tenant.id, %{
          url: "http://example.com/staleness-test-4",
          response_body: ~s({"status": "ok"}),
          content_type: "application/json",
          response_headers: %{
            "content-type" => "application/json",
            "x-amz-request-id" => "new",
            "x-amz-trace-id" => "new-trace"
          }
        })

      test_struct = load_test(mock.id, tenant.id)
      tenant_struct = load_tenant(tenant.id)

      diff_result = ResponseDiffer.generate_diff(test_struct, exchange)
      ignored = IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct)

      assert ignored == true,
             "Expected candidate to be ignored (x-amz-* wildcard matches both headers)"

      # Cleanup
      cleanup_candidates(mock.id, tenant.id)
    end

    test "merged rules: test header + tenant wildcard cover all changes", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Tenant covers x-amz-* pattern
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored_patterns" => [
                %{"pattern" => "x-amz-*", "reason" => "AWS headers"}
              ]
            }
          }
        })

      # Test covers x-custom-id specifically
      {:ok, mock} =
        create_mock(tenant.id, %{
          name: "Test: Staleness Merged Rules",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "contains", "value" => "/staleness-test-5"}
          },
          response_text_body: ~s({"status": "ok"}),
          response_content_type: "application/json",
          response_headers: %{
            "content-type" => "application/json",
            "x-amz-request-id" => "old",
            "x-custom-id" => "old-custom"
          }
        }, api_key)

      :ok =
        update_test_via_api(tenant.id, mock.id, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [
                %{"name" => "x-custom-id", "change_types" => ["added", "removed", "changed"]}
              ]
            }
          }
        }, api_key)

      exchange =
        create_fake_exchange(tenant.id, %{
          url: "http://example.com/staleness-test-5",
          response_body: ~s({"status": "ok"}),
          content_type: "application/json",
          response_headers: %{
            "content-type" => "application/json",
            "x-amz-request-id" => "new",
            "x-custom-id" => "new-custom"
          }
        })

      test_struct = load_test(mock.id, tenant.id)
      tenant_struct = load_tenant(tenant.id)

      diff_result = ResponseDiffer.generate_diff(test_struct, exchange)
      ignored = IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct)

      assert ignored == true,
             "Expected candidate to be ignored (test covers x-custom-id, tenant covers x-amz-*)"

      # Cleanup
      cleanup_candidates(mock.id, tenant.id)
    end

    test "does not ignore when merged rules don't cover all changes", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Tenant covers x-amz-* pattern
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored_patterns" => [
                %{"pattern" => "x-amz-*", "reason" => "AWS headers"}
              ]
            }
          }
        })

      {:ok, mock} =
        create_mock(tenant.id, %{
          name: "Test: Staleness Partial Merge",
          conditions: %{
            "path" => %{"type" => "path", "operator" => "contains", "value" => "/staleness-test-6"}
          },
          response_text_body: ~s({"status": "ok"}),
          response_content_type: "application/json",
          response_headers: %{
            "content-type" => "application/json",
            "x-amz-request-id" => "old",
            "x-uncovered-header" => "old-value"
          }
        }, api_key)

      exchange =
        create_fake_exchange(tenant.id, %{
          url: "http://example.com/staleness-test-6",
          response_body: ~s({"status": "ok"}),
          content_type: "application/json",
          response_headers: %{
            "content-type" => "application/json",
            "x-amz-request-id" => "new",
            "x-uncovered-header" => "new-value"
          }
        })

      test_struct = load_test(mock.id, tenant.id)
      tenant_struct = load_tenant(tenant.id)

      diff_result = ResponseDiffer.generate_diff(test_struct, exchange)
      ignored = IgnoreRuleMatcher.should_ignore_candidate?(test_struct, diff_result, tenant_struct)

      assert ignored == false,
             "Expected candidate NOT to be ignored (x-uncovered-header is not covered by any rule)"

      # Cleanup
      cleanup_candidates(mock.id, tenant.id)
    end
  end

  describe "no-change detection" do
    test "identical response bodies produce no diff changes" do
      test_struct = %{
        ignored_diff_patterns: %{},
        response_text_body: ~s({"status": "ok", "data": [1, 2, 3]}),
        response_content_type: "application/json",
        response_headers: %{"content-type" => "application/json"},
        status_code: 200
      }

      exchange = %{
        response_text_body: ~s({"status": "ok", "data": [1, 2, 3]}),
        response_content_type: "application/json",
        response_headers: %{"content-type" => "application/json"},
        status_code: 200
      }

      diff_result = ResponseDiffer.generate_diff(test_struct, exchange)

      # Check that body diff has no actual changes
      has_body_changes =
        diff_result.response_diff != nil and
          diff_result.response_diff != "" and
          (String.contains?(diff_result.response_diff, ["\n+ ", "\n- "]) or
             String.starts_with?(diff_result.response_diff, ["+ ", "- "]))

      assert has_body_changes == false,
             "Identical bodies should not produce diff changes, got: #{inspect(diff_result.response_diff)}"
    end
  end
end

# Run the tests
ExUnit.run()
