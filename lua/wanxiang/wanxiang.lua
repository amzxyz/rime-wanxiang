---@diagnostic disable: undefined-global

-- 万象的一些共用工具函数
local wanxiang = {}

-- x-release-please-start-version

wanxiang.version = "v19.0.0"

-- x-release-please-end

-- 全局内容
---@alias PROCESS_RESULT ProcessResult
wanxiang.RIME_PROCESS_RESULTS = {
    kRejected = 0, -- 表示处理器明确拒绝了这个按键，停止处理链但不返回 true
    kAccepted = 1, -- 表示处理器成功处理了这个按键，停止处理链并返回 true
    kNoop = 2,     -- 表示处理器没有处理这个按键，继续传递给下一个处理器
}

-- 第二项为 true 表示移动端，false 表示桌面端。跨平台前端留空，按运行环境判断。
-- 万象新端的 distribution_code_name 统一用 wanxiang-ime-<平台>，平台名用小写。
local frontends = {
    ["wanxiang-ime-windows"] = {"万象输入法（Windows）", false},
    ["wanxiang-ime-android"] = {"万象输入法（Android）", true},
    ["wanxiang-ime-macos"] = {"万象输入法（macOS）", false},
    ["wanxiang-ime-ios"] = {"万象输入法（iOS）", true},
    ["wanxiang-ime-linux"] = {"万象输入法（Linux）", false},
    ["中州鹅"] = {"中州鹅", true},
    trime = {"同文输入法", true},
    lyraime = {"灵韵输入法", true},
    hamster = {"仓输入法", true},
    hamster3 = {"元书输入法", true},
    xime = {"曦码输入法"}, kime = {"曦码输入法", true},
    ["xime yao"] = {"曦码·曜"}, ximeche = {"曦码·澈"},
    rimes = {"犀术输入法"}, rimes_ios = {"犀术输入法", true},
    rabbit = {"玉兔毫"},
    weasel = {"小狼毫"}, squirrel = {"鼠须管"}, cobra = {"元书输入法（桌面）"},
    ["fcitx-rime"] = {"小企鹅输入法"}, ["ibus-rime"] = {"IBus Rime"},
}

-- 旧版前端仍能识别。没有安装 ID 时，沿用旧标识计算统计设备编号。
local legacy_codes = {
    ["wanxiang-ime-windows"] = "wanxiang-ime",
    ["wanxiang-ime-android"] = "wanxiang.pinyin.ime",
}
for code, legacy in pairs(legacy_codes) do
    frontends[legacy] = frontends[code]
end

local function mobile_path(path)
    return path:match("^/data/user/%d+/") or path:match("^/data/user_de/%d+/")
        or path:match("^/data/data/") or path:match("^/data/storage/") or path:match("^/data/media/%d+/")
        or path:match("^/sdcard/") or path:match("^/mnt/sdcard/") or path:match("^/storage/emulated/")
        or path:match("^/storage/self/primary/") or path:match("^/storage/%x%x%x%x%-%x%x%x%x/")
        or path:match("^/private/var/mobile/") or path:match("^/var/mobile/")
        or path:match("^/private/var/containers/") or path:match("^/var/containers/")
        or path:find("/library/developer/coresimulator/devices/", 1, true)
end

---@class WanxiangFrontend
---@field name string
---@field stats_code string 仅用于输入统计的备用设备编号
---@field mobile boolean
---@field special_desktop boolean

---@type WanxiangFrontend?
local frontend

