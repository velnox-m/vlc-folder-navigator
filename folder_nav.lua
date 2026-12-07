local CHECK_INTERVAL_US = 500000
local RETRY_DELAY_US = 5000000
local MAX_RETRIES = 3
local MAX_DEPTH = 4
local MAX_ENTRIES = 10000
local MAX_FILES = 2000
local WORK_PER_TICK = 64

local cfg = type(config) == "table" and config or {}

local function as_bool(value, default)
    if value == nil then return default end
    if type(value) == "string" then
        local v = value:lower()
        return not (v == "false" or v == "0" or v == "no" or v == "off" or v == "")
    end
    if type(value) == "number" then return value ~= 0 end
    return value and true or false
end

local function bounded_number(value, default, minimum, maximum)
    local n = tonumber(value)
    if not n or n ~= n then n = default end
    n = math.floor(n)
    if n < minimum then n = minimum end
    if n > maximum then n = maximum end
    return n
end

local DEPTH = bounded_number(cfg.depth, 0, 0, MAX_DEPTH)
local AUTO_LOOP = as_bool(cfg.loop, false)
local PRESERVE_CUSTOM = as_bool(cfg.preserve_custom, true)
local DEBUG = as_bool(cfg.debug, false)
local ENTRY_LIMIT = bounded_number(cfg.max_entries, MAX_ENTRIES, 100, MAX_ENTRIES)
local FILE_LIMIT = bounded_number(cfg.max_files, MAX_FILES, 1, MAX_FILES)
local WORK_BUDGET = bounded_number(cfg.work_per_tick, WORK_PER_TICK, 8, 512)

local STAT_KEYS = {
    mtime = "modification_time",
    ctime = "creation_time",
    size = "size"
}

local SORT_FIELD, SORT_DESC = "name", false
do
    local spec = tostring(cfg.sort or "name"):lower()
    local field = spec:gsub("_desc$", ""):gsub("_asc$", "")
    if field == "name" or STAT_KEYS[field] then
        SORT_FIELD, SORT_DESC = field, spec:match("_desc$") ~= nil
    end
end

local NEED_STAT = SORT_FIELD ~= "name"

local MEDIA_EXTENSIONS = {
    "mkv", "mp4", "avi", "webm", "mov", "m4v", "flv", "wmv", "mpg", "mpeg",
    "ts", "m2ts", "mts", "ogm", "ogv", "vob", "divx", "asf", "rmvb", "3gp",
    "3g2", "f4v", "mxf", "mp3", "flac", "wav", "ogg", "m4a", "opus", "wma",
    "aac", "alac", "ape", "aiff", "aif", "mka", "wv", "dsf", "dff", "mpc",
    "amr", "ac3", "mid", "midi", "caf", "m4b"
}

local media_exts = {}
for _, ext in ipairs(MEDIA_EXTENSIONS) do media_exts[ext] = true end

local PLAYLIST_EXTENSIONS = {
    m3u = true, m3u8 = true, xspf = true, pls = true,
    asx = true, cue = true, b4s = true, wpl = true, vlc = true
}

local IS_WINDOWS = (package and package.config and package.config:sub(1, 1) == "\\")
    or vlc.win ~= nil

local state = {
    managed_ids = {},
    handled_id = nil,
    job = nil,
    handled_uri = nil,
    retry_id = nil,
    retry_uri = nil,
    retry_count = 0,
    retry_after = 0,
    last_error = nil
}

local function log(message)
    if DEBUG and vlc.msg and vlc.msg.warn then
        pcall(vlc.msg.warn, "[folder_nav] " .. tostring(message))
    end
end

local function report_error(message)
    local value = tostring(message)
    if value ~= state.last_error then
        state.last_error = value
        if vlc.msg and vlc.msg.err then
            pcall(vlc.msg.err, "[folder_nav] " .. value)
        end
    end
end

local function to_slash(path)
    if IS_WINDOWS then return (path:gsub("\\", "/")) end
    return path
end

local function normalize(path)
    local p = to_slash(tostring(path))
    if IS_WINDOWS then p = p:lower() end
    return p
end

