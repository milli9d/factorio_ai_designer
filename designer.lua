-- Describes the world to the model and turns its answer into ghosts and character tasks.
local worker = require("worker")
local designer = {}

designer.MAX_SIDE = 64
local MAX_GHOSTS = 1000
local MAX_COUNT = 2000
local RESOURCE_RADIUS = 150

local DIRECTIONS = {
  north = defines.direction.north,
  east = defines.direction.east,
  south = defines.direction.south,
  west = defines.direction.west,
}

local can_craft

-- For example "1 iron-plate + 3 copper-cable -> 1 electronic-circuit, 0.5s @a".
-- @a: made in assembling-machine-1, @f: in stone-furnace. The sidecar turns this into output per machine.
local function describe_recipe(recipe)
  local function join(parts)
    local list = {}
    for _, part in pairs(parts) do
      table.insert(list, (part.amount or ((part.amount_min or 1) + (part.amount_max or 1)) / 2) .. " " .. part.name)
    end
    return table.concat(list, " + ")
  end
  return join(recipe.ingredients) .. " -> " .. join(recipe.products) .. ", " .. recipe.energy .. "s"
    .. (can_craft(prototypes.entity["assembling-machine-1"], recipe) and " @a"
      or can_craft(prototypes.entity["stone-furnace"], recipe) and " @f" or "")
end

function designer.snap(area)
  return {
    left_top = { x = math.floor(area.left_top.x), y = math.floor(area.left_top.y) },
    right_bottom = { x = math.ceil(area.right_bottom.x), y = math.ceil(area.right_bottom.y) },
  }
end

function designer.around(position)
  local half = designer.MAX_SIDE / 2
  local x, y = math.floor(position.x), math.floor(position.y)
  return { left_top = { x = x - half, y = y - half }, right_bottom = { x = x + half, y = y + half } }
end

-- Positions are relative to the top-left corner. Entities are grouped by name to keep the prompt short.
function designer.describe(c, area, selected)
  local left, top = area.left_top.x, area.left_top.y
  local state = {
    width = area.right_bottom.x - left,
    height = area.right_bottom.y - top,
    area_selected_by_player = selected,
    character = { x = math.floor(c.position.x - left), y = math.floor(c.position.y - top) },
    inventory = {},
    buildings = {},
    ghosts = 0,
    resources_nearby = {},
    recipes = {},
  }

  local inventory = c.get_main_inventory()
  if inventory then
    for _, item in pairs(inventory.get_contents()) do
      state.inventory[item.name] = (state.inventory[item.name] or 0) + item.count
    end
  end

  local listed = 0
  for _, entity in pairs(c.surface.find_entities_filtered({ area = area, force = c.force })) do
    if entity.type == "entity-ghost" then
      state.ghosts = state.ghosts + 1
    elseif entity.type ~= "character" and listed < 200 then
      listed = listed + 1
      local list = state.buildings[entity.name] or {}
      table.insert(list, { entity.position.x - left, entity.position.y - top })
      state.buildings[entity.name] = list
    end
  end

  for _, name in ipairs({ "iron-ore", "copper-ore", "coal", "stone" }) do
    if prototypes.entity[name] then
      state.resources_nearby[name] = c.surface.count_entities_filtered({
        name = name, position = c.position, radius = RESOURCE_RADIUS, limit = 100,
      }) > 0
    end
  end

  local recipes = 0
  for name, recipe in pairs(c.force.recipes) do
    if recipe.enabled and not recipe.hidden and recipes < 400 then
      recipes = recipes + 1
      state.recipes[name] = describe_recipe(recipe)
    end
  end
  return state
end

local function place_ghost(c, area, action, prototype, x, y)
  local position = { x = area.left_top.x + x, y = area.left_top.y + y }
  if position.x < area.left_top.x or position.x > area.right_bottom.x
    or position.y < area.left_top.y or position.y > area.right_bottom.y then
    return false
  end
  local spec = {
    name = action.name,
    position = position,
    direction = DIRECTIONS[action.direction] or defines.direction.north,
    force = c.force,
    build_check_type = defines.build_check_type.manual_ghost,
  }
  if not c.surface.can_place_entity(spec) then return false end
  spec.name, spec.inner_name, spec.build_check_type = "entity-ghost", action.name, nil
  local ghost = c.surface.create_entity(spec)
  if not ghost then return false end
  local recipe = type(action.recipe) == "string" and c.force.recipes[action.recipe]
  if recipe and recipe.enabled and prototype.type == "assembling-machine" then
    pcall(ghost.set_recipe, action.recipe)
  end
  return true
