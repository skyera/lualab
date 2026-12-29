--------------------------------------------------------------------------------
-- apps.lua
-- The web apps that the hub can start. The ports are those in the README.
--
-- Each app has:
--   id, name, icon, description
--   port       where it listens; the hub does not change it
--   arguments  the script and its options, run with luvit in the repository
--   folder     name of the hub option whose folder is the last argument
--   is_open    true if other devices on the network can reach the app
--------------------------------------------------------------------------------

-- These apps listen on all interfaces unless told otherwise.
local LOCAL_ONLY = { "--host", "127.0.0.1" }

--- Returns the arguments that run a LuaJIT app on Luvit.
local function luvit_web(name, options)
    return { "luvit_web.lua", name, unpack(options or {}) }
end

return {
    {
        id = "codefind",
        name = "Code search",
        icon = "🔎",
        description = "Search the text of your source code",
        port = 8101,
        arguments = luvit_web("codefind", LOCAL_ONLY),
    },
    {
        id = "gitglance",
        name = "Git overview",
        icon = "🌿",
        description = "See which repositories have unsaved or unpushed work",
        port = 8117,
        arguments = { "gitglance/server.lua" },
        folder = "projects",
    },
    {
        id = "hookbin",
        name = "Request catcher",
        icon = "🪝",
        description = "Catch HTTP requests and look at them",
        port = 8105,
        arguments = { "hookbin/hookbin.lua" },
    },
    {
        id = "ssh",
        name = "SSH terminal",
        icon = "🖥️",
        description = "Use a remote shell in the browser",
        port = 8113,
        arguments = { "ssh_term/server.lua" },
    },
    {
        id = "sysmon",
        name = "System monitor",
        icon = "📈",
        description = "Watch CPU, memory, disks and network",
        port = 8114,
        arguments = { "sysmon_live/server.lua" },
    },
    {
        id = "lan",
        name = "LAN dashboard",
        icon = "📡",
        description = "Find the devices on your network",
        port = 8106,
        arguments = luvit_web("lan", LOCAL_ONLY),
    },
    {
        id = "landrop",
        name = "LAN file drop",
        icon = "📤",
        description = "Share files and text with your phone",
        port = 8107,
        arguments = luvit_web("landrop"),
        is_open = true,
    },
    {
        id = "wiki",
        name = "Leaf Wiki",
        icon = "📚",
        description = "Keep a linked notebook",
        port = 8115,
        arguments = luvit_web("wiki"),
    },
    {
        id = "notes",
        name = "My Notes",
        icon = "📝",
        description = "Write notes from any device at home",
        port = 8108,
        arguments = { "notes_app/server.lua" },
        is_open = true,
    },
    {
        id = "quick_notes",
        name = "Quick notes",
        icon = "📌",
        description = "Jot something down",
        port = 8112,
        arguments = { "quick_notes/server.lua" },
    },
    {
        id = "feeds",
        name = "Feed reader",
        icon = "📰",
        description = "Follow blogs and news sites",
        port = 8120,
        arguments = { "feeds/server.lua" },
    },
    {
        id = "dropnote",
        name = "Dropnote",
        icon = "💧",
        description = "Save short notes as files",
        port = 8104,
        arguments = { "dropnote/dropnote.lua" },
    },
    {
        id = "dictionary",
        name = "Dictionary",
        icon = "📖",
        description = "Look up words and practise them. "
            .. "The first start downloads its word list",
        port = 8103,
        arguments = luvit_web("dictionary"),
    },
    {
        id = "pix",
        name = "Media gallery",
        icon = "🖼️",
        description = "Browse photos, videos and music",
        port = 8109,
        arguments = luvit_web("pix", LOCAL_ONLY),
        folder = "pictures",
    },
    {
        id = "yt",
        name = "YouTube player",
        icon = "🎬",
        description = "Search and play videos",
        port = 8116,
        arguments = luvit_web("yt"),
    },
    {
        id = "chat",
        name = "Chat",
        icon = "💬",
        description = "Chat between the browser and a terminal",
        port = 8100,
        arguments = { "chat.lua" },
    },
    {
        id = "pixel",
        name = "Pixel canvas",
        icon = "🎨",
        description = "Draw pixels together",
        port = 8110,
        arguments = { "pixel_live/server.lua" },
    },
    {
        id = "pomodoro",
        name = "Pomodoro timer",
        icon = "🍅",
        description = "Work in focused intervals",
        port = 8111,
        arguments = { "pomodoro_live/server.lua" },
    },
    {
        id = "cutline",
        name = "Cutline analyzer",
        icon = "📐",
        description = "Measure brightness along a line in an image",
        port = 8102,
        arguments = { "cutline/server.lua" },
    },
    {
        id = "defectscope",
        name = "Defect inspector",
        icon = "🔬",
        description = "Find defects on wafers and dies",
        port = 8118,
        arguments = { "defectscope/server.lua" },
    },
}
