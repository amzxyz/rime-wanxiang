-- 万象上下文调频与上屏联想。两种模式共用真实上屏词与一阶、二阶记录。
local wanxiang = require("wanxiang/wanxiang")
local userdb = require("wanxiang/userdb")
local result = wanxiang.RIME_PROCESS_RESULTS
local off, reorder, post = "user_predict_off", "user_predict_reorder", "user_predict_post"
local tag = "wanxiang_predict"
local sep = " \t" -- Rime UserDb 的编码与词条分隔符
local backspace, escape = KeyEvent("BackSpace").keycode, KeyEvent("Escape").keycode
local enter, kp_enter = KeyEvent("Return").keycode, KeyEvent("KP_Enter").keycode
local number_prefix = "1;#NUM" .. sep
local max_count, window_size, group_limit = 2147483000, 50, 10
local eligible = {phrase = true, user_phrase = true}
local default_classifiers = "百千万亿个多只名位口头匹条群批伙张把件台部块根颗粒滴片朵面扇顶栋座所辆艘架盏支枝杆双对副套打串束排阵堆叠摞扎杯瓶盒包份碗锅盆桶袋罐盘次场局回趟顿番遍声项宗桩款步招年月天周岁秒分刻代期届任夜季本册篇首句段卷幅节堂门帖字行米寸尺里斤两吨克升元角毛笔"
local sessions = setmetatable({}, {__mode = "v"})
-- 只要还有会话使用同名库，就共享句柄和诗句探测结果。
local stores = setmetatable({}, {__mode = "v"})
local classifier_sets = setmetatable({}, {__mode = "v"})
local serial, revision = 0, 0

local function now()
    return rime_api.get_time_ms and rime_api.get_time_ms() or os.time() * 1000
end

local function classifiers(config)
    local path = "user_predict/custom_classifiers"
    local chars = default_classifiers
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
    local lookup = classifier_sets[chars]
    if lookup then return lookup end
    lookup = {}
    for _, cp in utf8.codes(chars) do lookup[utf8.char(cp)] = true end
    classifier_sets[chars] = lookup
    return lookup
end

local function start_number(s, env)
    s.number = true
    if not s.classifiers then s.classifiers = classifiers(env.engine.schema.config) end
end

-- P/T/F 的 env 各自独立，以 Context 的私有属性关联同一输入会话。
local function attach(env)
    local ctx, config = env.engine.context, env.engine.schema.config
    local id = ctx:get_property("_wanxiang_user_predict")
    local s = sessions[id]
    if not s then
        serial = serial + 1
        id = tostring(serial)
        s = {
            name = config:get_string("user_predict/db_name") or "context_reorder",
            timeout = config:get_int("user_predict/context_timeout") or 5000,
            fallback = config:get_bool("user_predict/enable_fallback_reorder"),
            limit = config:get_int("user_predict/max_candidates") or 5,
            rounds = config:get_int("user_predict/max_predictions") or 3,
        }
        sessions[id] = s
        ctx:set_property("_wanxiang_user_predict", id)
    end
    env.state = s
end

local function database(s)
    if s.store then return s.store.db end
    local store = stores[s.name]
    if not store then
        local db = userdb.LevelDb(s.name)
        if not db or not (db:loaded() or db:open()) then return nil end
        store = {db = db, users = 0}
        stores[s.name] = store
    end
    store.users = store.users + 1
    s.store = store
    return store.db
end

local function clear_panel(s)
    s.panel, s.request, s.depth = nil, nil, 0
end

local function reset(s)
    s.prev, s.one, s.two, s.time, s.undo = nil, nil, nil, nil, nil
    s.snapshot, s.number, s.backspacing, s.reverted = nil, false, false, nil
    s.verse_prefix, s.refresh = nil, false
    clear_panel(s)
end

local function has_panel(ctx)
    local seg = ctx.composition:back()
    return seg and seg:has_tag(tag)
end

local function count(value)
    return tonumber((value or ""):match("^c=(%-?%d+)")) or 0
end

local function write_count(db, key, n, previous, undo)
    local value = ("c=%d d=0 t=0"):format(n)
    if value == previous then return end
    if db:update(key, value) then
        revision = revision + 1
        if undo then undo[key] = {previous, value} end
    end
end

