local designer = require("designer")
local worker = require("worker")

local SIDECAR_PORT = 25101
local TIMEOUT_TICKS = 5 * 60 * 60 -- five minutes of game time
local FRAME = "ai_designer_frame"
local MAX_CHAT, SENT_CHAT = 40, 10 -- messages kept, and messages sent along with a request
local OUTPUT_CHARACTER, OUTPUT_GHOSTS, OUTPUT_BLUEPRINT = 1, 2, 3

local function player_data(index)
  storage.players = storage.players or {}
  storage.players[index] = storage.players[index] or {}
  return storage.players[index]
end

local function show_progress(player, text)
  local frame = player.gui.screen[FRAME]
  if frame then frame.ai_designer_status.caption = text end
end

local function set_status(player, text)
  show_progress(player, text)
  player.print("[AI Designer] " .. text)
end

local SPEAKERS = {
  user = "[color=0.6,0.8,1]You:[/color] ",
  assistant = "[color=1,0.8,0.4]AI:[/color] ",
  result = "[color=0.6,0.6,0.6]Result:[/color] ",
}

local function draw_message(pane, message)
  local label = pane.add({ type = "label", caption = SPEAKERS[message.role] .. message.text })
  label.style.single_line = false
  label.style.maximal_width = 440
end

-- Adds to the conversation. The AI sees the last messages, including results, with each request.
local function say(player, role, text)
  local data = player_data(player.index)
  data.chat = data.chat or {}
  local message = { role = role, text = text }
  table.insert(data.chat, message)
  if #data.chat > MAX_CHAT then table.remove(data.chat, 1) end

  local frame = player.gui.screen[FRAME]
  if frame then
    draw_message(frame.ai_designer_chat, message)
    frame.ai_designer_chat.scroll_to_bottom()
  elseif role ~= "user" then
    player.print("[AI Designer] " .. text)
  end
end

local function report(player, text)
  show_progress(player, "")
  say(player, "result", text)
end

local function toggle_gui(player)
  local existing = player.gui.screen[FRAME]
  if existing then
    existing.destroy()
    return
  end

  local data = player_data(player.index)
  local frame = player.gui.screen.add({ type = "frame", name = FRAME, direction = "vertical", caption = "AI Factory Designer" })
  frame.auto_center = true

  local chat = frame.add({ type = "scroll-pane", name = "ai_designer_chat", horizontal_scroll_policy = "never" })
  chat.style.width = 470
  chat.style.height = 280
  for _, message in ipairs(data.chat or {}) do draw_message(chat, message) end
  chat.scroll_to_bottom()

  local prompt = frame.add({ type = "textfield", name = "ai_designer_prompt", text = data.prompt or "" })
  prompt.style.width = 470
  prompt.focus()

  local buttons = frame.add({ type = "flow", direction = "horizontal" })
  buttons.add({ type = "button", name = "ai_designer_select", caption = "Select area" })
  buttons.add({ type = "button", name = "ai_designer_send", caption = "Send", style = "confirm_button" })
  buttons.add({ type = "button", name = "ai_designer_stop", caption = "Stop", style = "red_button" })
  buttons.add({ type = "button", name = "ai_designer_forget", caption = "Clear area" })
  buttons.add({ type = "button", name = "ai_designer_new_chat", caption = "New chat" })
  buttons.add({ type = "button", name = "ai_designer_close", caption = "Close" })

  local output = frame.add({ type = "flow", direction = "horizontal" })
  output.add({ type = "label", caption = "Result:" })
  output.add({
    type = "drop-down",
    name = "ai_designer_output",
    items = { "My character does it", "Ghosts only", "Blueprint in my hand" },
    selected_index = data.output or OUTPUT_CHARACTER,
  })

  frame.add({ type = "label", caption = "Also tell the AI about:" })
  frame.add({
    type = "checkbox",
    name = "ai_designer_use_factory",
    caption = "My whole factory (building totals, production rates)",
    state = data.use_factory ~= false,
  })
  frame.add({
    type = "checkbox",
    name = "ai_designer_use_blueprint",
    caption = "The blueprint I am holding when I press Send",
    state = data.use_blueprint or false,
  })

  local status = frame.add({
    type = "label",
    name = "ai_designer_status",
    caption = data.area and "Area selected." or "Ask a question or give an order. Without a selected area, your surroundings are used.",
  })
  status.style.single_line = false
  status.style.maximal_width = 470
end

local function stop(player)
  local data = player_data(player.index)
  if data.job then worker.stop(data.job, player.character) end
  data.job, data.request = nil, nil
