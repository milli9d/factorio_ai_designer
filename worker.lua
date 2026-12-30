-- Carries out a list of tasks with a real character: it walks, spends items and takes time.
-- Everything here works on the character entity, never on the player or the GUI.
local worker = {}

local SEARCH_RADIUS = 150
local MAX_TARGETS = 500

local function distance(a, b)
  return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
end

local function stop_walking(c)
  c.walking_state = { walking = false, direction = c.walking_state.direction }
end

local function note(job, text)
  if #job.notes < 6 then table.insert(job.notes, text) end
end

local function request_path(job, c)
  local w = job.walk
  w.path, w.next = nil, 1
  w.asked = game.tick
  w.id = c.surface.request_path({
    bounding_box = c.prototype.collision_box,
    collision_mask = c.prototype.collision_mask,
    start = c.position,
    goal = w.goal,
    force = c.force,
    radius = math.max(w.radius * 0.7, 0.5),
    can_open_gates = true,
    entity_to_ignore = c,
    pathfind_flags = { cache = false },
  })
end

-- Returns "there", "walking" or "failed".
local function go(job, c, goal, radius)
  if distance(c.position, goal) <= radius then
    if job.walk then stop_walking(c) end
    job.walk = nil
    return "there"
  end

  local w = job.walk
  if not w or w.goal.x ~= goal.x or w.goal.y ~= goal.y then
    job.walk = { goal = { x = goal.x, y = goal.y }, radius = radius, tries = 0 }
    request_path(job, c)
    return "walking"
  end

  if w.retry_at and game.tick >= w.retry_at then
    w.retry_at = nil
    request_path(job, c)
  end
  local waited_too_long = not w.path and game.tick - w.asked > 600
  if w.failed or waited_too_long or w.tries > 3 then
    stop_walking(c)
    job.walk = nil
    return "failed"
  end
  if not w.path then return "walking" end

  local point = w.path[w.next]
  while point and distance(c.position, point) < 0.4 do
    w.next = w.next + 1
    point = w.path[w.next]
  end
  if not point then
    w.tries = w.tries + 1
    request_path(job, c)
    return "walking"
  end

  local dx, dy = point.x - c.position.x, point.y - c.position.y
  local eighth = math.floor(math.atan2(dx, -dy) / (math.pi / 4) + 0.5) % 8
  c.walking_state = { walking = true, direction = eighth * 2 }

  if not w.checked or game.tick - w.checked >= 60 then
    if w.last and distance(w.last, c.position) < 0.5 then
      w.tries = w.tries + 1
      request_path(job, c)
    end
    w.last, w.checked = { x = c.position.x, y = c.position.y }, game.tick
  end
  return "walking"
end

function worker.path_finished(job, event)
  local w = job.walk
  if not w or w.id ~= event.id then return end
  if event.try_again_later then
    w.retry_at = game.tick + 30
  elseif event.path then
    w.path, w.next = {}, 1
    for _, waypoint in ipairs(event.path) do table.insert(w.path, waypoint.position) end
  else
    w.failed = true
  end
end

local function nearest(c, entities)
  local best, best_distance
  for key, entity in pairs(entities) do
    if entity.valid then
      local d = distance(c.position, entity.position)
      if not best or d < best_distance then best, best_distance = key, d end
    else
      entities[key] = nil
    end
  end
  return best and entities[best], best
end

local function mining_ticks(c, entity)
  local time = entity.prototype.mineable_properties.mining_time or 0.5
  local speed = c.prototype.mining_speed * (1 + c.force.manual_mining_speed_modifier)
  return math.max(3, math.ceil(60 * time / speed))
end

local function matches(entity, name)
  return name == "all" or entity.name == name or entity.type == name
end

-- Starts hand crafting. Returns how many crafts were queued.
local function craft(c, item, count)
  local recipe = c.force.recipes[item]
  if not (recipe and recipe.enabled) then return 0 end
  local per_craft = 1
  for _, product in pairs(recipe.products) do
    if product.name == item then per_craft = product.amount or 1 end
  end
  local crafts = math.min(math.ceil(count / per_craft), c.get_craftable_count(item))
  if crafts < 1 then return 0 end
  return c.begin_crafting({ recipe = item, count = crafts, silent = true })