local function basename(path)
    if IS_WINDOWS then return path:match("([^/\\]+)$") end
    return path:match("([^/]+)$")
end

local function extension(name)
    local ext = tostring(name):match("%.([^%.]+)$")
    return ext and ext:lower() or nil
end

local function is_media_file(name)
    local ext = extension(name)
    return ext ~= nil and media_exts[ext] == true
end

local function is_playlist_file(path)
    local ext = extension(basename(path) or path)
    return ext ~= nil and PLAYLIST_EXTENSIONS[ext] == true
end

local function natural_key(name)
    return (name:lower():gsub("%d+", function(digits)
        local n = digits:gsub("^0+", "")
        if n == "" then n = "0" end
        return string.format("%03d", #n) .. n
    end))
end

local function by_name(a, b)
    if a.key ~= b.key then return a.key < b.key end
    if a.lname ~= b.lname then return a.lname < b.lname end
    return a.name < b.name
end

local function build_comparator()
    if SORT_FIELD == "name" then
        if SORT_DESC then return function(a, b) return by_name(b, a) end end
        return by_name
    end
    return function(a, b)
        local av, bv = a[SORT_FIELD], b[SORT_FIELD]
        if av ~= bv then
            if av == nil then return false end
            if bv == nil then return true end
            if SORT_DESC then return av > bv end
            return av < bv
        end
        return by_name(a, b)
    end
end

local compare_items = build_comparator()

local function percent_decode(value)
    return (value:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local function percent_encode(value)
    return (value:gsub("[^%w%-%._~/:]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function path_to_uri(path)
    local p = to_slash(path)
    local host = ""
    if IS_WINDOWS and p:sub(1, 2) == "//" then
        host, p = p:match("^//([^/]*)(.*)$")
        if not host or host == "" or p == "" then return nil end
    elseif p:sub(1, 1) ~= "/" then
        p = "/" .. p
    end
    return "file://" .. host .. percent_encode(p)
end

local function uri_to_path(uri)
    if type(uri) ~= "string" then return nil end
    local rest = uri:match("^[fF][iI][lL][eE]://(.*)$")
    if not rest then return nil end
    rest = rest:gsub("[?#].*$", "")
    local host, path = rest:match("^([^/]*)(/.*)$")
    if not host then return nil end
    path = percent_decode(path)
    local remote = host ~= "" and host:lower() ~= "localhost"
    if IS_WINDOWS then
        if remote then return "\\\\" .. host .. (path:gsub("/", "\\")) end
        path = path:gsub("^/(%a:)", "%1")
        return (path:gsub("/", "\\"))
    end
    if remote then return nil end
    return path
end

local function split_dir(path)
    local dir = to_slash(tostring(path)):match("^(.*)/[^/]*$")
    if dir == nil then return nil end
    if IS_WINDOWS then
        dir = dir:gsub("/", "\\")
        if dir:match("^%a:$") then dir = dir .. "\\" end
    elseif dir == "" then
        dir = "/"
    end
    return dir
end

local function join_path(dir, name)
    local last = dir:sub(-1)
    if last == "\\" or last == "/" then return dir .. name end
    return dir .. (IS_WINDOWS and "\\" or "/") .. name
end

local function current_uri()
    local item_fn = (vlc.player and vlc.player.item) or (vlc.input and vlc.input.item)
    if type(item_fn) ~= "function" then return nil end
    local ok, uri = pcall(function()
        local item = item_fn()
        return item and item:uri() or nil
    end)
    return ok and uri or nil
end

local function stat_path(path)
    local stat_fn = (vlc.io and vlc.io.stat) or (vlc.net and vlc.net.stat)
    if type(stat_fn) ~= "function" then return nil end
    local ok, result = pcall(stat_fn, path)
    if ok and type(result) == "table" then return result end
    return nil
end

local function list_entries(dir)
    local readers = {}
    if vlc.io and type(vlc.io.readdir) == "function" then
        readers[#readers + 1] = vlc.io.readdir
    end
    if vlc.net and type(vlc.net.opendir) == "function" then
        readers[#readers + 1] = vlc.net.opendir
    end
    local last_error
    for _, reader in ipairs(readers) do
        local ok, entries = pcall(reader, dir)
        if ok and type(entries) == "table" then return entries end
        if not ok then last_error = entries end
    end
    return nil, "cannot read directory '" .. tostring(dir) .. "'"
        .. (last_error and (": " .. tostring(last_error)) or "")
end

local function entry_info(path, name, probe_dirs)
    if not probe_dirs and not NEED_STAT then
        return is_media_file(name) and "file" or nil
    end
    local stat = stat_path(path)
    local kind = stat and tostring(stat.type or ""):lower() or ""
    if kind == "dir" or kind == "directory" then return "directory", stat end
    if kind == "file" or kind == "regular" then return "file", stat end
    if is_media_file(name) then return "file", stat end
    if probe_dirs and list_entries(path) then return "directory", stat end
    return nil, stat
end

local function make_item(dir, name, stat)
    local item = {
        name = name,
        lname = name:lower(),
        key = natural_key(name),
        path = join_path(dir, name)
    }
    if NEED_STAT then
        stat = stat or stat_path(item.path)
        item[SORT_FIELD] = stat and tonumber(stat[STAT_KEYS[SORT_FIELD]]) or nil
    end
    return item
end

local function current_playlist_id()
    if not (vlc.playlist and type(vlc.playlist.current) == "function") then return nil end
    local ok, id = pcall(vlc.playlist.current)
    if ok and type(id) == "number" and id >= 0 then return id end
    return nil
end

local function playlist_leaves()
    local ids, root_id = {}, nil
    if not vlc.playlist then return ids, root_id end

    local function visit(node)
        if type(node) ~= "table" then return end
        if type(node.children) == "table" then
            for _, child in ipairs(node.children) do visit(child) end
        elseif node.id ~= nil then
            ids[#ids + 1] = node.id
        end
    end

    if type(vlc.playlist.get) == "function" then
        local ok, tree = pcall(vlc.playlist.get, "playlist")
        if ok and type(tree) == "table" then
            root_id = tree.id
            visit(tree)
            return ids, root_id
        end
    end

    if type(vlc.playlist.list) == "function" then
        local ok, list = pcall(vlc.playlist.list)
        if ok and type(list) == "table" then
            for _, item in ipairs(list) do
                if type(item) == "table" and item.id ~= nil then
                    ids[#ids + 1] = item.id
                end
            end
        end
    end
    return ids, root_id
end

local function id_set(ids)
    local result = {}
    for _, id in ipairs(ids) do result[id] = true end
    return result
end

local function safe_playlist_call(name, ...)
    local fn = vlc.playlist and vlc.playlist[name]
    if type(fn) ~= "function" then
        return false, "playlist API unavailable: " .. name
    end
    local ok, result = pcall(fn, ...)
    if not ok then return false, tostring(result) end
    if type(result) == "number" and result < 0 then
        return false, name .. " returned error " .. tostring(result)
    end
    return true, result
end

local function mark_managed(ids)
    for _, id in ipairs(ids) do state.managed_ids[id] = true end
end

local function delete_ids(ids)
    local failures = {}
    for _, id in ipairs(ids) do
        local ok, err = safe_playlist_call("delete", id)
        if not ok then failures[#failures + 1] = tostring(id) .. ": " .. tostring(err) end
    end
    return #failures == 0, table.concat(failures, "; ")
end

local function discard_ids(ids)
    local cleaned, err = delete_ids(ids)
    if not cleaned then mark_managed(ids) end
    return cleaned, err
end

local function move_to_top(ids, count, root_id)
    if count == 0 then return true end
    if count > #ids or root_id == nil then return false, "playlist tree cannot be reordered" end
    for i = #ids, #ids - count + 1, -1 do
        local ok, err = safe_playlist_call("move", ids[i], root_id)
        if not ok then return false, tostring(err) end
    end
    return true
end

local function scan_entries(dir, want_dirs, counters)
    local entries, err = list_entries(dir)
    if not entries then return nil, err end

    local files, dirs = {}, {}
    for _, name in pairs(entries) do
        if type(name) == "string" and name ~= "." and name ~= ".." then
            counters.entries = counters.entries + 1
            if counters.entries > ENTRY_LIMIT then
                error("directory scan exceeded max_entries", 0)
            end

            local kind, stat = entry_info(join_path(dir, name), name, want_dirs)
            if kind == "file" and is_media_file(name) then
                counters.files = counters.files + 1
                if counters.files > FILE_LIMIT then
                    error("directory scan exceeded max_files", 0)
                end
                files[#files + 1] = make_item(dir, name, stat)
            elseif kind == "directory" and want_dirs then
                dirs[#dirs + 1] = make_item(dir, name, stat)
            end

            counters.work = counters.work + 1
            if counters.work >= WORK_BUDGET then
                counters.work = 0
                coroutine.yield()
            end
        end
    end

    table.sort(files, compare_items)
    table.sort(dirs, compare_items)
    return files, dirs
end

local function collect_tree(dir, depth, output, counters)
    local files, dirs = scan_entries(dir, depth > 0, counters)
    if not files then return end
    for _, item in ipairs(files) do output[#output + 1] = item end
    for _, subdir in ipairs(dirs) do
        collect_tree(subdir.path, depth - 1, output, counters)
    end
end

local function find_index(files, path)
    local wanted = normalize(path)
    for i, item in ipairs(files) do
        if normalize(item.path) == wanted then return i end
    end
    local name = basename(path)
    if name then
        local lname = name:lower()
        for i, item in ipairs(files) do
            if item.lname == lname then return i end
        end
    end
    return nil
end

local function build_queue(path)
    local dir = split_dir(path)
    if not dir then error("cannot determine the containing directory", 0) end

    local counters = { entries = 0, files = 0, work = 0 }
    local files, dirs = scan_entries(dir, DEPTH > 0, counters)
    if not files then error(dirs, 0) end

    local index = find_index(files, path)
    if not index then
        local name = basename(path)
        if not name then error("cannot determine the current file name", 0) end
        files[#files + 1] = make_item(dir, name)
        table.sort(files, compare_items)
        index = find_index(files, path)
        if not index then error("current file could not be matched in its directory", 0) end
    end

    local following, preceding = {}, {}
    for i = index + 1, #files do following[#following + 1] = files[i] end
    for i = 1, index - 1 do preceding[#preceding + 1] = files[i] end

    if DEPTH > 0 then
        for _, subdir in ipairs(dirs) do
            collect_tree(subdir.path, DEPTH - 1, following, counters)
        end
    end
    return following, preceding
end

local function custom_playlist_present(ids, current_id)
    if not PRESERVE_CUSTOM then return false end
    for _, id in ipairs(ids) do
        if id ~= current_id and not state.managed_ids[id] then return true end
    end
    return false
end

local function apply_queue(current_id, following, preceding)
    local entries = {}
    for _, group in ipairs({ following, preceding }) do
        for _, item in ipairs(group) do
            local uri = path_to_uri(item.path)
            if not uri then return false, "could not convert path to a file URI: " .. item.path end
            entries[#entries + 1] = { path = uri, name = item.name }
        end
    end

    local before_ids = playlist_leaves()
    local before_set = id_set(before_ids)

    if #entries > 0 then
        local ok, err = safe_playlist_call("enqueue", entries)
        if not ok then
            local partial = {}
            for _, id in ipairs((playlist_leaves())) do
                if not before_set[id] then partial[#partial + 1] = id end
            end
            local cleaned, cleanup_error = discard_ids(partial)
            local message = "could not enqueue folder items: " .. tostring(err)
            if not cleaned then
                message = message .. "; partial enqueue cleanup failed: " .. cleanup_error
            end
            return false, message
        end
    end

    local after_ids, root_id = playlist_leaves()
    local fresh = {}
    for _, id in ipairs(after_ids) do
        if not before_set[id] then fresh[#fresh + 1] = id end
    end

    if #fresh ~= #entries then
        local cleaned, cleanup_error = discard_ids(fresh)
        local message = string.format(
            "playlist verification failed: expected %d new entries, found %d", #entries, #fresh)
        if not cleaned then message = message .. "; cleanup failed: " .. cleanup_error end
        return false, message
    end

    local ordered, order_error = move_to_top(fresh, #preceding, root_id)
    if not ordered then
        local cleaned, cleanup_error = discard_ids(fresh)
        local message = "could not arrange the folder queue: " .. tostring(order_error)
        if not cleaned then message = message .. "; cleanup failed: " .. cleanup_error end
        return false, message
    end

    local stale = {}
    for _, id in ipairs(before_ids) do
        if id ~= current_id then stale[#stale + 1] = id end
    end

    local deleted, delete_error = delete_ids(stale)
    if not deleted then
        local retained = { current_id }
        for _, id in ipairs(fresh) do retained[#retained + 1] = id end
        state.managed_ids = id_set(retained)
        return false, "folder queue was added, but old playlist entries could not all be removed: "
            .. delete_error
    end

    state.managed_ids = id_set((playlist_leaves()))
    return true
end

local function begin_job(path, id, uri)
    state.job = {
        id = id,
        uri = uri,
        worker = coroutine.create(function()
            return build_queue(path)
        end)
    }
end

local function mark_handled(id, uri)
    state.handled_id, state.handled_uri = id, uri
end

local function fail_job(id, uri, message)
    state.job = nil
    if state.retry_id == id and state.retry_uri == uri then
        state.retry_count = state.retry_count + 1
    else
        state.retry_id, state.retry_uri, state.retry_count = id, uri, 1
    end

    message = tostring(message)
    if state.retry_count >= MAX_RETRIES then
        mark_handled(id, uri)
        message = message .. " (giving up on this file)"
    else
        state.retry_after = vlc.misc.mdate() + RETRY_DELAY_US
    end
    report_error(message)
end

local function process_job(current_id)
    local job = state.job
    if not job then return end
    if current_id ~= job.id or current_uri() ~= job.uri then
        state.job = nil
        return
    end

    local ok, following, preceding = coroutine.resume(job.worker)
    if not ok then
        fail_job(job.id, job.uri, following)
        return
    end
    if coroutine.status(job.worker) ~= "dead" then return end

    state.job = nil

    if custom_playlist_present(playlist_leaves(), job.id) then
        mark_handled(job.id, job.uri)
        log("existing user playlist preserved")
        return
    end

    local applied, err = apply_queue(job.id, following, preceding)
    if not applied then
        fail_job(job.id, job.uri, err)
        return
    end

    mark_handled(job.id, job.uri)
    state.retry_id, state.retry_uri, state.retry_count, state.retry_after = nil, nil, 0, 0
    state.last_error = nil

    if AUTO_LOOP then
        local loop_ok, loop_error = safe_playlist_call("loop", "on")
        if not loop_ok then report_error("could not enable looping: " .. tostring(loop_error)) end
    end
    log(string.format("queued %d following and %d preceding item(s)", #following, #preceding))
end

local function poll()
    local uri = current_uri()
    if not uri then
        state.job = nil
        return
    end

    local id = current_playlist_id()
    if not id then return end

    if state.job then
        process_job(id)
        return
    end

    if state.managed_ids[id] then return end
    if state.handled_id == id and state.handled_uri == uri then return end
    if state.retry_id == id and state.retry_uri == uri
        and vlc.misc.mdate() < state.retry_after then
        return
    end

    local path = uri_to_path(uri)
    if not path or is_playlist_file(path) then
        mark_handled(id, uri)
        return
    end

    if custom_playlist_present(playlist_leaves(), id) then
        mark_handled(id, uri)
        log("existing user playlist preserved")
        return
    end

    begin_job(path, id, uri)
    process_job(id)
end

if not (vlc.misc and type(vlc.misc.mwait) == "function" and type(vlc.misc.mdate) == "function") then
    report_error("required VLC timing APIs are unavailable")
    return
end

while true do
    local ok, err = pcall(poll)
    if not ok then report_error(err) end
    vlc.misc.mwait(vlc.misc.mdate() + CHECK_INTERVAL_US)
end