local function prefixes(s)
    if s.number then return next(s.classifiers) and number_prefix, nil end
    return s.one, s.two
end

local function is_chinese_codepoint(cp)
    if not cp or cp == 0 then return false end
    return (cp >= 0x4E00 and cp <= 0x9FFF)
        or (cp >= 0x3400 and cp <= 0x4DBF)
        or (cp >= 0x20000 and cp <= 0x2A6DF)
        or (cp >= 0x2A700 and cp <= 0x2B73F)
        or (cp >= 0x2B740 and cp <= 0x2B81F)
        or (cp >= 0x2B820 and cp <= 0x2CEAF)
        or (cp >= 0x2CEB0 and cp <= 0x2EBEF)
        or (cp >= 0x30000 and cp <= 0x3134F)
        or (cp >= 0x31350 and cp <= 0x323AF)
        or (cp >= 0x2EBF0 and cp <= 0x2EE5F)
        or (cp >= 0xF900 and cp <= 0xFAFF)
        or (cp >= 0x2F800 and cp <= 0x2FA1F)
end

local function han_length(text)
    if not text or text == "" then return nil end
    local n = 0
    for _, cp in utf8.codes(text) do
        if not is_chinese_codepoint(cp) then return nil end
        n = n + 1
    end
    return n
end

-- 同步结束全部会话。重新打开库后再探测，同一打开周期只查一次。
local function has_verses(store)
    if store.has_verses == nil then
        store.has_verses = false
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
    -- 单字只接受显式的整句键，避免“书”扫描所有以“书”开头的长句。
    local rows = db:query(utf8.offset(text, 3) and prefix or prefix .. sep)
    if not rows then return end
    local start, first_suffix = #prefix + 1, nil
    for key, value in rows:iter() do
        local boundary = key:find(sep, start, true)
        if boundary then
            local exact = boundary == start
            if not exact and not first_suffix then
                first_suffix = #menu + 1
                if first_suffix > limit then break end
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
end