end

-- Each step function runs once per tick and returns true when its task is finished.
local steps = {}

function steps.move(job, task, c)
  local result = go(job, c, task.position, 1.5)
  if result == "failed" then note(job, "could not reach the destination") end
  return result ~= "walking"
end

function steps.craft(job, task, c)
  if not task.started then
    task.started = true
    local crafts = craft(c, task.item, task.count)
    if crafts == 0 then
      note(job, "cannot craft " .. task.item)
      return true
    end
  end
  return c.crafting_queue_size == 0
end

local function find_resource(c, item)
  local filter = item == "wood" and { type = "tree" } or { type = "resource", name = item }
  filter.position = c.position
  for _, radius in ipairs({ 5, 30, SEARCH_RADIUS }) do
    filter.radius = radius
    local found = c.surface.find_entities_filtered(filter)
    if #found > 0 then return c.surface.get_closest(c.position, found) end
  end
end

function steps.gather(job, task, c)
  local have = c.get_item_count(task.item)
  task.goal = task.goal or have + task.count
  if have >= task.goal then return true end

  if not (task.target and task.target.valid) then
    task.target = find_resource(c, task.item)
    task.ready_at = nil
    if not task.target then
      note(job, "no " .. task.item .. " nearby")
      return true
    end
  end

  local result = go(job, c, task.target.position, 2.2)
  if result == "failed" then
    note(job, "could not reach " .. task.item)
    return true
  elseif result == "there" then
    task.ready_at = task.ready_at or game.tick + mining_ticks(c, task.target)
    if game.tick >= task.ready_at then
      task.ready_at = nil
      c.mine_entity(task.target)
      if c.get_item_count(task.item) <= have then
        note(job, "could not pick up " .. task.item .. " (inventory full?)")
        return true
      end
    end
  end
  return false
end

-- Walks to each target in turn, nearest first, and calls act on it.
local function visit(job, task, c, radius, act)
  if game.tick < (task.wait_until or 0) then return false end
  if not (task.current and task.current.valid) then
    task.current, task.key = nearest(c, task.targets)
    if not task.current then return true end
  end
  local result = go(job, c, task.current.position, radius)
  if result == "walking" then return false end
  local finished = true
  if result == "there" then
    finished = act(task.current)
  else
    task.unreachable = (task.unreachable or 0) + 1
  end
  if finished then
    task.targets[task.key] = nil
    task.current = nil
  end
  return false
end

local function finish(job, task, verb)
  note(job, verb .. " " .. (task.done or 0))
  if task.unreachable then note(job, task.unreachable .. " unreachable") end
end

local function find_targets(job, c, task, filter)
  if task.targets then return end
  filter.area, filter.limit = job.area, MAX_TARGETS
  task.targets = {}
  for _, entity in pairs(c.surface.find_entities_filtered(filter)) do
    if entity ~= c and entity.type ~= "character" and (not task.name or matches(entity, task.name)) then
      table.insert(task.targets, entity)
    end
  end
end

function steps.construct(job, task, c)
  if not task.targets then
    find_targets(job, c, task, { type = "entity-ghost", force = c.force })
    task.missing, task.needed = {}, {}
    for _, ghost in pairs(task.targets) do
      local item = ghost.ghost_prototype.items_to_place_this[1]
      if item then task.needed[item.name] = (task.needed[item.name] or 0) + item.count end
    end
    -- Craft what is missing up front, in one batch per item.
    for item, count in pairs(task.needed) do
      local short = count - c.get_item_count(item)
      if short > 0 then craft(c, item, short) end
    end
  end

  local reach = math.max(2, math.min(c.build_distance, c.reach_distance) - 1)
  if task.away then
    if go(job, c, task.away, 1) == "walking" then return false end
    task.away = nil
  end

  local done = visit(job, task, c, reach, function(ghost)
    local item = ghost.ghost_prototype.items_to_place_this[1]
    if not item or c.get_item_count(item.name) < item.count then
      if c.crafting_queue_size > 0 then return false end
      local name = item and item.name or ghost.ghost_name
      task.missing[name] = (task.missing[name] or 0) + 1
      return true
    end
    local position = ghost.position
    local _, entity = ghost.silent_revive({ raise_revive = true })
    if entity then
      c.remove_item({ name = item.name, count = item.count })
      task.done = (task.done or 0) + 1
      task.wait_until = game.tick + 4
      return true
    end
    -- Usually the character is standing in the way: step aside once and retry.
    if task.stepped_for ~= task.key then
      task.stepped_for = task.key
      task.away = c.surface.find_non_colliding_position("character", { x = position.x + 5, y = position.y + 5 }, 4, 0.5)
      return task.away == nil
    end
    return true
  end)

  if done then
    finish(job, task, "built")
    for name, count in pairs(task.missing) do note(job, "missing " .. count .. " " .. name) end
  end
  return done
