-- 万象拼音 · 手动自由排序
-- 核心规则：向前移动 = "Control+j"，向后移动 = "Control+k"，重置 = "Control+l"，置顶 = "Control+p"
--
-- 1) raw key = 输入编码 + 候选词，同一候选始终使用同一个同步键
-- 2) c 高位保存候选自己的逻辑版本，低位保存最终位置
-- 3) d 固定写 0；t 交给 librime，不参与业务排序
-- 4) 只保存主动操作的候选；普通候选被动让位时不创建记录
-- 5) 已经手动排序过的候选若再次被挤动，只更新它自己的最终位置
-- 6) c<0 为重置墓碑；墓碑版本高于旧状态，可通过原生 UserDb 同步传播

local wanxiang = require("wanxiang/wanxiang")
local userdb   = require("wanxiang/userdb")
local byte     = string.byte

------------------------------------------------------------
-- 一、常量与键位
------------------------------------------------------------
local DEFAULT_SEQ_KEY = {
    up = "Control+j",
    down = "Control+k",
    reset = "Control+l",
    pin = "Control+p",
}

-- 只限制主动后移的位置与提前查找的工作量，不限制普通候选流。
local MAX_DOWN_POSITION = 50
local MAX_LOOKAHEAD = 1000
local DB_POSITION_LIMIT = 500
local POSITION_BASE = 512
local TOMBSTONE_SLOT = 511
local C_MAX = 2147483000
local MAX_VERSION = math.floor((C_MAX - TOMBSTONE_SLOT) / POSITION_BASE)

local RECORD_SEPARATOR = " \t"


-- 包裹功能共享的快照通道（保持现有接口）
_G.WanxiangSharedState = _G.WanxiangSharedState or {
    sorter_active = false,
    last_input = "",
    page_cache = {},
}

-- 包裹快照使用独立候选，排序流仍保留原生候选。
local function clone_candidate(c)
    local nc = Candidate(c.type, c.start, c._end, c.text, c.comment or "")
    nc.preedit = c.preedit
    nc.quality = c.quality
    return nc
end

local function clear_array(t)
    for i = #t, 1, -1 do t[i] = nil end
end

