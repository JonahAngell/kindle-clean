-- Desktop unit tests for the pure-Lua parts of the Profanity Mask plugin.
-- Run from the repo root:  luajit tests/run.lua

package.path = "./profanitymask.koplugin/?.lua;" .. package.path

local Matcher = require("matcher")
local WordList = require("wordlist")
local Profiles = require("profiles")

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
    else
        failed = failed + 1
        io.write("FAIL  ", name, "\n      ", tostring(err), "\n")
    end
end

local function eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s: expected %s, got %s", msg or "", tostring(expected), tostring(actual)), 2)
    end
end

-- Returns the masked substring(s) of `token`, joined by "|", or nil.
local function masked(m, token)
    local spans = m:matchToken(token)
    if not spans then return nil end
    local chars = Matcher.splitChars(token)
    local parts = {}
    for _, s in ipairs(spans) do
        parts[#parts + 1] = table.concat(chars, "", s[1], s[2])
    end
    return table.concat(parts, "|")
end

local function make(list, plurals)
    return Matcher.new{ entries = Matcher.parseEntries(list), plurals = plurals }
end

local m = make("damn\nhell\n# comment\n\n[Strong]\nson of a\n")
local mp = make("damn\nparty\nbox\n", true)

-- FR-1 exact match
test("exact", function() eq(masked(m, "damn"), "damn") end)
test("no partial word", function() eq(masked(m, "damnation"), nil); eq(masked(m, "hello"), nil); eq(masked(m, "shell"), nil) end)

-- FR-2 case insensitive
test("case", function()
    eq(masked(m, "DAMN"), "DAMN"); eq(masked(m, "Damn"), "Damn"); eq(masked(m, "DaMn"), "DaMn")
end)

-- FR-3 punctuation
test("punctuation", function()
    eq(masked(m, "damn,"), "damn"); eq(masked(m, "damn."), "damn"); eq(masked(m, "(damn)"), "damn")
    eq(masked(m, "“Damn!”"), "Damn"); eq(masked(m, "—hell…"), "hell"); eq(masked(m, "'damn'"), "damn")
end)

-- FR-4 possessive
test("possessive", function()
    eq(masked(m, "damn's"), "damn"); eq(masked(m, "Hell’s"), "Hell"); eq(masked(m, "hell's,"), "hell")
end)

-- FR-5 plurals (configurable)
test("plurals off", function() eq(masked(m, "damns"), nil) end)
test("plurals on", function()
    eq(masked(mp, "damns"), "damns"); eq(masked(mp, "parties"), "parties"); eq(masked(mp, "boxes"), "boxes")
    eq(masked(mp, "damns'"), "damns"); eq(masked(mp, "damn's"), "damn")
end)

test("compound tokens", function()
    eq(masked(m, "damn-it"), "damn"); eq(masked(m, "hell/damn"), "hell|damn"); eq(masked(m, "well-made"), nil)
end)

test("phrases", function()
    local _, n1 = m:matchToken("Son"); local _, n2 = m:matchToken("of"); local _, n3 = m:matchToken("a,")
    eq(m:matchPhraseEnding({ "you", n1, n2, n3 }), 3)
    eq(m:matchPhraseEnding({ n1, n2 }), nil)
end)

test("page pre-check", function()
    eq(m:textMayMatch("Nothing to see here."), false)
    eq(m:textMayMatch("Well, DAMN."), true)
    eq(mp:textMayMatch("Two parties."), true)
    eq(make("# only comments\n"):isEmpty(), true)
end)

test("regex lines reserved", function()
    local e = Matcher.parseEntries("re:d.mn\n")
    eq(e[1].kind, "regex")
end)

test("sequence (PDF words)", function()
    local hits = m:matchSequence({ "Well,", "damn's", "it,", "you", "son", "of", "a", "gun.", "“Hell!”" })
    eq(#hits, 3)
    eq(hits[1].first, 2); eq(hits[1].s, 1); eq(hits[1].e, 4); eq(hits[1].n, 6)
    eq(hits[2].first, 5); eq(hits[2].last, 7); eq(hits[2].s, nil)
    eq(hits[3].first, 9); eq(hits[3].s, 2); eq(hits[3].e, 5); eq(hits[3].n, 7)
end)

test("categories", function()
    local entries = Matcher.parseEntries("damn\n[Strong]\nfrak\nson of a\n[ Mild ]\nheck\n")
    local cats = Matcher.categories(entries)
    eq(table.concat(cats, ","), "General,Strong,Mild")
    eq(entries[1].category, "General")
    local all = Matcher.new{ entries = entries }
    eq(masked(all, "frak"), "frak"); eq(masked(all, "heck"), "heck")
    local some = Matcher.new{ entries = entries, disabled_categories = { Strong = true } }
    eq(masked(some, "frak"), nil); eq(masked(some, "damn"), "damn"); eq(masked(some, "heck"), "heck")
    eq(some.max_phrase_len, 1, "phrase in disabled category dropped")
    eq(some:textMayMatch("frak it"), false)
    local none = Matcher.new{ entries = entries, disabled_categories = { General = true, Strong = true, Mild = true } }
    eq(none:isEmpty(), true)
end)

test("profiles", function()
    local s = Profiles.normalize({ active_profile = "Gone" })
    eq(s.active_profile, "Default")
    eq(Profiles.isCategoryEnabled(s, "Default", "Strong"), true)
    Profiles.setCategoryEnabled(s, "Default", "Mild", false)
    eq(Profiles.disabled(s, "Default").Mild, true)
    eq(Profiles.create(s, "  Kids "), true)
    eq(Profiles.create(s, "Kids"), false, "duplicate")
    eq(Profiles.create(s, "   "), false, "empty")
    eq(Profiles.create(s, "Adult", "Default"), true)
    eq(Profiles.disabled(s, "Adult").Mild, true, "copied")
    Profiles.setCategoryEnabled(s, "Adult", "Mild", true)
    eq(Profiles.disabled(s, "Default").Mild, true, "copy is independent")
    eq(table.concat(Profiles.names(s), ","), "Default,Adult,Kids")
    s.active_profile = "Kids"
    eq(Profiles.resolve(s, nil), "Kids")
    eq(Profiles.resolve(s, "Adult"), "Adult")
    eq(Profiles.resolve(s, "Missing"), "Kids")
    eq(Profiles.delete(s, "Default"), false)
    eq(Profiles.delete(s, "Kids"), true)
    eq(s.active_profile, "Default")
end)

-- Sensitivity levels
local function makeS(list, sensitivity)
    return Matcher.new{ entries = Matcher.parseEntries(list), sensitivity = sensitivity }
end

test("sensitivity exact", function()
    local x = makeS("damn\n", "exact")
    eq(masked(x, "damn"), "damn"); eq(masked(x, "damns"), nil); eq(masked(x, "damned"), nil)
end)

test("sensitivity plurals", function()
    local x = makeS("damn\nparty\n", "plurals")
    eq(masked(x, "damns"), "damns"); eq(masked(x, "parties"), "parties"); eq(masked(x, "damned"), nil)
end)

test("sensitivity forms", function()
    local x = makeS("damn\ncrap\nhate\nhell\nbitch\nfuck\nparty\npiss\n", "forms")
    for _, w in ipairs({ "damns", "damned", "damning", "Damnin'", "crappy", "crapped", "crapping",
            "hating", "hated", "hates", "hellish", "bitches", "bitchy", "bitchiest", "fucker", "fuckers",
            "fucking", "parties", "partied", "pissed", "pisses" }) do
        local core = w:gsub("'$", "")
        eq(masked(x, w), core, w)
    end
    eq(masked(x, "damned's"), "damned")
    for _, w in ipairs({ "damnation", "hello", "shell", "scrap", "hat", "pis" }) do
        eq(masked(x, w), nil, w)
    end
    eq(x:textMayMatch("They were hating it."), true)
end)

test("sensitivity partial", function()
    local x = makeS("shit\nfuck\nhell\nass\n!shell\n!hello\n!class\n", "partial")
    eq(masked(x, "bullshit"), "bullshit"); eq(masked(x, "Motherfuckers,"), "Motherfuckers")
    eq(masked(x, "hellhole"), "hellhole")
    eq(masked(x, "shell"), nil, "exception"); eq(masked(x, "shells"), nil, "exception form")
    eq(masked(x, "seashell"), nil, "exception inside word"); eq(masked(x, "nutshells"), nil)
    eq(masked(x, "Hello!"), nil); eq(masked(x, "classes"), nil)
    eq(masked(x, "dumbass"), "dumbass")
    eq(masked(make("ab\n"), "abba"), nil, "short words not partial")
end)

test("exceptions with forms", function()
    local x = makeS("cock\n!cocking\n!cocked\n", "forms")
    eq(masked(x, "cocks"), "cocks"); eq(masked(x, "cocking"), nil); eq(masked(x, "Cocked"), nil)
end)

test("phrases with forms", function()
    local x = makeS("piece of shit\n", "forms")
    eq(x:matchPhraseEnding({ "pieces", "of", "shit" }), 3)
    eq(makeS("piece of shit\n", "exact"):matchPhraseEnding({ "pieces", "of", "shit" }), nil)
end)

test("plurals option still works", function()
    eq(mp.sensitivity, "plurals"); eq(m.sensitivity, "exact")
end)

-- Substitutes
local function repl(mm, token)
    local spans = mm:matchToken(token)
    if not spans then return nil end
    local parts = {}
    for _, s in ipairs(spans) do parts[#parts + 1] = tostring(s[3]) end
    return table.concat(parts, "|")
end

test("parse substitutes", function()
    local e = Matcher.parseEntries("damn = darn\nson of a = son of a gun\nhell\n!hello\nfoo=\n")
    eq(e[1].text, "damn"); eq(e[1].sub, "darn"); eq(e[1].kind, "word")
    eq(e[2].kind, "phrase"); eq(e[2].text, "son of a"); eq(e[2].sub, "son of a gun")
    eq(e[3].sub, nil)
    eq(e[4].kind, "exception"); eq(e[4].text, "hello")
    eq(e[5].text, "foo"); eq(e[5].sub, nil)
end)

test("substitute replacement", function()
    local x = makeS("damn = darn\nshit = crap\nfuck = freak\nhell\nparty = fete\nbitch = witch\n", "forms")
    eq(repl(x, "damn"), "darn"); eq(repl(x, "Damn!"), "Darn"); eq(repl(x, "DAMN"), "DARN")
    eq(repl(x, "damned"), "darned"); eq(repl(x, "Damnin'"), "Darnin")
    eq(repl(x, "shitty"), "crappy"); eq(repl(x, "shitting"), "crapping"); eq(repl(x, "shits"), "craps")
    eq(repl(x, "fuckers"), "freakers"); eq(repl(x, "Fucking"), "Freaking")
    eq(repl(x, "bitches"), "witches"); eq(repl(x, "parties"), "fetes")
    eq(repl(x, "damn's"), "darn"); eq(masked(x, "damn's"), "damn")
    eq(repl(x, "hell"), "nil", "no substitute")
    eq(repl(x, "damn-shit"), "darn|crap")
end)

test("substitute partial", function()
    local x = makeS("shit = crap\nfuck = freak\n", "partial")
    eq(repl(x, "bullshit"), "bullcrap"); eq(repl(x, "Bullshitting"), "Bullcrapping")
    eq(repl(x, "shithead"), "craphead"); eq(repl(x, "Motherfuckers"), "Motherfreakers")
end)

test("inflect", function()
    eq(Matcher.inflect("darn", "ed"), "darned"); eq(Matcher.inflect("hate", "ing"), "hating")
    eq(Matcher.inflect("crud", "y", true), "cruddy"); eq(Matcher.inflect("crud", "y"), "crudy")
    eq(Matcher.inflect("party", "s"), "parties"); eq(Matcher.inflect("box", "s"), "boxes")
    eq(Matcher.inflect("party", "ed"), "partied"); eq(Matcher.inflect("free", "ing"), "freeing")
end)

test("substitute phrases and sequence", function()
    local x = makeS("son of a = son of a gun\ndamn = darn\n", "exact")
    local len, r = x:matchPhraseEnding({ "son", "of", "a" }, { "Son", "of", "a" })
    eq(len, 3); eq(r, "Son of a gun")
    local hits = x:matchSequence({ "Damn,", "you", "son", "of", "a" })
    eq(#hits, 2); eq(hits[1].repl, "Darn"); eq(hits[2].first, 3); eq(hits[2].repl, "son of a gun")
end)

-- Word list file round trip
local tmp = os.tmpname()
os.remove(tmp)
test("wordlist create/add/remove", function()
    local content = WordList.ensure(tmp)
    eq(WordList.contains(content, "Damn"), true)
    eq(WordList.add(tmp, "  Frak  "), true)
    eq(WordList.add(tmp, "frak"), false, "duplicate")
    eq(WordList.contains(WordList.read(tmp), "FRAK"), true)
    eq(WordList.remove(tmp, "frak"), true)
    eq(WordList.remove(tmp, "frak"), false)
    local after = WordList.read(tmp)
    eq(WordList.contains(after, "frak"), false)
    eq(after:find("# Profanity Mask word list", 1, true) ~= nil, true, "comments kept")
    eq(WordList.contains(after, "crap"), true)
end)
os.remove(tmp)

test("wordlist add goes to General section", function()
    local path = os.tmpname()
    WordList.write(path, "# header\nfoo\n\n[Strong]\nbar")
    eq(WordList.add(path, "baz"), true)
    eq(WordList.read(path), "# header\nfoo\nbaz\n\n[Strong]\nbar\n")
    local entries = Matcher.parseEntries(WordList.read(path))
    eq(entries[2].text, "baz"); eq(entries[2].category, "General")
    eq(WordList.remove(path, "bar"), true)
    eq(WordList.read(path), "# header\nfoo\nbaz\n\n[Strong]\n")
    os.remove(path)
end)

test("wordlist substitutes", function()
    local path = os.tmpname()
    WordList.write(path, "# c\ndamn\nhell = heck\n\n[Strong]\nfrak\n")
    eq(WordList.contains(WordList.read(path), "hell"), true)
    eq(WordList.getSubstitute(WordList.read(path), "HELL"), "heck")
    eq(WordList.getSubstitute(WordList.read(path), "damn"), nil)
    eq(WordList.add(path, "hell = blazes"), false, "already listed")
    eq(WordList.setSubstitute(path, "damn", "darn"), true)
    eq(WordList.setSubstitute(path, "frak", " frell "), true)
    eq(WordList.setSubstitute(path, "hell", ""), true)
    eq(WordList.setSubstitute(path, "hell", nil), false, "unchanged")
    eq(WordList.setSubstitute(path, "crap", "crud"), true, "adds new")
    eq(WordList.read(path), "# c\ndamn = darn\nhell\ncrap = crud\n\n[Strong]\nfrak = frell\n")
    eq(WordList.remove(path, "damn"), true)
    eq(WordList.remove(path, "crap = crud"), true)
    eq(WordList.read(path), "# c\nhell\n\n[Strong]\nfrak = frell\n")
    os.remove(path)
end)

io.write(string.format("%d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
