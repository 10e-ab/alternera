defmodule ReactiveProxy.RateLimiting.RateLimitManagerContractTest do
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.RateLimiting.RateLimitManager

  setup do
    # Ensure RateLimitManager is running
    case Process.whereis(RateLimitManager) do
      nil ->
        {:ok, _pid} = RateLimitManager.start_link([])
        :ok

      _pid ->
        :ok
    end

    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Manager Test Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 10
        },
        authorize?: false
      )

    # Update settings cache with new tenant
    ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
    # Synchronize - wait for cast to complete
    :sys.get_state(ReactiveProxy.SettingsCache)

    %{tenant: tenant}
  end

  describe "increment_counter/3 - contract validation" do
    test "increments counter atomically", %{tenant: tenant} do
      # Increment counter
      :ok = RateLimitManager.increment_counter(tenant.id, :http, :second)

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      # Counter should be 1
      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
      assert counter == 1
    end

    test "handles concurrent increments correctly", %{tenant: tenant} do
      # Spawn 100 concurrent processes to increment counter
      tasks =
        for _ <- 1..100 do
          Task.async(fn ->
            RateLimitManager.increment_counter(tenant.id, :http, :second)
          end)
        end

      # Wait for all tasks to complete
      Enum.each(tasks, &Task.await/1)

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      # Counter should be exactly 100 (atomic operations)
      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
      assert counter == 100
    end

    test "increments different windows independently", %{tenant: tenant} do
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      RateLimitManager.increment_counter(tenant.id, :http, :minute)

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 1
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 1
    end
  end

  describe "get_counter/3 - contract validation" do
    test "returns 0 for non-existent counter", %{tenant: tenant} do
      counter = RateLimitManager.get_counter(tenant.id, :http, :hour)
      assert counter == 0
    end

    test "returns current counter value after increments", %{tenant: tenant} do
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      RateLimitManager.increment_counter(tenant.id, :http, :second)

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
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

  describe "auto-resume when counter drops below threshold" do
    test "automatically resumes recording when window resets", %{tenant: tenant} do
      # Fill up counter to threshold (10)
      for _ <- 1..10 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      # Set to passthrough mode
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "limit exceeded")

      # Wait for second window to reset (1.1 seconds) + time for periodic check to run
      Process.sleep(2200)

      # Counter should be reset to 0
      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
      assert counter == 0

      # Mode should auto-resume to recording
      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :recording
    end
  end
end
