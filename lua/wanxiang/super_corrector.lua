-- 万象拼音 · 纯 Lua 26 键全拼盲打死码纠错滤镜
-- 仅在 Base (wanxiang) 与 Lite (wanxiang_lite) 的 26 键全拼模式下生效；
-- Pro / Pure / 双拼 / 18 键 / 14 键 / 9 键 / T9 自动零开销退避。
-- 出厂默认关闭（opt-in），首次开启且遇到合法长度段时全量懒初始化。
-- Stage 0 零分配门禁前移至 M.tags_match，95%+ 正常击键零协程直通。

local wanxiang = require("wanxiang/wanxiang")
local M = {}

local sub, byte, char, find, lower = string.sub, string.byte, string.char, string.find, string.lower
local gmatch, gsub, max, min, sort, concat = string.gmatch, string.gsub, math.max, math.min, table.sort, table.concat
local pcall, type, utf8_codes, utf8_len = pcall, type, utf8 and utf8.codes, utf8 and utf8.len

local MAX_SYL_LEN, INF_SYL, FIX_CACHE_LIMIT, OMIT_BUCKET_CAP = 6, 99, 16, 6
-- 校准到 librime 对数权重尺度（ln(freq) - ln(1e8) + credibility）
local W_EARLY_STOP   = -8.5   -- Top 0.3% 超高频强词，可安全提前跨层早停
local W_STRONG_SOFT  = -10.5  -- soft_prefix 乱序 / 长尾英文补全 / aeo 强词门槛
local W_NEIGHBOR_SOFT = -8.5  -- soft_prefix 尾位水平邻键超高频门槛
local W_VALID_PHRASE = -16.5  -- 覆盖词库 Top 93% 正常词条（含常见四字成语）
local W_DBL_SENT_MIN = -36.0  -- double_error 造句最低可接受质量，防低权垃圾句

-- 422 合法全拼音节（严格对齐 dicts/zi.dict.yaml + base/lite 全拼，含 hm，不含 abbrev ng）
local SYLLABLES_RAW = concat({
    "a ai an ang ao ba bai ban bang bao bei ben beng bi bian biang biao bie bin bing bo bu ",
    "ca cai can cang cao ce cei cen ceng cha chai chan chang chao che chen cheng chi chong chou chu chua chuai chuan chuang chui chun chuo ci cong cou cu cuan cui cun cuo ",
    "da dai dan dang dao de dei den deng di dia dian diao die ding diu dong dou du duan dui dun duo e ei en eng er ",
    "fa fan fang fei fen feng fiao fo fou fu ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui gun guo ",
    "ha hai han hang hao he hei hen heng hm hong hou hu hua huai huan huang hui hun huo ji jia jian jiang jiao jie jin jing jiong jiu ju juan jue jun jv ",
    "ka kai kan kang kao ke kei ken keng kong kou ku kua kuai kuan kuang kui kun kuo la lai lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lue lun luo lv lve ",
    "ma mai man mang mao me mei men meng mi mian miao mie min ming miu mo mou mu na nai nan nang nao ne nei nen neng ni nian niang niao nie nin ning niu nong nou nu nuan nue nun nuo nv nve o ou ",
    "pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu qi qia qian qiang qiao qie qin qing qiong qiu qu quan que qun qv ran rang rao re ren reng ri rong rou ru rua ruan rui run ruo ",
    "sa sai san sang sao se sen seng sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui shun shuo si song sou su suan sui sun suo ",
    "ta tai tan tang tao te tei teng ti tian tiao tie ting tong tou tu tuan tui tun tuo wa wai wan wang wei wen weng wo wu xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun xv ",
    "ya yan yang yao ye yi yin ying yo yong you yu yuan yue yun yv za zai zan zang zao ze zei zen zeng zha zhai zhan zhang zhao zhe zhei zhen zheng zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo zi zong zou zu zuan zui zun zuo"
})

-- 物理 QWERTY 键盘分层邻键：水平同排（高发 3~5x）与跨排斜向分开建模
local QWERTY_HORIZ = {
    q="w", w="qe", e="wr", r="et", t="ry", y="tu", u="yi", i="uo", o="ip", p="o",
    a="s", s="ad", d="sf", f="dg", g="fh", h="gj", j="hk", k="jl", l="k",
    z="x", x="zc", c="xv", v="cb", b="vn", n="bm", m="n",
}
local QWERTY_DIAG = {
    q="a", w="as", e="ds", r="fd", t="gf", y="hg", u="jh", i="kj", o="lk", p="l",
    a="qwz", s="wexz", d="erfcx", f="rtgvc", g="tybv", h="yunb", j="uikmn", k="iolm", l="op",
    z="as", x="sd", c="df", v="fg", b="gh", n="hj", m="jk",
}

local EDIT_PRIOR = {
    single_transpose = 0.0,
    transpose = 0.0,
    cross_transpose = -0.4,
    tail_fallback = -1.0,
    repeat_del = -1.0,
    extra_row = -1.4,
    neighbor_row = -1.8,
    extra_diag = -2.0,
    omit_keep = -2.2,
    neighbor_diag = -2.5,
    omit_drop = -3.2,
    double_error = -3.5,
}
local VOWEL_SINGLE = { a = true, e = true, o = true }

local BASE_READY, NEIGHBOR_READY, OMIT_READY = false, false, false
local SYLLABLES_LIST, TRIE_FWD, TRIE_REV, IS_CONS_BYTE, A_ALL, EN_ABBREV, CHARSET_FILTER
local HORIZ_MATRIX, HORIZ_LIST, NEIGHBOR_MATRIX, NEIGHBOR_LIST, OMIT_INDEX

-- 无闭包 pcall 访问器（热路径 0 closure 分配）
local function safe_to_sentence(c) return c:to_sentence() end
local function safe_to_phrase(c) return c:to_phrase() end
local function safe_word_lengths(s) return s.word_lengths end
local function safe_weight(o) return o.weight end
local function safe_query(tr, qcode, qseg) return tr:query(qcode, qseg) end
local function safe_disconnect(o) o:disconnect() end
local function safe_set_tr_mode(tr, tail) tr.enable_completion, tr.strict_spelling = tail, not tail end
local function safe_proj_load(proj, rules) return proj:load(rules) end
local function safe_proj_apply(proj, s) return proj:apply(s, true) end

-- ============================================================================
-- 1. 全懒静态表初始化、用户模糊音同步与基础工具
-- ============================================================================

local function trie_insert(root, s, lo, hi, step, mark_pre)
    local node = root
    for k = lo, hi, step do
        if mark_pre and k ~= hi then node.pre = true end
        local b = byte(s, k)
        local nxt = node[b]
        if not nxt then nxt = {}; node[b] = nxt end
        node = nxt
    end
    node.syl = true
end

