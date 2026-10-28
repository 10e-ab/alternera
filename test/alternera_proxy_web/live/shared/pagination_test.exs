defmodule AlterneraProxyWeb.Live.Shared.PaginationTest do
  @moduledoc """
  Unit tests for the shared admin-table pagination: slicing, the four assigns
  written from one prefix, and the clamping that keeps a stale page number from
  rendering an empty table.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Live.Shared.Pagination

  defp socket, do: %Phoenix.LiveView.Socket{}

  describe "parse_page/1" do
    test "reads a page number out of a phx-value-page string" do
      assert Pagination.parse_page("3") == 3
    end

    test "floors at page 1" do
      assert Pagination.parse_page("0") == 1
      assert Pagination.parse_page("-4") == 1
      assert Pagination.parse_page(-4) == 1
    end

    test "an unreadable param is page 1, never a crash" do
      assert Pagination.parse_page("banana") == 1
      assert Pagination.parse_page(nil) == 1
    end
  end

  describe "total_pages/2" do
    test "an empty table is page 1 of 1" do
      assert Pagination.total_pages(0) == 1
    end

    test "a partial last page still counts" do
      assert Pagination.total_pages(11, 10) == 2
      assert Pagination.total_pages(20, 10) == 2
      assert Pagination.total_pages(21, 10) == 3
    end
  end

  describe "offset/2" do
    test "is zero-based off a 1-based page" do
      assert Pagination.offset(1, 20) == 0
      assert Pagination.offset(3, 20) == 40
    end
  end

  describe "assign_page/5" do
    test "slices the requested page and writes the four counters" do
      socket = Pagination.assign_page(socket(), :members, Enum.to_list(1..25), 2)

      assert socket.assigns.members == Enum.to_list(11..20)
      assert socket.assigns.members_page == 2
      assert socket.assigns.members_total_pages == 3
      assert socket.assigns.members_total_count == 25
    end

    test "the last page holds the remainder" do
      socket = Pagination.assign_page(socket(), :members, Enum.to_list(1..25), 3)

      assert socket.assigns.members == Enum.to_list(21..25)
      assert socket.assigns.members_page == 3
    end

    test "a page past the end clamps to the last real page" do
      socket = Pagination.assign_page(socket(), :members, Enum.to_list(1..11), 9)

      assert socket.assigns.members == [11]
      assert socket.assigns.members_page == 2
    end

    test "an empty list is page 1 of 1 with no rows" do
      socket = Pagination.assign_page(socket(), :members, [], 3)

      assert socket.assigns.members == []
      assert socket.assigns.members_page == 1
      assert socket.assigns.members_total_pages == 1
      assert socket.assigns.members_total_count == 0
    end

    test ":as names the list assign independently of the counter prefix" do
      socket =
        Pagination.assign_page(socket(), :domain_cert, Enum.to_list(1..3), 1,
          as: :domain_certificates
        )

      assert socket.assigns.domain_certificates == [1, 2, 3]
      assert socket.assigns.domain_cert_page == 1
      assert socket.assigns.domain_cert_total_count == 3
      refute Map.has_key?(socket.assigns, :domain_cert)
    end

    test ":per_page overrides the shared default" do
      socket = Pagination.assign_page(socket(), :users, Enum.to_list(1..25), 2, per_page: 20)

      assert socket.assigns.users == Enum.to_list(21..25)
      assert socket.assigns.users_total_pages == 2
    end
  end
end
