defmodule Alternera.Mcp.ReviewToolsTest do
  @moduledoc """
  The MCP review tools (spec 060): an agent lists what needs review, joins
  the tenant's review session as a lease participant, claims, reads, proposes and
  applies verdicts, with the guards of `Testing.Review` and masking for a
  caller who may not read the tenant's recorded values.
  """

  # Each test's review and editing sessions are keyed by its own tenant and
  # stopped when it exits, and the licence override follows `$callers`, so
  # the application's registry and supervisor are shared safely.
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Mcp.ReviewTools
  alias Alternera.Review.Session
  alias Alternera.Review.Sessions
  alias Alternera.Testing.DismissedChanges
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestUpdateCandidate

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["x-secret"],
        mask_body_patterns: ["secret-[a-z]+"]
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")
    bob = create_user(%{name: "Bob"})
    create_membership(bob, tenant, "test_admin")

    on_exit(fn ->
      if pid = Sessions.lookup(tenant.id),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    %{tenant: tenant, ada: ada, bob: bob, admin: agent(ada, "admin-agent", :tenant_admin)}
  end

  defp agent(user, name, role),
    do: %{
      user
      | __metadata__:
          Map.put(user.__metadata__ || %{}, :api_key, %{
            id: "key-" <> name,
            role: role,
            name: name
          })
    }

  defp call(action, args, actor, tenant) do
    ReviewTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp join!(actor, tenant) do
    {:ok, result} = call(:join_review_session, %{}, actor, tenant)
    result
  end

  defp create_exchange(tenant) do
    Alternera.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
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
    })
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
          response_headers: %{"content-type" => "application/json"},
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_candidate(tenant, test, attrs \\ %{}) do
    TestUpdateCandidate
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          exchange_id: create_exchange(tenant).id,
          similarity_score: 0.95,
          diff_summary: %{"volatile_paths" => ["$.ts"]},
          response_diff: "- Alice\n+ Bob",
          headers_diff: %{"x-new" => %{"change" => "added", "value" => "1"}},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp failing_spy(tenant, actual \\ "other") do
    spy =
      create_mock(tenant, %{
        type: :spy,
        update_available: false,
        assertions: %{
          "assertions" => [
            %{"id" => "a1", "type" => "response_body", "operator" => "equals", "value" => "one"}
          ],
          "groups" => []
        }
      })

    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: spy.id,
        execution_type: :spy,
        execution_result: :failure,
        match_type: :conditions,
        assertion_results: %{
          "passed_count" => 0,
          "failed_count" => 1,
          "assertions" => [
            %{
              "assertion_id" => "a1",
              "assertion_type" => "response_body",
              "operator" => "equals",
              "passed" => false,
              "expected" => "one",
              "actual" => actual,
              "reason" => "Response body does not match"
            }
          ]
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    spy
  end

  defp reload(resource, record, tenant),
    do: Ash.get!(resource, record.id, authorize?: false, tenant: tenant.id)

  defp decode_participant(token) do
    {:ok, raw} = Base.url_decode64(token, padding: false)
    raw |> String.split("|") |> List.last()
  end

  describe "list_review_items" do
    test "lists updates oldest first and failures, with claimed_by", ctx do
      %{tenant: tenant, admin: admin} = ctx
      older = create_mock(tenant, %{name: "Older"})
      newer = create_mock(tenant, %{name: "Newer"})

      c1 =
        create_candidate(tenant, older, %{
          detected_at: DateTime.add(DateTime.utc_now(), -3600),
          diff_summary: %{"comparison" => "status_only"}
        })

      _c2 = create_candidate(tenant, newer)
      spy = failing_spy(tenant)

      # A settled candidate and a passing test are not listed.
      settled = create_candidate(tenant, newer)

      {:ok, _} =
        TestUpdateCandidate.dismiss_update(settled, %{}, authorize?: false, tenant: tenant.id)

      # Another participant takes the first candidate.
      other = join!(agent(ctx.bob, "bob-agent", :test_admin), tenant)

      {:ok, _} =
        call(
          :focus_review_item,
          %{token: other["token"], item: "candidate:#{c1.id}", note: "looking"},
          agent(ctx.bob, "bob-agent", :test_admin),
          tenant
        )

      assert {:ok, result} = call(:list_review_items, %{}, admin, tenant)

      assert [first, second] = result["updates"]
      assert first["item"] == "candidate:#{c1.id}"
      assert first["test_name"] == "Older"
      assert first["comparison"] == "status_only"
      assert first["claimed_by"] == ["bob-agent"]
      assert second["comparison"] == "update"
      assert second["claimed_by"] == []

      assert [%{"item" => item, "result" => "failure"}] = result["failures"]
      assert item == "failure:#{spy.id}"
      assert result["truncated"] == false
      assert result["count"] == 3

      assert {:ok, %{"updates" => [], "failures" => [_]}} =
               call(:list_review_items, %{kind: "failures"}, admin, tenant)

      assert {:ok, %{"updates" => [_, _], "failures" => []}} =
               call(:list_review_items, %{kind: "updates"}, admin, tenant)

      assert {:error, message} = call(:list_review_items, %{kind: "x"}, admin, tenant)
      assert message =~ "invalid"
    end

    test "test_ids and label narrow the list", ctx do
      %{tenant: tenant, admin: admin} = ctx
      billing = create_mock(tenant, %{labels: %{"service" => "billing"}})
      other = create_mock(tenant, %{labels: %{"service" => "users"}})
      create_candidate(tenant, billing)
      create_candidate(tenant, other)

      assert {:ok, %{"updates" => [%{"test_id" => id}]}} =
               call(:list_review_items, %{test_ids: [other.id]}, admin, tenant)

      assert id == other.id

      assert {:ok, %{"updates" => [%{"test_id" => id}]}} =
               call(:list_review_items, %{label: "service=billing"}, admin, tenant)

      assert id == billing.id

      assert {:error, message} = call(:list_review_items, %{label: "nokey"}, admin, tenant)
      assert message =~ "key=value"
    end
  end

  describe "join, token, focus, propose, changes" do
    test "a token is the caller's own; another actor's is refused", ctx do
      %{tenant: tenant, admin: admin} = ctx
      joined = join!(admin, tenant)
      assert "mcp:" <> _ = decode_participant(joined["token"])
      assert joined["participant_id"] == decode_participant(joined["token"])
      assert is_integer(joined["seq"])
      assert [%{"name" => "admin-agent", "participant_kind" => "agent"}] = joined["participants"]

      stolen = agent(ctx.bob, "bob-agent", :test_admin)

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :get_review_changes,
                   %{token: joined["token"], since_seq: 0},
                   stolen,
                   tenant
                 )

        assert message =~ "review_session_gone"
      end)
    end

    test "focus, propose and changes", ctx do
      %{tenant: tenant, admin: admin} = ctx
      mock = create_mock(tenant)
      candidate = create_candidate(tenant, mock)
      item = "candidate:#{candidate.id}"
      joined = join!(admin, tenant)
      token = joined["token"]

      assert {:ok, %{"ok" => true}} =
               call(
                 :focus_review_item,
                 %{token: token, item: item, note: "checking"},
                 admin,
                 tenant
               )

      assert {:ok, %{"proposed" => true, "proposal" => proposal}} =
               call(
                 :propose_review_verdict,
                 %{token: token, item: item, verdict: "dismiss", reason: "only ts changed"},
                 admin,
                 tenant
               )

      assert proposal["verdict"] == "dismiss"
      assert proposal["by"] == "admin-agent"

      assert {:ok, changes} =
               call(:get_review_changes, %{token: token, since_seq: 0}, admin, tenant)

      assert [%{"item" => ^item, "verdict" => "dismiss"}] = changes["proposals"]
      assert Enum.any?(changes["participants"], &(&1["focus"] == item))

      # Nothing was written.
      assert reload(TestUpdateCandidate, candidate, tenant).dismissed_at == nil

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :propose_review_verdict,
                   %{token: token, item: item, verdict: "accept_assertions", reason: "x"},
                   admin,
                   tenant
                 )

        assert message =~ "not a verdict for a candidate item"

        assert {:error, message} =
                 call(
                   :propose_review_verdict,
                   %{token: token, item: "bogus", verdict: "dismiss", reason: "x"},
                   admin,
                   tenant
                 )

        assert message =~ "invalid"
      end)

      assert {:ok, %{"ok" => true}} = call(:leave_review_session, %{token: token}, admin, tenant)

      warnings(fn ->
        assert {:error, message} = call(:leave_review_session, %{token: token}, admin, tenant)
        assert message =~ "review_session_gone"
      end)
    end

    test "an agent joins without the collaborative licence while a person is in", ctx do
      %{tenant: tenant, admin: admin, ada: ada} = ctx

      Licensing.put_test_override(
        :features,
        Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, false)
      )

      {:ok, pid} = Sessions.open(tenant.id)
      parent = self()

      person =
        spawn_link(fn ->
          send(parent, {:joined, Session.join(pid, ada, pid: self())})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:joined, {:ok, _participant_id, _snapshot}}

      assert %{"token" => _} = join!(admin, tenant)

      # A second person is not let in (the review is alone for them).
      assert {:error, {:review_cap, ["Ada"]}} =
               Session.join(pid, ctx.bob, pid: self())

      send(person, :stop)
    end
  end

  describe "apply_review_verdict" do
    test "dismiss settles the candidate and a second dismissal says who", ctx do
      %{tenant: tenant, admin: admin} = ctx
      candidate = create_candidate(tenant, create_mock(tenant))
      item = "candidate:#{candidate.id}"
      token = join!(admin, tenant)["token"]

      assert {:ok, %{"applied" => true, "candidate" => %{"state" => "dismissed"}}} =
               call(
                 :apply_review_verdict,
                 %{token: token, item: item, verdict: "dismiss", args: %{"reason" => "volatile"}},
                 admin,
                 tenant
               )

      settled = reload(TestUpdateCandidate, candidate, tenant)
      assert settled.dismissed_at
      assert settled.dismissed_reason == "volatile"
      assert reload(Test, %{id: candidate.test_id}, tenant).update_available == false

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :apply_review_verdict,
                   %{token: token, item: item, verdict: "dismiss"},
                   admin,
                   tenant
                 )

        assert message =~ "already_settled: dismissed by admin-agent at "
      end)
    end

    test "accept_all writes the exchange into the mock and applies the candidate", ctx do
      %{tenant: tenant, admin: admin} = ctx
      mock = create_mock(tenant)
      candidate = create_candidate(tenant, mock)
      token = join!(admin, tenant)["token"]

      assert {:ok, %{"applied" => true, "test_id" => test_id}} =
               call(
                 :apply_review_verdict,
                 %{token: token, item: "candidate:#{candidate.id}", verdict: "accept_all"},
                 admin,
                 tenant
               )

      assert test_id == mock.id
      updated = reload(Test, mock, tenant)
      assert updated.status_code == 201
      assert updated.response_text_body == ~s({"name":"Bob"})
      assert reload(TestUpdateCandidate, candidate, tenant).applied_at
    end

    test "a drift finding refuses accept_all with not_allowed", ctx do
      %{tenant: tenant, admin: admin} = ctx

      candidate =
        create_candidate(tenant, create_mock(tenant), %{
          diff_summary: %{"comparison" => "body_drift"}
        })

      token = join!(admin, tenant)["token"]

      warnings(fn ->
        assert {:error, message} =
                 call(
                   :apply_review_verdict,
                   %{token: token, item: "candidate:#{candidate.id}", verdict: "accept_all"},
                   admin,
                   tenant
                 )

        assert message =~ "not_allowed:"
      end)
    end

    test "accept_assertions copies the observed value into the test", ctx do
      %{tenant: tenant, admin: admin} = ctx
      spy = failing_spy(tenant, "observed")
      token = join!(admin, tenant)["token"]

      assert {:ok, %{"applied" => true, "accepted" => ["a1"]}} =
               call(
                 :apply_review_verdict,
                 %{token: token, item: "failure:#{spy.id}", verdict: "accept_assertions"},
                 admin,
                 tenant
               )

      [assertion] = reload(Test, spy, tenant).assertions["assertions"]
      assert assertion["value"] == "observed"
    end

    test "ignore_header adds a rule to the test; a missing arg is refused", ctx do
      %{tenant: tenant, admin: admin} = ctx
      mock = create_mock(tenant)
      candidate = create_candidate(tenant, mock)
      item = "candidate:#{candidate.id}"
      token = join!(admin, tenant)["token"]

      assert {:error, message} =
               call(
                 :apply_review_verdict,
                 %{token: token, item: item, verdict: "ignore_header"},
                 admin,
                 tenant
               )

      assert message =~ "args.name"

      assert {:ok, %{"applied" => true}} =
               call(
                 :apply_review_verdict,
                 %{token: token, item: item, verdict: "ignore_header", args: %{"name" => "date"}},
                 admin,
                 tenant
               )

      assert inspect(reload(Test, mock, tenant).ignored_diff_patterns) =~ "date"
    end
  end

  describe "get_review_item" do
    test "an unmasked caller reads the stored candidate and failure", ctx do
      %{tenant: tenant, admin: admin} = ctx
      mock = create_mock(tenant)

      candidate =
        create_candidate(tenant, mock, %{
          response_diff: "+ token secret-abc",
          headers_diff: %{"x-secret" => %{"change" => "added", "value" => "hunter2"}}
        })

      assert {:ok, view} =
               call(:get_review_item, %{item: "candidate:#{candidate.id}"}, admin, tenant)

      assert view["masked"] == false
      assert view["status"] == %{"state" => "pending"}
      assert view["response_diff"] =~ "secret-abc"
      assert view["headers_diff"]["x-secret"]["value"] == "hunter2"
      assert view["diff_summary"]["volatile_paths"] == ["$.ts"]
      assert view["test"]["name"] == mock.name

      spy = failing_spy(tenant, "secret-abc")

      assert {:ok, failure} = call(:get_review_item, %{item: "failure:#{spy.id}"}, admin, tenant)

      assert [%{"id" => "a1", "actual" => "secret-abc", "acceptable" => true}] =
               failure["assertions"]

      assert failure["acceptable"] == ["a1"]
    end

    test "a masked caller gets masked headers, diff, summary and assertion actuals", ctx do
      %{tenant: tenant} = ctx
      masked = agent(ctx.bob, "bob-agent", :test_admin)
      mock = create_mock(tenant)

      candidate =
        create_candidate(tenant, mock, %{
          response_diff: "+ token secret-abc",
          headers_diff: %{"x-secret" => %{"change" => "added", "value" => "hunter2"}},
          diff_summary: %{"volatile_paths" => ["$.ts"], "something_with_values" => "secret-abc"}
        })

      assert {:ok, view} =
               call(:get_review_item, %{item: "candidate:#{candidate.id}"}, masked, tenant)

      assert view["masked"] == true
      refute inspect(view) =~ "secret-abc"
      refute inspect(view) =~ "hunter2"
      assert view["diff_summary"] == %{"volatile_paths" => ["$.ts"]}

      spy = failing_spy(tenant, "secret-abc")
      assert {:ok, failure} = call(:get_review_item, %{item: "failure:#{spy.id}"}, masked, tenant)
      refute inspect(failure) =~ "secret-abc"
      # What can be accepted is still said, though the value is hidden.
      assert [%{"acceptable" => true}] = failure["assertions"]
    end

    test "an unknown item is not_found", ctx do
      assert {:error, message} =
               call(
                 :get_review_item,
                 %{item: "candidate:#{Ecto.UUID.generate()}"},
                 ctx.admin,
                 ctx.tenant
               )

      assert message =~ "not_found"
    end
  end

  describe "dismissed changes" do
    # A dismissal that hides a change: its fingerprint names the mock as it is.
    defp dismissed_candidate(tenant) do
      mock = create_mock(tenant)

      fingerprint = %{
        "kind" => "exchange",
        "mock" => DismissedChanges.mock_digest(mock),
        "paths" => [],
        "values" => %{"$.name" => 1},
        "shape" => nil,
        "headers" => %{},
        "status" => nil
      }

      tenant
      |> create_candidate(mock, %{
        diff_summary: %{"content_type" => "json", "fingerprint" => fingerprint}
      })
      |> TestUpdateCandidate.dismiss_update!(%{dismissed_reason: "volatile"},
        tenant: tenant.id,
        authorize?: false
      )
    end

    test "lists them without a session, and restoring makes the candidate pending", ctx do
      %{tenant: tenant, admin: admin} = ctx
      candidate = dismissed_candidate(tenant)
      item = "candidate:#{candidate.id}"

      assert {:ok, %{"count" => 1, "truncated" => false, "dismissed" => [listed]}} =
               call(:list_dismissed_changes, %{test_id: candidate.test_id}, admin, tenant)

      assert listed["item"] == item
      assert listed["dismissed_reason"] == "volatile"
      assert listed["comparison"] == "update"

      assert {:ok, %{"state" => "pending", "item" => ^item}} =
               call(:restore_dismissed_change, %{item: item}, admin, tenant)

      assert is_nil(reload(TestUpdateCandidate, candidate, tenant).dismissed_at)
      assert reload(Test, %{id: candidate.test_id}, tenant).update_available

      assert {:ok, %{"count" => 0}} =
               call(:list_dismissed_changes, %{test_id: candidate.test_id}, admin, tenant)

      warnings(fn ->
        assert {:error, message} = call(:restore_dismissed_change, %{item: item}, admin, tenant)
        assert message =~ "not_dismissed"
      end)
    end

    test "a log viewer may list but not restore", %{tenant: tenant} do
      candidate = dismissed_candidate(tenant)
      viewer_user = create_user(%{name: "Vic"})
      create_membership(viewer_user, tenant, "log_viewer")
      viewer = agent(viewer_user, "viewer-agent", :log_viewer)

      assert {:ok, %{"count" => 1}} =
               call(:list_dismissed_changes, %{test_id: candidate.test_id}, viewer, tenant)

      warnings(fn ->
        assert {:error, _} =
                 call(
                   :restore_dismissed_change,
                   %{item: "candidate:#{candidate.id}"},
                   viewer,
                   tenant
                 )
      end)

      refute is_nil(reload(TestUpdateCandidate, candidate, tenant).dismissed_at)
    end

    test "a failure item is not a dismissed change", ctx do
      %{tenant: tenant, admin: admin} = ctx

      assert {:error, message} =
               call(
                 :restore_dismissed_change,
                 %{item: "failure:#{Ecto.UUID.generate()}"},
                 admin,
                 tenant
               )

      assert message =~ "invalid"
    end
  end

  # The refusals under test log a warning; keep it out of the run.
  defp warnings(fun), do: capture_log(fun)
end
