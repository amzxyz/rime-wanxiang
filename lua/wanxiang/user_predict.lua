-- 万象上下文调频与上屏联想。A; 记录连续上文和下一次上屏的词，S; 记录手工联想。
local wanxiang = require("wanxiang/wanxiang")
local userdb = require("wanxiang/userdb")
local result = wanxiang.RIME_PROCESS_RESULTS
local off, reorder, post = "user_predict_off", "user_predict_reorder", "user_predict_post"
local tag = "wanxiang_predict"
local sep = " \t" -- Rime UserDb 的编码与词条分隔符
local backspace, escape = KeyEvent("BackSpace").keycode, KeyEvent("Escape").keycode
local enter, kp_enter = KeyEvent("Return").keycode, KeyEvent("KP_Enter").keycode
local number_prefix = "A;#NUM" .. sep
local max_count, window_size, group_limit = 2147483000, 50, 10
local eligible = {
    phrase = true,
    user_phrase_auto = true,
    user_phrase_manual = true,
}
local unlearned = {full = 0, short = 0}
local default_classifiers = "百千万亿个多只名位口头匹条群批伙张把件台部块根颗粒滴片朵面扇顶栋座所辆艘架盏支枝杆双对副套打串束排阵堆叠摞扎杯瓶盒包份碗锅盆桶袋罐盘次场局回趟顿番遍声项宗桩款步招年月天周岁秒分刻代期届任夜季本册篇首句段卷幅节堂门帖字行米寸尺里斤两吨克升元角毛笔"
local default_symbols = "，。？！～"
local default_particles = "吧呢吗啦嘛呀恩欸哒哈哇啊哦噢咯呗哟呦哎嗯么啥谁哪里儿了的过好行对成"
-- 首次装入处理器时登记一次。名称不以下划线开头，切方案时 Rime 保留编号。
-- 属性只存编号，词、候选、数据库句柄都随 Lua 组件释放。
local session_property = "wanxiang.user_predict.session"
local sessions = setmetatable({}, {__mode = "v"})
-- 只要还有会话使用同名库，就共享句柄和诗句探测结果。
local stores = setmetatable({}, {__mode = "v"})
local character_sets = setmetatable({}, {__mode = "v"})
local serial = 0

local function now()
    return rime_api.get_time_ms and rime_api.get_time_ms() or os.time() * 1000
end