end

local function held_blueprint(player)
  local stack, record = player.cursor_stack, player.cursor_record
  if stack and stack.valid_for_read and stack.is_blueprint then return designer.describe_blueprint(stack) end
  if record and record.type == "blueprint" then return designer.describe_blueprint(record) end
end

local function give_blueprint(player, character, request, actions)
  if not player.clear_cursor() then return set_status(player, "Empty your hand, then send again.") end
  local stack = player.cursor_stack
  stack.set_stack({ name = "blueprint" })
  local result = designer.write_blueprint(stack, character, request.area, actions, "AI: " .. request.prompt)
  if result.ghosts == 0 then
    stack.clear()
    return report(player, "There was nothing to put in a blueprint.")
  end
  report(player, "Blueprint with " .. result.ghosts .. " entities is in your hand"
    .. (result.skipped > 0 and " (" .. result.skipped .. " overlapping or unknown ones left out)" or "") .. ".")
end

local function send(player)
  local data = player_data(player.index)
  if not data.prompt or data.prompt == "" then return set_status(player, "Type a request first.") end
  local character = player.character
  if not character then return set_status(player, "You need to be in control of your character.") end

  local selected = data.area ~= nil and data.surface_index == character.surface.index
  local area = selected and data.area or designer.around(character.position)

  storage.next_id = (storage.next_id or 0) + 1
  data.request = {
    id = storage.next_id,
    expires = game.tick + TIMEOUT_TICKS,
    area = area,
    selected = selected,
    surface_index = character.surface.index,
    prompt = data.prompt,
    output = data.output or OUTPUT_CHARACTER,
  }

  local state = designer.describe(character, area, selected)
  if data.use_factory ~= false then state.factory = designer.factory_totals(character.force, character.surface) end
  if data.use_blueprint then
    state.held_blueprint = held_blueprint(player)
    if not state.held_blueprint then
      data.request = nil
      return set_status(player, "You are not holding a blueprint with a design in it.")
    end
  end

  local history = {}
  for i = math.max(1, #(data.chat or {}) - SENT_CHAT + 1), #(data.chat or {}) do
    table.insert(history, { role = data.chat[i].role, text = string.sub(data.chat[i].text, 1, 500) })
  end

  local ok, err = pcall(helpers.send_udp, SIDECAR_PORT, helpers.table_to_json({
    id = data.request.id,
    prompt = data.prompt,
    blueprint = data.request.output == OUTPUT_BLUEPRINT,
    history = history,
    state = state,
  }), player.index)

  if not ok then
    data.request = nil
    return set_status(player, "Could not send: " .. tostring(err))
  end
  say(player, "user", data.prompt)
  data.prompt = ""
  local frame = player.gui.screen[FRAME]
  if frame then frame.ai_designer_prompt.text = "" end
  show_progress(player, "Thinking... If nothing happens, the sidecar may not be running.")
end

-- The window's layout can change between versions, so never keep an old one open.
script.on_configuration_changed(function()
  for _, player in pairs(game.players) do
    if player.gui.screen[FRAME] then player.gui.screen[FRAME].destroy() end
  end
end)

script.on_event("ai-designer-toggle", function(event)
  toggle_gui(game.get_player(event.player_index))
end)

script.on_event(defines.events.on_lua_shortcut, function(event)
  if event.prototype_name == "ai-designer-toggle" then
    toggle_gui(game.get_player(event.player_index))
  end
end)

script.on_event(defines.events.on_gui_text_changed, function(event)
  if event.element.name == "ai_designer_prompt" then
    player_data(event.player_index).prompt = event.element.text
  end
end)

-- Enter sends the message.
script.on_event(defines.events.on_gui_confirmed, function(event)
  if event.element.name == "ai_designer_prompt" then send(game.get_player(event.player_index)) end
end)

script.on_event(defines.events.on_gui_click, function(event)
  local player = game.get_player(event.player_index)
  local name = event.element.name
  if name == "ai_designer_select" then
    if player.clear_cursor() then
      player.cursor_stack.set_stack({ name = "ai-designer-selector" })
    end
  elseif name == "ai_designer_send" then
    send(player)
  elseif name == "ai_designer_stop" then
    stop(player)
    set_status(player, "Stopped.")
  elseif name == "ai_designer_new_chat" then
    local data = player_data(player.index)
    data.chat, data.request = {}, nil
    player.gui.screen[FRAME].ai_designer_chat.clear()
    show_progress(player, "New chat.")
  elseif name == "ai_designer_forget" then
    player_data(player.index).area = nil
    set_status(player, "Area cleared. Your surroundings will be used.")
  elseif name == "ai_designer_close" then
    toggle_gui(player)
  end
end)

script.on_event(defines.events.on_gui_checked_state_changed, function(event)
  local data = player_data(event.player_index)
  if event.element.name == "ai_designer_use_factory" then
    data.use_factory = event.element.state
  elseif event.element.name == "ai_designer_use_blueprint" then
    data.use_blueprint = event.element.state
  end
end)

script.on_event(defines.events.on_gui_selection_state_changed, function(event)
  if event.element.name == "ai_designer_output" then
    player_data(event.player_index).output = event.element.selected_index
  end
end)

script.on_event(defines.events.on_player_selected_area, function(event)
  if event.item ~= "ai-designer-selector" then return end
  local player = game.get_player(event.player_index)
  local area = designer.snap(event.area)
  local width = area.right_bottom.x - area.left_top.x
  local height = area.right_bottom.y - area.left_top.y
  if width > designer.MAX_SIDE or height > designer.MAX_SIDE then
    return set_status(player, "Area too large. Maximum is " .. designer.MAX_SIDE .. " x " .. designer.MAX_SIDE .. ".")
  end
  local data = player_data(player.index)
  data.area = area
  data.surface_index = event.surface.index
  player.clear_cursor()
  set_status(player, "Selected " .. width .. " x " .. height .. " tiles.")
end)

-- Poll for replies only while a request is outstanding.
script.on_nth_tick(15, function()
  for index, data in pairs(storage.players or {}) do
    if data.request then
      local player = game.get_player(index)
      if not (player and player.connected) then
        data.request = nil
      elseif game.tick > data.request.expires then
        data.request = nil
        set_status(player, "Timed out waiting for the sidecar.")
      else
        pcall(helpers.recv_udp, index)
      end
    end
  end
end)

script.on_event(defines.events.on_udp_packet_received, function(event)
  local data = (storage.players or {})[event.player_index]
  if not (data and data.request) or event.source_port ~= SIDECAR_PORT then return end

  local reply = helpers.json_to_table(event.payload)
  if type(reply) ~= "table" or reply.id ~= data.request.id then return end
  local request = data.request
  data.request = nil

  local player = game.get_player(event.player_index)
  if reply.error then return set_status(player, "Sidecar error: " .. tostring(reply.error)) end

  show_progress(player, "")
  if type(reply.say) == "string" and reply.say ~= "" then say(player, "assistant", reply.say) end

  local character = player.character
  if type(reply.actions) ~= "table" then return set_status(player, "Unusable reply.") end
  if #reply.actions == 0 then return end -- just talking; whatever the character is doing continues
  if not character or character.surface.index ~= request.surface_index then
    return set_status(player, "Your character left the area. Send again.")
  end

  if request.output == OUTPUT_BLUEPRINT then return give_blueprint(player, character, request, reply.actions) end

  if data.job then
    worker.stop(data.job, character)
    data.job = nil
  end
  local plan = designer.plan(character, request.area, reply.actions, request.selected, request.output == OUTPUT_GHOSTS)
  local parts = { "Plan: " .. plan.ghosts .. " ghosts, " .. #plan.tasks .. " character tasks" }
  if plan.skipped > 0 then table.insert(parts, plan.skipped .. " placements skipped") end
  for i = 1, math.min(3, #plan.problems) do table.insert(parts, plan.problems[i]) end
  report(player, table.concat(parts, "; ") .. ".")
  if #plan.tasks > 0 then data.job = worker.new_job(request.area, plan.tasks) end
end)

script.on_event(defines.events.on_script_path_request_finished, function(event)
  for _, data in pairs(storage.players or {}) do
    if data.job then worker.path_finished(data.job, event) end
  end
end)

script.on_event(defines.events.on_tick, function(event)
  for index, data in pairs(storage.players or {}) do
    if data.job then
      local player = game.get_player(index)
      local character = player and player.character
      if not character or player.vehicle then
        data.job = nil
        if player then set_status(player, "Stopped: no character on foot to control.") end
      elseif worker.tick(data.job, character) then
        local notes = table.concat(data.job.notes, ", ")
        data.job = nil
        report(player, "Done" .. (notes ~= "" and ": " .. notes or "") .. ".")
      elseif event.tick % 30 == 0 then
        show_progress(player, worker.describe(data.job))
      end
    end
  end
end)