local function ensure_static_tables(need_neighbor, need_omit)
    if not BASE_READY then
        BASE_READY = true
        SYLLABLES_LIST, TRIE_FWD, TRIE_REV, IS_CONS_BYTE, EN_ABBREV = {}, {}, {}, {}, {}
        for syl in gmatch(SYLLABLES_RAW, "%S+") do
            SYLLABLES_LIST[#SYLLABLES_LIST + 1] = syl
            trie_insert(TRIE_FWD, syl, 1, #syl, 1, true)
            trie_insert(TRIE_REV, syl, #syl, 1, -1, false)
        end
        A_ALL = { a = true, e = true, o = true, zh = true, ch = true, sh = true, ng = true }
        local cons = "bpmfdtnlgkhjqxzcsryw"
        for i = 1, #cons do
            IS_CONS_BYTE[byte(cons, i)] = true
            A_ALL[sub(cons, i, i)] = true
        end
        local file, close_file = wanxiang.load_file_with_fallback("lua/data/en_abbrev.txt")
        if file then
            for line in file:lines() do
                if line ~= "" and byte(line, 1) ~= 35 then
                    local tab = find(line, "\t", 1, true)
                    local key = (tab and sub(line, 1, tab - 1) or line):match("^%s*(.-)%s*$")
                    if key and key ~= "" then EN_ABBREV[lower(key)] = true end
                end
            end
            close_file()
        end
        local ok, mod = pcall(require, "wanxiang/charset_filter")
        if ok and type(mod) == "table" then CHARSET_FILTER = mod end
    end

    if need_neighbor and not NEIGHBOR_READY then
        NEIGHBOR_READY = true
        HORIZ_MATRIX, HORIZ_LIST, NEIGHBOR_MATRIX, NEIGHBOR_LIST = {}, {}, {}, {}
        for k, hstr in pairs(QWERTY_HORIZ) do
            local kb = byte(k, 1)
            local hrow, hlist, nrow, nlist, seen = {}, {}, {}, {}, {}
            for i = 1, #hstr do
                local nb = byte(hstr, i)
                if not seen[nb] then
                    seen[nb], hrow[nb], nrow[nb] = true, true, true
                    hlist[#hlist + 1] = nb
                    nlist[#nlist + 1] = nb
                end
            end
            local dstr = QWERTY_DIAG[k] or ""
            for i = 1, #dstr do
                local nb = byte(dstr, i)
                if not seen[nb] then
                    seen[nb], nrow[nb] = true, true
                    nlist[#nlist + 1] = nb
                end
            end
            HORIZ_MATRIX[kb], HORIZ_LIST[kb] = hrow, hlist
            NEIGHBOR_MATRIX[kb], NEIGHBOR_LIST[kb] = nrow, nlist
        end
    end

    if need_omit and not OMIT_READY then
        OMIT_READY, OMIT_INDEX = true, {}
        local seen = {}
        for idx = 1, #SYLLABLES_LIST do
            local syl = SYLLABLES_LIST[idx]
            local slen = #syl
            if slen >= 2 then
                local b_init = byte(syl, 1)
                for k = 1, slen do
                    local sh = sub(syl, 1, k - 1) .. sub(syl, k + 1)
                    local key = sh .. "\0" .. syl
                    if not seen[key] then
                        seen[key] = true
                        local bucket = OMIT_INDEX[sh]
                        if not bucket then bucket = {}; OMIT_INDEX[sh] = bucket end
                        bucket[#bucket + 1] = { syl = syl, keep_init = (byte(sh, 1) == b_init) }
                    end
                end
            end
        end
        for _, bucket in pairs(OMIT_INDEX) do
            if #bucket > 1 then
                sort(bucket, function(a, b)
                    if a.keep_init ~= b.keep_init then return a.keep_init end
                    return a.syl < b.syl
                end)
            end
        end
    end
end

-- 同步用户 speller/algebra 中追加的模糊音（derive/fuzz，排除标准规则与带调规则）
-- 无模糊音时直接零拷贝共享全局 TRIE_FWD / TRIE_REV
local function build_env_tries(config)
    local algebra = config and config:get_list("speller/algebra")
    if not algebra or not Projection then return TRIE_FWD, TRIE_REV end

    local extra_projs = {}
    for i = 0, algebra.size - 1 do
        local val = algebra:get_value_at(i)
        local rule = val and val:get_string()
        if rule and (sub(rule, 1, 6) == "derive" or sub(rule, 1, 4) == "fuzz")
            and not find(rule, "\\d", 1, true)
            and not find(rule, "([nl])ve", 1, true)
            and not find(rule, "([jqxy])v", 1, true)
            and not find(rule, "([jqxy])u", 1, true)
            and not find(rule, "(.+)(\\d)", 1, true)
        then
            local proj = Projection()
            local ok, loaded = pcall(safe_proj_load, proj, { rule })
            if ok and loaded then extra_projs[#extra_projs + 1] = proj end
        end
    end
    if #extra_projs == 0 then return TRIE_FWD, TRIE_REV end

    local syl_set, list = {}, {}
    for i = 1, #SYLLABLES_LIST do
        local s = SYLLABLES_LIST[i]
        syl_set[s], list[i] = true, s
    end
    local added = 0
    for p = 1, #extra_projs do
        local proj, cur_n = extra_projs[p], #list
        for i = 1, cur_n do
            local ok, out = pcall(safe_proj_apply, proj, list[i])
            if ok and type(out) == "string" and #out >= 2 and #out <= MAX_SYL_LEN
                and not syl_set[out] and not find(out, "[^a-z]")
            then
                syl_set[out] = true
                list[#list + 1] = out
                added = added + 1
            end
        end
    end
    if added == 0 then return TRIE_FWD, TRIE_REV end

    local fwd, rev = {}, {}
    for i = 1, #list do
        local syl = list[i]
        trie_insert(fwd, syl, 1, #syl, 1, true)
        trie_insert(rev, syl, #syl, 1, -1, false)
    end
    return fwd, rev
end

-- 返回邻键蹭键等级：nil=非邻键，"row"=同排邻键，"diag"=斜向邻键
local function adj_neighbor_kind(s, n, i, bi)
    local hrow = HORIZ_MATRIX and HORIZ_MATRIX[bi]
    if hrow then
        if (i > 1 and byte(s, i - 1) ~= bi and hrow[byte(s, i - 1)])
            or (i < n and byte(s, i + 1) ~= bi and hrow[byte(s, i + 1)])
        then
            return "row"
        end
    end
    local nrow = NEIGHBOR_MATRIX and NEIGHBOR_MATRIX[bi]
    if nrow then
        if (i > 1 and byte(s, i - 1) ~= bi and nrow[byte(s, i - 1)])
            or (i < n and byte(s, i + 1) ~= bi and nrow[byte(s, i + 1)])
        then
            return "diag"
        end
    end
    return nil
end

-- 检测 18/14/9 键折叠键盘（20+ 小写字母折叠到 <20 键位，不误伤用户短 xlit）
local function is_folded_keyboard_algebra(config)
    local algebra = config:get_list("speller/algebra")
    if not algebra then return false end
    for i = 0, algebra.size - 1 do
        local val = algebra:get_value_at(i)
        local rule = val and val:get_string()
        if rule and sub(rule, 1, 4) == "xlit" and #rule >= 26 then
            local d = sub(rule, 5, 5)
            local p2 = find(rule, d, 6, true)
            if p2 then
                local src, p3 = sub(rule, 6, p2 - 1), find(rule, d, p2 + 1, true)
                local dst, lc = p3 and sub(rule, p2 + 1, p3 - 1) or sub(rule, p2 + 1), 0
                for j = 1, #src do local b = byte(src, j); if b >= 97 and b <= 122 then lc = lc + 1 end end
                if lc >= 20 then
                    local seen, uniq = {}, 0
                    for ch in gmatch(dst, "[%z\1-\127\194-\244][\128-\191]*") do
                        if not seen[ch] then seen[ch] = true; uniq = uniq + 1 end
                    end
                    if uniq < 20 then return true end
                end
            end
        end
    end
    return false
end

local function load_charset_rules(config)
    local rules, list = {}, config and config:get_list("charset_filter")
    if not list then return rules end
    for i = 0, list.size - 1 do
        local rule = list:get_at(i) and list:get_at(i):get_map()
        if rule then
            local opts = {}
            for _, key in ipairs({ "option", "options" }) do
                local oi = rule:get(key)
                if oi and oi.type == "kList" then
                    local ol = oi:get_list()
                    for j = 0, ol.size - 1 do
                        local s = ol:get_value_at(j) and ol:get_value_at(j):get_string()
                        if s and s ~= "" then opts[#opts + 1] = s end
                    end
                elseif oi and oi.type == "kScalar" then
                    local v = oi:get_value()
                    local s = v and (v:get_bool() and "true" or (v:get_string() ~= "true" and v:get_string() or nil))
                    if s and s ~= "" then opts[#opts + 1] = s end
                end
            end
            if #opts > 0 then
                local bv = rule:get_value("base")
                rules[#rules + 1] = { options = opts, base = bv and bv:get_string() or "" }
            end
        end
    end
    return rules
end

local function get_active_charset(env, ctx)
    if not CHARSET_FILTER or not CHARSET_FILTER.make_checker then return "0", nil end
    local rules = env.charset_rules
    if not rules or #rules == 0 then
        local on = ctx:get_option("charset_filter")
        return on and "a" or "0", on and CHARSET_FILTER.make_checker(env.schema_id, ctx, "a") or nil
    end
    local sigs, bases
    for i = 1, #rules do
        local r = rules[i]
        for j = 1, #r.options do
            if r.options[j] == "true" or ctx:get_option(r.options[j]) then
                if not sigs then sigs, bases = {}, {} end
                sigs[#sigs + 1] = i
                if r.base ~= "" then bases[#bases + 1] = r.base end
                break
            end
        end
    end
    if not sigs then return "0", nil end
    local base = #bases > 0 and concat(bases) or "a"
    return concat(sigs, ",") .. ":" .. base, CHARSET_FILTER.make_checker(env.schema_id, ctx, base)
end

local function cand_allowed_by_charset(text, ctype, checker)
    if not checker or not utf8_codes or not text or text == "" then return true end
    if ctype == "phrase" and utf8_len and (utf8_len(text) or 0) >= 2 then return true end
    for _, cp in utf8_codes(text) do if not checker(cp) then return false end end
    return true
end

local function clear_session_state(env)
    if env.fix_cache_size and env.fix_cache_size > 0 then
        wanxiang.clear_map(env.fix_cache)
        wanxiang.clear_array(env.fix_cache_order)
        env.fix_cache_size = 0
    end
    env.last_cache, env.last_seg_code, env.last_seg_start = nil, nil, -1
    env.staged_code, env.staged_start, env.staged_mode = nil, -1, nil
end

local function put_fix_cache(env, key, val)
    local map = env.fix_cache
    if map[key] ~= nil then map[key] = val; return end
    if env.fix_cache_size >= FIX_CACHE_LIMIT then
        local oldest = table.remove(env.fix_cache_order, 1)
        if oldest ~= nil then map[oldest] = nil; env.fix_cache_size = env.fix_cache_size - 1 end
    end
    env.fix_cache_order[#env.fix_cache_order + 1], map[key], env.fix_cache_size = key, val, env.fix_cache_size + 1
end

-- ============================================================================
-- 2. 零分配 byte Trie DP、Stage 0 精准分类与局部窗口 O(1) 衔接校验
-- ============================================================================

local function walk_trie(s, lo, hi, node)
    for i = lo, hi do node = node[byte(s, i)]; if not node then return nil end end
    return node
end

local function trie_has_syl(trie, s, lo, hi)
    if hi < lo or (hi - lo + 1) > MAX_SYL_LEN then return false end
    local node = walk_trie(s, lo, hi, trie)
    return node ~= nil and node.syl == true
end

local function run_prefix_trie_dp(trie, s, n, pref, cnt, off, reuse_a, src_pref)
    off = off or 0
    local start_i, l_max, is_pre = 0, 0, false
    if reuse_a then
        for i = 0, reuse_a do pref[i] = src_pref[i]; if pref[i] then l_max = i end end
        for i = reuse_a + 1, n do pref[i] = false end
        start_i = max(0, reuse_a - MAX_SYL_LEN + 1)
    else
        pref[0] = true; if cnt then cnt[0] = 0 end
        for i = 1, n do pref[i] = false; if cnt then cnt[i] = INF_SYL end end
    end
    for i = start_i, n - 1 do
        if pref[i] then
            local node, nc = trie, cnt and (cnt[i] + 1) or 0
            for j = i + 1, min(n, i + MAX_SYL_LEN) do
                node = node[byte(s, off + j)]
                if not node then break end
                if node.syl then
                    pref[j] = true
                    if cnt and nc < cnt[j] then cnt[j] = nc end
                    if j > l_max then l_max = j end
                end
                if j == n and node.pre then is_pre = true end
            end
        end
    end
    return l_max, is_pre
end

local function run_suffix_trie_dp(trie_rev, s, n, suff, scnt)
    suff[n], scnt[n] = true, 0
    for i = 0, n - 1 do suff[i], scnt[i] = false, INF_SYL end
    local r_min = n
    for i = n, 1, -1 do
        if suff[i] then
            local node, nc = trie_rev, scnt[i] + 1
            for j = i, max(1, i - MAX_SYL_LEN + 1), -1 do
                node = node[byte(s, j)]
                if not node then break end
                if node.syl then
                    local pos = j - 1
                    suff[pos] = true
                    if nc < scnt[pos] then scnt[pos] = nc end
                    if pos < r_min then r_min = pos end
                end
            end
        end
    end
    return r_min
end

-- 反向扫辅音尾：若全串均为辅音返回 0（纯辅音简拼）；若存在 pref[k] 且 k+1..n 全辅音返回 k；否则 nil
local function find_acons_tail_split(s, n, pref, off)
    off = off or 0
    for i = n, 1, -1 do
        if not IS_CONS_BYTE[byte(s, off + i)] then return nil end
        if pref[i - 1] then return i - 1 end
    end
    return nil
end

local function classify_tail_span(trie, s, lo, hi, pref, cnt)
    local m = hi - lo + 1
    if m <= 0 then return nil end
    local _, is_pre = run_prefix_trie_dp(trie, s, m, pref, cnt, lo - 1)
    if pref[m] then return "full" end
    return (is_pre or find_acons_tail_split(s, m, pref, lo - 1) ~= nil) and "tail" or nil
end

-- O(1) 零分配探测：伪前缀 N*P 的末尾是否可通过 1 次末位乱序或水平邻键直接拼成完整 N+
local function can_soft_prefix_fix(trie, s, n, pref, env)
    if (env.transpose or env.cross_transpose) and n >= 4 then
        local b1, b2 = byte(s, n - 1), byte(s, n)
        if b1 ~= b2 then
            for u = max(0, n - MAX_SYL_LEN), n - 2 do
                if pref[u] then
                    local node = walk_trie(s, u + 1, n - 2, trie)
                    node = node and node[b2] and node[b2][b1] or nil
                    if node and node.syl then return true end
                end
            end
            if env.cross_transpose and trie[b1] and trie[b1].syl then
                for u = max(0, n - MAX_SYL_LEN), n - 2 do
                    if pref[u] then
                        local node = walk_trie(s, u + 1, n - 2, trie)
                        node = node and node[b2] or nil
                        if node and node.syl then return true end
                    end
                end
            end
        end
    end
    if env.neighbor and HORIZ_LIST then
        local hlist = HORIZ_LIST[byte(s, n)]
        if hlist then
            for j = 1, #hlist do
                local nb = hlist[j]
                for u = max(0, n - MAX_SYL_LEN), n - 1 do
                    if pref[u] then
                        local node = walk_trie(s, u + 1, n - 1, trie)
                        node = node and node[nb] or nil
                        if node and node.syl then return true end
                    end
                end
            end
        end
    end
    return false
end

-- 默认乱序模式下对 N+Acons+（如 yijign/wanshagn/woemn/shagn vs zhongguorm）的 O(1) 预检
local function can_acons_tail_transpose(trie, s, n, pref, split_pos)
    local lo = max(1, split_pos - MAX_SYL_LEN + 1)
    for i = lo, n - 1 do
        local b1, b2 = byte(s, i), byte(s, i + 1)
        if b1 ~= b2 then
            for u = max(0, i - MAX_SYL_LEN), i - 1 do
                if pref[u] and (n - u) <= MAX_SYL_LEN then
                    local node = walk_trie(s, u + 1, i - 1, trie)
                    node = node and node[b2] and node[b2][b1] or nil
                    node = node and walk_trie(s, i + 2, n, node) or nil
                    if node and node.syl then return true end
                end
            end
            for u = max(0, i - MAX_SYL_LEN), i - 1 do
                if pref[u] and (i - u) <= MAX_SYL_LEN and (n - i) <= MAX_SYL_LEN then
                    local nl = walk_trie(s, u + 1, i - 1, trie)
                    nl = nl and nl[b2] or nil
                    if nl and nl.syl then
                        local nr = trie[b1]
                        nr = nr and walk_trie(s, i + 2, n, nr) or nil
                        if nr and nr.syl then return true end
                    end
                end
            end
        end
    end
    return false
end

local function match_local_one_syl(trie, s, n, a, b, m1, m2, pref, cnt, suff, scnt)
    local best = (m1 == nil and pref[a] and suff[b]) and (cnt[a] + scnt[b]) or nil
    local mlen = (m1 ~= nil and 1 or 0) + (m2 ~= nil and 1 or 0)
    for u = max(0, a - (MAX_SYL_LEN - mlen)), a do
        if pref[u] then
            local node = walk_trie(s, u + 1, a, trie)
            if node and m1 ~= nil then node = node[m1] end
            if node and m2 ~= nil then node = node[m2] end
            if node then
                if suff[b] and node.syl and (not best or cnt[u] + 1 + scnt[b] < best) then best = cnt[u] + 1 + scnt[b] end
                for v = b + 1, min(n, b + MAX_SYL_LEN - (a - u + mlen)) do
                    node = node[byte(s, v)]
                    if not node then break end
                    if suff[v] and node.syl and (not best or cnt[u] + 1 + scnt[v] < best) then best = cnt[u] + 1 + scnt[v] end
                end
            end
        end
    end
    return best
end

local function match_local_cross_swap(trie, s, n, a, b, b_next, b_curr, pref, cnt, suff, scnt)
    local best_l, best_r = nil, nil
    for u = max(0, a - MAX_SYL_LEN + 1), a do
        if pref[u] then
            local node = walk_trie(s, u + 1, a, trie)
            node = node and node[b_next] or nil
            if node and node.syl and (not best_l or cnt[u] + 1 < best_l) then best_l = cnt[u] + 1 end
        end
    end
    local node = best_l and trie[b_curr] or nil
    if not node then return nil end
    if suff[b] and node.syl then best_r = 1 + scnt[b] end
    for v = b + 1, min(n, b + MAX_SYL_LEN - 1) do
        node = node[byte(s, v)]
        if not node then break end
        if suff[v] and node.syl and (not best_r or 1 + scnt[v] < best_r) then best_r = 1 + scnt[v] end
    end
    return best_r and (best_l + best_r) or nil
end

-- ============================================================================
-- 3. Stage 1 探针与 Stage 2 分层死码候选生成
-- ============================================================================

local function add_plan_item(list, seen, code, tier, edit, prior, sc, is_single, allow_tail, fp_src, fp_val)
    local key = (allow_tail and "T:" or "F:") .. code
    if seen[key] then return end
    seen[key] = true
    list[#list + 1] = {
        code = code, tier = tier, edit = edit, prior = prior or EDIT_PRIOR[edit] or 0.0,
        syl_count = sc or 1, is_single = is_single == true, allow_tail = allow_tail == true,
        fixed_prefix_src = fp_src, fixed_prefix_val = fp_val, seq = #list + 1,
    }
end

local function try_add_multi(trie, list, seen, t, tier, edit, prior, sc, src_full)
    if #t > MAX_SYL_LEN or not trie_has_syl(trie, t, 1, #t) then
        add_plan_item(list, seen, t, tier, edit, prior, sc, false, false, src_full, t)
    end
end

local function compare_plan_items(a, b)
    if a.tier ~= b.tier then return a.tier < b.tier end
    if a.prior ~= b.prior then return a.prior > b.prior end
    if a.syl_count ~= b.syl_count then return a.syl_count < b.syl_count end
    return a.seq < b.seq
end

local function single_char_transposes(trie, s, n, out, seen)
    if n < 4 or n > MAX_SYL_LEN then return false end
    local found = false
    for i = 1, n - 1 do
        local b1, b2 = byte(s, i), byte(s, i + 1)
        if b1 ~= b2 then
            local node = walk_trie(s, 1, i - 1, trie)
            node = node and node[b2] and node[b2][b1] or nil
            node = node and walk_trie(s, i + 2, n, node) or nil
            if node and node.syl then
                if not out then return true end
                local t = sub(s, 1, i - 1) .. sub(s, i + 1, i + 1) .. sub(s, i, i) .. sub(s, i + 2, n)
                add_plan_item(out, seen, t, 1, "single_transpose", 0.0, 1, true, false, sub(s, 1, n), t)
                found = true
            end
        end
    end
    return found
end

-- 5+ 字母死码单字叠键删重（如 zhoong→中、zhanng→张/长）
local function single_char_repeats(trie, s, n, out, seen)
    if n < 5 or n > MAX_SYL_LEN + 1 then return false end
    local found = false
    for i = 1, n - 1 do
        local bi = byte(s, i)
        if bi == byte(s, i + 1) and (i == 1 or bi ~= byte(s, i - 1)) then
            local node = walk_trie(s, 1, i - 1, trie)
            node = node and walk_trie(s, i + 1, n, node) or nil
            if node and node.syl then
                local t = sub(s, 1, i - 1) .. sub(s, i + 1, n)
                add_plan_item(out, seen, t, 2, "repeat_del", EDIT_PRIOR.repeat_del, 1, true, false, sub(s, 1, n), t)
                found = true
            end
        end
    end
    return found
end

-- 检查 Phrase 是否含辅音简拼（允许 a/e/o 独立音节如"阿里"，识别 ng/zh/ch/sh 与单声母简拼）
local function phrase_has_cons_abbr(cand, split_pattern)
    local preedit = cand.preedit
    if not preedit or preedit == "" then return false end
    for part in gmatch(preedit, split_pattern) do
        local p = lower(part)
        if p == "ng" or p == "zh" or p == "ch" or p == "sh"
            or (#p == 1 and IS_CONS_BYTE[byte(p, 1)])
        then
            return true
        end
    end
    return false
end

local function inspect_sentence_preedit(trie, cand, split_pattern, seg_code, sc_active)
    local preedit = cand.preedit
    if not preedit or preedit == "" then return "broken" end
    local seen_abbr, has_full, has_aeo = false, false, false
    local parts, vowel_after = {}, nil
    for part in gmatch(preedit, split_pattern) do
        local p = lower(part)
        local is_abbr = A_ALL[p] == true
        parts[#parts + 1] = p
        if is_abbr then
            if #p == 1 and VOWEL_SINGLE[p] then
                has_aeo = true
                if seen_abbr then vowel_after = vowel_after or {}; vowel_after[#vowel_after + 1] = #parts end
            end
            seen_abbr = true
        else
            has_full = true
            if seen_abbr then return "broken" end
        end
    end
    if #parts == 0 then return "broken" end
    local sc_fb = not has_full and sc_active and single_char_transposes(trie, seg_code, #seg_code)
    if vowel_after then
        local ok, sent = pcall(safe_to_sentence, cand)
        local ok2, wlens = false, nil
        if ok and sent then ok2, wlens = pcall(safe_word_lengths, sent) end
        if ok2 and type(wlens) == "table" and #wlens > 0 then
            local pc, idx, np, valid = {}, 1, #parts, true
            for w = 1, #wlens do
                local wb, sp, acc = wlens[w], idx, 0
                if type(wb) ~= "number" or wb <= 0 then valid = false; break end
                while idx <= np and acc < wb do acc = acc + #parts[idx]; idx = idx + 1 end
                if acc ~= wb then valid = false; break end
                for k = sp, idx - 1 do pc[k] = idx - sp end
            end
            if valid and idx == np + 1 then
                for i = 1, #vowel_after do if (pc[vowel_after[i]] or 1) <= 1 then return "broken" end end
            elseif sc_fb then return "broken" end
        elseif sc_fb then return "broken" end
    end
    if has_aeo and sc_fb then return "broken" end
    return has_aeo and "clean_aeo" or "clean_strict"
end

-- soft_prefix 专用精准生成：仅生成末位两字换位与尾字水平邻键，0 冗余查询
local function generate_soft_prefix_edits(trie, s, n, pref, cnt, suff, scnt, env, tier_id, out, seen)
    local src_full = (n == #s) and s or sub(s, 1, n)
    if tier_id == 1 and (env.transpose or env.cross_transpose) then
        local i = n - 1
        local b1, b2 = byte(s, i), byte(s, n)
        if b1 ~= b2 then
            local sc = match_local_one_syl(trie, s, n, i - 1, n, b2, b1, pref, cnt, suff, scnt)
            local kind = (sc and sc >= 2) and "transpose" or nil
            if not kind then
                sc = match_local_cross_swap(trie, s, n, i - 1, n, b2, b1, pref, cnt, suff, scnt)
                if sc and sc >= 2 then kind = "cross_transpose" end
            end
            if kind and ((kind == "transpose" and env.transpose) or (kind == "cross_transpose" and env.cross_transpose)) then
                try_add_multi(trie, out, seen, sub(s, 1, i - 1) .. sub(s, n, n) .. sub(s, i, i), 1, kind, EDIT_PRIOR[kind], sc, src_full)
            end
        end
    elseif tier_id == 2 and env.neighbor and HORIZ_LIST then
        local hlist = HORIZ_LIST[byte(s, n)]
        if hlist then
            local left = sub(s, 1, n - 1)
            for j = 1, #hlist do
                local nb = hlist[j]
                local sc = match_local_one_syl(trie, s, n, n - 1, n, nb, nil, pref, cnt, suff, scnt)
                if sc and sc >= 2 then
                    try_add_multi(trie, out, seen, left .. char(nb), 2, "neighbor_row", EDIT_PRIOR.neighbor_row, sc, src_full)
                end
            end
        end
    end
end

-- 统一单点局部窗口编辑（tier_id: 1=Tier A, 2=Tier B, 3=Tier C）
local function generate_local_edits(trie, s, n, pref, cnt, l_max, suff, scnt, r_min, env, tier_id, out, seen)
    local win_l, win_r = max(1, r_min - MAX_SYL_LEN), min(n, l_max + MAX_SYL_LEN)
    -- 数学性质：r_min - l_max > 2 * MAX_SYL_LEN 时单点编辑必无解，O(1) 早退
    if win_l > win_r then return end
    local src_full = (n == #s) and s or sub(s, 1, n)

    if tier_id == 1 and (env.transpose or env.cross_transpose) then
        for i = win_l, min(n - 1, win_r) do
            local b1, b2 = byte(s, i), byte(s, i + 1)
            if b1 ~= b2 then
                local sc = match_local_one_syl(trie, s, n, i - 1, i + 1, b2, b1, pref, cnt, suff, scnt)
                local kind = (sc and sc >= 2) and "transpose" or nil
                if not kind then
                    sc = match_local_cross_swap(trie, s, n, i - 1, i + 1, b2, b1, pref, cnt, suff, scnt)
                    if sc and sc >= 2 then kind = "cross_transpose" end
                end
                if kind and ((kind == "transpose" and env.transpose) or (kind == "cross_transpose" and env.cross_transpose)) then
                    try_add_multi(trie, out, seen, sub(s, 1, i - 1) .. sub(s, i + 1, i + 1) .. sub(s, i, i) .. sub(s, i + 2, n), 1, kind, EDIT_PRIOR[kind], sc, src_full)
                end
            end
        end
    elseif tier_id == 2 then
        for i = win_l, win_r do
            local bi = byte(s, i)
            if env.repeat_del and n >= 5 and i < n and bi == byte(s, i + 1) and (i == 1 or bi ~= byte(s, i - 1)) then
                local sc = match_local_one_syl(trie, s, n, i - 1, i, nil, nil, pref, cnt, suff, scnt)
                if sc and sc >= 2 then
                    try_add_multi(trie, out, seen, sub(s, 1, i - 1) .. sub(s, i + 1, n), 2, "repeat_del", EDIT_PRIOR.repeat_del, sc, src_full)
                end
            end
            if env.extra_del and n >= 5 then
                local nkind = adj_neighbor_kind(s, n, i, bi)
                if nkind then
                    local sc = match_local_one_syl(trie, s, n, i - 1, i, nil, nil, pref, cnt, suff, scnt)
                    if sc and sc >= 2 then
                        local ed = nkind == "row" and "extra_row" or "extra_diag"
                        try_add_multi(trie, out, seen, sub(s, 1, i - 1) .. sub(s, i + 1, n), 2, ed, EDIT_PRIOR[ed], sc, src_full)
                    end
                end
            end
            if env.neighbor and NEIGHBOR_LIST and NEIGHBOR_LIST[bi] then
                local nbrs, hrow, left, right = NEIGHBOR_LIST[bi], HORIZ_MATRIX[bi], nil, nil
                for j = 1, #nbrs do
                    local nb = nbrs[j]
                    local sc = match_local_one_syl(trie, s, n, i - 1, i, nb, nil, pref, cnt, suff, scnt)
                    if sc and sc >= 2 then
                        if not left then left, right = sub(s, 1, i - 1), sub(s, i + 1, n) end
                        local ed = (hrow and hrow[nb]) and "neighbor_row" or "neighbor_diag"
                        try_add_multi(trie, out, seen, left .. char(nb) .. right, 2, ed, EDIT_PRIOR[ed], sc, src_full)
                    end
                end
            end
        end
    elseif tier_id == 3 and env.omit and OMIT_INDEX then
        for a = max(0, r_min - MAX_SYL_LEN), min(n - 1, l_max) do
            if pref[a] then
                for b = a + 1, min(n, a + MAX_SYL_LEN - 1) do
                    local bucket = suff[b] and OMIT_INDEX[sub(s, a + 1, b)] or nil
                    local sc = bucket and (cnt[a] + 1 + scnt[b]) or 0
                    if sc >= 2 then
                        local left, right = sub(s, 1, a), sub(s, b + 1, n)
                        local blen = #bucket
                        -- 小桶优先微调（如 zhon/shng 桶小高精度，先于 uo 16 项大桶）
                        local b_pen = -0.04 * min(blen, 20)
                        local lim = min(blen, OMIT_BUCKET_CAP)
                        for k = 1, lim do
                            local item = bucket[k]
                            local ed = item.keep_init and "omit_keep" or "omit_drop"
                            try_add_multi(trie, out, seen, left .. item.syl .. right, 3, ed, EDIT_PRIOR[ed] + b_pen, sc, src_full)
                        end
                    end
                end
            end
        end
    end
end

local function run_all_single_edits(trie, s, n, pref, cnt, lm, suff, scnt, rm, env, out, seen, stop_on_hit)
    generate_local_edits(trie, s, n, pref, cnt, lm, suff, scnt, rm, env, 1, out, seen)
    if (not stop_on_hit or #out == 0) and (env.repeat_del or env.extra_del or env.neighbor) then
        generate_local_edits(trie, s, n, pref, cnt, lm, suff, scnt, rm, env, 2, out, seen)
    end
    if (not stop_on_hit or #out == 0) and env.omit then
        generate_local_edits(trie, s, n, pref, cnt, lm, suff, scnt, rm, env, 3, out, seen)
    end
end

-- Tier D：长句分离双错（len >= 8，局部续跑前缀取 Top 4 再衔接右半段）
local function generate_tier_d(trie, trie_rev, s, n, pref, l_max, env, out, seen)
    if not env.double_error or n < 8 then return end
    local steps, seen_mid, tp = {}, {}, env.tmp_pref
    local function consider(t, a)
        if seen_mid[t] then return end
        local nl = run_prefix_trie_dp(trie, t, #t, tp, nil, 0, a, pref)
        if nl > l_max then seen_mid[t] = true; steps[#steps + 1] = { code = t, l_max = nl } end
    end
    for i = max(1, l_max - MAX_SYL_LEN + 1), min(n, l_max + MAX_SYL_LEN) do
        local bi = byte(s, i)
        if i < n and (env.transpose or env.cross_transpose) and bi ~= byte(s, i + 1) then
            consider(sub(s, 1, i - 1) .. sub(s, i + 1, i + 1) .. sub(s, i, i) .. sub(s, i + 2), i - 1)
        end
        if (env.repeat_del and i < n and bi == byte(s, i + 1) and (i == 1 or bi ~= byte(s, i - 1)))
            or (env.extra_del and adj_neighbor_kind(s, n, i, bi) ~= nil)
        then
            consider(sub(s, 1, i - 1) .. sub(s, i + 1), i - 1)
        end
        if env.neighbor and NEIGHBOR_LIST and NEIGHBOR_LIST[bi] then
            local nbrs, left, right = NEIGHBOR_LIST[bi], sub(s, 1, i - 1), sub(s, i + 1)
            for j = 1, #nbrs do consider(left .. char(nbrs[j]) .. right, i - 1) end
        end
    end
    if env.omit and OMIT_INDEX then
        for a = max(0, l_max - MAX_SYL_LEN + 1), min(n - 1, l_max) do
            if pref[a] then
                for b = a + 1, min(n, a + MAX_SYL_LEN - 1) do
                    local bucket = OMIT_INDEX[sub(s, a + 1, b)]
                    if bucket then
                        local left, right = sub(s, 1, a), sub(s, b + 1)
                        for k = 1, min(#bucket, OMIT_BUCKET_CAP) do consider(left .. bucket[k].syl .. right, a) end
                    end
                end
            end
        end
    end
    if #steps == 0 then return end
    sort(steps, function(x, y) return x.l_max > y.l_max end)
    local p2, c2, s2, sc2 = env.tmp_pref, env.tmp_cnt, env.tmp_suff, env.tmp_scnt
    for idx = 1, min(#steps, 4) do
        local mid, tmp, tseen = steps[idx].code, {}, {}
        local mlen = #mid
        local lm, rm = run_prefix_trie_dp(trie, mid, mlen, p2, c2), run_suffix_trie_dp(trie_rev, mid, mlen, s2, sc2)
        run_all_single_edits(trie, mid, mlen, p2, c2, lm, s2, sc2, rm, env, tmp, tseen, false)
        for k = 1, #tmp do
            add_plan_item(out, seen, tmp[k].code, 4, "double_error", EDIT_PRIOR.double_error, tmp[k].syl_count, false, false, s, tmp[k].code)
            if #out >= 8 then return end
        end
    end
end

-- 前缀增量续接（继承原 tier/prior 严禁洗白；严防非音节边界融合毒化 shnghu+o）
local function prefix_cache_step(trie, trie_rev, s, n, env, out, seen)
    if env.fix_cache_size == 0 then return false end
    local tp, tc, ts, tsc = env.tmp_pref, env.tmp_cnt, env.tmp_suff, env.tmp_scnt
    for k = n - 1, env.min_code_len, -1 do
        local e = env.fix_cache[sub(s, 1, k)]
        if e and e.fixed then
            local tail_kind = classify_tail_span(trie, s, k + 1, n, tp, tc)
            if not out then
                if tail_kind ~= nil then return true end
            else
                local tail = sub(s, k + 1)
                local combined = e.fixed .. tail
                local clen = #combined
                local e_tier, e_prior, e_edit = e.tier or 1, e.prior or 0.0, e.edit or "transpose"
                if clen <= MAX_SYL_LEN and trie_has_syl(trie, combined, 1, clen) and env.single_char then
                    add_plan_item(out, seen, combined, e_tier, e_edit, e_prior, 1, true, false, s, combined)
                    return true
                end
                run_prefix_trie_dp(trie, combined, clen, tp, tc)
                if tp[clen] then
                    -- 若 tail 非独立音节/未开启新音节（如 shnghu+o 吞并 hu→huo），且 e 来自多歧义层，不截断后续重生成
                    local fused = (tail_kind ~= "full") or (#tail == 1 and VOWEL_SINGLE[tail])
                    local pc_edit = (fused and e_tier >= 2) and "prefix_fused" or e_edit
                    add_plan_item(out, seen, combined, e_tier, pc_edit, e_prior, tc[clen], false, false, s, combined)
                    return true
                elseif tail_kind ~= nil then
                    add_plan_item(out, seen, combined, e_tier, e_edit, e_prior, 2, false, true, nil, nil)
                    return true
                elseif env.double_error and #tail >= 4 then
                    local tlen, tmp, tseen = #tail, {}, {}
                    local lt, rt = run_prefix_trie_dp(trie, tail, tlen, tp, tc), run_suffix_trie_dp(trie_rev, tail, tlen, ts, tsc)
                    run_all_single_edits(trie, tail, tlen, tp, tc, lt, ts, tsc, rt, env, tmp, tseen, false)
                    for i = 1, #tmp do
                        add_plan_item(out, seen, e.fixed .. tmp[i].code, 4, "double_error", EDIT_PRIOR.double_error, tmp[i].syl_count + 1, false, false, s, e.fixed .. tmp[i].code)
                    end
                    if #tmp > 0 then return true end
                end
            end
        end
    end
    return false
end

local function generate_tail_fallback(trie, trie_rev, s, n, pref, cnt, env, out, seen)
    local tp, tc, ts, tsc = env.tmp_pref, env.tmp_cnt, env.tmp_suff, env.tmp_scnt
    for tail_len = 1, min(MAX_SYL_LEN, n - env.min_code_len) do
        local body_len = n - tail_len
        local tail_kind = classify_tail_span(trie, s, body_len + 1, n, tp, tc)
        if tail_kind ~= nil then
            local lb, tmp, tseen = 0, {}, {}
            for i = body_len, 0, -1 do if pref[i] then lb = i; break end end
            local rb = run_suffix_trie_dp(trie_rev, s, body_len, ts, tsc)
            if env.single_char and env.transpose then single_char_transposes(trie, s, body_len, tmp, tseen) end
            run_all_single_edits(trie, s, body_len, pref, cnt, lb, ts, tsc, rb, env, tmp, tseen, true)
            if #tmp > 0 then
                local tail, body, allow_tail = sub(s, body_len + 1), sub(s, 1, body_len), (tail_kind == "tail")
                for i = 1, min(#tmp, 3) do
                    add_plan_item(out, seen, tmp[i].code .. tail, 4, "tail_fallback", EDIT_PRIOR.tail_fallback, tmp[i].syl_count + 1, false, allow_tail, body, tmp[i].code)
                end
                return
            end
        end
    end
end

-- ============================================================================
-- 4. Stage 3 & 4：影子查询、统一 Noisy-Channel 严格全序打分与贝叶斯门控
-- ============================================================================

local function get_cand_kind_and_weight(g)
    local ct = g.type or ""
    if ct == "sentence" or ct == "phrase" then
        local ok, obj = pcall(ct == "sentence" and safe_to_sentence or safe_to_phrase, g)
        if ok and obj then
            local ok2, w = pcall(safe_weight, obj)
            if ok2 and type(w) == "number" then return ct, w end
        end
    end
    return ct, g.quality or -999
end

local function compute_band(is_single, allow_tail, kind, w)
    if allow_tail then return 3 end
    if is_single or (kind == "phrase" and w >= W_VALID_PHRASE) then return 1 end
    return 2
end

-- 严格字典序全序比较器：(band asc, score desc, tier asc, order asc)，100% 无环
local function compare_scored_results(a, b)
    if a.band ~= b.band then return a.band < b.band end
    if a.score ~= b.score then return a.score > b.score end
    if a.tier ~= b.tier then return a.tier < b.tier end
    return a.order < b.order
end

local function query_corrected_code(env, seg, seg_len, item, checker, per_limit, results, order_ref)
    if not env.shadow_translator_checked then
        env.shadow_translator_checked = true
        local ctor = Component and (Component.ScriptTranslator or Component.Translator)
        if type(ctor) == "function" then
            local ok, tr = pcall(ctor, env.engine, "super_corrector_translator", "script_translator")
            if ok and tr then env.shadow_translator, env.tr_tail_mode = tr, false end
        end
    end
    local tr = env.shadow_translator
    if not tr then return 0 end
    if env.tr_tail_mode ~= item.allow_tail then
        if pcall(safe_set_tr_mode, tr, item.allow_tail) and tr.enable_completion == item.allow_tail then
            env.tr_tail_mode = item.allow_tail
        elseif item.allow_tail then
            return 0
        end
    end
    local qcode = item.code
    local qlen, qseg = #qcode, seg
    if qlen ~= seg_len then qseg = Segment(seg.start, seg.start + qlen); qseg.tags = seg.tags end
    local ok, trans = pcall(safe_query, tr, qcode, qseg)
    if not ok or not trans then return 0 end

    local exp_start, exp_end, collected, scanned, lseen = seg.start, seg.start + qlen, 0, 0, {}
    local cap = item.is_single and max(per_limit * 6, 30) or max(per_limit * 4, 12)
    for cand in trans:iter() do
        scanned = scanned + 1
        if scanned > cap or collected >= per_limit then break end
        if not item.allow_tail and cand._end < exp_end then break end
        local g = cand:get_genuine() or cand
        local ct = g.type or ""
        if ((ct == "phrase" or ct == "sentence") or (item.allow_tail and ct == "completion"))
            and cand.start == exp_start and cand._end == exp_end
            and g.text and g.text ~= "" and not lseen[g.text] and cand_allowed_by_charset(g.text, ct, checker)
        then
            lseen[g.text] = true
            local kind, w = get_cand_kind_and_weight(g)
            order_ref.n = order_ref.n + 1
            results[#results + 1] = {
                raw_cand = cand, genuine = g, text = g.text, code = qcode,
                tier = item.tier, edit = item.edit, prior = item.prior,
                is_single = item.is_single, allow_tail = item.allow_tail,
                fixed_prefix_src = item.fixed_prefix_src, fixed_prefix_val = item.fixed_prefix_val,
                kind = kind, weight = w, band = compute_band(item.is_single, item.allow_tail, kind, w),
                score = w + item.prior, order = order_ref.n,
            }
            collected = collected + 1
        end
    end
    return collected
end

-- 跨层早停判定：
-- mode=1（prefix_cache 后）：命中 Tier 1 allow_tail（尾段未完）或 Tier 1 超高频强词/单字，跳过后续层；
-- mode=2（Tier 1/2 后）：仅命中单字或 Top-0.3% 超高频强词（w >= -8.5）才跳过后续已开层（防中欧截断中国）；
-- mode=3（Tier 3 后进入双错前）：已有完整词或完整通顺句即跳过高代价双错。
local function should_stop_before_tier(results, mode)
    for i = 1, #results do
        local r = results[i]
        if r.is_single and r.tier == 1 then return true end
        if mode == 1 then
            if r.tier == 1 and r.edit ~= "prefix_fused" then
                if r.allow_tail then return true end
                if r.kind == "phrase" and r.weight >= W_EARLY_STOP then return true end
            end
        elseif mode == 2 then
            if not r.allow_tail and not r.is_single and r.kind == "phrase" and r.weight >= W_EARLY_STOP then return true end
        elseif mode == 3 then
            if not r.allow_tail and (r.kind == "sentence" or (r.kind == "phrase" and r.weight >= -14.5)) then return true end
        end
    end
    return false
end

local function read_bool(cfg, path, def) local v = cfg:get_bool(path); return v == nil and def or v end
local function read_int(cfg, path, def, lo, hi) local v = cfg:get_int(path); return max(lo, min(hi, v == nil and def or v)) end
local function passthrough(input) for cand in input:iter() do yield(cand) end end
local function passthrough_with_head(head, next_cand, state)
    for i = 1, #head do yield(head[i]) end
    while true do local c = next_cand(state); if not c then break end; yield(c) end
end

local function get_opt_mask(ctx)
    return (ctx:get_option("english") and 1 or 0)
        + (ctx:get_option("abbrev") and 2 or 0)
        + (ctx:get_option("s2t") and 4 or 0)
        + (ctx:get_option("s2hk") and 8 or 0)
        + (ctx:get_option("s2tw") and 16 or 0)
end

local function ensure_env_runtime(env)
    ensure_static_tables(env.extra_del or env.neighbor, env.omit)
    local cfg = env.engine and env.engine.schema and env.engine.schema.config
    env.trie_fwd, env.trie_rev = build_env_tries(cfg)
    env.dp_pref, env.dp_cnt, env.dp_suff, env.dp_scnt = {}, {}, {}, {}
    env.tmp_pref, env.tmp_cnt, env.tmp_suff, env.tmp_scnt = {}, {}, {}, {}
    env.fix_cache, env.fix_cache_order, env.fix_cache_size = {}, {}, 0
    env.last_cache, env.last_seg_code, env.last_seg_start = nil, nil, -1
    env.staged_code, env.staged_start, env.staged_mode, env.staged_lmax = nil, -1, nil, 0
    env.charset_rules = load_charset_rules(cfg)
    env.runtime_ready = true
end

function M.init(env)
    local schema = env.engine and env.engine.schema
    local cfg = schema and schema.config
    env.schema_id, env.enabled, env.runtime_ready = schema and schema.schema_id or "wanxiang", false, false
    if not cfg or not read_bool(cfg, "super_corrector/enable", true)
        or wanxiang.is_pro_scheme(env) or wanxiang.get_input_method_type(env) ~= "pinyin"
        or is_folded_keyboard_algebra(cfg)
    then return end

    env.enabled = true
    env.transpose = read_bool(cfg, "super_corrector/transpose", true)
    env.cross_transpose = read_bool(cfg, "super_corrector/cross_transpose", true)
    env.single_char = read_bool(cfg, "super_corrector/single_char", true)
    env.double_error = read_bool(cfg, "super_corrector/double_error", true)
    env.repeat_del = read_bool(cfg, "super_corrector/repeat", false)
    env.extra_del = read_bool(cfg, "super_corrector/extra", false)
    env.neighbor = read_bool(cfg, "super_corrector/neighbor", false)
    env.omit = read_bool(cfg, "super_corrector/omit", false)
    env.has_ext_edits = env.repeat_del or env.extra_del or env.neighbor or env.omit
    env.yield_on_english_completion = read_bool(cfg, "super_corrector/yield_on_english_completion", true)
    env.min_code_len = read_int(cfg, "super_corrector/min_code_len", 4, 2, 16)
    env.max_code_len = read_int(cfg, "super_corrector/max_code_len", 32, 8, 64)
    env.max_results = read_int(cfg, "super_corrector/max_results", 2, 1, 10)
    env.max_single_char_results = read_int(cfg, "super_corrector/max_single_char_results", 5, 1, 10)
    env.max_queries = read_int(cfg, "super_corrector/max_queries", 10, 1, 40)
    env.probe_limit = read_int(cfg, "super_corrector/probe_limit", 8, 1, 20)
    env.lookup_key = cfg:get_string("wanxiang_lookup/key") or "`"
    env.lookup_enable_direct = (cfg:get_bool("wanxiang_lookup/enable_direct") == true)
    local delim = cfg:get_string("speller/delimiter") or " '"
    env.preedit_split_pattern = "[^" .. gsub(delim ~= "" and delim or " ", "([%%%^%[%]%-])", "%%%1") .. "]+"
    env.shadow_translator, env.shadow_translator_checked, env.tr_tail_mode = nil, false, false
    -- 必须在主 lua_State (M.init) 连接 notifier，禁止在 M.func 临时协程中连接以防悬空状态
    local ctx = env.engine and env.engine.context
    if ctx and ctx.commit_notifier then
        env.commit_conn = ctx.commit_notifier:connect(function()
            if env.runtime_ready then clear_session_state(env) end
        end)
    end
end

-- Stage 0 零分配门禁前移至 M.tags_match（在 C++ TranslateSegments 阶段直接拦截 95%+ 正常击键）
function M.tags_match(seg, env)
    if not env.enabled then return false end
    local ctx = env.engine.context
    if not ctx or not ctx:get_option("super_corrector") then return false end
    local code = ctx.input or ""
    local s_start, s_end = seg.start, seg._end
    if s_end ~= #code or s_start < 0 or s_start >= s_end then return false end

    local seg_len = s_end - s_start
    if seg_len < env.min_code_len then
        if env.runtime_ready and (env.fix_cache_size > 0 or env.last_cache ~= nil) then clear_session_state(env) end
        return false
    end
    if seg_len > env.max_code_len then return false end
    if not wanxiang.match_input_segment(seg, env) or not seg:has_tag("abc") then return false end
    if seg:has_tag("wanxiang_reverse") or seg:has_tag("number") or seg:has_tag("unicode")
        or seg:has_tag("punct") or seg:has_tag("calculator") or seg:has_tag("shijian") or seg:has_tag("super_symbol")
    then
        return false
    end
    if env.lookup_key ~= "" and find(code, env.lookup_key, 1, true) then return false end

    local seg_code = sub(code, s_start + 1, s_end)
    if find(seg_code, "[^a-z]") then return false end

    if not env.runtime_ready then ensure_env_runtime(env) end
    if EN_ABBREV and EN_ABBREV[seg_code] then return false end

    -- 维护连续输入链，新词或切段时清空会话缓存
    if s_start ~= env.last_seg_start then
        if env.fix_cache_size > 0 or env.last_cache ~= nil then clear_session_state(env) end
    elseif env.last_seg_code and (env.fix_cache_size > 0 or env.last_cache ~= nil) then
        local prev = env.last_seg_code
        if min(seg_len, #prev) < env.min_code_len or sub(seg_code, 1, env.min_code_len) ~= sub(prev, 1, env.min_code_len) then
            clear_session_state(env)
        end
    end
    env.last_seg_code, env.last_seg_start = seg_code, s_start

    local trie, pref, cnt = env.trie_fwd, env.dp_pref, env.dp_cnt
    local l_max, is_prefix_tail = run_prefix_trie_dp(trie, seg_code, seg_len, pref, cnt)
    -- 1. 合法完整全拼 N+：零协程直通
    if pref[seg_len] then return false end

    local mode
    if is_prefix_tail then
        -- 2. 真前缀 N*P：仅尾位可 1 步复原为 N+ 时进入 soft_prefix，其余安全中途态零协程直通
        if can_soft_prefix_fix(trie, seg_code, seg_len, pref, env) then
            mode = "soft_prefix"
        else
            return false
        end
    else
        local split_pos = find_acons_tail_split(seg_code, seg_len, pref)
        if split_pos == 0 then
            -- 3. 纯辅音简拼（如 zgrm / zggc）：零协程直通
            return false
        elseif split_pos ~= nil then
            -- 4. N+Acons+（尾 >= 2 辅音且非 zh/ch/sh）：默认乱序模式再做 O(1) 换位预检，过滤 zhongguorm/beijingdx
            if not env.has_ext_edits then
                if can_acons_tail_transpose(trie, seg_code, seg_len, pref, split_pos) then
                    mode = "acons_tail"
                else
                    return false
                end
            elseif (seg_len - split_pos) <= 5 then
                mode = "acons_tail"
            else
                return false
            end
        else
            -- 5. 纯死码
            mode = "dead"
        end
    end

    env.staged_code, env.staged_start, env.staged_lmax, env.staged_mode = seg_code, s_start, l_max, mode
    return true
end

function M.func(input, env)
    if not env.enabled then return passthrough(input) end
    if not env.runtime_ready then ensure_env_runtime(env) end

    local ctx = env.engine.context
    local code = ctx.input or ""
    local comp = ctx.composition
    local seg = comp and not comp:empty() and comp:back() or nil
    if not seg or seg._end ~= #code or seg.start < 0 or seg.start >= seg._end then return passthrough(input) end

    local seg_code = sub(code, seg.start + 1, seg._end)
    local seg_len = #seg_code
    local trie, trie_rev = env.trie_fwd, env.trie_rev
    local pref, cnt = env.dp_pref, env.dp_cnt
    local l_max, stage0_mode
    if env.staged_code == seg_code and env.staged_start == seg.start and env.staged_mode then
        l_max, stage0_mode = env.staged_lmax, env.staged_mode
    else
        local is_pre
        l_max, is_pre = run_prefix_trie_dp(trie, seg_code, seg_len, pref, cnt)
        if pref[seg_len] then return passthrough(input) end
        stage0_mode = is_pre and "soft_prefix" or (find_acons_tail_split(seg_code, seg_len, pref) and "acons_tail" or "dead")
    end

    -- Stage 1：上游候选流探针（采样式读取真实上游权重基线）
    local next_cand, iter_state = input:iter()
    local head, sc_active = {}, env.single_char and env.transpose
    local should_yield, strict_sent, need_strong = false, false, false
    local orig_kind, orig_weight, orig_text = nil, nil, nil
    for _ = 1, env.probe_limit do
        local cand = next_cand(iter_state)
        if not cand then break end
        head[#head + 1] = cand
        local ct = cand.type or ""
        if ct == "custom_phrase" or ct == "abbrev" then should_yield = true; break end
        if cand.start == seg.start and cand._end == seg._end then
            if ct == "user_phrase" or ct == "table" or ct == "user_table"
                or (env.lookup_enable_direct and cand.quality and cand.quality >= 100)
            then
                should_yield = true; break
            elseif ct == "phrase" then
                if not phrase_has_cons_abbr(cand, env.preedit_split_pattern) then
                    should_yield = true; break
                elseif orig_kind ~= "phrase" then
                    local g = cand:get_genuine() or cand
                    local _, w = get_cand_kind_and_weight(g)
                    orig_kind, orig_weight, orig_text = "phrase", w, g.text
                end
            elseif ct == "completion" and env.yield_on_english_completion and cand.text and find(cand.text, "[A-Za-z]") then
                if (#cand.text - seg_len) <= 2 then should_yield = true; break else need_strong = true end
            elseif ct == "sentence" then
                if not orig_kind then
                    local g = cand:get_genuine() or cand
                    local _, w = get_cand_kind_and_weight(g)
                    orig_kind, orig_weight, orig_text = "sentence", w, g.text
                end
                if stage0_mode == "dead" and not strict_sent then
                    local st = inspect_sentence_preedit(trie, cand, env.preedit_split_pattern, seg_code, sc_active)
                    if st == "clean_strict" then strict_sent = true elseif st == "clean_aeo" then need_strong = true end
                end
            end
        end
    end
    if should_yield then return passthrough_with_head(head, next_cand, iter_state) end
    local active_prefix = (stage0_mode == "dead") and prefix_cache_step(trie, trie_rev, seg_code, seg_len, env, nil, nil) or false
    if stage0_mode == "dead" and strict_sent and not active_prefix then
        return passthrough_with_head(head, next_cand, iter_state)
    end
    local require_strong = need_strong and not active_prefix

    local charset_sig, checker = get_active_charset(env, ctx)
    local opt_mask = get_opt_mask(ctx)
    local h1 = head[1]
    local h1_type, h1_text = h1 and h1.type or "", h1 and h1.text or ""

    -- 零分配标量比对单槽位刷新缓存
    local lc = env.last_cache
    local cache_hit = lc ~= nil
        and lc.start == seg.start and lc._end == seg._end and lc.code == seg_code
        and lc.csig == charset_sig and lc.opt == opt_mask and lc.req == require_strong
        and lc.h1t == h1_type and lc.h1x == h1_text and lc.mode0 == stage0_mode

    local scored_results, order_ref = {}, { n = 0 }
    if cache_hit then
        if lc.mode == "none" then return passthrough_with_head(head, next_cand, iter_state) end
        for i = 1, #lc.items do
            local it = lc.items[i]
            query_corrected_code(env, seg, seg_len, it, checker, it.is_single and env.max_single_char_results or env.max_results, scored_results, order_ref)
        end
    else
        local queries_used, max_queries, gseen = 0, env.max_queries, {}
        local suff, scnt = env.dp_suff, env.dp_scnt
        local r_min = run_suffix_trie_dp(trie_rev, seg_code, seg_len, suff, scnt)
        local function run_batch(batch)
            if #batch == 0 then return end
            if #batch > 1 then sort(batch, compare_plan_items) end
            for i = 1, #batch do
                if queries_used >= max_queries then break end
                local it = batch[i]; queries_used = queries_used + 1
                query_corrected_code(env, seg, seg_len, it, checker, it.is_single and env.max_single_char_results or env.max_results, scored_results, order_ref)
            end
        end

        if stage0_mode == "soft_prefix" then
            local b = {}
            generate_soft_prefix_edits(trie, seg_code, seg_len, pref, cnt, suff, scnt, env, 1, b, gseen)
            run_batch(b)
            if env.neighbor and not should_stop_before_tier(scored_results, 2) and queries_used < max_queries then
                b = {}
                generate_soft_prefix_edits(trie, seg_code, seg_len, pref, cnt, suff, scnt, env, 2, b, gseen)
                run_batch(b)
            end
        else
            local b = {}
            if stage0_mode == "dead" then
                prefix_cache_step(trie, trie_rev, seg_code, seg_len, env, b, gseen)
                run_batch(b)
            end
            if not should_stop_before_tier(scored_results, 1) and queries_used < max_queries then
                b = {}
                if sc_active then single_char_transposes(trie, seg_code, seg_len, b, gseen) end
                generate_local_edits(trie, seg_code, seg_len, pref, cnt, l_max, suff, scnt, r_min, env, 1, b, gseen)
                run_batch(b)
            end
            if (env.repeat_del or env.extra_del or env.neighbor) and not should_stop_before_tier(scored_results, 2) and queries_used < max_queries then
                b = {}
                if env.repeat_del and env.single_char then single_char_repeats(trie, seg_code, seg_len, b, gseen) end
                generate_local_edits(trie, seg_code, seg_len, pref, cnt, l_max, suff, scnt, r_min, env, 2, b, gseen)
                run_batch(b)
            end
            if env.omit and not should_stop_before_tier(scored_results, 2) and queries_used < max_queries then
                b = {}
                generate_local_edits(trie, seg_code, seg_len, pref, cnt, l_max, suff, scnt, r_min, env, 3, b, gseen)
                run_batch(b)
            end
            if stage0_mode == "dead" and env.double_error and seg_len >= 8 and not should_stop_before_tier(scored_results, 3) and queries_used < max_queries then
                b = {}
                generate_tier_d(trie, trie_rev, seg_code, seg_len, pref, l_max, env, b, gseen)
                run_batch(b)
            end
            if stage0_mode == "dead" and #scored_results == 0 and queries_used < max_queries then
                b = {}
                generate_tail_fallback(trie, trie_rev, seg_code, seg_len, pref, cnt, env, b, gseen)
                run_batch(b)
            end
        end

        if #scored_results == 0 then
            env.last_cache = {
                start = seg.start, _end = seg._end, code = seg_code, csig = charset_sig,
                opt = opt_mask, req = require_strong, h1t = h1_type, h1x = h1_text,
                mode0 = stage0_mode, mode = "none",
            }
            return passthrough_with_head(head, next_cand, iter_state)
        end
    end

    if #scored_results == 0 then return passthrough_with_head(head, next_cand, iter_state) end
    sort(scored_results, compare_scored_results)
    local best = scored_results[1]

    -- Stage 4：5 条商业级贝叶斯防过度纠错安全门控（G1–G5）
    local reject = false
    if orig_kind == "phrase" then
        -- G1：上游已有完整段含简拼 Phrase（如 wmen→我们、zhongguorm→中国人民 vs zhagn→扎尕那）
        if best.text == orig_text then
            reject = true
        elseif best.band ~= 1 or (orig_weight and best.score < orig_weight + 3.0) then
            reject = true
        end
    end
    if not reject and stage0_mode == "soft_prefix" then
        -- G2：伪前缀 N*P 仅允许高频多字全拼 Phrase 且以显著优势胜过上游
        local min_w = (best.tier == 1) and W_STRONG_SOFT or W_NEIGHBOR_SOFT
        if best.is_single or best.allow_tail or best.kind ~= "phrase" or best.weight < min_w then
            reject = true
        elseif orig_weight and best.score < orig_weight + 6.0 then
            reject = true
        end
    elseif not reject and stage0_mode == "acons_tail" then
        -- G3：N+Acons+ 优先真实词/单字，拒绝用低权造句覆盖前全后简
        if best.band ~= 1 then
            if best.band ~= 2 or (orig_weight and best.score < orig_weight + 8.0) then reject = true end
        end
    end
    if not reject and best.edit == "double_error" and best.kind == "sentence" then
        -- G4：double_error 垃圾造句防线（根治 wanngluo→往努咯）
        if best.weight < W_DBL_SENT_MIN or (orig_weight and best.score < orig_weight + 4.0) then
            reject = true
        end
    end
    if not reject and require_strong then
        -- G5：长尾英文补全 / aeo 简拼句强词门控
        if not (best.is_single or (best.kind == "phrase" and best.weight >= W_STRONG_SOFT)) then
            reject = true
        end
    end

    if reject then
        env.last_cache = {
            start = seg.start, _end = seg._end, code = seg_code, csig = charset_sig,
            opt = opt_mask, req = require_strong, h1t = h1_type, h1x = h1_text,
            mode0 = stage0_mode, mode = "none",
        }
        return passthrough_with_head(head, next_cand, iter_state)
    end

    if best.fixed_prefix_src and best.fixed_prefix_val then
        put_fix_cache(env, best.fixed_prefix_src, {
            fixed = best.fixed_prefix_val, tier = best.tier, prior = best.prior, edit = best.edit,
        })
    end

    if not cache_hit then
        local items, pseen = {}, {}
        for i = 1, #scored_results do
            local r = scored_results[i]
            local pk = (r.allow_tail and "T:" or "F:") .. r.code
            if not pseen[pk] then
                pseen[pk] = true
                items[#items + 1] = {
                    code = r.code, tier = r.tier, edit = r.edit, prior = r.prior,
                    is_single = r.is_single, allow_tail = r.allow_tail,
                    fixed_prefix_src = r.fixed_prefix_src, fixed_prefix_val = r.fixed_prefix_val,
                }
                if #items >= 2 then break end
            end
        end
        env.last_cache = {
            start = seg.start, _end = seg._end, code = seg_code, csig = charset_sig,
            opt = opt_mask, req = require_strong, h1t = h1_type, h1x = h1_text,
            mode0 = stage0_mode, mode = "hit", items = items,
        }
    end

    local is_single_mode = best.is_single == true
    local inject_limit, emitted, injected = is_single_mode and env.max_single_char_results or env.max_results, {}, 0
    for i = 1, #scored_results do
        if injected >= inject_limit then break end
        local r = scored_results[i]
        if (not is_single_mode or r.code == best.code) and not emitted[r.text] then
            emitted[r.text] = true
            if not r.allow_tail then
                -- 保真原生 Phrase/Sentence：变长纠错（repeat/extra/omit）直接对齐 _end，恢复 userdb 学词与 Ctrl+Delete
                if #r.code ~= seg_len then r.raw_cand._end = seg._end end
                yield(r.raw_cand)
            else
                local g = r.genuine
                local out = Candidate(g.type, seg.start, seg._end, g.text, g.comment or "")
                if g.preedit and g.preedit ~= "" then out.preedit = g.preedit end
                if g.quality ~= nil then out.quality = g.quality end
                yield(out)
            end
            injected = injected + 1
        end
    end
    for i = 1, #head do if not emitted[head[i].text] then yield(head[i]) end end
    while true do local c = next_cand(iter_state); if not c then break end; if not emitted[c.text] then yield(c) end end
end

function M.fini(env)
    if env.commit_conn then
        pcall(safe_disconnect, env.commit_conn)
        env.commit_conn = nil
    end
    if env.shadow_translator and env.shadow_translator.disconnect then
        pcall(safe_disconnect, env.shadow_translator)
    end
    env.shadow_translator, env.shadow_translator_checked, env.tr_tail_mode = nil, nil, nil
    clear_session_state(env)
    env.fix_cache, env.fix_cache_order, env.fix_cache_size = nil, nil, nil
    env.dp_pref, env.dp_cnt, env.dp_suff, env.dp_scnt = nil, nil, nil, nil
    env.tmp_pref, env.tmp_cnt, env.tmp_suff, env.tmp_scnt = nil, nil, nil, nil
    env.trie_fwd, env.trie_rev, env.charset_rules, env.runtime_ready, env.enabled = nil, nil, nil, nil, nil
    env.schema_id, env.preedit_split_pattern, env.lookup_key, env.lookup_enable_direct = nil, nil, nil, nil
end

return M
