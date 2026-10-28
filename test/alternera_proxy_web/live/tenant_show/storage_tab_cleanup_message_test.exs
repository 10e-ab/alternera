defmodule AlterneraProxyWeb.TenantShow.StorageTabCleanupMessageTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.TenantShow.StorageTab

  test "names what was removed" do
    assert StorageTab.cleanup_result_message(
             {:ok,
              %{partitions_dropped: 3, notifications_deleted: 1, compiled_versions_deleted: 0}}
           ) ==
             {:success, "Cleanup finished: removed 3 expired partitions, 1 old notification."}
  end

  test "says so when nothing had expired" do
    assert StorageTab.cleanup_result_message({:ok, %{notifications_deleted: 0}}) ==
             {:success, "Cleanup finished: nothing had expired."}
  end

  test "a partition that could not be dropped is an error" do
    assert {:error, message} =
             StorageTab.cleanup_result_message(
               {:ok, %{partitions_dropped: 1, partitions_failed: 2}}
             )

    assert message =~ "removed 1 expired partition."
    assert message =~ "2 expired partitions could not be dropped"
  end

  test "body files left behind are a warning" do
    assert {:warning, message} =
             StorageTab.cleanup_result_message(
               {:ok, %{partitions_dropped: 2, partitions_with_file_failures: 1}}
             )

    assert message =~ "1 dropped partition could not be deleted"
  end

  test "a failed job passes its message through" do
    assert StorageTab.cleanup_result_message({:error, "Cleanup failed: :boom"}) ==
             {:error, "Cleanup failed: :boom"}
  end
end