---@return WanxiangFrontend
function wanxiang.get_frontend_info()
    if frontend then return frontend end
    local raw = rime_api.get_distribution_code_name()
    -- 一些 Cobra 版本在标识末尾带有零宽空格。
    local code = (raw or ""):lower():gsub("\226\128\139", ""):match("^%s*(.-)%s*$")
    local declared = rime_api.get_distribution_name and rime_api.get_distribution_name() or ""
    local user = (rime_api.get_user_data_dir() or ""):lower()
    local shared = (rime_api.get_shared_data_dir() or ""):lower()
    local entry = frontends[code] or frontends[declared:lower()]
    local mobile = entry and entry[2]
    if mobile == nil then
        local system = jit and jit.os and jit.os:lower()
        mobile = mobile_path(user) or mobile_path(shared) or system == "android" or system == "ios"
            or (os.getenv and os.getenv("ANDROID_ROOT") == "/system")
    end
    local name = entry and entry[1]
    if not name then
        if declared ~= "" and declared:lower() ~= "rime" and declared:lower() ~= "default" then
            name = declared
        elseif user:find("app.flytype.hmos.bim", 1, true) or shared:find("app.flytype.hmos.bim", 1, true) then
            name = "超越输入法"
        else
            name = code ~= "" and code ~= "default" and raw or "Rime"
        end
    end
    frontend = {
        name = name,
        stats_code = legacy_codes[code] or raw or "rime",
        mobile = not not mobile,
        special_desktop = not mobile and (code == "squirrel" or code == "cobra"
            or (code == "fcitx-rime" and shared:find("/library/", 1, true) ~= nil)),
    }
    return frontend
end

function wanxiang.is_mobile_device()
    return wanxiang.get_frontend_info().mobile
end

function wanxiang.is_special_desktop()
    return wanxiang.get_frontend_info().special_desktop
end

-- 普通数字键和数字小键盘共用 0 到 9 的值。
function wanxiang.key_digit(code)
    if code >= 0x30 and code <= 0x39 then return code - 0x30 end
    if code >= 0xffb0 and code <= 0xffb9 then return code - 0xffb0 end
end

---@class WanxiangPredictionKeyEnv: Env
---@field enable_predict_space boolean?

---只在带 prediction 标签的空分段调用。
---@param key KeyEvent
---@param env WanxiangPredictionKeyEnv
---@param ctx Context
---@param seg Segment
---@return ProcessResult
function wanxiang.handle_prediction_key(key, env, ctx, seg)
    local result = wanxiang.RIME_PROCESS_RESULTS
    local mods = key.modifier
    -- Caps Lock 和 Num Lock 不改变空格和数字的用途。
    if mods ~= 0 and mods ~= 2 and mods ~= 16 and mods ~= 18 then return result.kNoop end
    local digit = wanxiang.key_digit(key.keycode)
    if key.keycode == 0x20 then
        if wanxiang.is_mobile_device() and env.enable_predict_space then
            -- 移动端空格直接上屏并收起联想菜单。
            env.engine:commit_text(" ")
            ctx:clear()
            return result.kAccepted
        end
    elseif digit then
        if wanxiang.is_mobile_device() then
            -- 移走空分段，原按键继续走 speller 或直接输入。
            ctx.composition:pop_back()
        else
            -- 九键 speller 先于 selector 运行，在此按当前页选择，0 对应第十项。
            local size = env.engine.schema.page_size
            local offset = (digit + 9) % 10
            if offset < size then
                ctx:select(seg.selected_index - seg.selected_index % size + offset)
            end
            return result.kAccepted
        end
    end
    return result.kNoop
end

--- 检测是否为万象专业版
---@param env Env
---@return boolean
function wanxiang.is_pro_scheme(env)
    return env.engine.schema.schema_id == "wanxiang_pro"
end

-- 以 `tag` 方式检测是否处于反查模式
function wanxiang.is_in_radical_mode(env)
    local seg = env.engine.context.composition:back()
    return seg and (
        seg:has_tag("wanxiang_reverse")
    ) or false
end

---判断是否在命令模式
---@param context Context | nil
---@return boolean
function wanxiang.is_function_mode(context)
    if not context or not context.composition or context.composition:empty() then
        return false
    end

    local seg = context.composition:back()
    if not seg then return false end

    return seg:has_tag("number") or  -- number_translator.lua 数字金额转换 R+数字
        seg:has_tag("unicode") or    -- unicode.lua 输出 Unicode 字符 U+小写字母或数字
        --seg:has_tag("punct") or      -- 标点符号 全角半角提示
        seg:has_tag("calculator") or -- super_calculator.lua V键计算器
        seg:has_tag("shijian")       -- shijian.lua 时间日期相关功能
