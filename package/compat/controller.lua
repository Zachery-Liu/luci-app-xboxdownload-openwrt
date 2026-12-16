module("luci.controller.xboxdownload_openwrt", package.seeall)

local http = require "luci.http"
local dispatcher = require "luci.dispatcher"
local fs = require "nixio.fs"
local json = require "luci.jsonc"
local app = "xboxdownload_openwrt"
local base = "admin/services/" .. app

function index()
	-- The old dispatcher caches index() as bytecode, without its upvalues.
	local fs = require "nixio.fs"
	local app = "xboxdownload_openwrt"
	-- Match needs_lua_compat() in install.sh, including empty placeholder files.
	local function available(name)
		local file = fs.stat("/www/luci-static/resources/" .. name .. ".js")
		return file and file.size > 0
	end
	if available("luci") and available("form") and available("rpc") and available("ui") then return end
	if not fs.access("/usr/libexec/rpcd/" .. app) then return end
	local node = entry({"admin", "services", app}, call("page"), "Xbox 下载助手", 85)
	node.dependent = false
	node.leaf = true
end

local function read_json(path)
	return json.parse(fs.readfile(path) or "") or {}
end

-- Restrict the legacy bridge to the plugin's installed ACL, including the two
-- read-only dependencies. Never pass the client's session or a command to ubus.
local function allowed(acl, object, method)
	for _, group in ipairs({"read", "write"}) do
		local objects = (acl[group] or {}).ubus or {}
		for _, name in ipairs(objects[object] or {}) do
			if name == method then return true end
		end
	end
	return false
end

local function invoke(acl, args)
	local object, method, data = args[2], args[3], args[4]
	if type(data) ~= "table" or data.ubus_rpc_session ~= nil then return { 2 } end
	-- form.js asks for global UI defaults even for JSONMap. Supply defaults
	-- locally, without exposing a general-purpose UCI or filesystem endpoint.
	if object == "uci" and method == "get" and data.config == "luci" then
		return { 0, { values = {} } }
	end
	if not allowed(acl, object, method) then return { 3 } end
	local reply, status = require("luci.util").ubus(object, method, data)
	if not reply and object == "luci-rpc" and method == "getHostHints" then
		reply = require("luci.sys").net.host_hints()
		for _, host in pairs(reply) do
			if host.ipv4 then host.ipaddrs = { host.ipv4 } end
			if host.ipv6 then host.ip6addrs = { host.ipv6 } end
		end
	end
	if reply then return { 0, reply } end
	return { tonumber(status) or 4 }
end

local function rpc(token)
	if http.getenv("REQUEST_METHOD") ~= "POST" then return http.status(405, "Method Not Allowed") end
	local body = http.content()
	local request = body and json.parse(body)
	if type(request) ~= "table" then return http.status(400, "Bad Request") end
	-- LuCI probes its JSON-RPC endpoint before loading the view.
	if request.method == "list" and request.id == "init" then
		http.prepare_content("application/json")
		http.write('{"jsonrpc":"2.0","id":"init","result":{}}')
		return
	end
	local batch = request[1] ~= nil
	local calls = batch and request or { request }
	if #calls > 32 then return http.status(400, "Bad Request") end
	for _, call in ipairs(calls) do
		if type(call) ~= "table" or call.jsonrpc ~= "2.0" or call.method ~= "call"
			or type(call.params) ~= "table" or call.params[1] ~= token then
			return http.status(403, "Forbidden")
		end
	end
	local key = "luci-app-" .. app
	local acl = read_json("/usr/share/rpcd/acl.d/" .. key .. ".json")[key] or {}
	local replies = {}
	for i, call in ipairs(calls) do
		replies[i] = { jsonrpc = "2.0", id = call.id, result = invoke(acl, call.params) }
	end
	http.prepare_content("application/json")
	http.write(json.stringify(batch and replies or replies[1]))
end

function page(tab)
	local ctx = dispatcher.context
	if ctx.authuser ~= "root" or not ctx.authtoken or ctx.authtoken == "" then
		return http.status(403, "Forbidden")
	end
	http.header("Cache-Control", "no-store")
	http.header("X-Frame-Options", "SAMEORIGIN")
	if tab == "rpc" then return rpc(ctx.authtoken) end
	local template = require "luci.template"
	if not tab then
		template.render(app .. "/shell")
		return
	end

	-- The main package fingerprints its JS on every build. Read its actual
	-- view name and tab titles so the two packages can be updated independently.
	local menu = read_json("/usr/share/luci/menu.d/luci-app-" .. app .. ".json")
	local tabs = {}
	for key, item in pairs(menu) do
		local name = key:match("^" .. base .. "/([%w_]+)$")
		if name and item.action.type == "view" then
			tabs[#tabs+1] = { name = name, order = item.order, title = item.title }
		end
	end
	table.sort(tabs, function(a,b) return a.order < b.order end)
	local item = menu[base .. "/" .. tab]
	local view = item and item.action.path
	if not view or not view:match("^xboxdownload_openwrt_[a-f0-9]+$") then
		return http.status(404, "Not Found")
	end
	template.render(app .. "/frame", { tabs = tabs, viewname = view, tab = tab })
end
