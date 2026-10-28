defmodule AlterneraProxy.RateLimiting.RateLimitManagerContractTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.Connect
  alias AlterneraProxy.RateLimiting.RateLimitChecker
  alias AlterneraProxy.RateLimiting.RateLimitManager

  setup do
    # DataCase starts an isolated RateLimitManager for async tests via start_test_instance/1
    # Get the current server name (will be the test instance for async tests)
    server = RateLimitManager.server_name()

    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Manager Test Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 10
        },
        authorize?: false
      )

    # Update settings cache with new tenant (synchronously)
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant, server: server}
  end

  describe "increment_counter/3 - contract validation" do
    test "increments counter atomically", %{tenant: tenant, server: server} do
      # Increment counter
      :ok = RateLimitManager.increment_counter(tenant.id, :http, :second)

      # Synchronize - wait for cast to complete
      :sys.get_state(server)

      # Counter should be 1
      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
      assert counter == 1
    end

    test "handles concurrent increments correctly", %{tenant: tenant, server: server} do
      # Use a wide window for the same reason as the get_counter test below:
      # windows are calendar-aligned, so a :second counter starting at .997s
      # gets a 3 ms window. Spawning and awaiting 100 tasks reliably outruns
      # that on a loaded CI runner — the increments split across the boundary
      # and the read lands in a fresh (zero) window. The contract under test
      # is atomic counting, not window width.
      # Spawn 100 concurrent processes to increment counter
      # Pass server name to each task since process dictionary isn't inherited
      tasks =
        for _ <- 1..100 do
          Task.async(fn ->
            GenServer.cast(server, {:increment, tenant.id, :http, :month})
          end)
        end

      # Wait for all tasks to complete
      Enum.each(tasks, &Task.await/1)

      # Synchronize - wait for cast to complete
      :sys.get_state(server)

      # Counter should be exactly 100 (atomic operations)
      counter = RateLimitManager.get_counter(tenant.id, :http, :month)
      assert counter == 100
    end

    test "increments different windows independently", %{tenant: tenant, server: server} do
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      RateLimitManager.increment_counter(tenant.id, :http, :minute)

      # Synchronize - wait for cast to complete
      :sys.get_state(server)

      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 1
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 1
    end
  end

  describe "get_counter/3 - contract validation" do
    test "returns 0 for non-existent counter", %{tenant: tenant} do
      counter = RateLimitManager.get_counter(tenant.id, :http, :hour)
      assert counter == 0
    end

    test "returns current counter value after increments", %{tenant: tenant, server: server} do
      # Use a wide window: a :second counter legitimately resets when the wall
      # clock crosses a second boundary mid-test, which flaked in CI (2 of 3
      # increments landed in the expiring window). The contract under test is
      # counting, not window width.
      # Synchronize after each increment to ensure sequential processing
      RateLimitManager.increment_counter(tenant.id, :http, :month)
      :sys.get_state(server)
      RateLimitManager.increment_counter(tenant.id, :http, :month)
      :sys.get_state(server)
      RateLimitManager.increment_counter(tenant.id, :http, :month)
      :sys.get_state(server)

      counter = RateLimitManager.get_counter(tenant.id, :http, :month)
      assert counter == 3
    end
  end

  describe "get_mode/2 - contract validation" do
    test "returns :recording by default", %{tenant: tenant} do
      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :recording
    end

    test "returns :passthrough after mode change", %{tenant: tenant} do
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "test reason")

      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :passthrough
    end
  end

  describe "manual_override/3 - contract validation" do
    test "allows admin to force-enable recording", %{tenant: tenant} do
      # Set to passthrough mode
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "rate limited")

      # Manual override should switch back to recording
      :ok = RateLimitManager.manual_override(tenant.id, :http, :recording)

      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :recording
    end

    test "allows admin to force passthrough mode", %{tenant: tenant} do
      :ok = RateLimitManager.manual_override(tenant.id, :http, :passthrough)

      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :passthrough
    end
  end

  # Guards the fix for the WS-recording twin of the HTTP manual-pause bug: an
  # admin's manual pause must be honored per-mode even for tenants with rate
  # limiting disabled (WebSocketRecorder / Streaming.Recording check this FIRST).
  describe "RateLimitChecker.manually_paused?/2" do
    test "true only under a manual override, scoped per mode", %{tenant: tenant} do
      refute RateLimitChecker.manually_paused?(tenant.id, :websocket)
      refute RateLimitChecker.manually_paused?(tenant.id, :http)

      :ok = RateLimitManager.manual_override(tenant.id, :websocket, :passthrough)

      assert RateLimitChecker.manually_paused?(tenant.id, :websocket)
      # Mode-scoped: pausing WS does not pause HTTP.
      refute RateLimitChecker.manually_paused?(tenant.id, :http)
    end

    test "a threshold (non-manual) passthrough is NOT reported as a manual pause",
         %{tenant: tenant} do
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "rate limited")
      refute RateLimitChecker.manually_paused?(tenant.id, :http)
    end

    # The legacy CONNECT/H1 fallback path's recording gate must honor the manual
    # pause too (third instance of the bug this PR fixes on the streaming paths).
    test "Connect.should_record_based_on_rate_limit/1 honors a manual pause",
         %{tenant: tenant} do
      assert Connect.should_record_based_on_rate_limit(tenant.id)

      :ok = RateLimitManager.manual_override(tenant.id, :http, :passthrough)

      refute Connect.should_record_based_on_rate_limit(tenant.id)
    end
  end

  describe "auto-resume when counter drops below threshold" do
    test "automatically resumes recording when window resets", %{tenant: tenant, server: server} do
      # Fill up counter to threshold (10)
      for _ <- 1..10 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      # Set to passthrough mode
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "limit exceeded")

      # Expire counters immediately and trigger reset check
      RateLimitManager.expire_counters_for_test(tenant.id)
      send(server, :check_window_resets)
      :sys.get_state(server)

      # Counter should be reset to 0
      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
      assert counter == 0

      # Mode should auto-resume to recording
      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :recording
    end
  end
end