end

---@param context Context | nil
---@return boolean
function wanxiang.is_special_mode(context)
    if not context or not context.composition or context.composition:empty() then
        return false
    end

    local seg = context.composition:back()
    if not seg then return false end

    return seg:has_tag("number") or  -- number_translator.lua 数字金额转换 R+数字
        seg:has_tag("unicode") or    -- unicode.lua 输出 Unicode 字符 U+小写字母或数字
        seg:has_tag("punct") or      -- 标点符号 全角半角提示
        seg:has_tag("calculator") or -- super_calculator.lua V键计算器
        seg:has_tag("shijian") or    -- shijian.lua 时间日期相关功能
        seg:has_tag("super_symbol") or    -- 超级符号
        seg:has_tag("wanxiang_reverse")
end

---页缓存需要独立的候选快照，显示用的 preedit 和 quality 也要保留。
---@param candidate Candidate
---@return Candidate
function wanxiang.clone_candidate(candidate)
    local copy = Candidate(candidate.type, candidate.start, candidate._end, candidate.text, candidate.comment or "")
    copy.preedit = candidate.preedit
    copy.quality = candidate.quality
    return copy
end

---只清除连续的数组元素，保留表供下一轮复用。
---@param items table?
function wanxiang.clear_array(items)
    if not items then return end
    for i = #items, 1, -1 do items[i] = nil end
end

---@param items table?
function wanxiang.clear_map(items)
    if not items then return end
    for key in pairs(items) do items[key] = nil end
end

---判断文件是否存在
function wanxiang.file_exists(filename)
    local file = io.open(filename, "r")
    if not file then return false end
    file:close()
    return true
end

---统计包含部首，预测学习只接受汉字。调用方已有码位时无需重新解码 UTF-8。
---@param codepoint integer
---@param include_radicals? boolean
---@return boolean
function wanxiang.is_han_codepoint(codepoint, include_radicals)
    return (codepoint >= 0x4E00 and codepoint <= 0x9FFF)   -- Basic
        or (codepoint >= 0x3400 and codepoint <= 0x4DBF)  -- Ext A
        or (codepoint >= 0x20000 and codepoint <= 0x2A6DF) -- Ext B
        or (codepoint >= 0x2A700 and codepoint <= 0x2EE5F) -- Ext C–F、I 连续
        or (codepoint >= 0x30000 and codepoint <= 0x323AF) -- Ext G–H 连续
        or (codepoint >= 0xF900  and codepoint <= 0xFAFF)  -- Compatibility
        or (codepoint >= 0x2F800 and codepoint <= 0x2FA1F) -- Compatibility Supplement
        or (include_radicals == true and codepoint >= 0x2E80 and codepoint <= 0x2FDF)
end

---@param text string
---@return boolean
function wanxiang.IsChineseCharacter(text)
    return wanxiang.is_han_codepoint(utf8.codepoint(text), true)
end

-- 辅助函数：检测路径是否为绝对路径（以 / 或盘符开头）
local function is_absolute_path(path)
    if not path then return false end
    local first = path:sub(1, 1)
    return first == "/" or first == "\\" or path:match("^[a-zA-Z]:[\\/]") ~= nil
end

---优先使用用户目录，其次使用共享目录。
---@param filename string 相对路径
---@return string?
function wanxiang.get_filename_with_fallback(filename)
    local _path = filename:gsub("^[\\/]+", "")
    local user_dir = rime_api.get_user_data_dir()
    
    if not is_absolute_path(user_dir) then
        return filename
    end

    local user_path = user_dir .. "/" .. _path
    if wanxiang.file_exists(user_path) then
        return user_path
    end

    local shared_dir = rime_api.get_shared_data_dir()
    
    if not is_absolute_path(shared_dir) then
        return filename
    end
    local shared_path = shared_dir .. "/" .. _path
    if wanxiang.file_exists(shared_path) then
        return shared_path
    end
    return nil
end