end

function steps.clear(job, task, c)
  if not task.targets then
    if task.name == "tree" then
      find_targets(job, c, task, { type = "tree" })
    elseif task.name == "rock" then
      task.name = nil
      find_targets(job, c, task, { type = "simple-entity", force = "neutral" })
    else
      find_targets(job, c, task, { force = c.force })
    end
  end
  local done = visit(job, task, c, math.max(2, c.reach_distance - 1), function(entity)
    if not entity.minable then return true end
    if not task.ready_at then
      task.ready_at = game.tick + mining_ticks(c, entity)
      return false
    elseif game.tick < task.ready_at then
      return false
    end
    task.ready_at = nil
    if c.mine_entity(entity) then
      task.done = (task.done or 0) + 1
    else
      task.failed = (task.failed or 0) + 1
    end
    return true
  end)
  if done then
    finish(job, task, "removed")
    if task.failed then note(job, task.failed .. " could not be mined (inventory full?)") end
  end
  return done
end

function steps.fill(job, task, c)
  find_targets(job, c, task, { force = c.force })
  local done = visit(job, task, c, math.max(2, c.reach_distance - 1), function(entity)
    local count = math.min(task.count, c.get_item_count(task.item))
    if count > 0 and entity.can_insert({ name = task.item, count = count }) then
      local inserted = entity.insert({ name = task.item, count = count })
      if inserted > 0 then
        c.remove_item({ name = task.item, count = inserted })
        task.done = (task.done or 0) + 1
        task.wait_until = game.tick + 6
      end
    end
    return true
  end)
  if done then finish(job, task, "filled") end
  return done
end

function steps.collect(job, task, c)
  find_targets(job, c, task, { force = c.force })
  local done = visit(job, task, c, math.max(2, c.reach_distance - 1), function(entity)
    local inventory = entity.get_output_inventory()
    if inventory then
      for i = 1, #inventory do
        local stack = inventory[i]
        if stack.valid_for_read and (not task.item or stack.name == task.item) then
          local moved = c.insert(stack)
          task.done = (task.done or 0) + moved
          if moved == stack.count then stack.clear() else stack.count = stack.count - moved end
        end
      end
      task.wait_until = game.tick + 6
    end
    return true
  end)
  if done then finish(job, task, "collected") end
  return done
end

function worker.supports(kind) return steps[kind] ~= nil end

function worker.new_job(area, tasks)
  return { area = area, tasks = tasks, index = 1, notes = {} }
end

function worker.stop(job, c)
  if c and c.valid then stop_walking(c) end
  job.tasks = {}
end

-- Advances the job by one tick. Returns true when every task is finished.
function worker.tick(job, c)
  local task = job.tasks[job.index]
  if not task then return true end
  local ok, finished = pcall(steps[task.kind], job, task, c)
  if not ok then
    log("AI Designer task " .. task.kind .. " failed: " .. tostring(finished))
    note(job, task.kind .. " failed (see factorio-current.log)")
    if job.walk then stop_walking(c) end
    finished = true
  end
  if finished then
    job.walk = nil
    job.index = job.index + 1
  end
  return job.tasks[job.index] == nil
end

function worker.describe(job)
  local task = job.tasks[job.index]
  if not task then return "Finishing." end
  return "Step " .. job.index .. " of " .. #job.tasks .. ": " .. task.kind .. " " .. (task.item or task.name or "")
end

return worker
