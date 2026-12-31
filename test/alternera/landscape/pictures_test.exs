defmodule Alternera.Landscape.PicturesTest do
  @moduledoc """
  The pictures of systems and people (plan 072): initials, icons and
  colours, uploaded images checked and cleaned, who may set them, and an
  image that goes with its record.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Landscape.{Avatar, People, PictureFile, Pictures, Systems}
  import Alternera.PictureFixtures

  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [])
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})
    {:ok, tenant: tenant, admin: admin, erp: erp, sam: sam}
  end

  defp member(tenant, role) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, role)
    %{user | current_tenant_id: tenant.id}
  end

  test "without a choice a picture is initials on a colour that follows from the name", ctx do
    picture = Avatar.of(ctx.erp)
    assert %{shape: :square, kind: :initials, letters: "ER", src: nil} = picture
    assert picture.colour == Avatar.colour_for("ERP")
    assert Avatar.of(ctx.erp).colour == Avatar.of(%{name: "erp"}, shape: :square).colour
    assert %{shape: :round, letters: "SC"} = Avatar.of(ctx.sam)
  end

  test "a system's picture is letters or an icon on a chosen colour", ctx do
    assert {:ok, erp} =
             Pictures.set(ctx.erp, ctx.admin, %{
               "kind" => "initials",
               "letters" => "erp",
               "colour" => "teal"
             })

    assert %{kind: :initials, letters: "ERP", colour: :teal} = Avatar.of(erp)

    assert {:ok, erp} =
             Pictures.set(erp, ctx.admin, %{
               "kind" => "icon",
               "icon" => "database",
               "colour" => "violet"
             })

    assert %{kind: :icon, icon: :database, colour: :violet} = Avatar.of(erp)

    assert {:error, _} =
             Pictures.set(erp, ctx.admin, %{"kind" => "initials", "letters" => "ABCD"})
  end

  test "an uploaded image is stored with the record and removed when the kind changes", ctx do
    assert {:ok, erp} =
             Pictures.set(ctx.erp, ctx.admin, %{"kind" => "image", "image" => png(64, 64)})

    assert %{kind: :image, src: "/pictures/systems/" <> _} = Avatar.of(erp)
    assert {:ok, %{content_type: "image/png"}} = Pictures.image(:systems, erp.id)
    assert "data:image/png;base64," <> _ = Pictures.data_uris(:systems, [erp.id])[erp.id]

    # Saving again without a new upload keeps the image.
    assert {:ok, %{picture_digest: digest}} = Pictures.set(erp, ctx.admin, %{"kind" => "image"})
    assert digest == erp.picture_digest

    assert {:ok, erp} = Pictures.set(erp, ctx.admin, %{"kind" => "initials"})
    assert erp.picture_digest == nil
    assert :none = Pictures.image(:systems, erp.id)
  end

  test "an image kind without an image is refused", ctx do
    assert {:error, _} = Pictures.set(ctx.erp, ctx.admin, %{"kind" => "image"})
  end

  test "a photo is checked: square, at most 256 px, PNG or JPEG", ctx do
    assert {:ok, %{picture_digest: d}} =
             Pictures.set(ctx.sam, ctx.admin, %{"kind" => "image", "image" => png(256, 256)})

    assert is_binary(d)

    assert {:error, _} =
             Pictures.set(ctx.sam, ctx.admin, %{"kind" => "image", "image" => png(300, 300)})

    assert {:error, _} =
             Pictures.set(ctx.sam, ctx.admin, %{"kind" => "image", "image" => png(40, 30)})

    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10"/></svg>)

    assert {:error, _} = Pictures.set(ctx.sam, ctx.admin, %{"kind" => "image", "image" => svg})
    assert {:ok, _} = Pictures.set(ctx.erp, ctx.admin, %{"kind" => "image", "image" => svg})
  end

  test "deleting a person removes their photo", ctx do
    {:ok, sam} = Pictures.set(ctx.sam, ctx.admin, %{"kind" => "image", "image" => png(32, 32)})
    assert {:ok, _} = Pictures.image(:people, sam.id)
    assert :ok = People.delete(sam, ctx.admin)
    assert :none = Pictures.image(:people, sam.id)
  end

  test "a member who is not an admin may not set a system's or another person's picture", ctx do
    viewer = member(ctx.tenant, "log_viewer")
    refute Pictures.can_set?(ctx.erp, viewer)
    assert {:error, _} = Pictures.set(ctx.erp, viewer, %{"kind" => "icon", "icon" => "cart"})
    assert {:error, _} = Pictures.set(ctx.sam, viewer, %{"colour" => "rose"})
    assert Pictures.can_set?(ctx.erp, ctx.admin)
  end

  test "a person with a login sets their own picture", ctx do
    viewer = member(ctx.tenant, "log_viewer")
    {:ok, sam} = People.update(ctx.sam, ctx.admin, %{user_id: viewer.id})
    assert Pictures.can_set?(sam, viewer)
    assert {:ok, %{picture_colour: :rose}} = Pictures.set(sam, viewer, %{"colour" => "rose"})
  end

  # The work it took, in reductions: unlike time, the same on a busy machine.
  # Four times the size is about four times the work, and was sixteen times
  # when each tag walked the whole stack.
  defp clean_counted(svg) do
    {:reductions, before} = Process.info(self(), :reductions)
    result = PictureFile.clean_svg(svg)
    {:reductions, done} = Process.info(self(), :reductions)
    {done - before, result}
  end

  describe "SVG cleaning" do
    test "a style is checked whole, whatever splits its words" do
      for css <- [
            "@imp<!-- -->ort 'https://example.com/x.css';",
            "rect{fill:ur<!-- -->l(https://example.com/p.png)}",
            "@imp<![CDATA[ort 'https://example.com/x.css';]]>",
            "@imp<?x ?>ort 'https://example.com/x.css';"
          ] do
        assert {:ok, clean} = PictureFile.clean_svg("<svg><style>#{css}</style><rect/></svg>")
        refute clean =~ "example.com", css
        assert clean =~ "<rect"
      end

      # What a drawing program writes is kept.
      assert {:ok, clean} =
               PictureFile.clean_svg(
                 "<svg><style><!-- a --><![CDATA[.a{fill:red}]]></style><rect/></svg>"
               )

      assert clean =~ "<style>.a{fill:red}</style>"

      assert {:error, _} = PictureFile.clean_svg("<svg><style>a{}<g/></style></svg>")
      assert {:error, _} = PictureFile.clean_svg("<svg><style>a{}")
    end

    test "a style is checked with its entities decoded" do
      for css <- [
            "&#64;import url(#a); rect{fill:red}",
            "rect{fill:&#x75;rl(https://example.com/a)}",
            "<![CDATA[@import url(https://example.com/a.css);]]>",
            "\\40 import 'https://example.com/a.css';",
            "rect{fill:u\\72l(https://example.com/a)}",
            "rect{fill:image-set('https://example.com/a.png' 1x)}",
            "@font-face{font-family:x;src('https://example.com/f.woff')}"
          ] do
        assert {:ok, clean} = PictureFile.clean_svg("<svg><style>#{css}</style><rect/></svg>")
        refute clean =~ "import", css
        refute clean =~ "example.com", css
        refute clean =~ "&#", css
        refute clean =~ "\\", css
      end

      assert {:ok, clean} =
               PictureFile.clean_svg(
                 ~S|<svg><rect style="fill:u\72l(https://example.com/a)"/></svg>|
               )

      refute clean =~ "style="

      assert {:ok, clean} =
               PictureFile.clean_svg("<svg><style>rect{fill:url(#g)} a&gt;b{}</style></svg>")

      assert clean =~ "<style>rect{fill:url(#g)} a&gt;b{}</style>"
    end

    test "deep nesting is cleaned in time proportional to its size" do
      nested = fn depth ->
        "<svg>" <> String.duplicate("<g>", depth) <> String.duplicate("</g>", depth) <> "</svg>"
      end

      assert byte_size(nested.(36_000)) < PictureFile.system_limit()
      {small, {:ok, _}} = clean_counted(nested.(9_000))
      {large, {:ok, _}} = clean_counted(nested.(36_000))
      assert large < 6 * small

      assert {:ok, clean} =
               PictureFile.clean_svg("<svg><g><script><g><rect/></g></script><rect/></g></svg>")

      assert clean =~ "<g><rect></rect></g>" or clean =~ "<g><rect/></g>"
      refute clean =~ "script"
    end

    test "a long malformed tag is refused quickly" do
      malformed = fn attributes ->
        "<svg" <> String.duplicate(~s( a="1"), attributes) <> ~s( b="unclosed><rect/></svg>)
      end

      assert byte_size(malformed.(40_000)) < PictureFile.system_limit()
      {small, {:error, _}} = clean_counted(malformed.(10_000))
      {large, {:error, _}} = clean_counted(malformed.(40_000))
      assert large < 6 * small
    end

    test "a wide or tall drawing is widened to a square around its middle" do
      root = fn svg ->
        {:ok, clean} = PictureFile.clean_svg(svg)
        [root] = Regex.run(~r/<svg[^>]*>/, clean)
        root
      end

      wide = root.(~s(<svg viewBox="10 0 300 80" width="600"><rect/></svg>))
      assert wide =~ ~s(viewBox="10 -110 300 300")
      assert wide =~ ~s(preserveAspectRatio="xMidYMid meet")
      assert wide =~ ~s(width="256" height="256")
      refute wide =~ ~s(width="600")

      assert root.(~s(<svg width="40px" height="100"><rect/></svg>)) =~
               ~s(viewBox="-30 0 100 100")

      assert root.(~s(<svg viewBox="0,0,1.5,3"><rect/></svg>)) =~ ~s(viewBox="-0.75 0 3 3")
      assert root.(~s(<svg><rect/></svg>)) =~ ~s(viewBox="0 -75 300 300")
      assert root.(~s(<svg viewBox="0 0 64 64"><rect/></svg>)) =~ ~s(viewBox="0 0 64 64")
    end

    test "drops scripts, handlers, foreign content and outside links" do
      dirty = """
      <?xml version="1.0"?>
      <svg viewBox="0 0 10 10" onload="alert(1)">
        <script>alert(1)</script>
        <foreignObject><div>hi</div></foreignObject>
        <a href="https://example.com"><rect width="1" height="1"/></a>
        <rect width="10" height="10" fill="url(#g)" onclick="x()"/>
        <image href="https://example.com/x.png"/>
        <use xlink:href="#g"/>
        <style>@import url(https://example.com/a.css); rect{fill:red}</style>
        <!-- a comment -->
        <text x="1" y="5">A &amp; B</text>
      </svg>
      """

      assert {:ok, clean} = PictureFile.clean_svg(dirty)
      refute clean =~ "script"
      refute clean =~ "onload"
      refute clean =~ "onclick"
      refute clean =~ "foreignObject"
      refute clean =~ "example.com"
      refute clean =~ "@import"
      refute clean =~ "comment"
      assert clean =~ ~s[fill="url(#g)"]
      assert clean =~ ~s(xlink:href="#g")
      assert clean =~ ~s(xmlns="http://www.w3.org/2000/svg")
      assert clean =~ "A &amp; B"
    end

    test "refuses entities, other roots and broken files" do
      assert {:error, _} =
               PictureFile.clean_svg(~s(<!DOCTYPE svg [<!ENTITY x "y">]><svg>&x;</svg>))

      assert {:error, _} = PictureFile.clean_svg(~s(<html><svg></svg></html>))
      assert {:error, _} = PictureFile.clean_svg(~s(<svg><g></svg>))
      assert {:error, _} = PictureFile.clean_svg("plain text")
    end
  end
end