---@param filename string 相对路径
---@param mode? openmode
---@return file*? file
---@return fun() close
---@return string? err
function wanxiang.load_file_with_fallback(filename, mode)
    mode = mode or "r" -- 默认读取模式

    local _filename = wanxiang.get_filename_with_fallback(filename)

    local file, err
    local function close()
        if not file then return end
        file:close()
        file = nil
    end

    if _filename then
        file, err = io.open(_filename, mode)
    end

    return file, close, err
end

local USER_ID_DEFAULT = "unknown"
---作为「小狼毫」和「仓」 `rime_api.get_user_id()` 的一个 workaround
---详见：
---1. https://github.com/rime/weasel/pull/1649
---2. https://github.com/rime/librime/issues/1038
---@return string
function wanxiang.get_user_id()
    local user_id = rime_api.get_user_id()
    if user_id ~= USER_ID_DEFAULT then return user_id end

    local user_data_dir = rime_api.get_user_data_dir()
    local installation_path = user_data_dir .. "/installation.yaml"
    local installation_file, _ = io.open(installation_path, "r")
    if not installation_file then return user_id end

    for line in installation_file:lines() do
        local key, value = line:match('^([^#:]+):%s+"?([^"]%S+[^"])"?')
        if key == "installation_id" then
            user_id = value
            break
        end
    end

    installation_file:close()
    return user_id
end
---@class WanxiangRegexMatcher
---@field projection Projection
---@field pattern string

-- Projection 没有直接暴露 bool match 接口；这里用单条 erase 规则把
-- “完整匹配 / 不匹配”映射为“空字符串 / 原字符串”。
-- matcher 在初始化时构建一次，热路径只执行已编译正则的匹配。
-- 此做法缘起规避直接暴露的接口在一些Linux机型上导致fcitx5异常退出，但其缓存初始化的做法其实在性能上更优。
local REGEX_DELIMITERS = { "#", "%", ";", "~", "|", "@", "/", "!", ",", "=", "_" }

---@param pattern string
---@return WanxiangRegexMatcher|nil matcher
---@return string|nil error_message
function wanxiang.compile_regex(pattern)
    if type(pattern) ~= "string" or pattern == "" then
        return nil, "pattern must be a non-empty string"
    end

    local delimiter = nil
    for _, candidate in ipairs(REGEX_DELIMITERS) do
        if not pattern:find(candidate, 1, true) then
            delimiter = candidate
            break
        end
    end

    if not delimiter then
        return nil, "pattern contains every supported projection delimiter"
    end

    local projection = Projection()
    local rule = "erase" .. delimiter .. pattern .. delimiter
    local ok, loaded = pcall(function()
        return projection:load({ rule })
    end)

    if not ok then
        return nil, tostring(loaded)
    end
    if not loaded then
        return nil, "projection rejected pattern: " .. pattern
    end

    return {
        projection = projection,
        pattern = pattern,
    }
end

---@param matcher WanxiangRegexMatcher|nil
---@param input string
---@return boolean
function wanxiang.regex_matches(matcher, input)
    if not matcher or not matcher.projection or type(input) ~= "string" then
        return false
    end

    -- erase 匹配成功和“空输入未匹配”都会得到空字符串，因此该兼容层
    -- 明确只用于当前两处非空编码匹配场景。
    if input == "" then
        return false
    end

    return matcher.projection:apply(input, true) == ""
end

