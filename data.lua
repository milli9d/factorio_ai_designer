local ICON = "__base__/graphics/icons/blueprint.png"

local function selection_mode()
  return { border_color = { 0.2, 0.8, 1 }, cursor_box_type = "copy", mode = { "nothing" } }
end

data:extend({
  {
    type = "selection-tool",
    name = "ai-designer-selector",
    icon = ICON,
    icon_size = 64,
    flags = { "only-in-cursor", "spawnable", "not-stackable" },
    hidden = true,
    stack_size = 1,
    select = selection_mode(),
    alt_select = selection_mode(),
  },
  {
    type = "shortcut",
    name = "ai-designer-toggle",
    action = "lua",
    associated_control_input = "ai-designer-toggle",
    icon = ICON,
    icon_size = 64,
    small_icon = ICON,
    small_icon_size = 64,
  },
  {
    type = "custom-input",
    name = "ai-designer-toggle",
    key_sequence = "CONTROL + SHIFT + A",
  },
})
