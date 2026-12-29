-- =============================================================================
-- feeds - Leaf Wiki Client
--
-- Creates pages in a running Leaf Wiki through its own API, so that its index
-- and page history stay correct.
-- =============================================================================

local json = require("json")

local HTTP_OK = 200
local HTTP_CONFLICT = 409

local M = {}

--- Report whether `address` is one that `create_page` can use, such as
--- "http://127.0.0.1:8115".
function M.is_valid_address(address)
    return address:match("^http://[%w.-]+:%d+$") ~= nil
end

--- Return the outcome of Leaf Wiki's answer: true, or nil, err.
local function read_answer(response, page_id)
    if response.status == HTTP_OK then
        return true
    end
    if response.status == HTTP_CONFLICT then
        return nil, 'Leaf Wiki already has a page "' .. page_id
            .. '"; it was not changed'
    end
    local answer = json.parse(response.body)
    local reason = type(answer) == "table" and answer.error
    return nil, "Leaf Wiki refused the page: "
        .. tostring(reason or "HTTP status " .. response.status)
end

--- Create the page `page_id` in the Leaf Wiki at `address`. An existing page
--- is never changed. `post_json` is that of fetcher.lua. Calls
--- `callback(true)` or `callback(nil, err)` once.
function M.create_page(post_json, address, page_id, content, callback)
    -- An empty revision tells Leaf Wiki that the page must be new.
    local page = { id = page_id, content = content, revision = "" }
    local url = address .. "/api/page"
    post_json(url, json.stringify(page), function(response, err)
        if response then
            callback(read_answer(response, page_id))
        else
            callback(nil, "Cannot reach Leaf Wiki: " .. err
                .. ". Start it with: luvit luvit_web.lua wiki")
        end
    end)
end

return M