-- 包裹功能只需要最终前两页的独立快照；普通候选始终输出原对象。
local function make_emitter(has_symbol, cache_limit, page_cache)
    if has_symbol then return yield end
    local cached = {}
    return function(candidate)
        if #page_cache < cache_limit then
            local text = candidate.text
            if not cached[text] then
                cached[text] = true
                page_cache[#page_cache + 1] = clone_candidate(candidate)
            end
        end
        yield(candidate)
    end
end

------------------------------------------------------------
-- 二、UserDb 记录格式
------------------------------------------------------------
local function to_integer(value, minimum, maximum)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        value = 0
    end

    value = value < 0 and math.ceil(value) or math.floor(value)
    if minimum and value < minimum then value = minimum end
    if maximum and value > maximum then value = maximum end
    return value
end

local function parse_record_tail(tail)
    if type(tail) ~= "string" then return 0, 0, false end

    local commits, dee, tick = tail:match(
        "^c=([^%s\t]+) d=([^%s\t]+) t=([^%s\t]+)$"
    )
    commits, dee, tick = tonumber(commits), tonumber(dee), tonumber(tick)

    if not commits or commits ~= math.floor(commits)
        or not dee or dee ~= dee
        or not tick or tick < 0 or tick ~= math.floor(tick)
    then
        return 0, 0, false
    end

    return to_integer(commits, -C_MAX, C_MAX), to_integer(tick, 0), true
end

local function make_record_tail(commits, tick)
    commits = to_integer(commits, -C_MAX, C_MAX)
    tick = to_integer(tick, 0)

    -- UserDb 标准尾巴：c、d、t，字段间仅一个空格。
    return string.format("c=%d d=0 t=%d", commits, tick)
end

local function make_raw_key(input, item)
    if not input or input == "" or not item or item == "" then return nil end
    return input .. RECORD_SEPARATOR .. item
end

local function decode_state(commits)
    commits = tonumber(commits) or 0
    if commits == 0 then return 0, nil, false end

    local magnitude = math.abs(commits)
    local version = math.floor(magnitude / POSITION_BASE)
    local slot = magnitude % POSITION_BASE

    if commits < 0 then return version, nil, false end
    if slot < 1 or slot > DB_POSITION_LIMIT then return version, nil, false end

    local position = DB_POSITION_LIMIT + 1 - slot
    return version, position, true
end

local function next_version(commits)
    local magnitude = math.abs(tonumber(commits) or 0)
    local version = math.floor(magnitude / POSITION_BASE)

    if version >= MAX_VERSION then return MAX_VERSION end
    return version + 1
end

local function encode_active(version, position)
    version = math.max(1, math.min(MAX_VERSION, tonumber(version) or 1))
    position = math.max(1, math.min(DB_POSITION_LIMIT, tonumber(position) or 1))

    local slot = DB_POSITION_LIMIT + 1 - position
    return version * POSITION_BASE + slot
end

local function encode_tombstone(version)
    version = math.max(1, math.min(MAX_VERSION, tonumber(version) or 1))
    return -(version * POSITION_BASE + TOMBSTONE_SLOT)
end

------------------------------------------------------------
-- 三、DB 与记录缓存
------------------------------------------------------------
local RECORD_CACHE_LIMIT = 128
-- 仅共享排序缓存状态；弱引用不会阻止组件退出后的状态与数据库包装器回收。
local SEQUENCE_STATES = setmetatable({}, { __mode = "v" })

local function resolve_db_name(config)
    local db_name = config and config:get_string("super_sequence/db_name") or nil
    if not db_name or db_name == "" then return "lua/sequence" end

    db_name = db_name:gsub("\\", "/"):gsub("^/+", "")
    while db_name:match("%.%./") do db_name = db_name:gsub("%.%./", "") end
    db_name = db_name:gsub("%./", "")
    return db_name ~= "" and db_name or "lua/sequence"
end

-- Processor / Filter 按 db_name 共享同一排序缓存状态。数据库包装器本身不再手工计数或关闭。
local function get_sequence_state(env, config)
    if env.sequence_state then return env.sequence_state end

    config = config or env.engine.schema.config
    local db_name = env.sequence_db_name or resolve_db_name(config)
    local state = SEQUENCE_STATES[db_name]

    if not state then
        local db = userdb.LevelDb(db_name)
        if not db or (not db:loaded() and not db:open()) then return nil end

        state = {
            db = db, cache = {},
            cache_size = 0, cache_clock = 0,
        }
        SEQUENCE_STATES[db_name] = state
    end

    env.sequence_db_name = db_name
    env.sequence_state = state
    return state
end

local function release_sequence_state(env)
    if not env then return end
    env.sequence_state = nil
    env.sequence_db_name = nil
    collectgarbage()
end

local function invalidate_input_cache(state, input)
    if not state then return end

    if input then
        if state.cache[input] then
            state.cache[input] = nil
            state.cache_size = math.max(0, state.cache_size - 1)
        end
    else
        state.cache = {}
        state.cache_size = 0
        state.cache_clock = 0
    end
end

local function touch_cached_entry(state, cached)
    state.cache_clock = state.cache_clock + 1
    cached.last_used = state.cache_clock
end

local function trim_record_cache(state)
    if state.cache_size <= RECORD_CACHE_LIMIT then return end

    local oldest_input = nil
    local oldest_clock = math.huge

    for input, cached in pairs(state.cache) do
        local last_used = cached.last_used or 0
        if last_used < oldest_clock then
            oldest_input = input
            oldest_clock = last_used
        end
    end

    if oldest_input then
        state.cache[oldest_input] = nil
        state.cache_size = math.max(0, state.cache_size - 1)
    end
end

local function load_input_records(state, input)
    if not state or not input or input == "" then return {}, false end

    local cached = state.cache[input]
    if cached then
        touch_cached_entry(state, cached)
        return cached.records, cached.has_active
    end

    local records = {}
    local active_count = 0
    local prefix = input .. RECORD_SEPARATOR
    local prefix_len = #prefix
    local accessor = state.db:query(prefix)

    if accessor then
        for raw_key, tail in accessor:iter() do
            if raw_key:find(prefix, 1, true) ~= 1 then break end

            local item = raw_key:sub(prefix_len + 1)
            if item and item ~= "" and not item:match("^i=.- p=") then
                local commits, tick = parse_record_tail(tail)
                local version, position, active = decode_state(commits)

                records[item] = {
                    commits = commits,
                    tick = tick,
                    version = version,
                    position = position,
                    active = active,
                }

                if active then active_count = active_count + 1 end
            end
        end
    end

    accessor = nil

    cached = {
        records = records,
        active_count = active_count,
        has_active = active_count > 0,
    }
    touch_cached_entry(state, cached)

    state.cache[input] = cached
    state.cache_size = state.cache_size + 1
    trim_record_cache(state)

    return records, active_count > 0
end

local function update_cached_record(state, input, item, commits, tick)
    local cached = state.cache[input]
    if not cached then return end

    touch_cached_entry(state, cached)
    local old_record = cached.records[item]
    local old_active = old_record and old_record.active or false
    local version, position, active = decode_state(commits)

    cached.records[item] = {
        commits = commits,
        tick = tick,
        version = version,
        position = position,
        active = active,
    }

    if old_active ~= active then
        if active then
            cached.active_count = cached.active_count + 1
        else
            cached.active_count = math.max(0, cached.active_count - 1)
        end
    end

    cached.has_active = cached.active_count > 0
    cached.plan = nil
end

local function write_active_position(state, input, item, position, records)
    local record = records[item]
    local current = record and record.commits or 0
    local tick = record and record.tick or 0
    local version = next_version(current)
    local commits = encode_active(version, position)
    local raw_key = make_raw_key(input, item)

    if not raw_key then return false end

    local tail = make_record_tail(commits, tick)
    if not tail or not state.db:update(raw_key, tail) then return false end

    update_cached_record(state, input, item, commits, tick)
    records[item] = state.cache[input]
        and state.cache[input].records[item]
        or {
            commits = commits,
            tick = tick,
            version = version,
            position = position,
            active = true,
        }

    return true
end

local function write_reset_tombstone(state, input, item, records)
    local record = records[item]
    if not record or not record.active then return true end

    local version = next_version(record.commits)
    local commits = encode_tombstone(version)
    local raw_key = make_raw_key(input, item)
    if not raw_key then return false end

    local tail = make_record_tail(commits, record.tick)
    if not tail or not state.db:update(raw_key, tail) then return false end

    update_cached_record(state, input, item, commits, record.tick)
    records[item] = state.cache[input]
        and state.cache[input].records[item]
        or {
            commits = commits,
            tick = record.tick,
            version = version,
            position = nil,
            active = false,
        }

    return true
end

------------------------------------------------------------
-- 四、手排计划：只排序 DB 中的有效记录，不排序普通候选
------------------------------------------------------------
local function position_less(a, b)
    if a.position ~= b.position then return a.position < b.position end
    if a.version ~= b.version then return a.version > b.version end
    if a.commits ~= b.commits then return a.commits > b.commits end
    return a.text < b.text
end

local function get_plan(state, code, records)
    local cached = state.cache[code]
    if cached and cached.plan then return cached.plan end

    local plan = {}
    for text, record in pairs(records) do
        if record.active then
            plan[#plan + 1] = {
                text = text,
                position = record.position,
                version = record.version,
                commits = record.commits,
            }
        end
    end
    table.sort(plan, position_less)
    if cached then cached.plan = plan end
    return plan
end

------------------------------------------------------------
-- 五、惰性候选流：到目标位置才查找，普通候选按原顺序输出
------------------------------------------------------------
local function yield_sorted(input, plan, emit)
    local iterator, iterator_state, control = input:iter()
    local pending, ready, seen = {}, {}, {}
    local queue, head, tail = {}, 1, 0
    local position, next_fixed, scanned = 1, 1, 0
    local exhausted = false

    for _, item in ipairs(plan) do pending[item.text] = true end

    local function scan_one()
        local cand = iterator(iterator_state, control)
        control = cand
        if not cand then
            exhausted = true
            return
        end
        scanned = scanned + 1
        local text = cand.text
        if seen[text] then return end
        seen[text] = true

        if pending[text] then
            ready[text] = cand
        else
            tail = tail + 1
            queue[tail] = cand
        end
    end

    local function pop_normal()
        local cand = queue[head]
        queue[head] = nil
        head = head + 1
        return cand
    end

    local function output(cand)
        position = position + 1
        emit(cand)
    end

    -- 只有真正读到流末尾，才知道剩余候选总数；此时按原规则
    -- 处理超出末尾的位置及冲突（先向后找空位，再向前找）。
    local function finish_remaining()
        local fixed = {}
        for i = next_fixed, #plan do
            local item = plan[i]
            if ready[item.text] then fixed[#fixed + 1] = item end
        end
        local last = position + tail - head + #fixed
        local slots = {}
        for i, item in ipairs(fixed) do
            fixed[i] = {
                text = item.text,
                position = math.min(last, item.position),
                version = item.version,
                commits = item.commits,
            }
        end
        table.sort(fixed, position_less)
        for _, item in ipairs(fixed) do
            local target = math.max(position, item.position)
            local slot = target
            while slot <= last and slots[slot] do slot = slot + 1 end
            if slot > last then
                slot = target - 1
                while slots[slot] do slot = slot - 1 end
            end
            slots[slot] = ready[item.text]
        end
        for i = position, last do
            emit(slots[i] or pop_normal())
        end
    end

    while next_fixed <= #plan do
        local item = plan[next_fixed]
        if item.position <= position then
            -- 提前候选：只查到目标出现为止；期间仅暂存被越过的候选。
            while not ready[item.text] and scanned < MAX_LOOKAHEAD and not exhausted do
                scan_one()
            end
            if exhausted then return finish_remaining() end

            local cand = ready[item.text]
            ready[item.text], pending[item.text] = nil, nil
            next_fixed = next_fixed + 1
            if cand then output(cand) end
        else
            -- 后移候选：遇到时暂存，其他候选正常释放。
            while head > tail and not exhausted do scan_one() end
            if exhausted then return finish_remaining() end
            output(pop_normal())
        end
    end

    -- 已无待调度的手排记录。清空暂存队列后直接交给原生 uniquifier，
    -- 不再为长尾候选维护 seen、排序条目或位置表。
    pending, ready, seen = nil, nil, nil
    while head <= tail do emit(pop_normal()) end
    for cand in iterator, iterator_state, control do emit(cand) end
end

------------------------------------------------------------
-- 六、Processor：仅手排快捷键更新 DB，Filter 不再承担写入
------------------------------------------------------------
local P = {}

function P.init(env)
    local config = env.engine.schema.config
    env.seq_keys = {
        up = config:get_string("super_sequence/up") or DEFAULT_SEQ_KEY.up,
        down = config:get_string("super_sequence/down") or DEFAULT_SEQ_KEY.down,
        reset = config:get_string("super_sequence/reset") or DEFAULT_SEQ_KEY.reset,
        pin = config:get_string("super_sequence/pin") or DEFAULT_SEQ_KEY.pin,
    }
    get_sequence_state(env, config)
end

function P.fini(env)
    env.seq_keys = nil
    release_sequence_state(env)
end

local function is_single_lowercase_letter(text)
    if type(text) ~= "string" or #text ~= 1 then return false end

    local code = byte(text, 1)
    return code >= 97 and code <= 122
end

-- 按旧版规则，以当前实际显示顺序为准修正已有手排记录。
-- 位置冲突及末尾回填可能使记录位置与显示位置不一致，不能只检查移动区间。
local function position_after_move(position, from, target)
    if position == from then return target end
    if target < from and position >= target and position < from then
        return position + 1
    end
    if target > from and position > from and position <= target then
        return position - 1
    end
    return position
end

local function collect_position_changes(records, menu, text, from, target)
    local changes = {}
    if from == target then return changes end

    local remaining, max_position = 0, 0
    for key, record in pairs(records) do
        if record.active then
            max_position = math.max(max_position, record.position)
            if key ~= text then remaining = remaining + 1 end
        end
    end
    if remaining == 0 then return changes end

    -- 每条有效记录至多使后续冲突项再让出一个位置。
    -- 只在主动排序时检查可能出现手排项的范围，全部找到即停止。
    local limit = math.min(MAX_LOOKAHEAD, max_position + remaining)
    for position = 1, limit do
        local cand = menu:get_candidate_at(position - 1)
        if not cand then break end
        local key = cand.text
        local record = records[key]
        if key ~= text and record and record.active then
            remaining = remaining - 1
            local new_position = position_after_move(position, from, target)
            -- 位置编码上限不变；不能把超出上限的位置强行压成同一个位置。
            if new_position <= DB_POSITION_LIMIT and record.position ~= new_position then
                changes[#changes + 1] = { text = key, position = new_position }
            end
            if remaining == 0 then break end
        end
    end
    return changes
end

-- 置顶与移动都是显式位置；只有 reset 写入重置墓碑。
local function save_move(state, code, records, menu, text, from, target)
    local changes = collect_position_changes(records, menu, text, from, target)
    local selected_record = records[text]

    if not selected_record or not selected_record.active or selected_record.position ~= target then
        if not write_active_position(state, code, text, target, records) then
            return false
        end
    end
    for _, change in ipairs(changes) do
        if not write_active_position(state, code, change.text, change.position, records) then
            log.error("super_sequence: failed to update displaced candidate")
        end
    end
    return true
end

-- 刷新后优先按目标位置定位；重置或位置冲突时有限查找原候选。
local function refresh_and_highlight(context, text, target)
    context:refresh_non_confirmed_composition()
    if not context.highlight or context.composition:empty() then return end
    local seg = context.composition:back()
    local menu = seg and seg.menu
    if not menu then return end

    if target then
        local cand = menu:get_candidate_at(target - 1)
        if cand and cand.text == text then
            context:highlight(target - 1)
            return
        end
    end
    for index = 0, MAX_LOOKAHEAD - 1 do
        local cand = menu:get_candidate_at(index)
        if not cand then return end
        if cand.text == text then
            context:highlight(index)
            return
        end
    end
end

function P.func(key_event, env)
    local noop = wanxiang.RIME_PROCESS_RESULTS.kNoop
    local accepted = wanxiang.RIME_PROCESS_RESULTS.kAccepted
    local repr = key_event:repr()
    local keys = env.seq_keys or DEFAULT_SEQ_KEY
    if repr ~= keys.up and repr ~= keys.down and repr ~= keys.reset and repr ~= keys.pin then
        return noop
    end

    local context = env.engine.context
    local raw = context.input
    if raw == "" or wanxiang.is_function_mode(context) or not context:has_menu() then return noop end
    local code = raw:sub(1, context.caret_pos)
    if code == "" or is_single_lowercase_letter(code) then return accepted end

    local seg = context.composition:back()
    local menu = seg and seg.menu
    local selected = context:get_selected_candidate()
    if not menu or not selected or selected.text == "" then return noop end
    local text = selected.text
    local from = seg.selected_index + 1
    local target

    if repr == keys.up then
        if from <= 1 or from - 1 > DB_POSITION_LIMIT then return accepted end
        target = from - 1
    elseif repr == keys.down then
        if from >= MAX_DOWN_POSITION or not menu:get_candidate_at(from) then return accepted end
        target = from + 1
    elseif repr == keys.pin then
        -- 超过常规提前查找预算的候选不保存无法保证恢复的位置。
        if from > MAX_LOOKAHEAD then return accepted end
        target = 1
    end

    local state = get_sequence_state(env)
    if not state then return accepted end
    -- 交互时重新读取，避免使用同步之前的旧记录。
    invalidate_input_cache(state, code)
    local records = load_input_records(state, code)
    local ok
    if repr == keys.reset then
        if not records[text] or not records[text].active then return accepted end
        ok = write_reset_tombstone(state, code, text, records)
    else
        ok = save_move(state, code, records, menu, text, from, target)
    end
    if ok then
        refresh_and_highlight(context, text, target)
    else
        log.error("super_sequence: failed to save manual position")
    end
    return accepted
end

------------------------------------------------------------
-- 七、Filter
------------------------------------------------------------
local F = {}

function F.init(env)
    local config = env.engine.schema.config
    local symbol = config and (
        config:get_string("paired_symbols/symbol")
        or config:get_string("paired_symbols/trigger")
    ) or "\\"

    env.symbol = string.sub(symbol, 1, 1)
    env.page_size = config and config:get_int("menu/page_size") or 5
    get_sequence_state(env, config)
end

function F.fini(env)
    local shared = _G.WanxiangSharedState
    if shared then
        shared.sorter_active = false
        shared.last_input = ""
        if shared.page_cache then
            clear_array(shared.page_cache)
        end
    end

    env.symbol = nil
    env.page_size = nil
    release_sequence_state(env)
end


function F.func(input, env)
    local shared = _G.WanxiangSharedState
    shared.sorter_active = true

    local context = env.engine.context
    local code = context.input or ""
    local symbol = env.symbol or "\\"
    local has_symbol = code:find(symbol, 1, true) ~= nil
    local page_cache = shared.page_cache
    if not has_symbol then
        shared.last_input = code
        clear_array(page_cache)
    end

    if code == "" then
        for cand in input:iter() do yield(cand) end
        return
    end
    local page_size = env.engine.schema.page_size or env.page_size or 5
    local emit = make_emitter(has_symbol, page_size * 2, page_cache)
    local adjust_code = code:sub(1, context.caret_pos)
    if adjust_code ~= "" and not is_single_lowercase_letter(adjust_code)
        and not wanxiang.is_function_mode(context)
    then
        local state = get_sequence_state(env)
        if state then
            local records, has_active = load_input_records(state, adjust_code)
            if has_active then
                return yield_sorted(input, get_plan(state, adjust_code, records), emit)
            end
        end
    end

    -- 无手排记录、功能模式、单字母编码：不预取、不包装、不排序。
    for cand in input:iter() do emit(cand) end
end

return { P = P, F = F }
