-- 万象拼音 · 自定义短语与简码前置
-- @amzxyz https://github.com/amzxyz/rime-wanxiang
-- 需通过两个方案分别生成词典及对应 prism：自定义短语置顶，简码按位置灵活插入。
-- 实现了任意26、14、17、18、9键都能还原实际的编码，如九键则能避免了数字暴露，共用字母编码词库
-- 保存到 lua/wanxiang/custom_phrase.lua，挂接：lua_filter@*wanxiang.custom_phrase
-- 自定义短语，用来置顶
-- custom_phrase:
--   dictionary: custom_phrase
--   prism: wanxiang_phrase_t9
--   enable_user_dict: false
--   enable_completion: false
--   always_show_comments: true
--   spelling_hints: 50
--
-- 自定义简码，用来游走在候选任意位置（自定义短语优先）
-- abbrev_phrase:
--   dictionary: wanxiang_abbrev
--   prism: wanxiang_abbrev_t9
--   enable_user_dict: false
--   enable_completion: false
--   always_show_comments: true
--   spelling_hints: 50
--   insert_position: 2
--   max_candidates: 1
--
-- switches:
--   - name: abbrev
--     states: [简码关, 简码开]

local wanxiang = require("wanxiang/wanxiang")

local M = {}

local function passthrough(input)
    for cand in input:iter() do yield(cand) end
end

local function whole_phrase(cand, input_end)
    if cand.type == "sentence" or cand.start ~= 0 or cand._end ~= input_end
        or cand.text == "" then
        return nil
    end
    local source = cand:get_genuine() or cand
    if source.type == "sentence" then return nil end
    return source
end

local function original_preedit(cand, source)
    local comment = source.comment
    if comment and comment ~= "" then return comment end
    local preedit = cand.preedit
    if preedit and preedit ~= "" then return preedit end
    return source.preedit or ""
end

local function prepare_candidate(cand, source, candidate_type)
    local preedit = original_preedit(cand, source)
    if candidate_type == "custom_phrase" then
        source.type = candidate_type
        source.preedit = preedit
        source.comment = ""
        cand.type = candidate_type
        cand.preedit = preedit
        cand.comment = ""
        return cand
    end
    local result = Candidate(candidate_type, cand.start, cand._end, cand.text, "")
    result.preedit = preedit
    result.quality = cand.quality
    return result
end

function M.init(env)
    local config = env.engine.schema.config
    env.insert_position = math.max(1, config:get_int("abbrev_phrase/insert_position") or 2)
    env.max_candidates = math.max(0, config:get_int("abbrev_phrase/max_candidates") or 3)
    env.page_size = env.engine.schema.page_size
    local promote = config:get_list("abbrev/promote_on_types")
    env.promote_types = {}
    if promote then
        for i = 0, promote.size - 1 do
            local value = promote:get_value_at(i)
            local candidate_type = value and value:get_string()
            if candidate_type and candidate_type ~= "" then
                env.promote_types[candidate_type] = true
            end
        end
    else
        local candidate_type = config:get_string("abbrev/promote_on_types")
        env.promote_types = candidate_type and candidate_type ~= "" and { [candidate_type] = true }
            or { table = true, user_table = true, completion = true }
    end
    if not next(env.promote_types) then env.promote_types = nil end
    env.custom_translator = Component.Translator(env.engine, "custom_phrase", "script_translator")
    env.abbrev_translator = nil
end

function M.func(input, env)
    local context = env.engine.context
    local code = context.input or ""
    local composition = context.composition
    if code == "" or not composition or composition:empty() then
        passthrough(input)
        return
    end
    local seg = composition:back()
    local input_end = #code
    if not seg or seg.start ~= 0 or seg._end ~= input_end then
        passthrough(input)
        return
    end

    local input_type = wanxiang.get_input_method_type(env)
    local abbrev_enabled =
        context:get_option("abbrev")
        and env.max_candidates > 0
        and input_type ~= "pinyin"
    local reserved = {}
    local custom = {}

    local custom_translation = env.custom_translator and env.custom_translator:query(code, seg)
    if custom_translation then
        for cand in custom_translation:iter() do
            local source = whole_phrase(cand, input_end)
            if source and cand.text and cand.text ~= "" and not reserved[cand.text] then
                reserved[cand.text] = true
                custom[#custom + 1] = prepare_candidate(cand, source, "custom_phrase")
            end
        end
    end

    local selected = {}
    local abbrev_loaded = false
    local function load_abbrev()
        if abbrev_loaded then return end
        abbrev_loaded = true
        if not abbrev_enabled then return end

        if not env.abbrev_translator then
            env.abbrev_translator = Component.Translator(env.engine, "abbrev_phrase", "script_translator")
        end

        local translation = env.abbrev_translator and env.abbrev_translator:query(code, seg)
        if not translation then return end

        local seen = {}
        for cand in translation:iter() do
            local source = whole_phrase(cand, input_end)
            local text = cand.text
            if source and text and text ~= "" and not seen[text] and not reserved[text] then
                seen[text] = true
                selected[#selected + 1] = prepare_candidate(cand, source, "abbrev")
            end
        end
    end

    for i = 1, #custom do yield(custom[i]) end
    local emitted = #custom
    local abbrev_done = false

    local function emit_abbrev(full_mode)
        if abbrev_done then return end
        abbrev_done = true
        load_abbrev()
        local n = #selected
        if not full_mode and n > env.max_candidates then
            n = env.max_candidates
        end
        for i = 1, n do
            emitted = emitted + 1
            yield(selected[i])
        end
    end

    local function emit_original(cand)
        if not reserved[cand.text] then
            emitted = emitted + 1
            yield(cand)
        end
    end

    local function is_correction(cand)
        return cand.is_correction and cand.start == 0 and cand._end == input_end
    end

    local next_candidate, translation = input:iter()
    local cand = next_candidate(translation)
    local has_original = cand ~= nil
    if abbrev_enabled and cand and env.promote_types
        and (is_correction(cand) or env.promote_types[cand.type]) then
        load_abbrev()
        if #selected > 0 then
            -- 在首屏内保留同码纠错，再插入简码，遇到正常候选即停止前移。
            local deferred = {}
            for _ = 1, env.page_size do
                if not cand then break end
                if is_correction(cand) then
                    emit_original(cand)
                elseif env.promote_types[cand.type] then
                    deferred[#deferred + 1] = cand
                else
                    break
                end
                cand = next_candidate(translation)
            end
            if #deferred > 0 then
                emit_abbrev(true)
                for i = 1, #deferred do emit_original(deferred[i]) end
            end
        end
    end

    while cand do
        if not abbrev_done and emitted >= env.insert_position - 1 then
            emit_abbrev(false)
        end
        emit_original(cand)
        cand = next_candidate(translation)
    end

    emit_abbrev(not has_original)
end

local function release_translator(translator)
    if translator then
        translator:disconnect()
    end
end

function M.fini(env)
    release_translator(env.custom_translator)
    release_translator(env.abbrev_translator)
    env.custom_translator = nil
    env.abbrev_translator = nil
end

return M