end

-- How many machines make per_second of the recipe's main product.
local function machines_for(force, prototype, recipe_name, per_second)
  local recipe = type(recipe_name) == "string" and force.recipes[recipe_name]
  local speed = prototype.get_crafting_speed()
  if not recipe or not speed or speed <= 0 then return 1 end
  local per_craft = 1
  for _, product in pairs(recipe.products) do
    if product.name == recipe_name then per_craft = product.amount or 1 end
  end
  return math.ceil(per_second * recipe.energy / speed / per_craft - 0.0001)
end

function can_craft(prototype, recipe)
  if not prototype then return false end
  for _, ingredient in pairs(recipe.ingredients) do
    if ingredient.type == "fluid" then return false end
  end
  local categories = prototype.crafting_categories or {}
  for _, category in pairs(recipe.categories) do
    if categories[category] then return true end
  end
  return false
end

-- Turns a "chain" action into one line per intermediate product, raw materials first.
-- Ore, fluids and anything not yet researched are left as inputs for the player to supply.
local function expand_chain(action, force, lines)
  local assembler = prototypes.entity[action.name or ""] or prototypes.entity["assembling-machine-1"]
  local furnace = prototypes.entity["stone-furnace"]
  local final = type(action.recipe) == "string" and force.recipes[action.recipe]
  if not final then return end
  local rate = tonumber(action.per_second)
  if not rate then
    local per_craft = 1
    for _, product in pairs(final.products) do
      if product.name == final.name then per_craft = product.amount or 1 end
    end
    rate = (tonumber(action.count) or 1) * assembler.get_crafting_speed() / final.energy * per_craft
  end

  local demand, depth, machine = {}, {}, {}
  local function need(item, per_second, level)
    local recipe = force.recipes[item]
    if level > 12 or not recipe or not recipe.enabled then return end
    local maker = can_craft(assembler, recipe) and assembler or can_craft(furnace, recipe) and furnace
    if not maker then return end
    local per_craft = 0
    for _, product in pairs(recipe.products) do
      if product.name == item then per_craft = per_craft + (product.amount or 1) end
    end
    if per_craft <= 0 then return end
    demand[item] = (demand[item] or 0) + per_second
    depth[item] = math.max(depth[item] or 0, level)
    machine[item] = maker.name
    for _, ingredient in pairs(recipe.ingredients) do
      need(ingredient.name, per_second / per_craft * ingredient.amount, level + 1)
    end
  end
  need(final.name, rate, 0)

  local order = {}
  for item in pairs(demand) do table.insert(order, item) end
  table.sort(order, function(a, b)
    if depth[a] ~= depth[b] then return depth[a] > depth[b] end
    return a < b
  end)
  for _, item in ipairs(order) do
    table.insert(lines, {
      ["do"] = "line", name = machine[item], recipe = item, per_second = demand[item], x = action.x, y = action.y,
    })
  end
end

-- Turns a "line" action into plain build actions: input belt, inserters, machines, inserters,
-- output belt, with power poles between the inserters. The model is unreliable at this geometry.
local function expand_lines(actions, force)
  local expanded = {}
  local next_free = 0 -- first row below the lines placed so far
  local lines = {}
  for _, action in ipairs(actions) do
    if type(action) == "table" and action["do"] == "chain" then
      expand_chain(action, force, lines)
    else
      table.insert(lines, action)
    end
  end
  for _, action in ipairs(lines) do
    local prototype = type(action) == "table" and action["do"] == "line"
      and type(action.name) == "string" and prototypes.entity[action.name]
    if prototype and prototype.tile_width >= 2 and prototype.tile_height >= 2 then
      local width, height = prototype.tile_width, prototype.tile_height
      local per_second = tonumber(action.per_second)
      local wanted = per_second and machines_for(force, prototype, action.recipe, per_second) or tonumber(action.count) or 1
      local count = math.min(math.max(math.floor(wanted), 1), 100)
      local left = math.floor(tonumber(action.x) or 0)
      local per_row = math.max(1, math.floor((designer.MAX_SIDE - 16 - left) / width))
      local rows = math.min(math.max(math.floor(tonumber(action.ny) or 1), math.ceil(count / per_row)), 20)
      local top = math.max(math.floor(tonumber(action.y) or 0), next_free)
      next_free = top + math.min(rows, count) * (height + 5)
      local arm = math.floor((width - 1) / 2) + 0.5
      local function add(name, x, y, nx, step, extra)
        local entry = { ["do"] = "build", name = name, x = left + x, y = y, nx = nx, step = step }
        for key, value in pairs(extra or {}) do entry[key] = value end
        table.insert(expanded, entry)
      end
      for row = 0, rows - 1 do
        local in_row = math.floor(count / rows) + (row < count % rows and 1 or 0)
        if in_row > 0 then
          local y = top + row * (height + 5)
          add("transport-belt", 0.5, y + 0.5, in_row * width, 1, { direction = "east" })
          add("inserter", arm, y + 1.5, in_row, width, { direction = "north" })
          add("small-electric-pole", arm + 1, y + 1.5, math.ceil(in_row / 2), width * 2)
          add(action.name, width / 2, y + 2 + height / 2, in_row, width, { recipe = action.recipe })
          add("inserter", arm, y + height + 2.5, in_row, width, { direction = "north" })
          add("small-electric-pole", arm + 1, y + height + 2.5, math.ceil(in_row / 2), width * 2)
          add("transport-belt", 0.5, y + height + 3.5, in_row * width, 1, { direction = "east" })
        end
      end
    else
      table.insert(expanded, action)
    end
  end
  return expanded
