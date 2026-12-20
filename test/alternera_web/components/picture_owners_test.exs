defmodule AlterneraWeb.Components.PictureOwnersTest do
  @moduledoc """
  The drawings with pictures: a system's picture in place of the grey
  badge, its owners on the node's lower edge when detailed (three, then
  "+N", each named and linked), none when simple, and all of them on the
  near drawing's own box.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraWeb.Components.Picture

  defp picture(name, attrs \\ %{}) do
    Map.merge(
      %{
        shape: :round,
        kind: :initials,
        letters: "XX",
        icon: nil,
        colour: :blue,
        src: nil,
        name: name
      },
      attrs
    )
  end

  defp owners(count) do
    for i <- 1..count do
      %{
        name: "Person #{i}",
        role: "decides",
        href: "/people/p#{i}",
        picture: picture("Person #{i}")
      }
    end
  end

  defp system_node(owners) do
    %{
      id: "erp",
      name: "ERP",
      sub: "Other",
      href: "/systems/erp",
      picture:
        picture("ERP", %{
          shape: :square,
          kind: :image,
          src: "/pictures/systems/s1/abc",
          letters: "ER"
        }),
      owners: owners
    }
  end

  defp landscape(detailed, owners) do
    render_component(&Picture.landscape/1,
      left: [system_node(owners)],
      right: [],
      flows: [],
      detailed: detailed,
      label: "Map"
    )
    |> LazyHTML.from_fragment()
  end

  test "the system's picture replaces the badge" do
    html = landscape(true, [])

    assert [_] =
             html |> LazyHTML.query(~s(image[href="/pictures/systems/s1/abc"])) |> Enum.to_list()
  end

  test "detailed shows three owners, then +N, each named and linked" do
    html = landscape(true, owners(5))

    assert html |> LazyHTML.query(".alternera-pic-owner-ring") |> Enum.count() == 3
    assert html |> LazyHTML.query(".alternera-pic-more-t") |> LazyHTML.text() =~ "+2"
    assert html |> LazyHTML.query(~s(a[href="/people/p1"])) |> Enum.count() == 1
    refute html |> LazyHTML.query(~s(a[href="/people/p4"])) |> Enum.any?()

    titles = html |> LazyHTML.query("title") |> Enum.map(&LazyHTML.text/1)
    assert "Person 1 · decides" in titles
    assert "2 more" in titles
  end

  test "simple leaves the owners out" do
    html = landscape(false, owners(2))
    refute html |> LazyHTML.query(".alternera-pic-owner-ring") |> Enum.any?()
  end

  test "the near drawing shows every owner up to seven on the system's box" do
    html =
      render_component(&Picture.near/1,
        flows: [],
        target: %{
          name: "ERP",
          sub: "Other",
          picture: picture("ERP", %{shape: :square}),
          owners: owners(4)
        },
        label: "Near"
      )
      |> LazyHTML.from_fragment()

    assert html |> LazyHTML.query(".alternera-pic-owner-ring") |> Enum.count() == 4
    refute html |> LazyHTML.query(".alternera-pic-more") |> Enum.any?()
  end
end
