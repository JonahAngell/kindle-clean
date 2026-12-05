--[[--
Pure-Lua word/phrase matcher for the Profanity Mask plugin.

Has no KOReader dependencies so it can be unit-tested on a desktop LuaJIT.

A token is whatever the renderer considers one word (it may carry leading or
trailing punctuation, e.g. "(damn)," or "damn's"). matchToken() returns the
character span(s) inside that token that should be masked, so punctuation and
possessive suffixes stay visible while the base word is hidden.

Sensitivity levels decide how far a listed word reaches:
  exact    only the word itself (and possessives)
  plurals  + plural forms (damns, parties, boxes)
  forms    + common word endings (damned, damning, damnin', crappy, hellish,
           fuckers...), so variations need not be listed one by one
  partial  + the word inside longer words (bullshit, motherfucker)
Lines starting with "!" are exceptions that are never masked (e.g. "!hello").

An entry may carry a substitute ("damn = darn"). Matches then also return the
replacement text, adapted to the matched word's ending and capitalization
("Damned" -> "Darned").

@module matcher
--]]

local Matcher = {}
Matcher.__index = Matcher

-- Characters treated as punctuation when trimming tokens (in addition to
-- ASCII punctuation). Apostrophes are handled specially for possessives.
local UNICODE_PUNCT = {
    ["“"] = true, ["”"] = true, ["‘"] = true, ["’"] = true,
    ["«"] = true, ["»"] = true, ["—"] = true, ["–"] = true,
    ["…"] = true, ["„"] = true, ["‚"] = true, ["‹"] = true, ["›"] = true,
}

--- Category of entries that appear before any [Name] header.
Matcher.DEFAULT_CATEGORY = "General"

local APOSTROPHES = { ["'"] = true, ["’"] = true }
-- Separators that may join words inside one rendered token ("damn-it").
local INNER_SEPARATORS = { ["-"] = true, ["—"] = true, ["–"] = true, ["/"] = true }