end

-- One build action can cover a whole line or grid through nx and ny.
-- place(action, prototype, x, y) returns whether the entity was accepted.
local function build(action, result, place)
  local prototype = type(action.name) == "string" and prototypes.entity[action.name]
  local x, y = tonumber(action.x), tonumber(action.y)
  if not (prototype and prototype.items_to_place_this and x and y) then
    result.skipped = result.skipped + 1
    return
  end
  local step_x = math.max(1, prototype.tile_width, tonumber(action.step) or 0)
  local step_y = math.max(1, prototype.tile_height, tonumber(action.step) or 0)
  local columns = math.max(1, math.floor(tonumber(action.nx) or 1))
  local rows = math.max(1, math.floor(tonumber(action.ny) or 1))
  for row = 0, math.min(rows, MAX_GHOSTS) - 1 do
    for column = 0, math.min(columns, MAX_GHOSTS) - 1 do
      local px, py = x + column * step_x, y + row * step_y
      if result.ghosts + result.skipped >= MAX_GHOSTS then return end
      if place(action, prototype, px, py) then
        result.ghosts = result.ghosts + 1
      else
        result.skipped = result.skipped + 1
      end
    end
  end
end

local function to_task(area, action, selected)
  local kind = action["do"]
  if not worker.supports(kind) then return nil, "unknown action " .. tostring(kind) end
  local task = {
    kind = kind,
    count = math.min(math.max(math.floor(tonumber(action.count) or 1), 1), MAX_COUNT),
  }
  if kind == "move" then
    local x, y = tonumber(action.x), tonumber(action.y)
    if not (x and y) then return nil, "move without a position" end
    task.position = { x = area.left_top.x + x, y = area.left_top.y + y }
  elseif kind == "gather" or kind == "craft" or kind == "fill" then
    if type(action.item) ~= "string" or not prototypes.item[action.item] then
      return nil, "unknown item " .. tostring(action.item)
    end
    task.item = action.item
    local resource = prototypes.entity[action.item]
    if kind == "gather" and action.item ~= "wood"
      and not (resource and resource.type == "resource" and resource.resource_category == "basic-solid"
        and not resource.mineable_properties.required_fluid) then
      return nil, action.item .. " cannot be mined by hand"
    end
  elseif kind == "collect" and type(action.item) == "string" and prototypes.item[action.item] then
    task.item = action.item
  end
  if kind == "fill" or kind == "collect" or kind == "clear" then
    if type(action.name) ~= "string" then return nil, kind .. " without a target" end
    task.name = action.name
  end
  -- Never tear down buildings in an area the player did not draw.
  if kind == "clear" and not selected and task.name ~= "tree" and task.name ~= "rock" then
    return nil, "select an area before removing buildings"
  end
  return task
end

-- Returns placed/skipped counts, the character's tasks, and any problems.
function designer.plan(c, area, actions, selected, ghosts_only)
  local result = { ghosts = 0, skipped = 0, tasks = {}, problems = {} }
  local constructing = false
  for i, action in ipairs(expand_lines(actions, c.force)) do
    if i > 300 then break end
    if type(action) == "table" then
      if action["do"] == "build" then
        build(action, result, function(a, prototype, x, y)
          return place_ghost(c, area, a, prototype, x, y)
        end)
      elseif action["do"] == "construct" then
        constructing = true
      else
        local task, problem = to_task(area, action, selected)
        if task then table.insert(result.tasks, task) else table.insert(result.problems, problem) end
      end
    end
  end
  if ghosts_only then
    result.tasks = {}
  elseif constructing or result.ghosts > 0 then
    -- After gathering and crafting, but before filling the new buildings.
    local at = #result.tasks + 1
    for i, task in ipairs(result.tasks) do
      if task.kind == "fill" or task.kind == "collect" then at = i break end
    end
    table.insert(result.tasks, at, { kind = "construct" })
  end
  return result
