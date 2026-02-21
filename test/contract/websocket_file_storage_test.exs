defmodule ReactiveProxy.Contract.WebSocketFileStorageTest do
  @moduledoc """
  Contract tests for WebSocket file storage paths.

  Tests that:
  - week_storage_path returns correct path for websocket_messages
  - delete_week_files removes websocket directory
  """

  # async: false because the delete_week_files tests override global Application config
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Partition.FileCleanup
  alias ReactiveProxy.Partition.Naming

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"

  describe "week_storage_path/4 for websocket_messages" do
    test "returns correct path with websocket subdirectory" do
      path = Naming.week_storage_path(:websocket_messages, @tenant_id, 2026, 2)
      assert path == "#{@tenant_id}/websocket/2026w02"
    end

    test "returns nil for websocket_sessions (no file storage)" do
      path = Naming.week_storage_path(:websocket_sessions, @tenant_id, 2026, 2)
      assert path == nil
    end

    test "returns nil for rule_executions (no file storage)" do
      path = Naming.week_storage_path(:rule_executions, @tenant_id, 2026, 2)
      assert path == nil
    end

    test "returns path for http_exchanges" do
      path = Naming.week_storage_path(:http_exchanges, @tenant_id, 2026, 2)
      assert path == "#{@tenant_id}/http/2026w02"
    end
  end

  describe "delete_week_files/4 for table types" do
    setup do
      # Use a temp directory to avoid permission issues with priv/body_storage
      tmp_dir =
        Path.join(System.tmp_dir!(), "file_storage_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)

      # Override the storage dir config for this test
      original_config = Application.get_env(:reactive_proxy, :storage_paths, [])

      Application.put_env(
        :reactive_proxy,
        :storage_paths,
        Keyword.put(original_config, :body_storage_dir, tmp_dir)
      )

      # Create test directories for different table types
      http_path = Path.join([tmp_dir, @tenant_id, "http", "2026w02", "test-record"])
      websocket_path = Path.join([tmp_dir, @tenant_id, "websocket", "2026w02", "test-record"])

      File.mkdir_p!(http_path)
      File.mkdir_p!(websocket_path)

      # Create test files
      File.write!(Path.join(http_path, "body.json"), "http content")
      File.write!(Path.join(websocket_path, "payload.bin"), "websocket content")

      on_exit(fn ->
        # Restore original config
        Application.put_env(:reactive_proxy, :storage_paths, original_config)
        # Cleanup temp directory
        File.rm_rf(tmp_dir)
      end)

      %{storage_dir: tmp_dir}
    end

    test "deletes http_exchanges week directory", %{storage_dir: storage_dir} do
      http_week_path = Path.join([storage_dir, @tenant_id, "http", "2026w02"])
      assert File.exists?(http_week_path)

      :ok = FileCleanup.delete_week_files(:http_exchanges, @tenant_id, 2026, 2)

      refute File.exists?(http_week_path)
    end

    test "deletes websocket_messages week directory", %{storage_dir: storage_dir} do
      websocket_week_path = Path.join([storage_dir, @tenant_id, "websocket", "2026w02"])
      assert File.exists?(websocket_week_path)

      :ok = FileCleanup.delete_week_files(:websocket_messages, @tenant_id, 2026, 2)

      refute File.exists?(websocket_week_path)
    end

    test "returns :ok for websocket_sessions (no file storage)" do
      # websocket_sessions doesn't have file storage, should be a no-op
      :ok = FileCleanup.delete_week_files(:websocket_sessions, @tenant_id, 2026, 2)
    end

    test "returns :ok for rule_executions (no file storage)" do
      # rule_executions doesn't have file storage, should be a no-op
      :ok = FileCleanup.delete_week_files(:rule_executions, @tenant_id, 2026, 2)
    end

    test "is idempotent - deleting non-existent directory succeeds" do
      # First deletion
      :ok = FileCleanup.delete_week_files(:websocket_messages, @tenant_id, 2026, 2)
      # Second deletion should also succeed
      :ok = FileCleanup.delete_week_files(:websocket_messages, @tenant_id, 2026, 2)
    end

    test "backward compatible 3-arity function works for http_exchanges", %{
      storage_dir: storage_dir
    } do
      http_week_path = Path.join([storage_dir, @tenant_id, "http", "2026w02"])
      assert File.exists?(http_week_path)

      # Use the 3-arity function (backward compatible)
      :ok = FileCleanup.delete_week_files(@tenant_id, 2026, 2)

      refute File.exists?(http_week_path)
    end
  end
end