wanxiang.INPUT_METHOD_MARKERS = {
    ["Ⅰ"] = "pinyin",   -- 全拼
    ["Ⅱ"] = "zrm",      -- 自然码双拼
    ["Ⅲ"] = "flypy",    -- 小鹤双拼
    ["Ⅳ"] = "mspy",     -- 微软双拼
    ["Ⅴ"] = "sogou",    -- 搜狗双拼
    ["Ⅵ"] = "abc",      -- 智能ABC双拼
    ["Ⅶ"] = "ziguang",  -- 紫光双拼
    ["Ⅷ"] = "pyjj",     -- 拼音加加
    ["Ⅸ"] = "gbpy",     -- 国标双拼
    ["Ⅺ"] = "zrlong",   -- 自然龙
    ["Ⅻ"] = "hxlong",   -- 汉心龙
    ["Ⅿ"] = "ltsp",     -- 蓝天双拼
    ["Ⅼ"] = "lxsq",     -- 乱序17
    ["Ⅽ"] = "dnsp",    -- 大牛双拼
    ["Ⅾ"] = "sdpy",     -- 首道双拼
    ["ⅲ"] = "ⅲ",        -- 间接辅助标记
    ["ⅱ"] = "t9",       -- 拼音九键
    ["Ⅹ"] = "wxsp",     -- 万象双拼

--ↀ  --备用名额不多了，谁再发明双拼掂量一下必要性。。。
--ↁ
--ↂ
}

-- 固定检测顺序，避免使用 pairs() 时顺序不确定。
-- “ⅲ”属于辅助标记，单独检测，不放入正常输入类型顺序。
local INPUT_METHOD_MARKER_ORDER = {
    "Ⅰ", "Ⅱ", "Ⅲ", "Ⅳ", "Ⅴ", "Ⅵ", "Ⅶ", "Ⅷ",
    "Ⅸ", "Ⅹ", "Ⅺ", "Ⅻ", "Ⅿ", "Ⅼ", "Ⅽ", "Ⅾ", "ⅱ",
}

local INPUT_METHOD_MD_MARKER = "ⅲ"

--- 返回形式：
---   id
---   id, "ⅲ"  -- 命中辅助标记时
---@param env Env
---@return string id
---@return string|nil md
function wanxiang.get_input_method_type(env)
    local config = env.engine.schema.config
    local prism = config:get_string("translator/prism")
    local group = prism and prism:match("^%$%{([%w_-]+)%}$")
    local selected = group and env.engine.context:get_setting_value(group)
        or (not group and prism and prism:sub(1, 1) == "$" and config:get_resource("translator/prism")) or ""
    if selected ~= "" then
        -- 共键 Prism 使用独立资源名，输入方式仍取原拼写类型。
        local input_type = selected:gsub("_1[48]key$", "")
        local dictionary = config:get_resource("translator/dictionary")
        local algebra = dictionary and config:get_list("build/$" .. dictionary .. "/prism/$" .. selected)
        algebra = algebra or config:get_list("speller/algebra")
        if algebra then
            for i = 0, algebra.size - 1 do
                local value = algebra:get_value_at(i)
                local rule = value and value:get_string()
                if rule and rule:find(INPUT_METHOD_MD_MARKER, 1, true) then
                    return input_type, INPUT_METHOD_MD_MARKER
                end
            end
        end
        return input_type
    end

    -- 未声明 input_types 的独立方案仍按其 speller/algebra 标记识别。
    local algebra = config:get_list("speller/algebra")
    if not algebra then return "unknown" end

    local result_id = "unknown"
    local md = nil

    for i = 0, algebra.size - 1 do
        local value = algebra:get_value_at(i)
        local rule = value and value:get_string()

        if rule then
            if not md and rule:find(INPUT_METHOD_MD_MARKER, 1, true) then
                md = INPUT_METHOD_MD_MARKER
            end

            if result_id == "unknown" then
                for j = 1, #INPUT_METHOD_MARKER_ORDER do
                    local symbol = INPUT_METHOD_MARKER_ORDER[j]

                    if rule:find(symbol, 1, true) then
                        result_id = wanxiang.INPUT_METHOD_MARKERS[symbol]
                        break
                    end
                end
            end

            if result_id ~= "unknown" and md then break end
        end
    end

    if md then return result_id, md end
    return result_id
end

-- Resolve a fixed AUX group or the currently selected auxiliary type.
function wanxiang.get_aux_group(env)
    local config = env.engine.schema.config
    local group = config:get_string("translator/aux")
    local setting = group and group:match("^%$%{([%w_-]+)%}$")
    if not setting then return config:get_resource("translator/aux") end
    local selected = env.engine.context:get_setting_value(setting)
    return selected ~= "" and selected or nil
end

return wanxiang