end

-- Totals for the whole surface, so designs can match what the factory lacks.
function designer.factory_totals(force, surface)
  local totals = { buildings = {}, per_minute = {}, research = force.current_research and force.current_research.name }
  for name, prototype in pairs(prototypes.entity) do
    if prototype.items_to_place_this and prototype.type ~= "entity-ghost" then
      local count = force.get_entity_count(name)
      if count > 0 then totals.buildings[name] = count end
    end
  end
  local statistics = force.get_item_production_statistics(surface)
  local precision = defines.flow_precision_index.ten_minutes
  for _, side in ipairs({ { "input", "made" }, { "output", "used" } }) do
    for name in pairs(statistics[side[1] .. "_counts"]) do
      local rate = statistics.get_flow_count({ name = name, category = side[1], precision_index = precision })
      if rate >= 0.5 then
        totals.per_minute[name] = totals.per_minute[name] or {}
        totals.per_minute[name][side[2]] = math.floor(rate + 0.5)
      end
    end
  end
  return totals
end

-- blueprint is a stack or a blueprint library record. Returns nil when it holds no design.
function designer.describe_blueprint(blueprint)
  local entities = blueprint.is_blueprint_setup() and blueprint.get_blueprint_entities()
  if not entities or #entities == 0 then return nil end
  local names = {}
  for value = 0, 15 do
    for name, direction in pairs(DIRECTIONS) do
      if direction == value then names[value] = name end
    end
  end
  local left, top = math.huge, math.huge
  for _, entity in ipairs(entities) do
    local prototype = prototypes.entity[entity.name]
    left = math.min(left, entity.position.x - prototype.tile_width / 2)
    top = math.min(top, entity.position.y - prototype.tile_height / 2)
  end
  local list = {}
  for i, entity in ipairs(entities) do
    if i > 200 then break end
    table.insert(list, {
      name = entity.name,
      x = entity.position.x - left,
      y = entity.position.y - top,
      direction = names[entity.direction or 0],
      recipe = entity.recipe,
    })
  end
  return { label = blueprint.label, entities = list }
end

-- Writes the model's design into an empty blueprint stack. Returns placed and skipped counts.
function designer.write_blueprint(stack, c, area, actions, label)
  local result = { ghosts = 0, skipped = 0 }
  local entities, taken = {}, {}

  local function place(action, prototype, x, y)
    local width, height = prototype.tile_width, prototype.tile_height
    if action.direction == "east" or action.direction == "west" then width, height = height, width end
    -- Snap the center so that the entity's edges fall on whole tiles.
    local left, top = math.floor(x - width / 2 + 0.5), math.floor(y - height / 2 + 0.5)
    local tiles = {}
    for tx = left, left + width - 1 do
      for ty = top, top + height - 1 do
        local key = tx .. "," .. ty
        if taken[key] then return false end
        table.insert(tiles, key)
      end
    end
    for _, key in ipairs(tiles) do taken[key] = true end
    local recipe = type(action.recipe) == "string" and c.force.recipes[action.recipe]
    table.insert(entities, {
      entity_number = #entities + 1,
      name = action.name,
      position = { x = left + width / 2, y = top + height / 2 },
      direction = DIRECTIONS[action.direction] or defines.direction.north,
      recipe = recipe and prototype.type == "assembling-machine" and action.recipe or nil,
    })
    return true
  end

  local capture = false
  for _, action in ipairs(expand_lines(actions, c.force)) do
    if type(action) == "table" then
      if action["do"] == "build" then
        build(action, result, place)
      elseif action["do"] == "capture" then
        capture = true
      end
    end
  end

  if #entities > 0 then
    stack.set_blueprint_entities(entities)
  elseif capture then
    stack.create_blueprint({
      surface = c.surface, force = c.force,
      area = { area.left_top, area.right_bottom },
    })
    result.ghosts = #(stack.get_blueprint_entities() or {})
  end
  if result.ghosts > 0 then stack.label = string.sub(label, 1, 60) end
  return result
end

return designer