-- 每次只扫描这个上文的连续键区间，最多保留可显示的 K 项。
-- 二阶同分才查一阶次数，再同分则沿用数据库顺序。
local function append_history(db, prefix, menu, seen, limit, one)
    if not prefix or #menu >= limit then return end
    local iter = db:query(prefix)
    if not iter then return end
    local top, room, start = {}, limit - #menu, #prefix + 1
    for key, value in iter:iter() do
        local n, last = count(value), top[room]
        if n > 0 and (not last or n >= last.n) then
            local word = key:sub(start)
            if not seen[word] then
                local tie
                local pos = #top + 1
                while pos > 1 do
                    local prev = top[pos - 1]
                    if prev.n > n then break end
                    if prev.n == n then
                        if not one then break end
                        tie = tie or math.max(0, count(db:fetch(one .. word)))
                        prev.tie = prev.tie or math.max(0, count(db:fetch(one .. prev.text)))
                        if prev.tie >= tie then break end
                    end
                    pos = pos - 1
                end
                if pos <= room then
                    table.insert(top, pos, {text = word, n = n, tie = tie})
                    top[room + 1] = nil
                end
            end
        end
    end
    for _, item in ipairs(top) do
        seen[item.text] = true
        menu[#menu + 1] = item
    end
end

local function predictions(s, text)
    local menu, seen = {}, {}
    local db = database(s)
    if not db then return menu end
    if has_verses(s.store) then
        add_verses(db, text, menu, seen, s.limit)
        if #menu == 0 and text ~= s.prev then
            text = s.prev
            add_verses(db, text, menu, seen, s.limit)
        end
        s.verse_prefix = (#menu > 0 or not utf8.offset(text, 3)) and text or nil
    end
    local one, two = prefixes(s)
    append_history(db, two, menu, seen, s.limit, one)
    append_history(db, one, menu, seen, s.limit)
    return menu
end

-- post 保留候选成员，只有真正选中新词且候选组可能已满才核对分支数。
local function has_room(snap, db, one, two, selected)
    if snap.known and snap.revision == revision then return snap.known < group_limit end
    if snap.size and snap.size <= group_limit then return true end
    local known = 0
    for word in pairs(snap.words) do
        if word ~= selected and (count(db:fetch(one .. word)) > 0
                or (two and count(db:fetch(two .. word)) > 0)) then
            known = known + 1
            if known == group_limit then return false end
        end
    end
    return true
end

local function learn(s, word, selected, front)
    local one, two = prefixes(s)
    if not one or (s.number and not s.classifiers[word]) then return end
    local db = database(s)
    if not db then return end
    local key1, key2 = one .. word, two and (two .. word)
    local value1 = db:fetch(key1)
    local value2 = key2 and db:fetch(key2)
    local a, b = count(value1), count(value2)
    local snap = s.snapshot
    local in_group = snap and snap.one == one and snap.two == two and snap.words[word]
    if a <= 0 and b <= 0 and not (in_group and has_room(snap, db, one, two, word)) then return end
    local stable = selected and front or (in_group and snap.front == word)
    if not stable or a <= 0 then
        write_count(db, key1, math.min(max_count, math.abs(a) + 1), value1, s.undo.writes)
    end
    if key2 and (not stable or b <= 0) then
        write_count(db, key2, math.min(max_count, math.abs(b) + 1), value2, s.undo.writes)
    end
end

local function on_commit(s, ctx, env)
    if not s.mode then return end
    local word, time = ctx:get_commit_text(), now()
    if not han_length(word) then
        reset(s)
        if word and word:match("^%d+$") then start_number(s, env) end
        return
    end
    local selected, index
    if s.panel and has_panel(ctx) then
        for i, item in ipairs(s.panel) do
            if item.text == word then selected, index = item, i; break end
        end
    end
    local depth = selected and s.depth + 1 or 1
    if s.time and s.timeout > 0 and time - s.time > s.timeout then reset(s) end
    s.undo = {prev = s.prev, one = s.one, two = s.two, time = s.time,
              number = s.number, verse_prefix = s.verse_prefix, writes = {}}
    -- 选中静态诗句只推进上文，保留手工 S 权重并跳过本次动态学习。
    if not (selected and selected.verse) then learn(s, word, selected, index == 1) end
    local verse = selected and selected.verse or (s.verse_prefix and s.verse_prefix .. word) or word
    s.two = s.prev and ("2;" .. s.prev .. ";" .. word .. sep)
    s.one = "1;" .. word .. sep
    s.prev = word
    s.time, s.number, s.reverted, s.snapshot, s.verse_prefix = time, false, nil, nil, nil
    clear_panel(s)
    if s.mode == post and s.limit > 0 and depth <= s.rounds then
        s.request = {text = verse, depth = depth}
    end
end

local function on_update(s, ctx)
    local request = s.request
    s.request = nil
    if request and ctx.input == "" and ctx.composition:empty() and s.mode == post then
        local menu = predictions(s, request.text)
        if #menu > 0 then
            local seg = Segment(0, 0)
            seg.tags = {placeholder = true, prediction = true, [tag] = true}
            if ctx.composition:toSegmentation():add_segment(seg) then
                s.panel, s.depth = menu, request.depth
            end
        end
    elseif s.panel and (ctx.input ~= "" or not has_panel(ctx)) then
        clear_panel(s)
    end
end

local function on_delete(s, ctx)
    if not s.mode then return end
    local cand = ctx:get_selected_candidate()
    if not cand then return end
    local owned = s.panel and has_panel(ctx)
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
    local one, two = prefixes(s)
    local db = one and database(s)
    if db then
        for _, prefix in ipairs({one, two}) do
            local key = prefix .. cand.text
            local value = db:fetch(key)
            if value then
                write_count(db, key, -math.min(max_count, math.abs(count(value)) + 1), value)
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
    for key, pair in pairs(undo.writes) do
        local db = s.store.db
        if db:fetch(key) == pair[2] then
            if pair[1] then db:update(key, pair[1]) else db:erase(key) end
            revision = revision + 1
        end
    end
    s.prev, s.one, s.two = undo.prev, undo.one, undo.two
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
    if env.update then
        env.update:disconnect()
        env.update = nil
    end
    reset(s)
    if ctx.input == "" and has_panel(ctx) then ctx:clear() end
    -- 同步器枚举本机已有的 .userdb，首次开启后即可接收其他设备的学习记录。
    if mode then database(s) end
    if mode == post then
        -- 在原生 Compose 之前插入空分段，只有弹出预测需要逐次接收更新。
        env.update = ctx.update_notifier:connect(function(c) on_update(s, c) end, 0)
    end
end

local P, T, F = {}, {}, {}
function P.init(env)
    attach(env)
    env.enable_predict_space = env.engine.schema.config:get_bool("super_processor/enable_predict_space") ~= false
    local s, ctx = env.state, env.engine.context
    env.commit = ctx.commit_notifier:connect(function(c) on_commit(s, c, env) end)
    env.delete = ctx.delete_notifier:connect(function(c) on_delete(s, c) end)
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

function P.func(key, env)
    local s, ctx = env.state, env.engine.context
    if not s.mode then return result.kNoop end
    if s.refresh then
        s.refresh = false
        ctx:refresh_non_confirmed_composition()
    end
    if key:release() then return result.kNoop end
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
    for _, conn in pairs({env.commit, env.delete, env.update, env.option}) do conn:disconnect() end
    local s = env.state
    local store = s.store
    if store then
        s.store = nil
        store.users = store.users - 1
        if store.users == 0 then
            -- 先回收借用库的游标，再释放句柄，让原生同步器可以立即打开该库。
            if store.has_verses ~= nil then collectgarbage("collect") end
            stores[s.name] = nil
            store.db = nil
            collectgarbage("collect")
        end
    end
    reset(s)
    env.state = nil
end

T.init = attach
function T.func(input, seg, env)
    local menu = env.state.panel
    if input == "" and menu and seg:has_tag(tag) then
        for _, item in ipairs(menu) do yield(Candidate("predict", seg.start, seg._end, item.text, "")) end
    end
end

local function word_length(cand, last)
    if cand._end == last and eligible[cand.type] then return han_length(cand.text) end
end

-- 先收集同段中最短词的槽位。post 也保存同码候选快照供学习，但沿用输入时的顺序。
local function rank_window(s, window, one, two, last)
    local lengths, length = {}, s.number and 1 or nil
    for i, cand in ipairs(window) do
        local n = word_length(cand, last)
        lengths[i] = n
        if n and not s.number and (not length or n < length) then length = n end
    end
    if s.mode == post and not s.number then
        local snap = {one = one, two = two, words = {}, size = 0}
        for i, cand in ipairs(window) do
            if length and lengths[i] == length then
                local word = cand.text
                if not snap.words[word] then
                    snap.words[word] = true
                    snap.size = snap.size + 1
                    snap.front = snap.front or word
                end
            end
        end
        s.snapshot = snap
        return
    end
    local db = database(s)
    if not db then s.snapshot = nil; return end
    -- 只复用上一次窗口里的纯数据，缓存上限就是 window_size。
    local previous = s.snapshot
    if previous and (previous.one ~= one or previous.two ~= two or previous.revision ~= revision) then
        previous = nil
    end
    local snap = {one = one, two = two, words = {}, known = 0, revision = revision}
    s.snapshot = snap
    local entries, slots = {}, {}
    for i, cand in ipairs(window) do
        if length and lengths[i] == length then
            local word = cand.text
            local score = snap.words[word] or (previous and previous.words[word])
            if not score then
                score = {math.max(0, count(db:fetch(one .. word))),
                         two and math.max(0, count(db:fetch(two .. word))) or 0}
            end
            local a, b = score[1], score[2]
            if not snap.words[word] and (a > 0 or b > 0) then snap.known = snap.known + 1 end
            snap.words[word] = score
            entries[#entries + 1] = {cand = cand, a = a, b = b, i = i, classifier = s.number and s.classifiers[word] or false}
            slots[#slots + 1] = i
        end
    end
    if #entries == 0 then return end
    table.sort(entries, function(x, y)
        if x.classifier ~= y.classifier then return x.classifier end
        if x.b ~= y.b then return x.b > y.b end
        if x.a ~= y.a then return x.a > y.a end
        return x.i < y.i
    end)
    for i, entry in ipairs(entries) do window[slots[i]] = entry.cand end
    snap.front = entries[1].cand.text
end

F.init = attach
function F.func(input, env)
    local s, ctx = env.state, env.engine.context
    local one, two = prefixes(s)
    local code = ctx.input
    local flip = s.fallback and code ~= "" and code == s.reverted
    if s.mode and code ~= "" and (one or flip) and not wanxiang.is_special_mode(ctx) then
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
            rank_window(s, window, one, two, #code)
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