--- Split a UTF-8 string into an array of characters.
function Matcher.splitChars(str)
    local chars = {}
    for c in str:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        chars[#chars + 1] = c
    end
    return chars
end

local function isPunct(c)
    if #c == 1 then
        return c:match("%p") ~= nil
    end
    return UNICODE_PUNCT[c] == true
end

local function isSpace(c)
    return c:match("^%s$") ~= nil or c == "\194\160" -- nbsp
end

--[[--
Parse word-list file contents into entries.

Format (one entry per line):
    word                -- single word
    son of a            -- phrase (any line containing spaces)
    damn = darn         -- entry with a substitute shown in its place
    !hello              -- exception: never masked, even if it would match
    [Strong]            -- category header; applies to following entries
                        -- (entries before any header are in "General")
    # comment           -- ignored, as are blank lines
    re:...              -- reserved for a future regex mode (currently skipped)
--]]
function Matcher.parseEntries(text, lower)
    lower = lower or string.lower
    local entries = {}
    local category = Matcher.DEFAULT_CATEGORY
    for line in (text .. "\n"):gmatch("(.-)\r?\n") do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line == "" or line:sub(1, 1) == "#" then -- luacheck: ignore 542
            -- skip
        elseif line:match("^%[.+%]$") then
            category = line:sub(2, -2):gsub("^%s+", ""):gsub("%s+$", "")
        elseif line:sub(1, 3) == "re:" then
            entries[#entries + 1] = { kind = "regex", pattern = line:sub(4), category = category }
        elseif line:sub(1, 1) == "!" then
            local w = lower(line:sub(2)):gsub("^%s+", ""):gsub("%s+", " ")
            if w ~= "" then
                entries[#entries + 1] = { kind = "exception", text = w, category = category }
            end
        else
            local key, sub = Matcher.splitEntry(line)
            if key ~= "" then
                local norm = lower(key):gsub("%s+", " ")
                local words = {}
                for w in norm:gmatch("%S+") do words[#words + 1] = w end
                entries[#entries + 1] = {
                    kind = #words > 1 and "phrase" or "word",
                    text = norm,
                    words = words,
                    sub = sub,
                    category = category,
                }
            end
        end
    end
    return entries
end

--- Split "word = substitute" into its parts (substitute is nil if absent).
function Matcher.splitEntry(line)
    local key, sub = line:match("^(.-)%s*=%s*(.-)$")
    if not key then
        return (line:gsub("^%s+", ""):gsub("%s+$", "")), nil
    end
    key = key:gsub("^%s+", "")
    sub = sub:gsub("%s+", " ")
    return key, sub ~= "" and sub or nil
end

--- Category names used by `entries`, in file order (General first if used).
function Matcher.categories(entries)
    local list, seen = {}, {}
    for _, e in ipairs(entries) do
        if e.category and not seen[e.category] then
            seen[e.category] = true
            list[#list + 1] = e.category
        end
    end
    return list
end

Matcher.SENSITIVITIES = { "exact", "plurals", "forms", "partial" }
local LEVEL = { exact = 1, plurals = 2, forms = 3, partial = 4 }
-- Listed words shorter than this are not searched for inside longer words.
local MIN_PARTIAL_LEN = 3

-- Suffix rules: { ending, suffix to re-apply to a substitute, replacement
-- for the ending when stripping, ending starts with a vowel }.
local PLURAL_RULES = {
    { "ies", "s", "y" },
    { "es", "s" },
    { "s", "s" },
}
local FORM_RULES = {
    { "ied", "ed", "y" }, { "ier", "er", "y" }, { "iest", "est", "y" },
    { "iness", "ness", "y" }, { "ily", "ly", "y" },
    { "ing", "ing", nil, true }, { "in", "in", nil, true },
    { "ed", "ed", nil, true }, { "er", "er", nil, true },
    { "est", "est", nil, true }, { "ish", "ish", nil, true },
    { "y", "y", nil, true },
    { "ly", "ly" }, { "ness", "ness" }, { "less", "less" },
}
for _, r in ipairs(PLURAL_RULES) do FORM_RULES[#FORM_RULES + 1] = r end

local function isConsonant(c)
    return c ~= "" and c:match("^[b-df-hj-np-tv-z]$") ~= nil
end

--[[--
Possible base forms of a lowercase word at a sensitivity level.
Calls visit(base, chain) for each; stops and returns as soon as visit returns
true. `chain` lists the stripped endings (innermost first) as
{ suffix, doubled } so they can be re-applied to a substitute.
--]]
local function eachBase(word, level, visit)
    if visit(word, {}) then return true end
    if level < LEVEL.plurals then return false end
    local rules = level >= LEVEL.forms and FORM_RULES or PLURAL_RULES
    local max_depth = level >= LEVEL.forms and 2 or 1
    local function walk(w, chain, depth)
        for _, r in ipairs(rules) do
            local ending, suffix, repl, vowel = r[1], r[2], r[3], r[4]
            local n = #w - #ending
            if n >= 2 and w:sub(n + 1) == ending then
                local stem = w:sub(1, n) .. (repl or "")
                local tries = { { stem, false } }
                if vowel then
                    -- hating -> hate, crappy -> crap
                    tries[#tries + 1] = { stem .. "e", false }
                    local last = stem:sub(-1)
                    if isConsonant(last) and stem:sub(-2, -2) == last then
                        tries[#tries + 1] = { stem:sub(1, -2), true }
                    end
                end
                for _, t in ipairs(tries) do
                    local c = { { suffix, t[2] } }
                    for _, step in ipairs(chain) do c[#c + 1] = step end
                    if visit(t[1], c) then return true end
                    if depth > 1 and walk(t[1], c, depth - 1) then return true end
                end
            end
        end
        return false
    end
    return walk(word, {}, max_depth)
end

--- Re-apply a word ending to a (substitute) word: darn + ed -> darned.
function Matcher.inflect(word, suffix, doubled)
    if not word:match("%a$") then return word .. suffix end
    if suffix == "s" then
        if word:match("[^aeiou]y$") then return word:sub(1, -2) .. "ies" end
        if word:match("[sxz]$") or word:match("[cs]h$") then return word .. "es" end
        return word .. "s"
    end
    local first = suffix:sub(1, 1)
    if first:match("[aeiouy]") then
        if word:match("[^aeiou]y$") and first ~= "i" then
            word = word:sub(1, -2) .. "i"
        elseif word:match("[^e]e$") and first ~= "a" and first ~= "o" then
            word = word:sub(1, -2)
        elseif doubled and word:match("[^aeiou][aeiou][b-df-hj-np-tvz]$") then
            word = word .. word:sub(-1)
        end
    elseif word:match("[^aeiou]y$") then
        word = word:sub(1, -2) .. "i" -- happily, happiness
    end
    return word .. suffix
end

local function inflectChain(word, chain)
    for _, step in ipairs(chain) do
        word = Matcher.inflect(word, step[1], step[2])
    end
    return word
end

--[[--
Create a matcher.

@tparam table opts
  entries: array from parseEntries()
  sensitivity: "exact" | "plurals" | "forms" | "partial" (default "exact")
  plurals: boolean, same as sensitivity "plurals" (kept for compatibility)
  lower:   UTF-8 aware lowercase function (defaults to string.lower)
  upper:   UTF-8 aware uppercase function (defaults to string.upper)
  disabled_categories: optional set {name = true} of categories to ignore
--]]
function Matcher.new(opts)
    local self = setmetatable({}, Matcher)
    self.lower = opts.lower or string.lower
    self.upper = opts.upper or string.upper
    local sensitivity = opts.sensitivity
    if not LEVEL[sensitivity or ""] then
        sensitivity = opts.plurals and "plurals" or "exact"
    end
    self.sensitivity = sensitivity
    self.level = LEVEL[sensitivity]
    self.plurals = self.level >= LEVEL.plurals
    self.words = {}       -- set of normalized single words
    self.subs = {}        -- word or phrase -> substitute
    self.exceptions = {}  -- set of words never masked
    self.has_exceptions = false
    self.partial_words = {} -- words searched for inside longer words
    self.phrases = {}     -- array of { words = {...} }
    self.needles = {}     -- substrings for the fast page pre-check
    self.max_phrase_len = 1
    local seen_needle = {}
    local disabled = opts.disabled_categories or {}
    for _, e in ipairs(opts.entries or {}) do
        if disabled[e.category] then -- luacheck: ignore 542
            -- skip
        elseif e.kind == "word" then
            self.words[e.text] = true
            if e.sub then self.subs[e.text] = e.sub end
            if #e.text >= MIN_PARTIAL_LEN then
                self.partial_words[#self.partial_words + 1] = e.text
            end
        elseif e.kind == "phrase" then
            self.phrases[#self.phrases + 1] = e
            if e.sub then self.subs[e.text] = e.sub end
            if #e.words > self.max_phrase_len then
                self.max_phrase_len = #e.words
            end
        elseif e.kind == "exception" then
            self.exceptions[e.text] = true
            self.has_exceptions = true
        end
        if e.words and e.words[1] and not disabled[e.category] then
            local needle = e.words[1]
            -- for "parties" from "party" or "hating" from "hate", search the stem
            if #needle > 2 and ((self.plurals and needle:sub(-1) == "y")
                    or (self.level >= LEVEL.forms and needle:sub(-1) == "e")) then
                needle = needle:sub(1, -2)
            end
            if not seen_needle[needle] then
                seen_needle[needle] = true
                self.needles[#self.needles + 1] = needle
            end
        end
    end
    -- Prefer the longest listed word when several occur inside one word.
    table.sort(self.partial_words, function(a, b) return #a > #b end)
    return self
end

function Matcher:isEmpty()
    return #self.needles == 0
end

--- Fast check: could this page text contain any entry at all?
function Matcher:textMayMatch(text)
    if not text or text == "" or #self.needles == 0 then return false end
    local lowered = self.lower(text)
    for _, needle in ipairs(self.needles) do
        if lowered:find(needle, 1, true) then
            return true
        end
    end
    return false
end

-- Base form of `word` found in `set` at the current sensitivity, and the
-- chain of endings stripped to reach it.
function Matcher:_findBase(set, word)
    local found, found_chain
    eachBase(word, self.level, function(base, chain)
        if set[base] then
            found, found_chain = base, chain
            return true
        end
    end)
    return found, found_chain
end

function Matcher:isException(word)
    return self.has_exceptions and self:_findBase(self.exceptions, word) ~= nil
end

--[[--
Look up a lowercase word.
@treturn string|nil the listed word it matches
@treturn table|nil endings stripped to reach it (see eachBase)
@treturn int|nil, int|nil byte range of the listed word for partial matches
--]]
function Matcher:lookup(word)
    if word == "" or self:isException(word) then return nil end
    local base, chain = self:_findBase(self.words, word)
    if base then return base, chain end
    if self.level >= LEVEL.partial then
        for _, w in ipairs(self.partial_words) do
            local s = word:find(w, 1, true)
            while s do
                local e = s + #w - 1
                if not self:_coveredByException(word, s, e) then
                    return w, nil, s, e
                end
                s = word:find(w, s + 1, true)
            end
        end
    end
    return nil
end

-- Is bytes [s, e] of `word` inside an exception ("!shell" protects "seashell")?
function Matcher:_coveredByException(word, s, e)
    if not self.has_exceptions then return false end
    for x in pairs(self.exceptions) do
        local xs = word:find(x, math.max(1, e - #x + 1), true)
        while xs and xs <= s do
            if xs + #x - 1 >= e then return true end
            xs = word:find(x, xs + 1, true)
        end
    end
    return false
end

-- Is `word` (already lowercased) in the list, directly or as a variant?
function Matcher:isListedWord(word)
    return self:lookup(word) ~= nil
end

-- Make `repl` follow the capitalization of `src` (DAMN -> DARN, Damn -> Darn).
function Matcher:matchCase(src, repl)
    if src == "" or repl == "" then return repl end
    local lo = self.lower(src)
    if lo == src then return repl end
    local up = self.upper(src)
    if up == src and #Matcher.splitChars(src) > 1 then
        return self.upper(repl)
    end
    local first = Matcher.splitChars(src)[1]
    if self.lower(first) ~= first then
        local rc = Matcher.splitChars(repl)
        if rc[1] then
            rc[1] = self.upper(rc[1])
            return table.concat(rc)
        end
    end
    return repl
end

-- Substitute text for a lowercase word that lookup() matched.
function Matcher:_replacement(word, base, chain, ps, pe)
    local sub = self.subs[base]
    if not sub then return nil end
    if not ps then
        return inflectChain(sub, chain)
    end
    -- Partial: keep the rest of the word, inflecting what follows the
    -- listed word when it is a known ending (bullshitting -> bullcrapping).
    local tail = word:sub(ps)
    local tbase, tchain = self:_findBase({ [base] = true }, tail)
    if tbase then
        return word:sub(1, ps - 1) .. inflectChain(sub, tchain)
    end
    return word:sub(1, ps - 1) .. sub .. word:sub(pe + 1)
end

-- Match a punctuation-free core given as a char array slice [a, b].
-- Returns the masked span (a', b', replacement or nil) or nil.
function Matcher:_matchCore(chars, a, b)
    if a > b then return nil end
    local function try(x, y)
        local src = table.concat(chars, "", x, y)
        local word = self.lower(src)
        local base, chain, ps, pe = self:lookup(word)
        if not base then return nil end
        local repl = self:_replacement(word, base, chain, ps, pe)
        return x, y, repl and self:matchCase(src, repl)
    end
    local s, e, r = try(a, b)
    if s then return s, e, r end
    -- Possessive: damn's / damn’s  -> mask "damn"
    if b - a >= 2 and APOSTROPHES[chars[b - 1]] and (chars[b] == "s" or chars[b] == "S") then
        s, e, r = try(a, b - 2)
        if s then return s, e, r end
    end
    -- Plural possessive: damns' -> mask "damns"
    if b - a >= 1 and APOSTROPHES[chars[b]] then
        s, e, r = try(a, b - 1)
        if s then return s, e, r end
    end
    return nil
end

--[[--
Match a single rendered token.

@string token raw token text as rendered
@treturn table|nil array of {start_char, end_char, replacement} spans
  (1-based, inclusive, in UTF-8 characters of `token`; replacement is nil when
  the entry has no substitute), or nil if nothing matches
@treturn string normalized core of the token (used for phrase matching)
--]]
function Matcher:matchToken(token)
    local chars = Matcher.splitChars(token)
    local a, b = 1, #chars
    while a <= b and (isSpace(chars[a]) or isPunct(chars[a])) do a = a + 1 end
    while b >= a and (isSpace(chars[b]) or (isPunct(chars[b]) and not APOSTROPHES[chars[b]])) do b = b - 1 end
    -- Trailing apostrophe is kept only if it might be a plural possessive;
    -- otherwise it's a closing quote.
    local core_b = b
    if b >= a and APOSTROPHES[chars[b]] and not (b > a and (chars[b - 1] == "s" or chars[b - 1] == "S")) then
        core_b = b - 1
        b = core_b
    end
    local norm = a <= core_b and self.lower(table.concat(chars, "", a, core_b)) or ""

    local s, e, r = self:_matchCore(chars, a, b)
    if s then
        return { { s, e, r } }, norm
    end

    -- Compound tokens: damn-it, hell/damn
    local spans
    local seg_start = a
    for i = a, b + 1 do
        if i > b or INNER_SEPARATORS[chars[i]] then
            if i > seg_start and (i <= b or seg_start > a) then
                local ss, se, sr = self:_matchCore(chars, seg_start, i - 1)
                if ss then
                    spans = spans or {}
                    spans[#spans + 1] = { ss, se, sr }
                end
            end
            seg_start = i + 1
        end
    end
    return spans, norm
end

-- Does normalized token `tok` stand for phrase word `pword`?
function Matcher:_tokenIs(tok, pword)
    if tok == pword then return true end
    if self.level < LEVEL.plurals then return false end
    return self:_findBase({ [pword] = true }, tok) ~= nil
end

--[[--
Check whether a listed phrase ends at the latest token.

@tparam table window array of normalized token cores, most recent last
@tparam[opt] table raw the raw tokens matching `window`, used to capitalize
  the substitute like the phrase's first word
@treturn int|nil number of trailing tokens covered by the longest matching
  phrase, or nil
@treturn string|nil the phrase's substitute, if it has one
--]]
function Matcher:matchPhraseEnding(window, raw)
    local best, best_phrase
    local n = #window
    for _, p in ipairs(self.phrases) do
        local len = #p.words
        if len <= n and (not best or len > best) then
            local ok = true
            for k = len, 1, -1 do
                if not self:_tokenIs(window[n - len + k], p.words[k]) then
                    ok = false
                    break
                end
            end
            if ok then best, best_phrase = len, p end
        end
    end
    if not best then return nil end
    local repl = self.subs[best_phrase.text]
    if repl and raw and raw[n - best + 1] then
        local first = raw[n - best + 1]
        local chars = Matcher.splitChars(first)
        local i = 1
        while chars[i] and (isPunct(chars[i]) or isSpace(chars[i])) do i = i + 1 end
        local c = chars[i]
        if c and self.lower(c) ~= c then
            repl = self:matchCase(c .. "x", repl)
        end
    end
    return best, repl
end

--[[--
Match a whole sequence of tokens (e.g. the words of a PDF page, in reading order).

@tparam table tokens array of raw token strings
@treturn table array of hits. A word hit is
  { first = i, last = i, s = start_char, e = end_char, n = token_chars };
  a phrase hit covers whole tokens: { first = i, last = j }.
  Either kind has `repl` set when the entry has a substitute.
--]]
function Matcher:matchSequence(tokens)
    local hits = {}
    local window, raw, idx = {}, {}, {}
    local max_window = self.max_phrase_len
    for i, token in ipairs(tokens) do
        local spans, norm = self:matchToken(token)
        if spans then
            local n = #Matcher.splitChars(token)
            for _, sp in ipairs(spans) do
                hits[#hits + 1] = { first = i, last = i, s = sp[1], e = sp[2], n = n, repl = sp[3] }
            end
        end
        if max_window > 1 and norm ~= "" then
            window[#window + 1] = norm
            raw[#raw + 1] = token
            idx[#idx + 1] = i
            if #window > max_window then
                table.remove(window, 1)
                table.remove(raw, 1)
                table.remove(idx, 1)
            end
            local len, repl = self:matchPhraseEnding(window, raw)
            if len then
                hits[#hits + 1] = { first = idx[#idx - len + 1], last = i, repl = repl }
            end
        end
    end
    return hits
end

return Matcher
