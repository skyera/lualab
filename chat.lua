local net = require("net")
local http = require("http")
local runtime_label = require("./runtime_label")

local TCP_PORT = 4000
local HTTP_PORT = 8100
local clients = {}
local sse_clients = {}
local next_id = 1

local function broadcast(message, sender)
    for client in pairs(clients) do
        if client ~= sender then
            client:write(message)
        end
    end
    local clean = message:gsub("[\r\n]+$", "")
    for res in pairs(sse_clients) do
        res:write("data: " .. clean .. "\n\n")
    end
end

local HTML = [[<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>Luvit Chat</title>
  <style>
    body { font: 15px monospace; max-width: 600px; margin: 24px auto; }
    #log {
      height: 340px;
      overflow-y: auto;
      border: 1px solid #ccc;
      padding: 8px;
      white-space: pre-wrap;
    }
    form { display: flex; gap: 6px; margin-top: 8px; }
    #name { width: 110px; }
    #msg { flex: 1; }
    .runtime-label {
      margin: 16px 0 0;
      text-align: center;
      font-size: 0.8rem;
      color: #777;
    }
  </style>
</head>
<body>
  <div id="log"></div>
  <form id="f">
    <input id="name" value="web" placeholder="name">
    <input id="msg" placeholder="Say something..." autocomplete="off" autofocus>
    <button>Send</button>
  </form>
  <p class="runtime-label">]] .. runtime_label.text .. [[</p>
  <script>
    const log = document.getElementById("log");
    const es = new EventSource("/events");
    es.onmessage = (e) => {
      log.textContent += e.data + "\n";
      log.scrollTop = log.scrollHeight;
    };
    document.getElementById("f").onsubmit = (e) => {
      e.preventDefault();
      const msg = document.getElementById("msg");
      if (!msg.value.trim()) return;
      const body = document.getElementById("name").value + ": " + msg.value;
      fetch("/send", { method: "POST", body });
      msg.value = "";
    };
  </script>
</body>
</html>]]

http.createServer(function(req, res)
    if req.method == "GET" and req.url == "/" then
        res:writeHead(200, { ["Content-Type"] = "text/html; charset=utf-8" })
        res:finish(HTML)
    elseif req.method == "GET" and req.url == "/events" then
        res:writeHead(200, {
            ["Content-Type"] = "text/event-stream",
            ["Cache-Control"] = "no-cache",
            ["Connection"] = "keep-alive",
        })
        res:write(": connected\n\n")
        sse_clients[res] = true
        req.socket:on("close", function()
            sse_clients[res] = nil
        end)
    elseif req.method == "POST" and req.url == "/send" then
        local chunks = {}
        req:on("data", function(c)
            table.insert(chunks, c)
        end)
        req:on("end", function()
            local text = table.concat(chunks):gsub("[\r\n]+", " ")
            if text ~= "" then
                broadcast("[web] " .. text .. "\n")
            end
            res:writeHead(204)
            res:finish()
        end)
    else
        res:writeHead(404)
        res:finish("Not found\n")
    end
end):listen(HTTP_PORT, "127.0.0.1", function()
    print("Web chat: http://127.0.0.1:" .. HTTP_PORT)
end)

local function list_users()
    local names = {}
    for _, name in pairs(clients) do
        table.insert(names, name)
    end
    table.sort(names)
    return "Online (TCP): " .. table.concat(names, ", ") .. "\n"
end

net.createServer(function(client)
    local name = "guest-" .. next_id
    next_id = next_id + 1
    clients[client] = name

    client:write("Welcome " .. name .. "! Commands: /nick <name>, /who\n")
    broadcast("* " .. name .. " joined\n", client)

    client:on("data", function(chunk)
        local line = chunk:gsub("[\r\n]+$", "")
        if line == "" then
            return
        end

        local new_name = line:match("^/nick%s+(%S+)$")
        if new_name then
            broadcast("* " .. name .. " is now " .. new_name .. "\n", client)
            name = new_name
            clients[client] = name
            client:write("Renamed to " .. name .. "\n")
        elseif line == "/who" then
            client:write(list_users())
        else
            broadcast("[" .. name .. "] " .. line .. "\n", client)
        end
    end)

    local function leave()
        if clients[client] then
            clients[client] = nil
            broadcast("* " .. name .. " left\n", client)
        end
    end

    client:on("end", leave)
    client:on("error", leave)
end):listen(TCP_PORT, "127.0.0.1", function()
    print("TCP chat: nc 127.0.0.1 " .. TCP_PORT)
end)
