local wanxiang = require("wanxiang/wanxiang")

-- librime 造句时逐词累加词条权重和语法分。没有语法插件或没有命中
-- 搭配时，每个词的语法分都是固定值，比较均值可以排除分词数的影响。
local function sentence_score(translator, code)
    local segment = Segment(0, #code)
    segment.tags = Set{"abc"}
    local translation = translator:query(code, segment)
    if not translation then return end
    for cand in translation:iter() do
        -- 已经收录为整词的输入不参与比较。
        local sentence = cand:get_genuine():to_sentence()
        if not sentence or sentence.entrys_size < 2 then return end
        local weight = sentence.weight
        for _, word in ipairs(sentence.entrys) do
            weight = weight - word.weight
        end
        return weight / sentence.entrys_size
    end
end

-- “他去哪里”“我不乐意”在全拼和常用双拼中同码，以下布局需要单独转写。
local function check_scores(translator, env)
    local layout = wanxiang.get_input_method_type(env)
    local codes = {
        lxsq = {"thqdnhlj", "wxbdlwyj"},
        wxsp = {"tdqonulw", "wqbjlryt"},
        zrlong = {"tlqfnmlg", "wibhliyt"},
        hxlong = wanxiang.is_pro_scheme(env) and {"oeahyvdf", "gjiidrjl"} or {"OEAHYVDF", "GJIIDRJL"},
    }
    local baseline
    for _, code in ipairs(codes[layout] or {"taqunali", "wobuleyi", "wobukeqi", "wobulini"}) do
        local score = sentence_score(translator, code)
        if score then
            if baseline and math.abs(score - baseline) > 0.0001 then return true end
            baseline = score
        end
    end
    return false
end

local function grammar_status(env)
    local config = env.engine.schema.config
    local language = config:get_string("grammar/language")
    if not language or language == "" then return "未配置语法模型" end
    local filename = language .. ".gram"

    -- 仅在查询版本时创建，释放后再输出候选。旧版绑定缺少接口时保留原有 /wx 功能。
    if Component and Component.ScriptTranslator and config:get_bool("grammar_check/enable_user_dict") == false then
        local probe = Component.ScriptTranslator(env.engine, "grammar_check", "script_translator")
        if probe then
            local ok, matched = pcall(check_scores, probe, env)
            probe:disconnect()
            if ok and matched then return "模型自检通过 · " .. filename end
        end
    end

    local file, close = wanxiang.load_file_with_fallback(filename, "rb")
    if not file then return "模型缺失或不可读 · " .. filename end
    local magic = "Rime::Grammar/"
    local header = file:read(#magic)
    close()
    if header ~= magic then return "模型格式异常 · " .. filename end
    return "模型状态未确认 · " .. filename
end

-- 输入 /wx 查看版本、语法模型状态和项目网址
local function translator(input, seg, env)
    if input == "/wx" then
        -- 判断是否为专业版
        local version_prefix = wanxiang.is_pro_scheme(env) and "增强版" or "标准版"

        -- 自检结果只显示在版本注释中，不改变上屏文字和候选顺序。
        local ok, status = pcall(grammar_status, env)
        local comment = "〔" .. (ok and status or "模型状态未确认") .. "〕"
        yield(Candidate("version", seg.start, seg._end, version_prefix .. wanxiang.version, comment))

        -- 候选2: GitHub 国际
        yield(Candidate("url", seg.start, seg._end, "https://github.com/amzxyz/rime-wanxiang", "〔国际〕"))

        -- 候选3: CNB 国内
        yield(Candidate("url", seg.start, seg._end, "https://cnb.cool/amzxyz/rime-wanxiang", "〔国内〕"))

        -- 候选4: 项目文档
        yield(Candidate("url", seg.start, seg._end, "https://amzxyz.github.io/rime-wanxiang/", "〔文档〕"))
    end
end

return translator