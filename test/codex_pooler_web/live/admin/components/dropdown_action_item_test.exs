defmodule CodexPoolerWeb.Admin.DropdownActionItemTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias CodexPoolerWeb.Admin.Components

  # A browser shows the title of an element only when the pointer can reach it, and a
  # disabled menu action has no other place for its reason. daisyUI turns the pointer
  # off for every disabled item of a menu, so the action has to turn it on again.
  for variant <- [:secondary, :positive, :warning, :danger] do
    test "a disabled #{variant} action lets the pointer reach the reason in its title" do
      button =
        (&Components.dropdown_action_item/1)
        |> render_component(id: "menu-action", icon: "hero-pause", label: "Pause", variant: unquote(variant), disabled: true, title: "Assign this account to a Pool first.")
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#menu-action[disabled]")

      assert LazyHTML.attribute(button, "title") == ["Assign this account to a Pool first."]
      [class] = LazyHTML.attribute(button, "class")
      assert "disabled:pointer-events-auto" in String.split(class)
      refute "disabled:pointer-events-none" in String.split(class)
    end
  end
end
