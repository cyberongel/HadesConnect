-- WorldShop.lua - HadesConnect 1.0.6 local-only shop mode adapter (owned by WorldLoot).
-- Pure Lua 5.2, no direct entry point: WorldLoot.install(rt) optionally creates
-- this object.  Every player uses the complete vanilla shop locally: stock
-- generation/quantity, price discounts, purchases, selling, rerolls and
-- refreshes.  Nothing here publishes, reads, or caches host shop snapshots,
-- and no shop global is wrapped at all, so vanilla RerollStore, Store
-- purchases, relog/reconnect and late packets stay per-player.  The module is
-- deliberately lightweight and optional: a missing file leaves WorldLoot's
-- boon sync and all vanilla shop code untouched.
local WorldShop = { version = "1.0.6", mode = "local", localOnly = true }

local methods = {}
WorldShop.methods = methods
local W = methods

function W:_onRunChange(epoch)
  self.epoch = epoch or ((self.epoch or 0) + 1)
end

function W:_ensureHooks()
  -- Local mode installs zero hooks: shop globals remain the original vanilla
  -- functions for both host and visitor.
  return self.installed == true and not self.closed
end

function W:install()
  if self.closed then return false end
  self.installed = true
  return true
end

function W:close()
  if self.closed then return false end
  self.closed = true
  return true
end

function W:status()
  return {
    version = WorldShop.version,
    mode = WorldShop.mode,
    localOnly = WorldShop.localOnly,
    shared = false,
    installed = self.installed == true,
    closed = self.closed == true,
    appliedCount = 0,
    hooks = self.hooks,
    published = 0,
  }
end

function WorldShop.new(loot)
  if type(loot) ~= "table" then return nil, "BAD_LOOT" end
  return setmetatable({
    loot = loot,
    hooks = {},
    epoch = 0,
    installed = false,
    closed = false,
  }, { __index = methods })
end

return WorldShop
