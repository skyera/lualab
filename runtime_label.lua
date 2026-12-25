--------------------------------------------------------------------------------
-- runtime_label.lua
-- The "Powered by Luvit" or "Powered by LuaJIT" text that every web app shows.
--
-- LuaJIT scripts load it with require("runtime_label"), Luvit apps with a
-- relative path such as require("../runtime_label").
--------------------------------------------------------------------------------

local PLACEHOLDER = "{{runtime}}"

local M = {}

-- Luvit always has its uv module loaded; plain LuaJIT never does. The version
-- is left out because some apps are open to the network.
M.name = package.loaded.uv and "Luvit" or "LuaJIT"
M.text = "Powered by " .. M.name

-- Returns `page` with every {{runtime}} replaced by the runtime's name. Use it
-- only on page files: a page with user content could contain the placeholder.
function M.fill(page)
    return (page:gsub(PLACEHOLDER, M.name))
end

return M