local function character_set(config, path, chars)
    if config:get_item(path) then
        local list = config:get_list(path)
        if list then
            local parts = {}
            for i = 0, list.size - 1 do parts[#parts + 1] = list:get_value_at(i):get_string() end
            chars = table.concat(parts)
        else
            chars = config:get_string(path) or ""
        end
    end
    local lookup = character_sets[chars]
    if lookup then return lookup end
    lookup = {}
    for _, cp in utf8.codes(chars) do lookup[utf8.char(cp)] = true end
    character_sets[chars] = lookup
    return lookup
end

local function popup_rules(config)
    local map = config:get_map("user_predict/always_popup")
    if not map then return end
    local rules = {}
    for _, trigger in ipairs(map:keys()) do
        local list = map:get(trigger):get_list()
        if trigger ~= "" and list then
            local menu, seen = {}, {}
            for i = 0, list.size - 1 do
                local value = list:get_value_at(i)
                local text = value and value:get_string()
                if text and text ~= "" and not seen[text] then
                    menu[#menu + 1] = {text = text}
                    seen[text] = true
                end
            end
            if #menu > 0 then rules[trigger] = {menu = menu, depth = 0} end
        end
    end
    if next(rules) then return rules end
end

local function start_number(s, env)
    s.number = true
    if not s.classifiers then
        s.classifiers = character_set(env.engine.schema.config, "user_predict/custom_classifiers", default_classifiers)
    end
end

-- 官方 librime 先创建处理器，再创建翻译器和过滤器。后两者只在初始化时读取。
local function attach_reader(env)
    env.state = sessions[env.engine.context:get_property(session_property)]
end

local migrate_legacy_values

local function database(s)
    if s.store then return s.store.db end
    local store = stores[s.name]
    if not store then
        local db = userdb.LevelDb(s.name)
        if not db or not (db:loaded() or db:open()) then
            log.error("user_predict: cannot open prediction UserDB")
            return nil
        end
        if not migrate_legacy_values(db) then
            log.error("user_predict: cannot prepare five-field prediction UserDB")
            return nil
        end
        store = {db = db, users = 0, revision = 0}
        stores[s.name] = store
    end
    store.users = store.users + 1
    s.store = store
    return store.db
end

local function clear_panel(s)
    s.panel, s.request, s.fixed_panel, s.depth = nil, nil, false, 0
end

local function end_context(s)
    s.prev, s.prev_length, s.prefix, s.shorter = nil, nil, nil, nil
    s.number, s.verse_prefix = false, nil
end

local function reset(s)
    end_context(s)
    s.time, s.undo = nil, nil
    s.snapshot, s.backspacing, s.reverted = nil, false, nil
    s.refresh, s.reads = false, nil
    clear_panel(s)
end

local function has_panel(ctx)
    local seg = ctx.composition:back()
    return seg and seg:has_tag(tag)
end

-- EVO UserDB 五字段：commits,dynamic,last_tick,position,manual_stamp。
-- 预测库只维护 commits；其余字段必须完整解析、保留，并按 EVO 规范序列化。
local max_int, max_uint64 = 2147483647, "18446744073709551615"
local max_manual_stamp = "3w5e11264sgsf"

local function canonical_uint(raw, max_digits, max_value)
    if type(raw) ~= "string" or not raw:match("^%d+$") then return nil end
    local value = raw:gsub("^0+", "")
    if value == "" then value = "0" end
    if #value > max_digits or (#value == max_digits and value > max_value) then return nil end
    return value
end

local function parse_signed_int(raw)
    if type(raw) ~= "string" or not raw:match("^%-?%d+$") then return nil end
    local value = tonumber(raw)
    if not value or value % 1 ~= 0 or value < -2147483648 or value > max_int then return nil end
    return value
end

local function parse_nonnegative_int(raw)
    if type(raw) ~= "string" or not raw:match("^%d+$") then return nil end
    local value = tonumber(raw)
    if not value or value % 1 ~= 0 or value > max_int then return nil end
    return value
end

local function canonical_dynamic(raw)
    if type(raw) ~= "string" or
        not (raw:match("^%-?%d+%.?%d*$") or raw:match("^%-?%d+%.?%d*[eE][+-]?%d+$")) then
        return nil
    end
    local value = tonumber(raw)
    if not value or value ~= value or value == math.huge or value == -math.huge or
        value < 0 or value > 10000 then
        return nil
    end
    -- 与 EVO UserDbState::Pack 的默认精度（6 位有效数字）保持一致。
    return string.format("%.6g", value)
end

local function canonical_manual_stamp(raw)
    if type(raw) ~= "string" or raw == "" or #raw > 13 or
        not raw:match("^[0-9a-z]+$") or (#raw > 1 and raw:sub(1, 1) == "0") then
        return nil
    end
    if #raw == 13 and raw > max_manual_stamp then return nil end
    return raw
end

local function parse_state_fields(commits_raw, dynamic_raw, last_tick_raw, position_raw, manual_stamp_raw)
    local commits = parse_signed_int(commits_raw)
    local dynamic = canonical_dynamic(dynamic_raw)
    local last_tick = canonical_uint(last_tick_raw, 20, max_uint64)
    local position = parse_nonnegative_int(position_raw)
    local manual_stamp = canonical_manual_stamp(manual_stamp_raw)
    if commits == nil or dynamic == nil or last_tick == nil or position == nil or
        manual_stamp == nil or (position > 0 and manual_stamp == "0") then
        return nil
    end
    return {
        commits = commits,
        dynamic = dynamic,
        last_tick = last_tick,
        position = position,
        manual_stamp = manual_stamp,
    }
end

local function empty_state()
    return {commits = 0, dynamic = "0", last_tick = "0", position = 0, manual_stamp = "0"}
end

local function parse_state(value)
    if type(value) ~= "string" or #value == 0 or #value > 120 then return nil end
    local commits, dynamic, last_tick, position, manual_stamp =
        value:match("^([^,]+),([^,]+),([^,]+),([^,]+),([^,]+)$")
    if not commits then return nil end
    return parse_state_fields(commits, dynamic, last_tick, position, manual_stamp)
end

local function parse_legacy_state(value)
    if type(value) ~= "string" then return nil end
    local commits, dynamic, last_tick = value:match("^c=(-?%d+) d=([^ ]+) t=(%d+)$")
    if not commits then
        commits, dynamic, last_tick =
            value:match("^commits=(-?%d+) dynamic=([^ ]+) last_tick=(%d+)$")
    end
    if not commits then return nil end
    return parse_state_fields(commits, dynamic, last_tick, "0", "0")
end

local function pack_state(state)
    return string.format("%d,%s,%s,%d,%s",
        state.commits, state.dynamic, state.last_tick, state.position, state.manual_stamp)
end

local function count(value)
    local state = parse_state(value)
    return state and state.commits or 0
end

local function compare_unsigned(a, b)
    if #a ~= #b then return #a < #b and -1 or 1 end
    if a == b then return 0 end
    return a < b and -1 or 1
end

-- 首次打开时把旧 c/d/t 记录迁移为 EVO 五字段，并规范化上次试验版
-- 已写入的五字段。无法解析的记录保留原样，不参与预测，也不阻断其余有效记录。
migrate_legacy_values = function(db)
    if not db.meta_fetch or not db.meta_update then return false end
    if db:meta_fetch("user_predict_format") == "evo-five-field-v2" then return true end

    local pending, invalid = {}, 0
    local max_tick, max_stamp = "0", "0"
    local rows = db:query("")
    if not rows then return false end
    for key, value in rows:iter() do
        if key:sub(1, 2) ~= "\001/" then
            local state = parse_state(value) or parse_legacy_state(value)
            if state then
                local normalized = pack_state(state)
                if normalized ~= value then
                    pending[#pending + 1] = {key = key, value = normalized}
                end
                if compare_unsigned(state.last_tick, max_tick) > 0 then max_tick = state.last_tick end
                if compare_unsigned(state.manual_stamp, max_stamp) > 0 then max_stamp = state.manual_stamp end
            else
                invalid = invalid + 1
            end
        end
    end
    rows = nil
    collectgarbage("collect")

    for _, item in ipairs(pending) do
        if not db:update(item.key, item.value) then return false end
    end

    local raw_tick = db:meta_fetch("tick") or "0"
    local current_tick = canonical_uint(raw_tick, 20, max_uint64)
    if not current_tick then return false end
    local target_tick = compare_unsigned(max_tick, current_tick) > 0 and max_tick or current_tick
    if raw_tick ~= target_tick and not db:meta_update("tick", target_tick) then return false end

    local raw_clock = db:meta_fetch("manual_clock") or "0"
    local current_clock = canonical_manual_stamp(raw_clock)
    if not current_clock then return false end
    local target_clock = compare_unsigned(max_stamp, current_clock) > 0 and max_stamp or current_clock
    if raw_clock ~= target_clock and not db:meta_update("manual_clock", target_clock) then return false end

    if invalid > 0 then
        -- 不删除无法识别的用户数据，也不标记迁移完成；严格的原生同步仍需有效记录。
        log.warning(("user_predict: %d invalid UserDB records preserved; prediction skips them"):format(invalid))
        return true
    end
    return db:meta_update("user_predict_format", "evo-five-field-v2")
end

local function write_count(store, key, n, previous, undo)
    local state
    if previous then
        state = parse_state(previous)
        if not state then return false end
    else
        state = empty_state()
    end
    state.commits = n
    local value = pack_state(state)
    if value == previous then return true end
    if store.db:update(key, value) then
        store.revision = store.revision + 1
        if undo then undo[#undo + 1] = {key = key, previous = previous, value = value} end
        return true
    end
    return false
end

local function prefixes(s)
    if s.number then return next(s.classifiers) and number_prefix, nil end
    return s.prefix, s.shorter
end

local is_han_codepoint = wanxiang.is_han_codepoint

local function ends_in_particle(s)
    return not s.number and s.prev and s.particles[s.prev:sub(utf8.offset(s.prev, -1))]
end

local function han_length(text)
    if not text or text == "" then return nil end
    local n = 0
    for _, cp in utf8.codes(text) do
        if not is_han_codepoint(cp) then return nil end
        n = n + 1
    end
    return n
end

-- 只采用能还原实际上屏文字的词典边界；显示文字经滤镜转换后可能已不同。
local function committed_words(ctx, text)
    local comp = ctx.composition:toSegmentation()
    local size, parts = comp.size, nil
    for i = 0, size - 1 do
        local seg = comp:get_at(i)
        local cand = seg:get_selected_candidate()
        if cand then
            local genuine = cand:get_genuine()
            local sentence = genuine and genuine:to_sentence()
            if sentence and sentence.entrys_size > 1 and sentence.text == cand.text then
                parts = parts or {}
                for _, entry in ipairs(sentence.entrys) do
                    local part = entry.text
                    if part == "" then return end
                    parts[#parts + 1] = part
                end
            elseif size > 1 and (seg:has_tag("punct") or (genuine and genuine:to_phrase())) and cand.text ~= "" then
                parts = parts or {}
                parts[#parts + 1] = cand.text
            else
                return
            end
        end
    end
    if parts and #parts > 1 and table.concat(parts) == text then return parts end
end

-- 同步结束全部会话。重新打开库后再探测，同一打开周期只查一次。
local function has_verses(store)
    if store.has_verses == nil then
        store.has_verses, store.used_cursor = false, true
        local rows = store.db:query("S;")
        if rows then
            for _ in rows:iter() do store.has_verses = true; break end
        end
    end
    return store.has_verses
end

local function offer_verse(menu, seen, first, limit, text, word, n, exact)
    local old = seen[word]
    if old and (old.exact or old.n >= n) then return end
    if #menu == limit and menu[limit].n >= n then return end
    if old then
        for i = first, #menu do
            if menu[i] == old then table.remove(menu, i); break end
        end
    end
    local i = #menu + 1
    while i > first and menu[i - 1].n < n do i = i - 1 end
    local item = {text = word, n = n, exact = exact, verse = exact and word or text .. word}
    table.insert(menu, i, item)
    seen[word] = item
    if #menu > limit then seen[table.remove(menu).text] = nil end
end

-- 同一前缀在 LevelDB 中连续，空格分隔的整句键先于汉字开头的延长键。
local function add_verses(db, text, menu, seen, limit)
    local prefix = "S;" .. text
    -- 单字只展示显式续接；看到首条更长记录即可决定是否保留这个字。
    local single = not utf8.offset(text, 3)
    local rows = db:query(prefix)
    if not rows then return end
    local start, first_suffix = #prefix + 1, nil
    for key, value in rows:iter() do
        local boundary = key:find(sep, start, true)
        if boundary then
            local exact = boundary == start
            if not exact and not first_suffix then
                first_suffix = #menu + 1
                if single or first_suffix > limit then break end
            end
            local n = count(value)
            if n > 0 then
                local word = exact and key:sub(boundary + #sep) or key:sub(start, boundary - 1)
                -- '-' 表示该句到此结束。半句仍可补全，完整上屏后跳过标记。
                if word ~= "-" then
                    offer_verse(menu, seen, first_suffix or 1, limit, text, word, n, exact)
                end
            end
        end
    end
    return first_suffix ~= nil
end

-- 会话只保留当前长、短上文的原始值；任一窗口写库后重新读取。
local function history_reads(s, prefix, shorter)
    local reads, revision = s.reads, s.store.revision
    if not reads or reads.prefix ~= prefix or reads.shorter ~= shorter or reads.revision ~= revision then
        reads = {prefix = prefix, shorter = shorter, revision = revision}
        s.reads = reads
    end
    return reads
end

-- 完整读完的小区间可以直接判断词是否缺席，也能保留删除记录的原值。
-- 调频遇到多个候选才预读，最多缓存同码学习上限那么多行；联想仍遍历整个区间取最高频项。
local function scan_history(store, prefix, visit)
    store.used_cursor = true
    local rows = store.db:query(prefix)
    if not rows then return end
    local values, size, start = {}, 0, #prefix + 1
    for key, value in rows:iter() do
        if values then
            if size == group_limit then
                values = false
                if not visit then break end
            else
                values[key:sub(start)] = value
                size = size + 1
            end
        end
        if visit then visit(key, value) end
    end
    return values
end

local function history_value(store, reads, prefix, word, batch)
    local values = reads[prefix]
    if values == nil and batch then
        values = scan_history(store, prefix)
        reads[prefix] = values
    end
    if values then return values[word] end
    return store.db:fetch(prefix .. word)
end

-- 每次只扫描这个上文的连续键区间，最多保留可显示的 K 项。
-- 同一上文按次数降序，同分沿用数据库顺序。
local function append_history(s, reads, prefix, menu, seen, limit)
    if not prefix or #menu >= limit then return end
    local top, room, start = {}, limit - #menu, #prefix + 1
    reads[prefix] = scan_history(s.store, prefix, function(key, value)
        local n, last = count(value), top[room]
        if n > 0 and (not last or n > last.n) then
            local word = key:sub(start)
            if not seen[word] and word ~= "" and
                (is_han_codepoint(utf8.codepoint(word)) or (s.symbols[word] and ends_in_particle(s))) then
                local pos = #top + 1
                while pos > 1 and top[pos - 1].n < n do pos = pos - 1 end
                table.insert(top, pos, {text = word, n = n})
                top[room + 1] = nil
            end
        end
    end)
    for _, item in ipairs(top) do
        seen[item.text] = true
        menu[#menu + 1] = item
    end
end

local function predictions(s, text, fallback)
    local menu, seen = {}, {}
    local db = database(s)
    if not db then return menu end
    if has_verses(s.store) then
        local extends = add_verses(db, text, menu, seen, s.limit)
        if #menu == 0 and fallback then
            text = fallback
            extends = add_verses(db, text, menu, seen, s.limit)
        end
        s.verse_prefix = extends and text or nil
    end
    local prefix, shorter = prefixes(s)
    local reads = history_reads(s, prefix, shorter)
    append_history(s, reads, prefix, menu, seen, s.limit)
    append_history(s, reads, shorter, menu, seen, s.limit)
    return menu
end

-- post 保留候选成员，只有真正选中新词且候选组可能已满才核对分支数。
local function has_room(snap, store, reads, prefix, selected)
    if snap.prefix == prefix and snap.reads == reads then return snap.known < group_limit end
    if snap.size and snap.size <= group_limit then return true end
    local known = 0
    for word in pairs(snap.words) do
        if word ~= selected and count(history_value(store, reads, prefix, word, true)) > 0 then
            known = known + 1
            if known == group_limit then return false end
        end
    end
    return true
end

local function learn_at(s, reads, prefix, word, selected, front, snap)
    local value
    if snap and snap.prefix == prefix and snap.reads == reads then
        value = snap.words[word].raw
    else
        value = history_value(s.store, reads, prefix, word)
    end
    local n = count(value)
    if n <= 0 and not selected and not (snap and has_room(snap, s.store, reads, prefix, word)) then return end
    if n > 0 and front then return end
    write_count(s.store, prefix .. word, math.min(max_count, math.abs(n) + 1), value, s.undo)
end

local function learning_prefixes(s, word)
    if not s.number or s.classifiers[word] then return prefixes(s) end
end

local function learn(s, word, selected, front)
    local prefix, shorter = learning_prefixes(s, word)
    if not prefix or not database(s) then return end
    local reads, snap = history_reads(s, prefix, shorter), s.snapshot
    if snap and (snap.prefix ~= prefix or not snap.words[word]) then snap = nil end
    front = front or (snap and snap.front == word)
    learn_at(s, reads, prefix, word, selected, front, snap)
    if shorter then learn_at(s, reads, shorter, word, selected, front, snap) end
end

local function advance(s, word, length)
    s.number, s.shorter = false, nil
    if length > s.max_context_length then
        s.prev, s.prev_length, s.prefix = nil, nil, nil
        return
    end
    local current = "A;" .. word .. sep
    if s.prev_length and s.prev_length + length <= s.max_context_length then
        s.prefix, s.shorter = "A;" .. s.prev .. word .. sep, current
    else
        s.prefix = current
    end
    s.prev, s.prev_length = word, length
end

-- 一次组句中重复出现的同一词对合计次数，只读写一次。
local function learn_sentence(s, parts)
    local hits = {}
    for _, word in ipairs(parts) do
        local length = han_length(word)
        local prefix, shorter
        if length then
            prefix, shorter = learning_prefixes(s, word)
        elseif s.symbols[word] and ends_in_particle(s) then
            prefix, shorter = prefixes(s)
        end
        if prefix then
            local key = prefix .. word
            hits[key] = (hits[key] or 0) + 1
            if shorter then
                key = shorter .. word
                hits[key] = (hits[key] or 0) + 1
            end
        end
        if length then advance(s, word, length) else end_context(s) end
    end
    if not next(hits) or not database(s) then return end
    for key, times in pairs(hits) do
        local raw = s.store.db:fetch(key)
        local n = count(raw)
        if n >= 0 then write_count(s.store, key, math.min(max_count, n + times), raw, s.undo) end
    end
end

local function learn_commit(s, ctx, env, word, direct)
    local time = now()
    local length = han_length(word)
    local selected, index
    if not direct and s.panel and has_panel(ctx) then
        for i, item in ipairs(s.panel) do
            if item.text == word then selected, index = item, i; break end
        end
    end
    local depth = selected and s.depth + 1 or 1
    if s.time and s.timeout > 0 and time - s.time > s.timeout then reset(s) end
    local parts
    if not direct and not selected and (not length or length > 1) then
        parts = committed_words(ctx, word)
    end
    -- 一个整词候选也可能自带末尾标点。
    if not length and not parts and word ~= "" then
        local pos = utf8.offset(word, -1)
        local mark = word:sub(pos)
        if s.symbols[mark] then
            if pos == 1 then
                parts = {mark}
            else
                local stem = word:sub(1, pos - 1)
                if han_length(stem) then parts = {stem, mark} end
            end
        end
    end
    if not length and not parts then
        reset(s)
        if word:match("^%d+$") then start_number(s, env) end
        return
    end
    s.undo = {prev = s.prev, prev_length = s.prev_length, prefix = s.prefix, shorter = s.shorter, time = s.time,
              number = s.number, verse_prefix = s.verse_prefix}
    if parts then
        if selected and selected.verse then end_context(s) else learn_sentence(s, parts) end
    else
        if not (selected and selected.verse) then learn(s, word, selected, index == 1) end
        advance(s, word, length)
    end
    s.time, s.reverted, s.snapshot = time, nil, nil
    clear_panel(s)
    if not length and not han_length(parts[#parts]) then return end
    if s.mode == post and s.limit > 0 and depth <= s.rounds then
        local tail = length and word or parts[#parts]
        local verse = selected and selected.verse or (s.verse_prefix and s.verse_prefix .. tail) or tail
        s.request = {text = verse, fallback = verse ~= tail and tail or nil, depth = depth}
    end
    s.verse_prefix = nil
end

-- 符号快打可以直接 commit_text 再 clear，只有上屏历史带有最终符号。
local function read_direct_symbol(s, ctx, env)
    if (not s.prev and not s.number) or ctx.input ~= "" then return end
    local rec = ctx.commit_history:back()
    if not rec or rec.type ~= "raw" then return end
    local text = rec.text
    if s.symbols[text] then
        learn_commit(s, ctx, env, text, true)
    elseif text:match("^%p$") or (#text > 1 and not han_length(text) and not text:match("^%d+$")) then
        reset(s)
    end
end

local function stop_updates(env)
    if env.update then
        env.update:disconnect()
        env.update = nil
    end
end

local function on_update(s, ctx, env)
    if s.mode and not s.request then read_direct_symbol(s, ctx, env) end
    local request = s.request
    s.request = nil
    if request and ctx.input == "" and ctx.composition:empty() then
        local menu = request.menu
        if not menu and s.mode == post then menu = predictions(s, request.text, request.fallback) end
        if menu and #menu > 0 then
            local seg = Segment(0, 0)
            seg.tags = {placeholder = true, prediction = true, [tag] = true}
            if ctx.composition:toSegmentation():add_segment(seg) then
                s.panel, s.depth, s.fixed_panel = menu, request.depth, request.menu ~= nil
            end
        end
    elseif s.panel and (ctx.input ~= "" or not has_panel(ctx)) then
        clear_panel(s)
    end
    if not s.mode and not s.panel then stop_updates(env) end
end

local function watch_updates(s, ctx, env)
    if not env.update then
        env.update = ctx.update_notifier:connect(function(c) on_update(s, c, env) end, 0)
    end
end

local function on_commit(s, ctx, env)
    if not (s.mode or s.popups) then return end
    if s.fixed_panel and has_panel(ctx) then
        reset(s)
        return
    end
    local word = ctx:get_commit_text()
    if s.mode then learn_commit(s, ctx, env, word) end

    -- 只匹配完整的上屏文本。命中时复用空分段，关闭预测时也可点选。
    local request = s.popups and s.popups[word]
    if request and not ctx:get_option("ascii_mode") then
        s.request = request
        watch_updates(s, ctx, env)
    end
end

local function on_delete(s, ctx)
    local owned = s.panel and has_panel(ctx)
    if owned and s.fixed_panel then
        ctx:clear()
        return
    end
    if not s.mode then return end
    local cand = ctx:get_selected_candidate()
    if not cand then return end
    if not owned and not eligible[cand.type] then return end
    if owned then
        for _, item in ipairs(s.panel) do
            if item.text == cand.text and item.verse then
                reset(s)
                ctx:clear()
                return
            end
        end
    end
    local prefix, shorter = prefixes(s)
    if prefix and database(s) then
        local reads, word = history_reads(s, prefix, shorter), cand.text
        for _, context in ipairs({prefix, shorter}) do
            local value = history_value(s.store, reads, context, word)
            if value then
                write_count(s.store, context .. word, -math.min(max_count, math.abs(count(value)) + 1), value)
            end
        end
    end
    s.snapshot = nil
    if owned then
        reset(s)
        ctx:clear()
    else
        s.refresh = true
    end
end

local function undo_commit(s)
    local undo = s.undo
    if not undo then return end
    s.undo = nil
    if s.timeout > 0 and now() - s.time > s.timeout then return end
    if #undo > 0 then
        local db = s.store.db
        for _, change in ipairs(undo) do
            if db:fetch(change.key) == change.value then
                local ok
                if change.previous then ok = db:update(change.key, change.previous) else ok = db:erase(change.key) end
                if ok then s.store.revision = s.store.revision + 1 end
            end
        end
    end
    s.prev, s.prev_length, s.prefix, s.shorter = undo.prev, undo.prev_length, undo.prefix, undo.shorter
    s.time, s.number = undo.time, undo.number
    s.verse_prefix = undo.verse_prefix
    s.snapshot = nil
end

-- Rime 的互斥开关在选单或前端中改变时才读取，按键、候选与上屏共用同一状态。
local function update_mode(env, ctx)
    local s = env.state
    local mode
    if not ctx:get_option(off) then
        if ctx:get_option(reorder) then mode = reorder
        elseif ctx:get_option(post) then mode = post end
    end
    if s.mode == mode then return end
    s.mode = mode
    stop_updates(env)
    reset(s)
    if ctx.input == "" and has_panel(ctx) then ctx:clear() end
    -- 同步器枚举本机已有的 .userdb，首次开启后即可接收其他设备的学习记录。
    if mode then
        database(s)
        watch_updates(s, ctx, env)
    end
end

local P, T, F = {}, {}, {}
function P.init(env)
    local config, ctx = env.engine.schema.config, env.engine.context
    local s = {
        name = config:get_string("user_predict/db_name") or "predict",
        timeout = config:get_int("user_predict/context_timeout") or 5000,
        fallback = config:get_bool("user_predict/enable_fallback_reorder"),
        limit = config:get_int("user_predict/max_candidates") or 5,
        rounds = config:get_int("user_predict/max_predictions") or 3,
        max_context_length = config:get_int("user_predict/max_context_length") or 8,
        popups = popup_rules(config),
        symbols = character_set(config, "user_predict/terminal_symbols", default_symbols),
        particles = character_set(config, "user_predict/terminal_particles", default_particles),
    }
    if s.max_context_length < 1 then s.max_context_length = 8 end
    local id = ctx:get_property(session_property)
    local first_use = id == ""
    if first_use then
        serial = serial + 1
        id = tostring(serial)
    end
    s.id = id
    env.state = s
    sessions[id] = s
    if first_use then ctx:set_property(session_property, id) end
    env.enable_predict_space = config:get_bool("super_processor/enable_predict_space") ~= false
    env.commit = ctx.commit_notifier:connect(function(c) on_commit(s, c, env) end)
    env.delete = ctx.delete_notifier:connect(function(c) on_delete(s, c) end)
    env.unhandled = ctx.unhandled_key_notifier:connect(function(_, key)
        local code = key.keycode
        if s.mode and code > 0 and code < 128 and not key:release() and not key:ctrl() and
            not key:alt() and not key:super() and string.char(code):match("^%p$") then reset(s) end
    end)
    env.option = ctx.option_update_notifier:connect(function(c, name)
        if name == off or name == reorder or name == post then
            update_mode(env, c)
        elseif name == "ascii_mode" then
            reset(s)
            if c.input == "" and has_panel(c) then c:clear() end
        end
    end, 0)
    update_mode(env, ctx)
end

---@param key KeyEvent
---@return ProcessResult
function P.func(key, env)
    local s, ctx = env.state, env.engine.context
    if not (s.mode or s.panel) then return result.kNoop end
    if s.refresh then
        s.refresh = false
        ctx:refresh_non_confirmed_composition()
    end
    if key:release() then return result.kNoop end
    read_direct_symbol(s, ctx, env)
    local code, plain = key.keycode, key.modifier == 0
    local back = plain and code == backspace
    local digit = wanxiang.key_digit(code)
    local modified = not plain and (key:ctrl() or key:alt() or key:super())
    local seg = s.panel and ctx.composition:back()
    if seg and seg:has_tag(tag) then
        if back or (plain and code == escape) then
            ctx:clear()
            if not back then s.undo = nil end
            return result.kAccepted
        end
        local newline = plain and (code == enter or code == kp_enter)
        if digit or code == 0x20 then
            local action = wanxiang.handle_prediction_key(key, env, ctx, seg)
            if action == result.kAccepted or not digit or has_panel(ctx) then return action end
        elseif newline or (not modified and code > 0x20 and (code < 0xff00 or code > 0xffff)) then
            ctx:clear()
        else
            return result.kNoop
        end
    end
    if not s.mode then return result.kNoop end
    local composing = ctx:is_composing()
    if back then
        if not s.backspacing and composing and ctx.input ~= "" then
            if s.reverted == ctx.input then s.reverted = nil else s.reverted = ctx.input end
        end
        s.backspacing = true
        if not composing then
            s.number = false
            undo_commit(s)
        end
    elseif not modified and (plain or not key:shift()) then
        s.backspacing, s.undo = false, nil
        if digit and not composing and not s.number and wanxiang.get_input_method_type(env) ~= "t9" then
            start_number(s, env)
        end
    end
    return result.kNoop
end

function P.fini(env)
    for _, conn in pairs({env.commit, env.delete, env.update, env.option, env.unhandled}) do conn:disconnect() end
    local s = env.state
    if sessions[s.id] == s then sessions[s.id] = nil end
    s.mode = nil
    local store = s.store
    if store then
        s.store = nil
        store.users = store.users - 1
        if store.users == 0 then
            -- 先回收借用库的游标，再释放句柄，让原生同步器可以立即打开该库。
            if store.used_cursor then collectgarbage("collect") end
            stores[s.name] = nil
            store.db = nil
            collectgarbage("collect")
        end
    end
    reset(s)
    env.state = nil
end

T.init = attach_reader
---@param input string
---@param seg Segment
function T.func(input, seg, env)
    if input ~= "" or not seg:has_tag(tag) then return end
    local s = env.state
    if s and s.panel then
        for _, item in ipairs(s.panel) do yield(Candidate("predict", seg.start, seg._end, item.text, "")) end
    end
end

-- 只调整消费到段尾、字数最少的同码词，原槽位供排序后回填。
local function rank_window(s, window, prefix, shorter, last)
    local slots, words, length = {}, {}, s.number and 1 or nil
    for i, cand in ipairs(window) do
        if cand._end == last and eligible[cand.type] then
            local word = cand.text
            local n = han_length(word)
            if n and (not length or n < length) then
                if length then slots, words = {}, {} end
                length = n
            end
            if n and n == length then
                local pos = #slots + 1
                slots[pos], words[pos] = i, word
            end
        end
    end
    local group_size = #slots
    if group_size == 0 then s.snapshot = nil; return end
    if s.mode == post and not s.number then
        local snap = {prefix = prefix, words = {}, size = 0, front = words[1]}
        for _, word in ipairs(words) do
            if not snap.words[word] then
                snap.words[word] = true
                snap.size = snap.size + 1
            end
        end
        s.snapshot = snap
        return
    end
    if not database(s) then s.snapshot = nil; return end
    -- 仅保留两批同码词的分数，改码和退格可复用；每批最多 window_size 个词。
    local reads = history_reads(s, prefix, shorter)
    local scores, older, size = reads.scores or {}, reads.older, reads.size or 0
    local snap = {prefix = prefix, reads = reads, words = {}, size = group_size, known = 0, front = words[1]}
    s.snapshot = snap
    local weighted = false
    for _, word in ipairs(words) do
        local score = snap.words[word] or scores[word] or (older and older[word])
        if not score then
            local raw = history_value(s.store, reads, prefix, word, group_size > 1)
            local full = math.max(0, count(raw))
            local short = full == 0 and shorter
                and math.max(0, count(history_value(s.store, reads, shorter, word, group_size > 1))) or 0
            if raw or short > 0 then
                score = {full = full, short = short, raw = raw}
            else
                score = unlearned
            end
            if size == window_size then older, scores, size = scores, {}, 0 end
            scores[word], size = score, size + 1
        end
        if not snap.words[word] and score.full > 0 then snap.known = snap.known + 1 end
        if score.full > 0 or score.short > 0 then weighted = true end
        snap.words[word] = score
    end
    reads.scores, reads.older, reads.size = scores, older, size
    if group_size > 1 and (weighted or s.number) then
        local entries = {}
        for i, word in ipairs(words) do
            entries[i] = {cand = window[slots[i]], score = snap.words[word], i = i,
                          classifier = s.number and s.classifiers[word] or false}
        end
        table.sort(entries, function(x, y)
            if x.classifier ~= y.classifier then return x.classifier end
            if x.score.full ~= y.score.full then return x.score.full > y.score.full end
            if x.score.short ~= y.score.short then return x.score.short > y.score.short end
            return x.i < y.i
        end)
        for i, entry in ipairs(entries) do window[slots[i]] = entry.cand end
        snap.front = words[entries[1].i]
    end
end

F.init = attach_reader
---@param input Translation
function F.func(input, env)
    local s = env.state
    if not s or not s.mode then
        for cand in input:iter() do yield(cand) end
        return
    end
    local ctx = env.engine.context
    local prefix, shorter = prefixes(s)
    local code = ctx.input
    local flip = s.fallback and code ~= "" and code == s.reverted
    if code ~= "" and (prefix or flip) and not wanxiang.is_special_mode(ctx) then
        local window = {}
        local limit = flip and 2 or window_size
        local iter, source, control = input:iter()
        for i = 1, limit do
            control = iter(source, control)
            if not control then break end
            window[i] = control
        end
        if flip then
            s.snapshot = nil
            local a, b = window[1], window[2]
            if a and b and eligible[a.type] and eligible[b.type] and a._end == b._end then
                window[1], window[2] = b, a
            end
        else
            rank_window(s, window, prefix, shorter, #code)
        end
        for _, cand in ipairs(window) do yield(cand) end
        if #window == limit then
            for cand in iter, source, control do yield(cand) end
        end
        return
    end
    s.snapshot = nil
    for cand in input:iter() do yield(cand) end
end

return {P = P, T = T, F = F}
