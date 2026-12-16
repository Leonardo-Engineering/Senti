-- ═══════════════════════════════════════════════════════════════════════
--  Senti — free speech-to-text for macOS. Dictation is 100% local: audio is recorded
--  locally, transcribed by a local whisper.cpp server on 127.0.0.1, and never leaves
--  this Mac. The AI modes send text (and a screenshot, if allowed) to the user's provider.
--
--  Everything lives on the global `wf` table on purpose: Hammerspoon does NOT
--  retain hs.eventtap objects, so a file-local tap gets garbage-collected and
--  silently stops firing. Keeping it on a global keeps hold-to-talk alive.
-- ═══════════════════════════════════════════════════════════════════════

-- SECURITY: `require("hs.ipc")` opens a local message port that the `hs` CLI uses to
-- run ARBITRARY Lua inside Hammerspoon. Because Hammerspoon holds Accessibility,
-- Microphone and Screen Recording, any same-uid process could `hs -c '<lua>'` to
-- borrow those TCC grants prompt-free (keylog, screen/mic capture, read the API key).
-- It is therefore OFF by default. Diagnostics run through the log instead
-- (menu bar → Troubleshooting → "Write Diagnostics to Log", and a line at startup) — no open port needed.
-- Opt back in for live `hs -c` debugging with:  touch ~/.cache/senti/allow-ipc
if io.open(os.getenv("HOME") .. "/.cache/senti/allow-ipc") then
  require("hs.ipc")   -- developer opt-in: restores the `hs` command-line bridge
end

wf = wf or {}
wf.HOME    = os.getenv("HOME")
wf.DICTATE = wf.HOME .. "/.config/senti/senti-dictate.sh"
wf.PROMPTS = wf.HOME .. "/.config/senti/senti-prompt.sh"
wf.SESSION  = wf.HOME .. "/.config/senti/senti-session.sh"
-- Load the 2x bitmap and size it in points below. Loading the 1x file gave a
-- 22px image that Retina displays scaled up, which is why the icon looked blurry.
wf.MENUICON = wf.HOME .. "/.config/senti/menubar/mic@2x.png"
wf.COMMAND = wf.HOME .. "/.config/senti/senti-command.sh"
wf.KEYSH   = wf.HOME .. "/.config/senti/senti-key.sh"      -- the ONE key writer/reader (Keychain)
wf.MODELS  = wf.HOME .. "/.config/senti/ai-models.json"    -- provider + model registry
wf.UIPREF  = wf.HOME .. "/.config/senti/ui.pref"           -- app-ui settings (prompt_screen, panel_seen)
wf.LASTREQ = wf.HOME .. "/.cache/senti/last-request.json"  -- counts and names of the last AI call, no content
wf.LEGACYKEY = wf.HOME .. "/.config/senti/openai-key"      -- read only when senti-key.sh is missing
wf.VISION  = wf.HOME .. "/.config/senti/senti-vision.sh"
wf.CTXPRE  = wf.HOME .. "/.config/senti/senti-lib.sh"   -- run directly = prefetch context
wf.SELFILE = wf.HOME .. "/.cache/senti/selection.txt"
wf.SHOT    = wf.HOME .. "/.cache/senti/screen.png"
wf.AUTH    = wf.HOME .. "/.config/senti/senti-mic-auth"  -- AVFoundation mic-permission helper
wf.MODELSH = wf.HOME .. "/.config/senti/senti-model.sh"
wf.LOG     = wf.HOME .. "/Library/Logs/senti.log"
-- A path inside a shell string for hs.execute: single-quoted, with any quote in it escaped ($HOME can hold one).
function wf.shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
wf.BASH    = "/bin/bash"
wf.VCSH    = wf.HOME .. "/.config/senti/senti-voicecheck.sh"  -- the voice check engine
wf.VCDIR   = wf.HOME .. "/.cache/senti/voicecheck"            -- its takes, only while the window is open
-- A fresh install: no ui.pref yet AND no line this file ever wrote in senti.log. ui.pref alone is not
-- enough (it is written only by a menu toggle or the key-panel first run, so an upgrade with a key
-- may have none), and the scripts log too, but only senti.lua writes "[hs] ". Read before this
-- load's first log line.
function wf.isFreshInstall(prefExists, logHead)
  return not prefExists and not (type(logHead) == "string" and logHead:find("[hs] ", 1, true))
end
do
  local pf = io.open(wf.UIPREF); if pf then pf:close() end
  local lf, head = io.open(wf.LOG), nil
  if lf then head = lf:read(65536); lf:close() end
  wf.freshInstall = wf.isFreshInstall(pf ~= nil, head)
end
wf.micOK   = false   -- cached once macOS authorizes the mic
-- Without the helper (swiftc missing or its build failed at install) the probe can never
-- answer and hold-to-talk did nothing at all. Record anyway: a denied mic still shows up
-- as an all-zero clip, which the silence gate reports.
if not hs.fs.attributes(wf.AUTH) then wf.micOK = true end

-- ── Tunables ───────────────────────────────────────────────────────────
wf.TRAILING_SPACE = true   -- add a space after inserted text
wf.HOLD_VERBATIM  = 61     -- keycode: Right Option (⌥)  → hold to dictate
wf.HOLD_PROMPT    = 54     -- keycode: Right Command (⌘) → hold to dictate+optimize
wf.HOLD_FN        = 63     -- keycode: Fn / 🌐 (globe) key → hold to dictate, like right ⌥ (ui.pref
                            -- fn_command=1: Command, as it was until December 2026)
local TOGGLE_VERBATIM = {{"ctrl","alt"}, "d"}
local TOGGLE_PROMPT   = {{"ctrl","alt"}, "p"}
local TOGGLE_COMMAND  = {{"ctrl","alt"}, "c"}
local PASTE_LAST      = {{"ctrl","alt"}, "l"}   -- paste the last result again (kept in memory for 5 minutes)
local TOGGLE_CONTEXT  = {{"ctrl","alt"}, "v"}   -- screenshot + speak → context-aware insert

-- ── State ──────────────────────────────────────────────────────────────
wf.state = "idle"    -- "idle" | "recording" | "working"
wf.mode  = nil       -- "verbatim" | "prompt"
wf.held  = nil       -- keycode of the hold-key currently down, or nil
wf.targetHint = ""   -- frontmost app at capture time → which model we're prompting for
wf.sessKey    = ""   -- focused WINDOW id → distinguishes your parallel terminals
wf.sessLabel  = ""   -- that window's title → carries project + current task for free

-- ── BEGIN pure helpers ────────────────────────────────────────────────
-- Providers, keys, models and notices. Nothing in this block calls hs.* or touches the
-- disk, so the scratch tests load it alone with a stub table. Keys never pass through
-- here: Lua only ever sees presence and the last 4 characters, from
-- `senti-key.sh status --json`. Lua never calls `security` itself.
wf.PROVIDERS = { "openai", "anthropic", "openrouter" }
-- Fallbacks for a missing or broken ai-models.json. key_url checked 13 Nov 2026
-- (console.anthropic.com now redirects to platform.claude.com). `domains` is the
-- allowlist a key_url from the registry must sit under before Senti opens it.
wf.PROVIDER_INFO = {
  openai     = { label = "OpenAI",     host = "api.openai.com",
                 key_url = "https://platform.openai.com/api-keys", domains = { "openai.com" } },
  anthropic  = { label = "Anthropic",  host = "api.anthropic.com",
                 key_url = "https://platform.claude.com/settings/keys", domains = { "anthropic.com", "claude.com" } },
  openrouter = { label = "OpenRouter", host = "openrouter.ai",
                 key_url = "https://openrouter.ai/settings/keys", domains = { "openrouter.ai" } },
}

function wf.isProvider(p) return type(p) == "string" and wf.PROVIDER_INFO[p] ~= nil end

-- Same id pattern as ai.pref: ^[A-Za-z0-9._:/-]{1,80}$
function wf.validId(id)
  return type(id) == "string" and #id >= 1 and #id <= 80 and not id:find("[^%w%._:/%-]")
end

-- The shape senti-key.sh accepts: ^[A-Za-z0-9._-]{8,512}$ (anything else could break the
-- `security -i` command line, so the panel refuses it before a process ever sees it).
function wf.validKeyShape(k)
  return type(k) == "string" and #k >= 8 and #k <= 512 and not k:find("[^%w%._%-]")
end

-- Short, printable, single-line text from an untrusted file (registry, last request).
function wf.cleanText(v, max)
  if type(v) ~= "string" then return nil end
  v = v:gsub("[%c]", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if #v > (max or 80) then v = v:sub(1, max or 80) end
  return v
end

-- A key page URL is opened only when it is https and its host sits under the provider's
-- own domain. The page itself never supplies a URL; Lua looks it up by provider.
function wf.safeKeyURL(url, provider)
  local info = wf.PROVIDER_INFO[provider]
  if not info or type(url) ~= "string" or #url > 200 then return nil end
  local host = url:match("^https://([%w%.%-]+)/[%w%-%._~/%?=&#]*$")
  if not host then return nil end
  host = host:lower()
  for _, d in ipairs(info.domains) do
    if host == d or host:sub(-(#d + 1)) == "." .. d then return url end
  end
  return nil
end

local KEY_SOURCES = { keychain = true, file = true }
local ACTIVE_SOURCES = { env = true, ["config.sh"] = true, ["ai.pref"] = true, auto = true }

-- `senti-key.sh status --json` → a normalized table, or nil + reason. `decode` is
-- hs.json.decode in the app and a test decoder in the scratch tests.
function wf.parseKeyStatus(text, decode)
  if type(text) ~= "string" or text == "" then return nil, "empty" end
  local ok, t = pcall(decode, text)
  if not ok or type(t) ~= "table" then return nil, "not json" end
  local out = { keys = {}, active = nil }
  -- A locked Keychain reports its keys as absent: remember why, so a turn says "locked", not "add a key".
  if t.keychain == "unavailable" then out.keychain = "unavailable" end
  local keys = type(t.keys) == "table" and t.keys or {}
  for _, p in ipairs(wf.PROVIDERS) do
    local k = type(keys[p]) == "table" and keys[p] or {}
    local e = { present = (k.present == true) }
    if e.present then
      e.source = KEY_SOURCES[k.source] and k.source or "file"
      if type(k.last4) == "string" and #k.last4 <= 4 and not k.last4:find("[^%w%._%-]") then
        e.last4 = k.last4
      end
      if type(k.mode) == "string" and k.mode:match("^%d%d%d%d?$") then e.mode = k.mode end
    end
    out.keys[p] = e
  end
  local a = type(t.active) == "table" and t.active or nil
  if a and wf.isProvider(a.provider) then
    out.active = {
      provider = a.provider,
      text_model = wf.validId(a.text_model) and a.text_model or nil,
      vision_model = wf.validId(a.vision_model) and a.vision_model or nil,
      source = ACTIVE_SOURCES[a.source] and a.source or "auto",
    }
  end
  return out
end

local function num(v) return (type(v) == "number" and v >= 0 and v < 10000) and v or nil end

-- ai-models.json → { checked, unit, providers = {id → info}, models = { … } }.
-- Unknown providers and malformed rows are dropped; a broken file leaves the built-in
-- provider list and no models, so the panel still offers keys.
function wf.parseRegistry(text, decode)
  local reg = { providers = {}, models = {} }
  for _, p in ipairs(wf.PROVIDERS) do
    local f = wf.PROVIDER_INFO[p]
    reg.providers[p] = { id = p, label = f.label, host = f.host, key_url = f.key_url,
                         default = nil, available = (p == "openai") }
  end
  local t
  if type(text) == "string" and text ~= "" then
    local ok, v = pcall(decode, text)
    if ok and type(v) == "table" then t = v end
  end
  if not t then return reg, false end
  reg.checked = wf.cleanText(t.checked, 20)
  reg.unit = wf.cleanText(t.unit, 60)
  local ps = type(t.providers) == "table" and t.providers or {}
  for _, p in ipairs(wf.PROVIDERS) do
    local src, dst = ps[p], reg.providers[p]
    if type(src) == "table" then
      dst.label = wf.cleanText(src.label, 30) or dst.label
      if type(src.host) == "string" and src.host:match("^[%w%.%-]+$") then dst.host = src.host end
      dst.key_url = wf.safeKeyURL(src.key_url, p) or dst.key_url
      if wf.validId(src.default) then dst.default = src.default end
      if type(src.available) == "boolean" then dst.available = src.available end
    end
  end
  for _, m in ipairs(type(t.models) == "table" and t.models or {}) do
    if type(m) == "table" and wf.isProvider(m.provider) and wf.validId(m.id) then
      reg.models[#reg.models + 1] = {
        provider = m.provider, id = m.id,
        role = wf.cleanText(m.role, 80) or "",
        input = num(m.input), output = num(m.output),
        vision = (m.vision == true),
      }
    end
  end
  return reg, true
end

function wf.modelsFor(reg, provider)
  local out = {}
  for _, m in ipairs((reg and reg.models) or {}) do
    if m.provider == provider then out[#out + 1] = m end
  end
  return out
end

function wf.findModel(reg, provider, id)
  for _, m in ipairs(wf.modelsFor(reg, provider)) do if m.id == id then return m end end
  return nil
end

-- Which provider and models the AI modes will use. senti-key.sh resolves this already
-- (env > config.sh > ai.pref > auto); Lua mirrors only the auto rule for when the status
-- is not known yet: the first provider with a key, else OpenAI.
function wf.resolveActive(status, reg)
  local a = status and status.active
  local r = { source = "auto" }
  if a then
    r.provider, r.text_model, r.vision_model, r.source = a.provider, a.text_model, a.vision_model, a.source
  else
    r.provider = "openai"
    for _, p in ipairs(wf.PROVIDERS) do
      if status and status.keys[p] and status.keys[p].present then r.provider = p; break end
    end
  end
  local def = reg and reg.providers[r.provider] and reg.providers[r.provider].default
  r.text_model = r.text_model or def
  r.vision_model = r.vision_model or def
  r.pinned = (r.source == "env" or r.source == "config.sh")
  return r
end

-- Prices: at least 2 decimals, up to 3 when the registry has them ($0.825).
function wf.fmtPrice(v)
  if not v then return "?" end
  local s = string.format("%.3f", v):gsub("0$", "")
  return s
end

function wf.priceLine(m)
  if not (m and m.input and m.output) then return "Price not listed" end
  return "$" .. wf.fmtPrice(m.input) .. " in, $" .. wf.fmtPrice(m.output) .. " out per 1M tokens"
end

-- An estimate, labelled as one: 1,694 tokens in and 39 out, the measured median of a Prompt
-- rewrite without a screenshot (gpt-6-luna, 17 Nov 2026; CLAUDE.md, the same figures the
-- website's price rows use), at list prices. Claude also bills thinking tokens, which this
-- leaves out, so it says so. A screenshot raises it (median 4,597 in, 63 out).
function wf.fmtCost(m)
  if not (m and m.input and m.output) then return nil end
  local c = (m.input * 1694 + m.output * 39) / 1e6
  if c <= 0 then return "$0" end
  local d = math.max(2, 1 - math.floor(math.log(c, 10)))   -- 2 significant digits
  return "$" .. string.format("%." .. d .. "f", c)
end

function wf.costEstimate(m)
  local c = wf.fmtCost(m)
  if not c then return nil end
  local s = "About " .. c .. " per prompt"
  if m.provider == "anthropic" or m.id:find("^anthropic/") then s = s .. ", plus thinking" end
  return s .. " (estimate)"
end

-- Exit codes 10 to 19 from senti-ai.sh / senti-key.sh → the notice the user sees.
-- Each template is kept as one literal string (lead plan section 4 item 6, keychain
-- contract): <P> is the provider label, <id> the model id.
wf.NOTICE = {
  [10] = "Add a <P> key to use this mode: Senti menu ▸ AI ▸ Provider and Key. What you said is on the clipboard.",
  [11] = "<P> did not accept the key. Check it in Senti menu ▸ AI ▸ Provider and Key.",
  [12] = "<P> says the account is out of quota or credit.",
  [13] = "<P> does not offer the model <id>. Pick another in the menu bar.",
  [14] = "The model declined this request. What you said is on the clipboard.",
  [15] = "Senti could not reach <P>. What you said is on the clipboard.",
  [16] = "<P> had a server error. Try again in a moment.",
  [17] = "The answer came back empty. Try a shorter request.",
  [18] = "<P> rejected the request.",
  [19] = "The macOS Keychain is locked or unavailable; Senti will use the key file instead",
}
-- A turn that ends with 19 had no key file to fall back on (senti-ai.sh); the text above is for saving a key.
wf.NOTICE_LOCKED = "The macOS Keychain is locked or unavailable, so Senti could not read your key. Unlock it and try again."
wf.NOTICE_OTHER = "The request failed. Check your network, and your key in Senti menu ▸ AI ▸ Provider and Key."
local CLIP_LINE = "What you said is on the clipboard."
local SEL_LINE = "Your selection is unchanged."

-- mode "command" restores the user's own clipboard and leaves the selection alone, so it
-- must never claim the words are on the clipboard. Every other AI mode hands them back.
function wf.noticeFor(code, label, model, mode)
  local t = (code == 19 and wf.NOTICE_LOCKED) or wf.NOTICE[code] or wf.NOTICE_OTHER
  t = t:gsub("<P>", function() return label or "The provider" end)
       :gsub("<id>", function() return model or "you picked" end)
  t = t:gsub("^Add a ([AEIOU])", "Add an %1")   -- an article that fits OpenAI or Anthropic
  t = t:gsub(" " .. CLIP_LINE:gsub("%.", "%%.") .. "$", "")
  return t .. "\n" .. ((mode == "command") and SEL_LINE or CLIP_LINE)
end

-- `senti-key.sh test` → one of the panel's states. The JSON line wins; the exit code is
-- the fallback when the line is missing.
wf.TEST_LABEL = { connected = "Connected", unverified = "Could not verify", rejected = "Rejected",
                  network = "No network", none = "No key saved", keychain = "Keychain locked",
                  error = "Test failed" }
local TEST_BY_RESULT = { ok = "connected", unverified = "unverified", rejected = "rejected",
                         network = "network", no_key = "none" }
local TEST_BY_CODE = { [0] = "connected", [10] = "none", [11] = "rejected", [15] = "network",
                       [16] = "unverified", [19] = "keychain" }
function wf.testState(code, stdout, decode)
  local line = type(stdout) == "string" and stdout:match("(%b{})") or nil
  if line and decode then
    local ok, t = pcall(decode, line)
    if ok and type(t) == "table" and TEST_BY_RESULT[t.result] then
      return TEST_BY_RESULT[t.result], (t.model_listed == false)
    end
  end
  return TEST_BY_CODE[code] or "error", false
end
-- One line under the key field after a test. No key ever appears here.
function wf.testDetail(state, label, host, model, unlisted)
  label, host = label or "The provider", host or "the provider"
  if state == "connected" then
    if model and unlisted then return model .. " is not on this key. Pick another model below." end
    if model then return model .. " is on this key." end
    return label .. " accepted the key."
  elseif state == "rejected" then return label .. " refused this key. Paste it again, or remove it."
  elseif state == "unverified" then return host .. " gave no clear answer. The key may still work."
  elseif state == "network" then return "Senti could not reach " .. host .. ". Check your connection."
  elseif state == "none" then return "No key is saved for " .. label .. "."
  elseif state == "keychain" then return wf.NOTICE[19] .. "."
  end
  return "The key test did not run."
end

-- The page talks to Lua only through these messages. Anything else, or a field of the
-- wrong type, is dropped. Only fields named here are copied out, so nothing extra from
-- the page reaches the handlers.
local BRIDGE = { ready = {}, save = { provider = true, key = true }, test = { provider = true },
                 clear = { provider = true }, use = { provider = true, model = true },
                 getkey = { provider = true }, close = {} }
function wf.validateBridge(body)
  if type(body) ~= "table" or type(body.type) ~= "string" then return nil, "not a message" end
  local spec = BRIDGE[body.type]
  if not spec then return nil, "unknown type" end
  local m = { type = body.type }
  if spec.provider then
    if not wf.isProvider(body.provider) then return nil, "bad provider" end
    m.provider = body.provider
  end
  if spec.key then
    if not wf.validKeyShape(body.key) then return nil, "bad key shape" end
    m.key = body.key
  end
  if spec.model then
    if not wf.validId(body.model) then return nil, "bad model id" end
    m.model = body.model
  end
  return m
end

-- The voice check window has its own message set, so neither page can send the other's messages.
-- The page sends take ids, typed names and the names to keep, nothing else: Lua builds the
-- sentences, clips and fixes from its own state. Names follow senti-voicecheck.sh's NAME_OK (a
-- letter or digit first, then letters, digits, space . ' -, at most 40 characters) and at most 4
-- words; Lua is stricter on spacing (no leading, trailing or double spaces).
function wf.vcValidId(id)
  if type(id) ~= "string" then return false end
  if id == "r1" or id == "r2" or id == "q1" then return true end
  local n = id:match("^n(%d%d?)[ab]$")
  n = tonumber(n)
  return n ~= nil and n >= 1 and n <= 10 and tostring(n) == id:match("^n(%d%d?)")
end
function wf.vcValidName(n)
  if type(n) ~= "string" or #n < 1 or #n > 40 then return false end
  if not n:match("^[%w][%w .'%-]*$") or n:find("  ", 1, true) or n:match("%s$") then return false end
  local words = 0
  for _ in n:gmatch("%S+") do words = words + 1 end
  return words <= 4
end
local function vcNameList(t)   -- 0 to 10 valid names, no repeats (case-insensitive), a plain array
  if type(t) ~= "table" then return nil end
  local out, seen, n = {}, {}, 0
  for _ in pairs(t) do n = n + 1 end
  if n > 10 or n ~= #t then return nil end
  for i = 1, n do
    local v = t[i]
    if not wf.vcValidName(v) or seen[v:lower()] then return nil end
    seen[v:lower()] = true; out[i] = v
  end
  return out
end
local VC_BRIDGE = { vc_ready = {}, vc_begin = {}, vc_start = { id = true }, vc_stop = { id = true },
                    vc_next = {}, vc_names = { names = true }, vc_save = { names = true }, vc_nosave = {},
                    vc_mic = {}, vc_close = {} }
function wf.validateVC(body)
  if type(body) ~= "table" or type(body.type) ~= "string" then return nil, "not a message" end
  local spec = VC_BRIDGE[body.type]
  if not spec then return nil, "unknown type" end
  local m = { type = body.type }
  if spec.id then
    if not wf.vcValidId(body.id) then return nil, "bad take id" end
    m.id = body.id
  end
  if spec.names then
    local l = vcNameList(body.names)
    if not l then return nil, "bad names" end
    m.names = l
  end
  return m
end

-- "Written for": the destination family the last Prompt turn was tailored to, from the
-- note name senti-ai.sh records in last-request.json (prompts/models/<family>.md).
local FAMILY = { openai = "OpenAI models (ChatGPT, Codex)", anthropic = "Claude",
                 ["google-open"] = "Gemini and open models", ["google-and-open"] = "Gemini and open models",
                 universal = "Any model (general guidance)", _techniques = "Any model (general guidance)" }
function wf.writtenForLabel(note)
  note = wf.cleanText(note, 60)
  if not note or note == "" then return nil end
  local key = note:gsub("%.md$", "")
  local name = FAMILY[key] or (key:find("^claude") and "Claude (" .. key .. ")") or key
  return name .. ", detected in your last prompt"
end

-- last-request.json → what the "What the last AI request sent" window shows. Untrusted
-- input: every string is cleaned and capped, unknown sources get a neutral label, and
-- nothing is copied that the contract does not name.
local PART_LABEL = { speech = "What you said", selection = "Selected text", window_title = "Window title",
                     session = "Earlier turns in this window", vault = "Notes from your vault",
                     notion = "Your Notion page",
                     target_digest = "Guidance for the destination model" }
local MODE_LABEL = { prompt = "Prompt", command = "Command", context = "Context" }
local function thousands(n)
  local s = tostring(math.floor(n + 0.5))
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (out:gsub("^,", ""))
end
wf.thousands = thousands
function wf.lastRequestView(t, labelFor)
  if type(t) ~= "table" then return { empty = true } end
  local rows = {}
  local function add(k, v) if v and v ~= "" then rows[#rows + 1] = { k = k, v = v } end end
  if type(t.ts) == "number" then add("When", os.date("%d %b %Y, %H:%M:%S", math.floor(t.ts)))
  else add("When", wf.cleanText(t.ts, 40)) end
  add("Mode", MODE_LABEL[t.mode] or wf.cleanText(t.mode, 20))
  local prov = wf.isProvider(t.provider) and t.provider or nil
  local plabel = prov and ((labelFor and labelFor(prov)) or wf.PROVIDER_INFO[prov].label) or wf.cleanText(t.provider, 30)
  local host = (type(t.host) == "string" and t.host:match("^[%w%.%-]+$")) and t.host or nil
  add("Sent to", plabel and (plabel .. (host and (" at " .. host) or "")) or host)
  local model = wf.validId(t.model) and t.model or nil
  local effort = (type(t.effort) == "string" and t.effort:match("^%a+$")) and t.effort or nil
  add("Model", model and (model .. (effort and (", effort " .. effort) or "")) or nil)
  if type(t.screenshot) == "boolean" then add("Screenshot", t.screenshot and "Yes, a downscaled copy of your screen" or "No") end
  if type(t.result) == "string" then
    local code = tonumber(t.result:match("^exit:(%d+)$"))
    local ms = (type(t.ms) == "number" and t.ms >= 0) and string.format(" in %.1f s", t.ms / 1000) or ""
    if t.result == "ok" then add("Result", "Answered" .. ms)
    elseif code then add("Result", "Failed with exit " .. code .. ms)
    else add("Result", wf.cleanText(t.result, 30)) end
  end
  if type(t.tokens) == "table" then
    local tk = t.tokens
    local parts = {}
    if type(tk["in"]) == "number" then parts[#parts + 1] = thousands(tk["in"]) .. " in" end
    if type(tk.out) == "number" then parts[#parts + 1] = thousands(tk.out) .. " out" end
    if type(tk.cache_read) == "number" and tk.cache_read > 0 then parts[#parts + 1] = thousands(tk.cache_read) .. " from cache" end
    if #parts > 0 then add("Tokens", table.concat(parts, ", ")) end
  end
  local list = {}
  for _, part in ipairs(type(t.parts) == "table" and t.parts or {}) do
    if type(part) == "table" and #list < 20 then
      list[#list + 1] = {
        label = PART_LABEL[part.source] or "Other context",
        note = wf.cleanText(part.note, 60),
        chars = (type(part.chars) == "number" and part.chars >= 0) and (thousands(part.chars) .. " characters") or nil,
      }
    end
  end
  return { empty = false, rows = rows, parts = list }
end

-- HUD motion maths. easeBar: frame-rate independent exponential approach with a fast
-- attack (0.03 s) and a slower release (0.09 s); dt is clamped so a stalled timer can't
-- overshoot. easeTo: the same with one time constant. mixColor: RGB blend, k in 0..1.
function wf.easeTo(d, t, dt, tau)
  dt = math.max(0, math.min(0.1, dt or 0))
  return d + (t - d) * (1 - math.exp(-dt / tau))
end
function wf.easeBar(d, t, dt)
  return wf.easeTo(d, t, dt, (t > d) and 0.03 or 0.09)
end
function wf.mixColor(a, b, k, alpha)
  k = math.max(0, math.min(1, k or 0))
  return { red = a.red + (b.red - a.red) * k, green = a.green + (b.green - a.green) * k,
           blue = a.blue + (b.blue - a.blue) * k, alpha = alpha or 1 }
end

-- How long a toast stays: long enough to read, never a fixed 3 s for an 18-word warning.
-- min(8, max(2.5, 1.2 + 0.3 per word)); an explicit value can only raise it (u4 fix 9).
function wf.toastSeconds(msg, secs)
  local words = 0
  for _ in tostring(msg or ""):gmatch("%S+") do words = words + 1 end
  local auto = math.min(8, math.max(2.5, 1.2 + 0.3 * words))
  return math.max(auto, tonumber(secs) or 0)
end

-- ~/.config/senti/ui.pref: strict key=value lines, never sourced or executed.
function wf.parseUIPref(text)
  local p = { prompt_screen = true, panel_seen = false, mute_recording = false, voicecheck_seen = false,
              fn_command = false }
  for line in (type(text) == "string" and text or ""):gmatch("[^\n]+") do
    local k, v = line:match("^%s*([%w_]+)%s*=%s*([01])%s*$")
    if k == "prompt_screen" then p.prompt_screen = (v == "1")
    elseif k == "panel_seen" then p.panel_seen = (v == "1")
    elseif k == "mute_recording" then p.mute_recording = (v == "1")
    elseif k == "voicecheck_seen" then p.voicecheck_seen = (v == "1")
    elseif k == "fn_command" then p.fn_command = (v == "1") end
  end
  return p
end
function wf.serializeUIPref(p)
  return "prompt_screen=" .. (p.prompt_screen and "1" or "0") .. "\n" ..
         "panel_seen=" .. (p.panel_seen and "1" or "0") .. "\n" ..
         "mute_recording=" .. (p.mute_recording and "1" or "0") .. "\n" ..
         "voicecheck_seen=" .. (p.voicecheck_seen and "1" or "0") .. "\n" ..
         "fn_command=" .. (p.fn_command and "1" or "0") .. "\n"
end
-- Snippets (~/.config/senti/snippets.txt): "what you say | what Senti types". Only a WHOLE
-- dictation that is exactly the phrase expands (compared without case or outer punctuation),
-- so a phrase inside a sentence never fires. "\n" in the text is a line break. Local only.
function wf.snipKey(s)
  s = (type(s) == "string" and s or ""):lower():gsub("%s+", " ")
  s = s:gsub("^[%s%p]+", ""):gsub("[%s%p]+$", "")
  return s
end
function wf.parseSnippets(text)
  local t = {}
  for line in (type(text) == "string" and text or ""):gmatch("[^\r\n]+") do
    if not line:match("^%s*#") then
      local k, v = line:match("^(.-)|(.*)$")
      if k and v then
        k = wf.snipKey(k); v = v:gsub("^%s+", ""):gsub("%s+$", ""):gsub("\\n", "\n")
        if k ~= "" and v ~= "" then t[k] = v end
      end
    end
  end
  return t
end
-- ── END pure helpers ──────────────────────────────────────────────────

-- ── Logging (so one test press reveals exactly where it breaks) ─────────
function wf.log(msg)
  local f = io.open(wf.LOG, "a")
  if f then f:write(os.date("%Y-%m-%d %H:%M:%S") .. " [hs] " .. msg .. "\n"); f:close() end
end

-- ── UI ─────────────────────────────────────────────────────────────────
-- Menu bar uses a real template image, not an emoji in setTitle: macOS keeps
-- only the alpha channel and tints it for light/dark/active automatically, which
-- is what makes it sit correctly next to system items. State is carried by the
-- floating HUD (which is only ever visible in the non-idle states anyway).
local function menuIcon()
  local img = hs.image.imageFromPath(wf.MENUICON)
  -- 22x18pt, the size make-icon.sh renders at. Any other size makes macOS
  -- resample the bitmap, which is what blurred the old icon.
  if img then img:setSize({ w = 22, h = 18 }); img:template(true) end
  return img
end

-- ── Floating HUD pill: a small bottom-center overlay with a live waveform ─
-- Deliberately quiet: no logo and, for plain dictation, no text. The pill is
-- only on screen while you are speaking, so it should stay out of the way and
-- say one thing: "I'm hearing you". The AI modes add a short label, because
-- there the pill is the only place that says which mode a held key started.
-- The brand mark lives in the menu bar, the app icon and the toasts instead.
-- Text uses the macOS system font through its UI names, which every Mac has.
-- Naming "SF Pro Text" only works where Apple's font download is installed;
-- elsewhere macOS silently substitutes another face. Sizes follow Apple's HIG:
-- 13 pt is the macOS default, medium weight for the mode label.
local SYS_FONT, SYS_FONT_MEDIUM = ".AppleSystemUIFont", ".AppleSystemUIFontMedium"
local HUD_H, NBARS = 34, 9
local BAR_W, BAR_PITCH = 3, 7
local BARS_SPAN = (NBARS - 1) * BAR_PITCH + BAR_W
local HUD_PAD, LABEL_W, LABEL_GAP = 20, 68, 10
local ACCENT  = { red = 0.302, green = 0.580, blue = 1.000, alpha = 1 }  -- brand blue (toasts, working)
-- RGB, not { white = … }, so the recording → working blend can mix the two.
local VOICE   = { red = 0.97, green = 0.97, blue = 0.97, alpha = 1 }       -- recording
local WORKING = ACCENT                                                    -- transcribing / thinking
-- Motion (u4-motion fixes 3, 5, 7, 8, 10, 14). One render rate, used only while the pill
-- shows; drop HUD_FPS to 30 if a 10 s hold costs Hammerspoon more than about 15% CPU.
local HUD_FPS      = 60
local SAMPLE_EVERY = 0.05   -- s between capture.wav reads (sox writes a 64 ms block)
local BLEND        = 0.2    -- s for the recording → working colour and height blend
local WAIT_ALPHA   = 0.45   -- bars before the first real audio block: armed, not hearing
local AI_LABEL     = { prompt = "Prompt", command = "Command", context = "Context" }
wf.hud = wf.hud or {}
wf.hud.barX, wf.hud.levels, wf.hud.shown, wf.hud.drawn = HUD_PAD, {}, {}, {}
wf.hud.live, wf.hud.seen, wf.hud.lastSize, wf.hud.since = false, false, 0, 0

-- macOS Reduce Motion: read at launch and again at each key-down (a cheap system call,
-- no process). When on, fades and blends are skipped and the working wave is a still
-- strip; bars that draw the live mic level are content and keep moving.
function wf.readReduceMotion()
  local ok, acc = pcall(hs.screen.accessibilitySettings)
  wf.hud.reduce = (ok and type(acc) == "table" and acc.ReduceMotion == true) or false
  return wf.hud.reduce
end
wf.readReduceMotion()

-- Element indices. Named because a bare c[3] is unreadable and the waveform
-- loop appends after them — inserting an element silently shifts every access.
local I_LABEL = 3

local function hudBuild()
  local c = hs.canvas.new({ x = 0, y = 0, w = BARS_SPAN + 2 * HUD_PAD, h = HUD_H })
  c:level(hs.canvas.windowLevels.overlay)
  c:behavior({ "canJoinAllSpaces", "stationary" })

  -- No frame on these two: they fill the canvas, so resizing the canvas in
  -- hudLayout resizes the pill with it.
  c[1] = { type = "rectangle", action = "fill",
           roundedRectRadii = { xRadius = HUD_H / 2, yRadius = HUD_H / 2 },
           fillColor = { red = 0.043, green = 0.043, blue = 0.055, alpha = 0.94 } }
  c[2] = { type = "rectangle", action = "stroke",
           roundedRectRadii = { xRadius = HUD_H / 2, yRadius = HUD_H / 2 },
           strokeColor = { white = 1, alpha = 0.12 }, strokeWidth = 1 }

  c[I_LABEL] = { type = "text", text = "",
                 frame = { x = HUD_PAD - 4, y = HUD_H / 2 - 9, w = LABEL_W, h = 18 },
                 textColor = { white = 0.97, alpha = 1 }, textSize = 13,
                 textFont = SYS_FONT_MEDIUM }

  for i = 1, NBARS do
    c[I_LABEL + i] = { type = "rectangle", action = "fill",
                       roundedRectRadii = { xRadius = BAR_W / 2, yRadius = BAR_W / 2 },
                       fillColor = VOICE,
                       frame = { x = HUD_PAD + (i - 1) * BAR_PITCH, y = HUD_H / 2 - 1.5,
                                 w = BAR_W, h = 3 } }
  end
  return c
end

-- Size and place the pill for this turn: bars only, or label + bars.
local function hudLayout(label)
  local c = wf.hud.canvas
  local w = BARS_SPAN + 2 * HUD_PAD
  wf.hud.barX = HUD_PAD
  if label then
    w = w + LABEL_W + LABEL_GAP - 4
    wf.hud.barX = w - HUD_PAD - BARS_SPAN
  end
  local scr = hs.screen.mainScreen():frame()
  c:frame({ x = scr.x + (scr.w - w) / 2, y = scr.y + scr.h - HUD_H - 28, w = w, h = HUD_H })
  c[I_LABEL].text = label or ""
end

-- Live level: while you speak, the bars draw what the mic actually hears. sox appends
-- capture.wav in 2048-byte blocks (64 ms of 16 kHz mono s16; --buffer in
-- senti-dictate.sh) and each new block becomes one bar entering on the right. A mic
-- macOS has silently muted records zeros with no prompt (see Gotchas); here that shows
-- as flat bars while you talk, not as an empty result afterwards. Read-only: nothing
-- is written, logged or cached, and the samples never leave readLevels.
local WAV_HDR, LEVEL_BLOCK = 44, 2048   -- sox's WAV header; bytes of audio per bar
local DB_FLOOR, DB_TOP = -55, -15       -- dBFS drawn as the shortest / tallest bar
-- s for capture.wav to appear before the synthetic fallback. Keyed on the file, not on
-- audio: sox creates it ~0.24 s after key-down but the first full block lands ~0.45 s
-- (measured), later on a Bluetooth mic, and a slow mic must rest flat, not fake a voice.
local LIVE_GRACE = 1.0

-- Whole blocks written since lastSize → their RMS levels (0..1), oldest first, at most
-- `cap`; the size consumed up to, so a partial block waits for the next tick; and
-- whether the file exists at all.
local function readLevels(path, lastSize, cap)
  local f = io.open(path, "rb")
  if not f then return {}, 0, false end
  local size = f:seek("end") or 0
  if size < lastSize then lastSize = 0 end           -- a new capture replaced the file
  local blocks = math.min(cap, (size - math.max(WAV_HDR, lastSize)) // LEVEL_BLOCK)
  if blocks < 1 then f:close(); return {}, lastSize, true end
  local from = size - blocks * LEVEL_BLOCK
  from = from - (from - WAV_HDR) % 2                 -- stay on a sample boundary
  f:seek("set", from)
  local data = f:read(blocks * LEVEL_BLOCK) or ""
  f:close()
  blocks = math.min(blocks, #data // LEVEL_BLOCK)    -- the sweep may truncate mid-read
  local out, n = {}, LEVEL_BLOCK // 2
  for b = 0, blocks - 1 do
    local sum = 0
    for i = b * LEVEL_BLOCK + 1, (b + 1) * LEVEL_BLOCK - 1, 2 do
      local s = string.unpack("<i2", data, i)
      sum = sum + s * s
    end
    out[#out + 1] = math.sqrt(sum / n) / 32768
  end
  return out, size, true
end

-- Loudness is logarithmic, so map dBFS, not raw RMS: a linear scale leaves normal
-- speech on a quiet built-in mic as a barely moving strip.
local function levelHeight(rms)
  if rms <= 0 then return 3 end
  local t = (20 * math.log(rms, 10) - DB_FLOOR) / (DB_TOP - DB_FLOOR)
  return 3 + 15 * math.max(0, math.min(1, t))
end

-- Pull any new audio into the bar history. Fails quiet: an unreadable file is the same
-- as no new audio.
local function hudSample()
  local ok, got, size, exists = pcall(readLevels, wf.CACHE .. "/capture.wav", wf.hud.lastSize, NBARS)
  if not ok then return end
  wf.hud.lastSize = size
  if exists then wf.hud.seen = true end
  if #got == 0 then return end
  wf.hud.live = true
  -- Once per turn: how long after key-down the first audio block reached the file. Numbers
  -- only. This is the real-microphone figure (the first word is lost in this gap).
  if not wf.firstAudioLogged and wf.keyDownAt then
    wf.firstAudioLogged = true
    wf.log(string.format("capture: first audio block %d ms after key-down", math.floor((hs.timer.secondsSinceEpoch() - wf.keyDownAt) * 1000)))
  end
  local lv = wf.hud.levels
  for _, rms in ipairs(got) do table.remove(lv, 1); lv[NBARS] = levelHeight(rms) end
end

-- One timer for every state, at HUD_FPS and only while the pill is on screen. Each bar keeps
-- a displayed height that eases toward its target (wf.easeBar: fast attack, slower
-- release), so 64 ms audio blocks arriving on a 50 ms read gate no longer step the bars in
-- a move, move, move, hold rhythm. Recording: the measured level; until the first block
-- lands the bars rest flat and dim (armed, not hearing). If capture.wav never appears within
-- LIVE_GRACE (WF_RUN moved it, or sox failed to start) a synthetic wave stands in, so the
-- pill never looks hung. Working: a travelling wave, blended in from wherever the bars were.
local function setBarColor(c, col)
  for i = 1, NBARS do c[I_LABEL + i].fillColor = col end
end

local function hudTick()
  local H, c = wf.hud, wf.hud.canvas
  if not c then return end
  local now = hs.timer.secondsSinceEpoch()
  local dt = math.max(0, math.min(0.1, now - (H.lastTick or now)))
  H.lastTick = now
  H.phase = (H.phase or 0) + dt
  local working = (H.state == "working")
  local waiting = false
  if not working then
    if now - (H.lastSample or 0) >= SAMPLE_EVERY then H.lastSample = now; hudSample() end
    waiting = not H.live and (H.seen or (now - H.since) < LIVE_GRACE)
  end
  -- k: 0 = recording look, 1 = working look, smoothstepped over BLEND seconds.
  local k = 0
  if working then
    k = H.reduce and 1 or math.min(1, (now - (H.blendAt or now)) / BLEND)
    k = k * k * (3 - 2 * k)
  end
  local aTarget = (waiting and not working) and WAIT_ALPHA or 1
  H.alpha = H.reduce and aTarget or wf.easeTo(H.alpha or aTarget, aTarget, dt, 0.08)
  local col = wf.mixColor(VOICE, WORKING, k, H.alpha)
  local last = H.lastColor
  if not last or math.abs(last.red - col.red) + math.abs(last.blue - col.blue) + math.abs(last.alpha - col.alpha) > 0.004 then
    setBarColor(c, col); H.lastColor = col
  end
  for i = 1, NBARS do
    local t
    if working then
      local wave = H.reduce and 6 or (3 + 7 * (0.5 + 0.5 * math.sin(H.phase * 4.4 - i * 0.7)))
      t = (H.frozen[i] or 3) * (1 - k) + wave * k
    elseif H.live then
      t = H.levels[i]
    elseif waiting then
      t = 3
    else
      -- Floor the envelope at 0.6 so the outer bars stay bars, not dots.
      local env = 0.6 + 0.4 * math.sin(math.pi * (i - 0.5) / NBARS)
      t = 3 + 15 * env * (0.5 + 0.5 * math.sin(H.phase * 6 + i * 0.75))
    end
    local d = (working and H.reduce) and t or wf.easeBar(H.shown[i] or 3, t, dt)
    H.shown[i] = d
    if math.abs(d - (H.drawn[i] or -1)) > 0.05 then
      H.drawn[i] = d
      c[I_LABEL + i].frame = { x = H.barX + (i - 1) * BAR_PITCH, y = (HUD_H - d) / 2, w = BAR_W, h = d }
    end
  end
end

local function startHudTimer()
  if not wf.hud.timer then
    wf.hud.lastTick = hs.timer.secondsSinceEpoch()
    wf.hud.timer = hs.timer.doEvery(1 / HUD_FPS, hudTick)
  end
end

-- Retire a canvas: fade it out on its own and delete it later. The next turn always gets a
-- fresh canvas, so a key press during a fade never fights the old one (u4 fix 8).
local function retireCanvas(c, fade)
  if not c then return end
  if fade and not wf.hud.reduce then
    c:hide(fade)
    hs.timer.doAfter(fade + 0.13, function() c:delete() end)
  else
    c:delete()
  end
end

local function freshCanvas()
  if wf.hud.flashTimer then wf.hud.flashTimer:stop(); wf.hud.flashTimer = nil end
  retireCanvas(wf.hud.canvas, nil)
  wf.hud.canvas = hudBuild()
  wf.hud.drawn, wf.hud.lastColor = {}, nil
  return wf.hud.canvas
end

function wf.hud.show(s)
  local H = wf.hud
  if s == "thinking" then s = "working" end   -- one state now; the label already says Thinking
  if s == "recording" then
    wf.readReduceMotion()
    local c = freshCanvas()
    -- A fresh history per turn. Start from the current size of any capture.wav still
    -- on disk, so a previous turn's audio is never drawn as this one's.
    H.levels, H.shown, H.live, H.seen = {}, {}, false, false
    for i = 1, NBARS do H.levels[i] = 3; H.shown[i] = 3 end
    H.lastSize = hs.fs.attributes(wf.CACHE .. "/capture.wav", "size") or 0
    H.since, H.lastSample, H.phase = hs.timer.secondsSinceEpoch(), 0, 0
    H.state, H.alpha = "recording", WAIT_ALPHA
    -- Plain dictation shows bars only; the AI modes name themselves.
    hudLayout(AI_LABEL[wf.mode])
    hudTick()
    c:show()                                   -- instant: a key press wants instant feedback
  elseif s == "working" then
    if not H.canvas then                       -- e.g. a watchdog path with no recording pill
      freshCanvas(); H.shown, H.levels = {}, {}
      for i = 1, NBARS do H.shown[i] = 3; H.levels[i] = 3 end
      H.alpha, H.phase = 1, 0
      hudLayout(AI_LABEL[wf.mode] and "Thinking" or nil)
      H.canvas:show()
    end
    if H.state ~= "working" then
      H.state, H.blendAt, H.frozen = "working", hs.timer.secondsSinceEpoch(), {}
      for i = 1, NBARS do H.frozen[i] = H.shown[i] or 3 end
    end
    -- AI modes swap "Prompt" for "Thinking" in the same box: the width stays put (it used
    -- to pop 173 → 99 → 173 px). Plain dictation stays bars only.
    if AI_LABEL[wf.mode] then H.canvas[I_LABEL].text = "Thinking" end
  end
  startHudTimer()
end

function wf.hud.hide()
  local H = wf.hud
  if H.timer then H.timer:stop(); H.timer = nil end
  local old = H.canvas
  H.canvas, H.state = nil, nil
  retireCanvas(old, 0.12)
end

-- A one-word message in the pill (for example "Cancelled"), centred, then gone.
function wf.hud.flash(text, secs)
  local H = wf.hud
  if H.timer then H.timer:stop(); H.timer = nil end
  H.state = nil
  local c = freshCanvas()
  local w = LABEL_W + 2 * HUD_PAD
  local scr = hs.screen.mainScreen():frame()
  c:frame({ x = scr.x + (scr.w - w) / 2, y = scr.y + scr.h - HUD_H - 28, w = w, h = HUD_H })
  c[I_LABEL].text = hs.styledtext.new(text, { font = { name = SYS_FONT_MEDIUM, size = 13 },
    color = { white = 0.97, alpha = 1 }, paragraphStyle = { alignment = "center" } })
  c[I_LABEL].frame = { x = HUD_PAD, y = HUD_H / 2 - 9, w = LABEL_W, h = 18 }
  setBarColor(c, { white = 0, alpha = 0 })
  c:show()
  H.flashTimer = hs.timer.doAfter(secs or 1, function()
    H.flashTimer = nil
    if H.canvas == c and H.state == nil then H.canvas = nil; retireCanvas(c, 0.12) end
  end)
end

-- ── Toast: short messages in the same dark pill language as the HUD ──────
-- Centred text in a pill sized to fit it, sitting just above where the HUD
-- appears. One brand colour: info and success look the same, because "it
-- worked" needs no special colour. Only a warning changes anything, and it
-- changes the outline, not the text.
wf.toast = { canvas = nil, timer = nil }
local T_INFO = ACCENT
local T_OK   = ACCENT
local T_WARN = { red = 0.98, green = 0.62, blue = 0.24, alpha = 1 }
local TOAST_FONT = { name = SYS_FONT, size = 13 }

-- Soft in (0.15 s) and out (0.12 s) like the pill; a replaced toast fades instead of
-- vanishing. Hovering holds it, so a warning with a menu path can be read to the end.
local function retireToast(c)
  if not c then return end
  if wf.hud.reduce then c:delete(); return end
  c:hide(0.12)
  hs.timer.doAfter(0.25, function() c:delete() end)
end

function wf.notify(msg, secs, tone)
  tone = tone or T_INFO
  msg = tostring(msg)
  secs = wf.toastSeconds(msg, secs)
  local text = hs.styledtext.new(msg, {
    font = TOAST_FONT, color = { white = 0.97, alpha = 1 },
    paragraphStyle = { alignment = "center", lineSpacing = 3 } })
  -- Measure the real text so the pill hugs it. A fixed-width pill with
  -- left-aligned text is what made short messages look off-centre.
  local size = hs.drawing.getTextDrawingSize(text) or { w = 320, h = 18 }
  local padX, padY = 24, 12
  local W = math.max(180, math.min(560, math.ceil(size.w) + 2 * padX))
  local H = math.ceil(size.h) + 2 * padY
  local radius = math.min(H / 2, 18)
  local scr = hs.screen.mainScreen():frame()
  if wf.toast.timer then wf.toast.timer:stop(); wf.toast.timer = nil end
  retireToast(wf.toast.canvas); wf.toast.canvas = nil
  local c = hs.canvas.new({ x = scr.x + (scr.w - W) / 2,
                            y = scr.y + scr.h - H - 76, w = W, h = H })
  c:level(hs.canvas.windowLevels.overlay)
  c:behavior({ "canJoinAllSpaces", "stationary" })
  c[1] = { type = "rectangle", action = "fill", trackMouseEnterExit = true,
           roundedRectRadii = { xRadius = radius, yRadius = radius },
           fillColor = { red = 0.043, green = 0.043, blue = 0.055, alpha = 0.94 } }
  local warn = (tone == T_WARN)
  c[2] = { type = "rectangle", action = "stroke",
           roundedRectRadii = { xRadius = radius, yRadius = radius },
           strokeColor = warn and { red = 0.98, green = 0.62, blue = 0.24, alpha = 0.7 }
                               or { white = 1, alpha = 0.12 },
           strokeWidth = 1 }
  c[3] = { type = "text", text = text,
           frame = { x = padX, y = padY, w = W - 2 * padX, h = H - 2 * padY } }
  local function expire()
    wf.toast.timer = nil
    if wf.toast.canvas == c then wf.toast.canvas = nil; retireToast(c) end
  end
  local deadline = hs.timer.secondsSinceEpoch() + secs
  c:clickActivating(false)
  c:canvasMouseEvents(nil, nil, true)
  c:mouseCallback(function(_, event)
    if wf.toast.canvas ~= c then return end
    if event == "mouseEnter" then
      if wf.toast.timer then wf.toast.timer:stop(); wf.toast.timer = nil end
    elseif event == "mouseExit" then
      local left = math.max(1.5, deadline - hs.timer.secondsSinceEpoch())
      deadline = hs.timer.secondsSinceEpoch() + left
      if wf.toast.timer then wf.toast.timer:stop() end
      wf.toast.timer = hs.timer.doAfter(left, expire)
    end
  end)
  c:show(wf.hud.reduce and 0 or 0.15)
  wf.toast.canvas = c
  wf.toast.timer = hs.timer.doAfter(secs, expire)
end
wf.TONE = { info = T_INFO, warn = T_WARN, ok = T_OK }

-- The AI request in flight (senti-prompt.sh, senti-vision.sh or senti-command.sh), so Esc
-- and the watchdog can stop it. hs.task:terminate() alone is not enough: it signals only
-- the outer bash, and the python child that makes the request carries on and sends (tested
-- with real processes on 13 Nov). So stop the whole tree: freeze each level before listing
-- its children (a frozen parent cannot start a new one), then TERM and CONT them all. argv
-- carries only pids, never `kill 0` (the task may share Hammerspoon's process group).
-- A request already on the wire cannot be called back, so no notice claims nothing was sent.
wf.aiTask = nil
local KILL_TREE = [[
all=""; front="$1"; depth=0
while [ -n "$front" ] && [ $depth -lt 8 ]; do
  all="$all $front"; next=""
  for p in $front; do kill -STOP "$p" 2>/dev/null; next="$next $(/usr/bin/pgrep -P "$p")"; done
  front=$(echo $next); depth=$((depth + 1))
done
kill -TERM $all 2>/dev/null; kill -CONT $all 2>/dev/null; exit 0
]]
wf.KILL_TREE = KILL_TREE
function wf.stopAITask()
  local t = wf.aiTask
  wf.aiTask = nil
  if not t then return end
  local okR, running = pcall(function() return t:isRunning() end)
  if okR and running == false then return end
  local okP, pid = pcall(function() return t:pid() end)
  if okP and type(pid) == "number" and pid > 1 then
    local k = hs.task.new(wf.BASH, nil, { "-c", KILL_TREE, "senti-stop", string.format("%d", pid) })
    if k and k:start() then wf.log("ai: stopped the request in flight"); return end
  end
  pcall(function() t:terminate() end)
end

-- Abandon the turn in flight: bumping the id makes its late callback drop its result
-- instead of pasting into whatever app is focused by then. Don't lose the user's words with
-- the turn: give back what they had copied (command mode cleared it to read the selection),
-- else what they said. Returns "words" when the words went to the clipboard.
function wf.abandonTurn()
  local abandoned = wf.turn
  wf.turn = (wf.turn or 0) + 1
  wf.stopAITask()                               -- nothing more goes out for this turn
  local p = wf.pending
  wf.pending = nil
  if p and p.turn ~= abandoned then p = nil end   -- left over from an earlier turn
  if p and p.clip and p.clipCount and hs.pasteboard.changeCount() ~= p.clipCount then
    return nil                                  -- the user copied something since our Cmd+C: theirs stays
  end
  if p and p.clip then
    wf.restoreClipboard(p.clip, hs.pasteboard.changeCount())
    -- runCommand's copy poll may still be waiting for Cmd+C. This count lets it tell a
    -- copy that lands after this restore (undo it) from the restore itself (ignore it).
    wf.cmdRestore = { turn = abandoned, count = hs.pasteboard.changeCount() }
  elseif p and p.raw then
    wf.setPrivateClipboard(p.raw); return "words"
  end
  return nil
end

-- ── Esc cancels (UI-8) ───────────────────────────────────────────────
-- The tap runs ONLY while Senti is recording or working, so every other app keeps Esc the
-- rest of the time (Claude Code uses it to interrupt). On wf.* so GC cannot collect it.
local ESC = 53
function wf.cancelTurn(quiet)
  if wf.state == "recording" then
    wf.held = nil
    wf.turn = (wf.turn or 0) + 1            -- nothing from this capture may paste later
    wf.pending = nil
    -- "cancel" stops sox and transcribes nothing; argv carries only the verb.
    -- The sweep waits for `cancel` (up to 1.6 s after a quick tap). A dictation started and released
    -- in that time is already working, and this late sweep deleted its audio: sweep only when idle.
    hs.task.new(wf.BASH, function() if wf.state == "idle" then wf.sweepCache() end end, { wf.DICTATE, "cancel" }):start()
    wf.log(quiet and "shortcut: recording cancelled (a key was pressed with the hold key down)" or "esc: recording cancelled")
    wf.setState("idle")
    if not quiet then wf.hud.flash("Cancelled", 1) end
  elseif wf.state == "working" then
    local back = wf.abandonTurn()
    wf.log("esc: working turn abandoned")
    wf.setState("idle")
    wf.sweepCache()   -- the stale callback skips its sweep; no newer turn owns these files yet
    wf.hud.flash("Cancelled", 1)
    if back == "words" then wf.notify("Cancelled. What you said is on the clipboard.") end
  end
end
if wf.escTap then wf.escTap:stop() end
-- A key pressed while a hold-to-talk key is down makes the hold a shortcut (right Command+C,
-- right Option+E for an accent, Fn+arrow), not dictation: cancel quietly and let the key through.
-- Only early in the hold, so a stray key in the middle of a long dictation cannot throw it away.
local SHORTCUT_WINDOW = 1.5
local ET = hs.eventtap.event.types
wf.escTap = hs.eventtap.new({ ET.keyDown, ET.leftMouseDown, ET.rightMouseDown, ET.otherMouseDown }, function(e)
  local ok, acted = pcall(function()
    local isKey = (e.getType == nil) or e:getType() == ET.keyDown
    wf.busyCancel()                              -- a key or a click with the hold key: a shortcut, not a dictation
    if not isKey then
      -- a click while holding: it may be right Command+click (a shortcut) or the user placing the
      -- cursor before speaking, so the take goes on. If it ends silent, say nothing (see handleTranscript).
      if wf.state == "recording" and wf.held ~= nil then wf.clickInHold = true end
      return false
    end
    if e:getKeyCode() ~= ESC then
      if wf.state == "recording" and wf.held ~= nil and wf.heldAt
         and hs.timer.secondsSinceEpoch() - wf.heldAt < SHORTCUT_WINDOW then
        wf.cancelTurn(true)
      end
      return false                              -- never swallow a shortcut key
    end
    if wf.state ~= "recording" and wf.state ~= "working" then return false end
    wf.cancelTurn()
    return true
  end)
  if not ok then wf.log("esc tap ERROR: " .. tostring(acted)); return false end
  return acted == true   -- swallow only the Esc that cancelled
end)

-- Opt-in (menu: Dictation ▸ "Mute Sound While Recording"): music or a call in the speakers ends up
-- in the microphone. Mute the output a moment after the start cue, and ALWAYS put it back: on
-- every state other than recording, and at launch if a marker says a mute was left behind.
-- Only a device Senti itself muted is unmuted; one the user had muted stays muted.
wf.MUTEFLAG = wf.HOME .. "/.cache/senti/muted-by-senti"
function wf.unmute()
  if wf.muteTimer then wf.muteTimer:stop(); wf.muteTimer = nil end
  local uid = wf.mutedUID
  if not uid then
    local f = io.open(wf.MUTEFLAG, "r")
    if not f then return end
    uid = f:read(256); f:close()
  end
  wf.mutedUID = nil
  pcall(function()
    local dev = uid and uid ~= "" and hs.audiodevice.findOutputByUID(uid) or nil
    if dev then dev:setMuted(false) end
  end)
  os.remove(wf.MUTEFLAG)
end
function wf.muteSoon()
  if wf.muteTimer then wf.muteTimer:stop(); wf.muteTimer = nil end
  if not (wf.prefs and wf.prefs.mute_recording) then return end
  wf.muteTimer = hs.timer.doAfter(0.35, function()      -- after the start cue has played
    wf.muteTimer = nil
    if wf.state ~= "recording" or wf.mutedUID then return end
    pcall(function()
      local dev = hs.audiodevice.defaultOutputDevice()
      if not dev or dev:muted() ~= false then return end     -- already muted by the user, or no mute control
      local uid = dev:uid()
      local f = io.open(wf.MUTEFLAG, "w"); if f then f:write(uid or ""); f:close() end   -- marker first: a crash must be recoverable
      if dev:setMuted(true) then wf.mutedUID = uid else os.remove(wf.MUTEFLAG) end
    end)
  end)
end

function wf.setState(s)
  wf.state = s
  if wf.bar then
    local img = menuIcon()
    if img then wf.bar:setIcon(img); wf.bar:setTitle("")
    else wf.bar:setTitle("●") end   -- template missing (icon build skipped): stay visible
  end
  if s == "recording" or s == "working" then wf.hud.show(s) else wf.hud.hide() end
  if wf.escTap then
    if s == "recording" or s == "working" then
      if not wf.escTap:isEnabled() then wf.escTap:start() end
    else
      wf.escTap:stop()
    end
  end
  if s == "recording" then wf.muteSoon() else wf.unmute() end
  -- Watchdog: never let a silent task or a missed key-up wedge the tool.
  if wf.stuckTimer then wf.stuckTimer:stop(); wf.stuckTimer = nil end
  if s == "working" then
    wf.stuckTimer = hs.timer.doAfter(75, function()
      if wf.state == "working" then
        wf.log("watchdog: 'working' stuck 75s → turn abandoned, reset idle")
        local msg = "That took too long and was cancelled."
        if wf.abandonTurn() == "words" then msg = msg .. "\nWhat you said is on the clipboard." end
        wf.notify(msg, 5, wf.TONE.warn)
        wf.setState("idle")
        wf.sweepCache()
      end
    end)
  elseif s == "recording" then
    wf.stuckTimer = hs.timer.doAfter(150, function()  -- no real dictation runs 2.5 min
      if wf.state == "recording" then
        -- A lost key-up or a forgotten toggle. Transcribe what was recorded instead of
        -- deleting up to 2.5 minutes of speech — but clipboard only: focus may be
        -- anywhere by now, so pasting (or rewriting a selection) would hit the wrong app.
        wf.log("watchdog: 'recording' stuck 150s → transcribing to the clipboard")
        wf.held = nil; wf.endCapture(true)
      end
    end)
  end
end

-- ── Insert text into whatever app is focused (clipboard paste) ──────────
-- Put text on the clipboard marked transient + concealed (the nspasteboard.org convention),
-- so clipboard managers skip it, and written "current host only", so Universal Clipboard does
-- not send dictated text to the user's other devices. hs.pasteboard cannot set that option, so
-- the write goes through JXA in-process (about 20 ms, measured 15 Nov 2026): the text is handed
-- over on a private named pasteboard, never inside the script source. If that fails, the plain
-- marked write is used (the marks alone do not stop Universal Clipboard).
local HOST_ONLY_JXA = [[ObjC.import('AppKit');
var src = $.NSPasteboard.pasteboardWithName('io.senti.handoff');
var dst = $.NSPasteboard.generalPasteboard;
var s = src.stringForType('public.utf8-plain-text');
dst.prepareForNewContentsWithOptions($.NSPasteboardContentsCurrentHostOnly);
var ok = dst.setStringForType(s, 'public.utf8-plain-text');
dst.setDataForType($.NSData.data, 'org.nspasteboard.TransientType');
dst.setDataForType($.NSData.data, 'org.nspasteboard.ConcealedType');
src.clearContents;
'' + ok;]]
function wf.writeHostOnly(text)
  local ok, done = pcall(function()
    if not hs.pasteboard.writeAllData("io.senti.handoff", { ["public.utf8-plain-text"] = text }) then return false end
    local good, res = hs.osascript.javascript(HOST_ONLY_JXA)
    pcall(hs.pasteboard.deletePasteboard, "io.senti.handoff")
    return good == true and tostring(res) == "true" and hs.pasteboard.getContents() == text
  end)
  return ok and done == true
end
function wf.setPrivateClipboard(text)
  if wf.writeHostOnly(text) then return end
  local ok, wrote = pcall(hs.pasteboard.writeAllData, {
    ["public.utf8-plain-text"] = text,
    ["org.nspasteboard.TransientType"] = "",
    ["org.nspasteboard.ConcealedType"] = "",
  })
  if not (ok and wrote) then hs.pasteboard.setContents(text) end
end

-- The window that had focus when the turn started (set in wf.record). A result that
-- arrives after the user moved to another window must not be typed there.
-- The first field of a window title ("project — task — command", or the whole title elsewhere).
function wf.titleHead(w)
  local ok, t = pcall(function() return w and w:title() end)
  if not ok or type(t) ~= "string" then return nil end
  local head = (t:match("^(.-) — ") or t)
  -- A title can change by itself during a turn: a spinner glyph in front (Claude Code in Ghostty or
  -- iTerm2), an unread count "(3) Inbox" or "Inbox (4)", an editor's unsaved dot. Compare without
  -- those, or a dictation into the SAME window is refused as "you switched windows".
  local raw = head
  head = head:gsub("%s*[%(%[]%d%d?%d?[%)%]]", ""):gsub("%s*[%(%[]%d%d?%d?[,.]%d%d%d[%)%]]", "")   -- "(1,234)" too      -- a count anywhere: "(3) Inbox", "Inbox (4)", "Inbox (3) - me - Mail"
  -- Leading symbols only: ASCII punctuation and spaces, and the Unicode blocks U+2000 to U+28FF
  -- (general punctuation, arrows, shapes, dingbats, Braille spinner frames; UTF-8 lead byte E2 with
  -- a second byte 80 to A3). Letters in any script stay, so 2 tabs titled in Cyrillic or Chinese
  -- still compare as different.
  while true do
    local a = head:match("^[%s%p]+")
    if a then head = head:sub(#a + 1)
    elseif head:match("^\226[\128-\163][\128-\191]") then head = head:sub(4)
    elseif head:match("^\239\184[\128-\143]") then head = head:sub(4)            -- a variation selector left by a glyph
    elseif head:match("^\240\159[\128-\191][\128-\191]") then head = head:sub(5)  -- an emoji (U+1F000 to U+1FFFF)
    else break end
  end
  head = head:gsub("%s+$", "")
  if head == "" then return raw end              -- a title of only symbols or a count: compare it as it is
  return head
end
-- Focus moved: another window, or the same window now showing another tab or document (its title
-- head changed). Only the head is compared, because the rest of a terminal title animates.
function wf.focusMoved()
  if not wf.focusAtStart then return false end
  local w = hs.window.focusedWindow()
  if (w and w:id()) ~= wf.focusAtStart then return true end
  local head = wf.titleHead(w)
  return wf.focusHeadAtStart ~= nil and head ~= nil and head ~= wf.focusHeadAtStart
end

function wf.paste(text)   -- low-level: put text on the clipboard and ⌘V it
  wf.setPrivateClipboard(text)
  hs.eventtap.keyStroke({"cmd"}, "v", 0)
end

-- ── Paste as one transaction ───────────────────────────────────────────────────────────
-- Everything that pastes goes through wf.deliver, which (1) waits until Option, Control, Fn and
-- Shift are up, so Cmd+V is not turned into another shortcut by a key still held from a toggle;
-- (2) asks Accessibility for the focused field's character count and caret position before and
-- after, never its text, to learn whether the paste landed; (3) puts the user's clipboard back
-- once, even when two pastes overlap; (4) remembers the result in memory for "paste last".
wf.TERMINALS = { ["com.apple.Terminal"] = true, ["com.googlecode.iterm2"] = true, ["com.mitchellh.ghostty"] = true,
                 ["dev.warp.Warp-Stable"] = true, ["net.kovidgoyal.kitty"] = true, ["org.alacritty"] = true,
                 ["com.github.wez.wezterm"] = true }
-- Counts only. nil when there is no focused element or it will not say; a password field is
-- never read beyond its role.
function wf.axCounts()
  local ok, res = pcall(function()
    -- Without a limit a busy front app can hold this lookup, and Hammerspoon's main thread
    -- with it, for the system default of several seconds before Cmd+V is even sent. A timeout
    -- on the system-wide element applies to every Accessibility call in this process, so it
    -- is set for this one lookup and put back (0 = the system default) straight after.
    local sys = hs.axuielement.systemWideElement()
    pcall(function() sys:setTimeout(0.5) end)
    local el = sys:attributeValue("AXFocusedUIElement")
    pcall(function() sys:setTimeout(0) end)
    if not el then return nil end
    pcall(function() el:setTimeout(0.25) end)
    local role, sub = el:attributeValue("AXRole"), el:attributeValue("AXSubrole")
    if role == "AXSecureTextField" or sub == "AXSecureTextField" then return { secure = true } end
    local n = el:attributeValue("AXNumberOfCharacters")
    local rng = el:attributeValue("AXSelectedTextRange")
    local loc = type(rng) == "table" and (rng.location or rng.loc) or nil
    if type(n) ~= "number" then n = nil end
    if type(loc) ~= "number" then loc = nil end
    if n == nil and loc == nil then return nil end
    return { n = n, loc = loc }
  end)
  if ok then return res end
  return nil
end
-- verified: the field changed. weak: it changed, but in a terminal, whose count moves on its
-- own. unchanged: readable and identical (a failed paste if it stays so). unverified: no evidence.
function wf.pasteVerdict(before, after, terminal)
  if not before or not after or before.secure or after.secure then return "unverified" end
  local changed = (before.n ~= nil and after.n ~= nil and before.n ~= after.n)
               or (before.loc ~= nil and after.loc ~= nil and before.loc ~= after.loc)
  if changed then return terminal and "weak" or "verified" end
  if terminal then return "unverified" end
  if (before.n ~= nil and after.n ~= nil) or (before.loc ~= nil and after.loc ~= nil) then return "unchanged" end
  return "unverified"
end
local function modsHeld()
  local ok, m = pcall(hs.eventtap.checkKeyboardModifiers)
  if not ok or type(m) ~= "table" then return false end
  return (m.alt or m.ctrl or m.fn or m.shift) and true or false      -- Command alone still gives Cmd+V
end
local function frontBundle()
  local ok, id = pcall(function() return hs.application.frontmostApplication():bundleID() end)
  return ok and id or nil
end

-- The last result, in memory only: never on disk, in the log, or on wf.* (a diagnostics dump of
-- wf must not contain it). Forgotten after 5 minutes and when the screen locks.
local LAST, LAST_TTL = nil, 300
local function rememberLast(text) LAST = { text = text, at = hs.timer.secondsSinceEpoch() } end
local function lastResult()
  if LAST and hs.timer.secondsSinceEpoch() - LAST.at > LAST_TTL then LAST = nil end
  return LAST and LAST.text or nil
end
function wf.lastLength() local t = lastResult(); return t and #t or 0 end
function wf.forgetLast() LAST = nil end
function wf.pasteLast()
  local t = lastResult()
  if not t then wf.notify("Nothing to paste again.\nSenti keeps the last result for 5 minutes.", 3); return end
  if wf.state ~= "idle" then wf.notify("Senti is busy.\nPress ⌃⌥L again when it finishes.", 3); return end
  wf.log("paste last: " .. #t .. " chars")
  wf.deliver(t, { label = "paste last: pasted", again = true, modWait = 1.0 })
end

wf.PASTE_WARN = false   -- show a notice when a paste could not be confirmed (see wf.deliver)
wf.txn = nil      -- the open paste: { saved, ours, timer, poll, late }
local function settle(txn, why)
  if not txn or txn.done then return end
  txn.done = true
  for _, k in ipairs({ "timer", "poll", "late" }) do if txn[k] then txn[k]:stop(); txn[k] = nil end end
  wf.restoreClipboard(txn.saved, txn.ours)
  if wf.txn == txn then wf.txn = nil end
end
-- Put the user's clipboard back now if a paste is still holding it (before Command mode copies).
function wf.settlePaste() settle(wf.txn, "settled early") end

function wf.deliver(text, opts)
  opts = opts or {}
  local saved
  if wf.txn and not wf.txn.done then
    -- A paste is still open (two results inside half a second). What is on the clipboard now is
    -- OUR earlier text, not the user's: inherit the clipboard that paste saved.
    local old = wf.txn
    for _, k in ipairs({ "timer", "poll", "late" }) do if old[k] then old[k]:stop(); old[k] = nil end end
    old.done = true; saved = old.saved; wf.txn = nil
  elseif wf.modWait and wf.modWaitSaved then
    -- A result is still waiting for keys to come up. It inherited the user's clipboard; so does
    -- the one that replaces it (a snapshot now would save Senti's own earlier text).
    saved = wf.modWaitSaved
  else
    saved = opts.saved or wf.saveClipboard()
  end
  if not opts.again then rememberLast(text) end
  local function go(waited)
    local terminal = wf.TERMINALS[frontBundle() or ""] == true
    local tAX = hs.timer.secondsSinceEpoch()
    local before = wf.axCounts()
    local axMs = (hs.timer.secondsSinceEpoch() - tAX) * 1000
    if axMs > 100 then wf.log(string.format("paste: the field took %d ms to answer before pasting", math.floor(axMs))) end
    wf.paste(text)
    local txn = { saved = saved, ours = hs.pasteboard.changeCount() }
    wf.txn = txn
    wf.log((opts.label or "paste:") .. " " .. #text .. " chars" .. (waited > 0 and string.format(" (waited %d ms for modifier keys)", math.floor(waited * 1000)) or ""))
    local t0, verdict = hs.timer.secondsSinceEpoch(), nil
    -- The floor: slow apps read the clipboard late, so nothing is restored before 0.5 s unless
    -- the field itself showed the text arrive.
    txn.timer = hs.timer.doAfter(0.5, function() txn.timer = nil; if not txn.late then settle(txn) end end)
    if before == nil or before.secure then wf.log("paste: unverified (the field gives no counts)"); return end
    txn.poll = hs.timer.doEvery(0.05, function()
      if txn.done then return end
      local v = wf.pasteVerdict(before, wf.axCounts(), terminal)
      local elapsed = hs.timer.secondsSinceEpoch() - t0
      if v == "verified" or v == "weak" then
        txn.poll:stop(); txn.poll = nil
        wf.log(string.format("paste: %s after %d ms", v == "verified" and "verified" or "seen (terminal)", math.floor(elapsed * 1000)))
        if v == "verified" then
          if txn.timer then txn.timer:stop() end
          txn.timer = hs.timer.doAfter(0.15, function() txn.timer = nil; settle(txn) end)
        end
      elseif elapsed >= 0.3 then
        txn.poll:stop(); txn.poll = nil
        if v ~= "unchanged" then wf.log("paste: unverified"); return end
        -- Readable and unchanged. Give a slow app until 1.5 s before calling it failed.
        txn.late = hs.timer.doAfter(1.2, function()
          txn.late = nil
          if txn.done then return end
          local v2 = wf.pasteVerdict(before, wf.axCounts(), terminal)
          if v2 == "unchanged" then
            -- Log only by default. This verdict has been exercised on stubs and in Terminal
            -- (which is excluded), not yet on a real native or web field, and a field that
            -- reports stale counts would warn on every paste. wf.PASTE_WARN = true shows it.
            wf.log("paste: not confirmed (the field did not change)")
            if wf.PASTE_WARN then wf.notify("The text may not have arrived in the field.\nPress ⌃⌥L to paste it again.", 6, wf.TONE.warn) end
          else
            wf.log("paste: verified late")
          end
          settle(txn)
        end)
      end
    end)
  end
  if not modsHeld() then go(0); return end
  -- A modifier is still down (a hands-free toggle just released, or the next hold key).
  local waited = 0
  if wf.modWait then wf.modWait:stop() end
  wf.modWaitSaved = saved
  -- A hold key pressed while the last turn was still working keeps a modifier down: wait longer
  -- for it (the user was just told to let go), so that result is still typed.
  local limit = opts.modWait or ((wf.busyTimer or (wf.busyAt and hs.timer.secondsSinceEpoch() - wf.busyAt < 6)) and 2.0 or 0.3)
  wf.modWait = hs.timer.doEvery(0.02, function()
    waited = waited + 0.02
    local clear = not modsHeld()
    if not clear and waited < limit then return end
    wf.modWait:stop(); wf.modWait = nil; wf.modWaitSaved = nil
    local moved = opts.checkFocus and wf.focusMoved()
    if clear and wf.state == "idle" and not moved then go(waited); return end
    -- Still held, a new recording started, or focus moved: do not send Cmd+V into that.
    local why = (not clear) and "keys were still held" or (moved and "you switched windows" or "a new recording started")
    wf.setPrivateClipboard(text)
    wf.log("paste: not sent after waiting " .. math.floor(waited * 1000) .. " ms (" .. why .. "); " .. #text .. " chars on the clipboard")
    wf.notify("Senti did not type it because " .. why .. ".\nIt's on the clipboard. ⌃⌥L pastes it.", 5, wf.TONE.warn)
  end)
end

-- Hand text back without typing it, because focus moved during the turn.
function wf.handBack(text, why)
  rememberLast(text)
  wf.setPrivateClipboard(text)
  wf.log("handed back " .. #text .. " chars on the clipboard (" .. why .. ")")
  wf.notify("You switched windows, so Senti did not type it.\nIt's on the clipboard.", 5, wf.TONE.warn)
end

-- Snapshot every flavour on the clipboard, not just its text: getContents() is nil for
-- an image and flattens a file or rich text, so the old restore lost them.
-- Plain text (the common case) needs only the cheap text snapshot. Promised data is
-- skipped: reading it makes the source app render every flavour on our main thread.
local TEXT_TYPES = { ["public.utf8-plain-text"] = true, ["public.plain-text"] = true,
                     ["NSStringPboardType"] = true, ["public.utf16-external-plain-text"] = true }
function wf.saveClipboard()
  local saved = { text = hs.pasteboard.getContents() }
  local okT, types = pcall(hs.pasteboard.contentTypes)
  if not okT or type(types) ~= "table" then return saved end
  -- A truly empty clipboard (no types at all) must be restored to empty, or a selection that
  -- command mode copied stays behind. Unreadable types (file promises) are NOT empty.
  if #types == 0 then saved.empty = true; return saved end
  local rich = false
  for _, t in ipairs(types) do
    if t:find("^dyn%.") or t:find("promise") then saved.unsaved = (saved.text == nil); return saved end
    if not TEXT_TYPES[t] then rich = true end
  end
  if rich then
    local ok, all = pcall(hs.pasteboard.readAllData)
    if ok and type(all) == "table" and next(all) then saved.all = all end
  end
  return saved
end

-- Restore after our paste, unless the user copied something new in the meantime.
function wf.restoreClipboard(saved, ourCount)
  if not saved or hs.pasteboard.changeCount() ~= ourCount then return end
  -- unsaved: the user's clipboard held only promised data we could not snapshot. It is gone
  -- either way once we paste; do not leave the dictated text there in its place.
  if saved.empty or saved.unsaved then hs.pasteboard.clearContents(); return end
  if saved.all then
    -- pcall's first value is only "didn't throw"; writeAllData's own result says whether
    -- every flavour was written (it clears first, so a failure can leave it empty).
    local ok, wrote = pcall(hs.pasteboard.writeAllData, saved.all)
    if ok and wrote then return end
  end
  if saved.text then hs.pasteboard.setContents(saved.text) end
end

wf.SNIPPETS = wf.HOME .. "/.config/senti/snippets.txt"
local SNIP = { mtime = nil, map = {} }
function wf.snippet(raw)      -- the text for a dictation that is exactly a snippet phrase, else nil
  local ok, res = pcall(function()
    local at = hs.fs.attributes(wf.SNIPPETS)
    if not at then SNIP.mtime, SNIP.map = nil, {}; return nil end
    if at.modification ~= SNIP.mtime then
      local f = io.open(wf.SNIPPETS, "r"); local text = f and f:read(65536) or ""; if f then f:close() end
      SNIP.map = wf.parseSnippets(text); SNIP.mtime = at.modification
    end
    return SNIP.map[wf.snipKey(raw)]
  end)
  return ok and res or nil
end

function wf.insert(text, exact)  -- dictation insert: trailing space + clipboard restore (exact: as given)
  if not text or text:gsub("%s+","") == "" then wf.log("insert: empty, nothing to paste"); return end
  if wf.TRAILING_SPACE and not exact then text = text .. " " end
  if wf.focusMoved() then wf.handBack(text, "focus moved"); return end
  wf.deliver(text, { label = "insert: pasted", checkFocus = true })
end

-- Command Mode: transform the current selection (or generate at cursor) by voice.
-- Another dictation tool on the same keys. Wispr Flow's defaults bind Fn (push to talk) and right
-- Command (its prompt polish), exactly Senti's Command and Prompt keys: with both running, one
-- press drives both tools and each pastes (found 15 Nov 2026). Senti cannot fix that; it can say so.
wf.RIVALS = { "Wispr Flow" }
function wf.keyClash()
  for _, name in ipairs(wf.RIVALS) do
    local ok, app = pcall(hs.application.get, name)
    if ok and app then return name end
  end
  return nil
end
-- With such a tool running, the "selection" Command mode copies can be that tool's own paste of
-- what was just said. A selection that is nearly the spoken words is not a selection.
function wf.sameWords(a, b)
  local function n(x) return (tostring(x or ""):lower():gsub("[^%w]", "")) end
  a, b = n(a), n(b)
  if #a < 12 or #b < 12 then return false end
  if a == b then return true end
  local short, long = a, b
  if #short > #long then short, long = long, short end
  return #short * 10 >= #long * 8 and long:find(short, 1, true) ~= nil
end

-- Ask Accessibility what is selected in the focused element. Returns the selected text, "" when
-- the element says nothing is selected (text AND range agree), or nil when it cannot say
-- (no element, no such attribute, an app that hides its text from Accessibility). Measured in
-- Terminal on 15 Nov 2026: an empty selection answers in about 80 ms, against a fixed 0.8 s
-- wait for a Cmd+C that never changes the clipboard.
function wf.axSelection()
  local ok, res = pcall(function()
    local sys = hs.axuielement.systemWideElement()
    pcall(function() sys:setTimeout(0.5) end)      -- a hung front app must not freeze the pill (see wf.axCounts)
    local el = sys:attributeValue("AXFocusedUIElement")
    pcall(function() sys:setTimeout(0) end)
    if not el then return nil end
    pcall(function() el:setTimeout(0.5) end)
    local sel = el:attributeValue("AXSelectedText")
    if type(sel) ~= "string" then return nil end
    if sel ~= "" then return sel end
    local rng = el:attributeValue("AXSelectedTextRange")
    local len = type(rng) == "table" and (rng.length or rng.len) or nil
    if len == 0 then return "" end
    return nil                         -- an empty string without a zero-length range is not proof
  end)
  if ok then return res end
  return nil
end

function wf.runCommand(command, turn)
  -- The selection is read from whatever is focused NOW and sent to the AI. If focus left the window
  -- the user spoke into, that would upload text from another window: hand the words back instead.
  if wf.focusMoved() then
    wf.pending = nil; wf.setState("idle"); wf.sweepCache()
    wf.handBack(command, "focus moved before command"); return
  end
  wf.hud.show("thinking")
  if wf.cmdPoll then wf.cmdPoll:stop(); wf.cmdPoll = nil end   -- an abandoned turn's poll
  wf.settlePaste()   -- an earlier paste may still hold the user's clipboard: put it back before we snapshot
  local prevClip = wf.saveClipboard()
  -- If this turn is abandoned, the watchdog restores this clipboard (see setState).
  if wf.pending and wf.pending.turn == turn then wf.pending.clip = prevClip end
  local function haveSelection(sel, copied) wf.commandWith(command, turn, prevClip, sel, copied) end
  local axSel = wf.axSelection()
  if axSel ~= nil then
    -- Accessibility answered: no Cmd+C, no wait, and the clipboard is never touched.
    if wf.pending and wf.pending.turn == turn then wf.pending.clip = nil end
    wf.log("command: selection read through Accessibility")
    haveSelection(axSel); return
  end
  -- Cmd+C waits for held modifiers, as Cmd+V does (wf.deliver): hands-free Command ends with ⌃⌥C,
  -- and with ⌃⌥ still down the copy went out as ⌃⌥⌘C, copied nothing, and the result was then
  -- pasted over a selection Senti never saw. Half a second at most, then it copies anyway.
  local function copyNow()
  if turn ~= wf.turn then return end
  hs.pasteboard.clearContents()
  local before = hs.pasteboard.changeCount()
  hs.eventtap.keyStroke({"cmd"}, "c", 0)      -- copy the current selection
  -- Wait for the copy to land (the change count moves) rather than a fixed delay: slow
  -- apps used to miss 0.18 s, which read as "nothing selected", and the result then
  -- overwrote a selection it never saw. No change within 0.8 s means no selection.
  local waited, poll = 0, nil
  poll = hs.timer.doEvery(0.04, function()
    waited = waited + 0.04
    if turn ~= wf.turn then
      -- Esc or the watchdog abandoned this turn and put the user's clipboard back. Read
      -- nothing and send nothing: that restore moved the change count too, so reading now
      -- would take the user's own clipboard for a selection and upload it. Until the window
      -- closes, undo a copy that lands late, unless a newer turn has started since.
      local r = wf.cmdRestore
      if r and r.turn == turn and wf.turn == turn + 1 and hs.pasteboard.changeCount() ~= r.count then
        wf.restoreClipboard(prevClip, hs.pasteboard.changeCount())
        r.count = hs.pasteboard.changeCount()
        wf.log("command: a copy that landed after Esc was undone")
      end
      if waited >= 0.8 then poll:stop(); if wf.cmdPoll == poll then wf.cmdPoll = nil end end
      return
    end
    if hs.pasteboard.changeCount() == before and waited < 0.8 then return end
    poll:stop(); wf.cmdPoll = nil
    haveSelection(hs.pasteboard.getContents() or "", true)
  end)
  wf.cmdPoll = poll
  end
  if not modsHeld() then copyNow(); return end
  local heldFor = 0
  if wf.cmdModWait then wf.cmdModWait:stop() end
  wf.cmdModWait = hs.timer.doEvery(0.02, function()
    heldFor = heldFor + 0.02
    if modsHeld() and heldFor < 0.5 and turn == wf.turn then return end
    wf.cmdModWait:stop(); wf.cmdModWait = nil
    if turn ~= wf.turn then return end
    -- Up to half a second passed since the focus check at the top: check again right before the
    -- copy, or a window switched to in the meantime would have its selection read and sent.
    if wf.focusMoved() then
      wf.pending = nil; wf.setState("idle"); wf.sweepCache()   -- the clipboard is untouched so far
      wf.handBack(command, "focus moved before command"); return
    end
    copyNow()
  end)
end
-- What happens once the selection is known (from Accessibility or from the copy).
function wf.commandWith(command, turn, prevClip, sel, copied)
  wf.cmdCopyCount = copied and hs.pasteboard.changeCount() or nil   -- the clipboard as our Cmd+C left it
  if copied and wf.pending and wf.pending.turn == turn then wf.pending.clipCount = wf.cmdCopyCount end
  wf.aiStarting()                               -- the 75 s clock starts at the request, as in Prompt and Context
  wf.hud.show("thinking")                       -- setState redraws the pill as working; put the thinking look back
  do
    local f = io.open(wf.SELFILE, "w"); if f then f:write(sel); f:close() end
    wf.log("command: " .. #command .. " chars on " .. #sel .. " selected chars")  -- not the text itself
    -- Nothing selected: there is no text to edit, so the spoken words are a rough idea. Write
    -- the prompt exactly as right Command would (focused window, destination model, memory).
    -- Before 15 Nov 2026 this case went to a generic "writing assistant" with no context at
    -- all, and its output read as off topic.
    if sel:find("%S") and wf.sameWords(sel, command) then
      wf.log("command: the copied text is what was just said (another dictation tool pasted it?), treated as no selection")
      sel = ""
    end
    if not sel:find("%S") then
      os.remove(wf.SELFILE)
      if copied then wf.restoreClipboard(prevClip, hs.pasteboard.changeCount()) end   -- only if Cmd+C cleared it
      if wf.pending and wf.pending.turn == turn then wf.pending.clip = nil end
      wf.log("command: nothing selected, writing a prompt instead")
      wf.mode = "prompt"
      wf.runAIMode(command, turn)
      return
    end
    local task
    task = wf.runScript({wf.COMMAND, "", wf.SELFILE}, command, function(exitCode, out)
      if wf.aiTask == task then wf.aiTask = nil end
      -- Stale: a newer turn may own selection.txt now; the sweep removes ours.
      if wf.staleTurn(turn) then return end
      os.remove(wf.SELFILE)                    -- selected text is the user's content; don't leave it on disk
      wf.pending = nil
      wf.setState("idle")
      wf.sweepCache()                          -- the audio of the spoken command
      -- Paste the answer as the script printed it: senti-command.sh puts back the selection's
      -- own first-line indentation and trailing newlines, and trimming here dropped them again.
      out = out or ""
      -- A terminal without bracketed paste (macOS bash 3.2) runs a line that ends in a newline:
      -- the selection's trailing newline is kept for editors, never pasted into a terminal.
      if wf.TERMINALS[frontBundle() or ""] then out = (out:gsub("\n+$", "")) end
      if exitCode ~= 0 or not out:find("%S") then
        wf.log("command: AI request failed (exit " .. tostring(exitCode) .. "), selection left unchanged")
        -- Only undo our own Cmd+C. Passing the current count made the guard useless, and a copy
        -- the user made while the request ran was overwritten.
        if copied then wf.restoreClipboard(prevClip, wf.cmdCopyCount or -1) end
        wf.notify(wf.aiNotice(exitCode ~= 0 and exitCode or 17, "command", false), 6, wf.TONE.warn)
        return
      end
      if wf.focusMoved() then
        if copied then wf.restoreClipboard(prevClip, wf.cmdCopyCount or -1) end
        wf.handBack(out, "focus moved during command"); return
      end
      -- Replaces the selection, or inserts at the cursor. The clipboard to put back is the one
      -- from before our Cmd+C, when there was one.
      wf.deliver(out, { label = "command: applied", checkFocus = true,
                        saved = (copied and hs.pasteboard.changeCount() == wf.cmdCopyCount) and prevClip or nil })
    end)
    wf.aiTask = task
  end
end

-- ── Cache hygiene ──────────────────────────────────────────────────────
-- ~/.cache/senti accumulates the most sensitive artefacts this app touches: the raw
-- audio of what you just said, a full-resolution PNG of your screen, and whatever text
-- you had selected. None of it is needed once the result has been inserted. Sweep it the
-- moment a turn finishes rather than leaving it on disk until the next dictation
-- overwrites it (which, for screen.png, could be days).
wf.CACHE = wf.HOME .. "/.cache/senti"
-- Sweep by PATTERN, not a hardcoded filename list: a stale full-res screenshot from
-- July survived on disk for weeks precisely because it wasn't on the old list. Any
-- top-level audio / screenshot / selection artefact is sensitive and gets removed;
-- subdirectories (sessions/, brain/), prefs (*.pref) and the allow-ipc toggle are left
-- alone. These files are same-uid readable regardless of mode, so the real protection
-- is a short on-disk life — this runs at the end of every turn, at startup, and on a
-- 60s backstop.
-- "ctx-*" are the prefetched prompt-context files (vault digest + session transcript,
-- written at key-down by senti-lib.sh). They're turn artefacts like the rest — the
-- self-test asserts this pattern still covers them.
-- "voicecheck" is the voice check's folder of takes (raw audio of the user reading and naming
-- things). It is a folder, so os.remove cannot delete it: the engine's `clear` does, and only while
-- no voice check window is open (the takes are in use until it closes).
function wf.sweepSensitive(name)
  return name:match("%.wav$") or name:match("%.png$") or name:match("%.jpg$")
      or name:match("%.jpeg$") or name == "selection.txt" or name:match("^ctx%-")
      or name == "voicecheck"
end
function wf.sweepCache()
  if wf.state == "recording" then return end   -- capture.wav is in use
  local n = 0
  local ok, iter, dObj = pcall(hs.fs.dir, wf.CACHE)
  if ok and iter then
    for entry in iter, dObj do
      if entry == "voicecheck" then
        if not (wf.vc and wf.vc.view) and wf.vcClear then wf.vcClear("sweep") end
      elseif entry ~= "." and entry ~= ".." and wf.sweepSensitive(entry) then
        if os.remove(wf.CACHE .. "/" .. entry) then n = n + 1 end
      end
    end
  end
  if n > 0 then wf.log("cache swept: " .. n .. " file(s)") end
  return n
end

-- Run a Senti script with the user's spoken text in the ENVIRONMENT, never argv.
-- `ps -Ao args` is readable by every process on the machine, so anything on a command
-- line is effectively public — and the speech is the one thing this app protects.
-- setEnvironment replaces the environment wholesale, so re-supply what the scripts need.
function wf.runScript(args, spoken, cb)
  local t = hs.task.new(wf.BASH, cb, args)
  if not t then
    wf.log("runScript: could not create task")
    -- The turn's callback must still run (as a failure), or the turn sits in "working" until
    -- the 75 s watchdog.
    if cb then wf.rsFailTimer = hs.timer.doAfter(0, function() wf.rsFailTimer = nil; cb(127, "", "") end) end   -- on wf.*: never collected
    return nil
  end
  t:setEnvironment({
    HOME = wf.HOME,
    PATH = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    SENTI_IN = spoken or "",
    SENTI_SKEY = wf.sessKey or "",
    SENTI_SLABEL = wf.sessLabel or "",
    SENTI_HINT = wf.targetHint or "",
  })
  t:start()
  return t
end

-- ── Keys and AI settings (cached; nothing here runs on key-down) ─────────
-- wf.keys is the parsed `senti-key.sh status --json`, refreshed at startup and after every
-- set, clear, use or migrate. Lua never reads a key and never calls `security`: the key
-- helper owns the Keychain. A key typed into the panel goes straight into one hs.task's
-- environment (SENTI_IN) and is never stored in a Lua global, a URL, a log line or the
-- pasteboard.
wf.keys = nil          -- nil until the first status answer (or when the helper is missing)
wf.keyTests = {}       -- provider → { state, at } from the last `test`
wf.registry = nil      -- parsed ai-models.json

local function readFile(path, max)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read(max or 65536); f:close()
  return s
end

function wf.loadRegistry()
  local ok, reg = pcall(wf.parseRegistry, readFile(wf.MODELS, 262144), hs.json.decode)
  wf.registry = ok and reg or wf.parseRegistry(nil, hs.json.decode)
  return wf.registry
end

function wf.active()
  return wf.resolveActive(wf.keys, wf.registry or wf.loadRegistry())
end

function wf.providerLabel(p)
  local reg = wf.registry or wf.loadRegistry()
  return (reg.providers[p or ""] or {}).label or "The provider"
end

-- Run senti-key.sh with a minimal environment. `key` (only for `set`) rides SENTI_IN,
-- the same channel speech uses; argv carries only the verb and the provider.
function wf.keyTask(args, key, cb)
  if not hs.fs.attributes(wf.KEYSH) then
    wf.log("keys: senti-key.sh is missing (re-run install.sh)")
    if cb then cb(127, "", "") end
    return nil
  end
  local argv = { wf.KEYSH }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local t = hs.task.new(wf.BASH, function(code, out, err)
    if cb then cb(code, out or "", err or "") end
  end, argv)
  if not t then if cb then cb(126, "", "") end; return nil end
  local env = { HOME = wf.HOME, PATH = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                SENTI_IN = key or "" }
  local kc = os.getenv("SENTI_KEYCHAIN")   -- test keychains only; unset in normal use
  if kc and kc ~= "" then env.SENTI_KEYCHAIN = kc end
  t:setEnvironment(env)
  t:start()
  return t
end

function wf.refreshKeys(cb)
  wf.keyTask({ "status", "--json" }, nil, function(code, out)
    local st = (code == 0) and wf.parseKeyStatus(out, hs.json.decode) or nil
    wf.keys = st
    if not st then wf.log("keys: status unavailable (exit " .. tostring(code) .. ")") end
    if wf.panelRefresh then wf.panelRefresh() end
    if cb then cb(st) end
  end)
end

-- True when the active provider has a key. When the status is unknown (helper missing,
-- bad JSON, Keychain trouble) the turn runs anyway and senti-ai.sh's exit 10 says what is
-- missing, rather than blocking a working setup on a status hiccup. An install that
-- predates senti-key.sh keeps the old check on the openai-key file.
function wf.hasAIKey()
  if wf.keys then
    local a = wf.active()
    return wf.keys.keys[a.provider] ~= nil and wf.keys.keys[a.provider].present == true
  end
  if not hs.fs.attributes(wf.KEYSH) then
    local a = hs.fs.attributes(wf.LEGACYKEY)
    return a ~= nil and a.mode == "file" and (a.size or 0) > 0
  end
  return true
end

-- The notice for a failed AI turn, named for the provider that failed.
function wf.aiNotice(code, mode, vision)
  local a = wf.active()
  local model = vision and a.vision_model or a.text_model
  return wf.noticeFor(code, wf.providerLabel(a.provider), model, mode)
end

-- ── UI prefs (~/.config/senti/ui.pref; app-ui only, gitignored as *.pref) ──
function wf.loadPrefs()
  wf.prefs = wf.parseUIPref(readFile(wf.UIPREF, 4096))
  return wf.prefs
end
function wf.savePrefs()
  local tmp = wf.UIPREF .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then wf.log("prefs: could not write ui.pref"); return end
  f:write(wf.serializeUIPref(wf.prefs)); f:close()
  os.rename(tmp, wf.UIPREF)
end
wf.loadPrefs()

-- ── "AI provider and key…" panel (hs.webview) ─────────────────────────
-- Locked down: the page is inline HTML with a CSP of default-src 'none' (no fetch, no
-- remote anything), navigation is allowed only until that one page has loaded, no new
-- windows, a fresh private datastore, and every message from the page is checked by
-- wf.validateBridge. The page never receives a key: Lua sends it presence and the last
-- 4 characters only. A pasted key travels page → this handler → one hs.task's SENTI_IN.
wf.panel = wf.panel or {}
wf.panelBusy, wf.panelSaved = {}, {}
local PANEL_W, PANEL_H = 820, 760
local MONO = { openai = "O", anthropic = "A", openrouter = "OR" }

local function ago(at)
  if not at then return "" end
  local s = os.time() - at
  if s < 60 then return " Checked just now." end
  if s < 3600 then return string.format(" Checked %d min ago.", s // 60) end
  return " Checked " .. os.date("%H:%M", at) .. "."
end

function wf.writtenFor()
  local ok, t = pcall(hs.json.decode, readFile(wf.LASTREQ, 65536) or "")
  if not ok or type(t) ~= "table" or type(t.parts) ~= "table" then return nil end
  for _, part in ipairs(t.parts) do
    if type(part) == "table" and part.source == "target_digest" then return wf.writtenForLabel(part.note) end
  end
  return nil
end

function wf.panelState(focus)
  local reg = wf.registry or wf.loadRegistry()
  local a = wf.active()
  local st = { providers = {}, unit = reg.unit, checked = reg.checked, writtenFor = wf.writtenFor(),
               focus = focus, refocus = (focus ~= nil),
               active = { provider = a.provider, text = a.text_model, vision = a.vision_model,
                          pinned = a.pinned, pinSource = a.source } }
  if not wf.keys then
    st.statusError = hs.fs.attributes(wf.KEYSH)
      and "Senti could not read the key status. Close this window and open it again from the menu bar."
      or "The key helper senti-key.sh is not installed. Run install.sh again, then reopen this window."
  end
  for _, p in ipairs(wf.PROVIDERS) do
    local info = reg.providers[p]
    local k = (wf.keys and wf.keys.keys[p]) or { present = false }
    local t = wf.keyTests[p]
    local e = { id = p, label = info.label, mono = MONO[p], host = info.host, isNew = not info.available,
                present = (k.present == true), source = k.source, last4 = k.last4,
                unknown = (wf.keys == nil),   -- status unreadable: say so, not "no key"
                busy = wf.panelBusy[p], saved = wf.panelSaved[p] or nil,
                test = t and t.state or nil,
                testDetail = t and (t.detail .. ((t.state == "connected" or t.state == "unverified") and ago(t.at) or "")) or nil,
                models = {} }
    for _, m in ipairs(wf.modelsFor(reg, p)) do
      e.models[#e.models + 1] = { id = m.id, role = m.role, vision = m.vision, isDefault = (m.id == info.default),
        price = (m.input and m.output) and ("$" .. wf.fmtPrice(m.input) .. " in, $" .. wf.fmtPrice(m.output) .. " out") or nil,
        cost = wf.fmtCost(m) }
    end
    st.providers[#st.providers + 1] = e
  end
  wf.panelSaved = {}
  return st
end

-- Push the current state into the page. hs.json.encode output is a JS literal, so the
-- page never parses anything else from Lua.
function wf.panelRefresh(focus)
  local v = wf.panel.view
  if not (v and wf.panel.loaded) then return end
  local ok, js = pcall(hs.json.encode, wf.panelState(focus))
  if ok and js then v:evaluateJavaScript("window.senti && window.senti.render(" .. js .. ")") end
end

function wf.saveKey(provider, key)
  wf.panelBusy[provider] = "saving"; wf.panelRefresh()
  wf.keyTask({ "set", provider }, key, function(code)
    wf.panelBusy[provider] = nil
    if code == 0 or code == 19 then
      wf.panelSaved[provider] = true
      wf.keyTests[provider] = (code == 19) and { state = "keychain", detail = wf.testDetail("keychain"), at = os.time() } or nil
      wf.log("keys: saved the " .. provider .. " key" .. (code == 19 and " (Keychain unavailable, file fallback)" or ""))
      wf.refreshKeys(function() wf.testKey(provider) end)
    else
      wf.log("keys: saving a " .. provider .. " key failed (exit " .. tostring(code) .. ")")
      wf.keyTests[provider] = { state = "error", at = os.time(),
        detail = (code == 127) and "senti-key.sh is missing. Run install.sh again."
                 or ("The key was not saved (senti-key.sh exit " .. tostring(code) .. ").") }
      wf.panelRefresh()
    end
  end)
end

function wf.testKey(provider, announce)
  local reg = wf.registry or wf.loadRegistry()
  local info, a = reg.providers[provider], wf.active()
  local model = (a.provider == provider) and a.text_model or info.default
  local args = { "test", provider }
  if model then args[3], args[4] = "--model", model end
  wf.panelBusy[provider] = "testing"; wf.panelRefresh()
  wf.keyTask(args, nil, function(code, out)
    wf.panelBusy[provider] = nil
    local state, unlisted = wf.testState(code, out, hs.json.decode)
    wf.keyTests[provider] = { state = state, at = os.time(),
                              detail = wf.testDetail(state, info.label, info.host, model, unlisted) }
    wf.log("keys: test " .. provider .. " → " .. state)
    wf.panelRefresh()
    if announce then
      wf.notify(info.label .. ": " .. (wf.TEST_LABEL[state] or state) .. "\n" .. wf.keyTests[provider].detail,
                nil, (state == "connected") and wf.TONE.ok or wf.TONE.warn)
    end
  end)
end

function wf.clearKey(provider)
  wf.keyTask({ "clear", provider }, nil, function(code)
    wf.keyTests[provider] = nil
    wf.log("keys: cleared " .. provider .. " (exit " .. tostring(code) .. ")")
    wf.refreshKeys()
  end)
end

function wf.openKeyPage(provider)
  local reg = wf.registry or wf.loadRegistry()
  local url = wf.safeKeyURL(reg.providers[provider].key_url, provider) or wf.PROVIDER_INFO[provider].key_url
  hs.urlevent.openURL(url)
end

function wf.panelMessage(raw)
  local body = raw
  if type(raw) == "table" and raw.body ~= nil then
    if type(raw.frameInfo) == "table" and raw.frameInfo.mainFrame == false then return end
    body = raw.body
  end
  local m, why = wf.validateBridge(body)
  if not m then
    wf.log("panel: dropped a message (" .. tostring(why) .. ")")
    if why == "bad key shape" then wf.panelRefresh() end   -- clears the page's "Saving"
    return
  end
  if m.type == "ready" then wf.panel.loaded = true; wf.panelRefresh(wf.panel.focus)
  elseif m.type == "save" then
    local key = m.key; m.key = nil
    wf.saveKey(m.provider, key)
    key = nil
  elseif m.type == "test" then wf.testKey(m.provider)
  elseif m.type == "clear" then wf.clearKey(m.provider)
  elseif m.type == "use" then if wf.useModel then wf.useModel(m.provider, m.model) end
  elseif m.type == "getkey" then wf.openKeyPage(m.provider)
  elseif m.type == "close" then if wf.panel.view then wf.panel.view:delete() end
  end
end

-- A locked-down window for Senti's own inline pages (the key panel, the last request).
-- Navigation policy: the inline page loads once; after that every navigation, response,
-- new window and auth challenge is refused. Before the first load only non-web schemes
-- pass, so even a mistake cannot point the window at a remote site. `slot` holds
-- { view, uc, loaded } on wf.* so Lua's GC cannot collect the window or its handler.
local function lockedPolicy(slot)
  return function(action, _, info)
    if action ~= "navigationAction" and action ~= "navigationResponse" then return false end
    if slot.loaded then wf.log("webview: refused a navigation"); return false end
    local url = ""
    if type(info) == "table" then
      local req = info.request or (info.response and { URL = info.response.URL }) or {}
      url = tostring(req.URL or "")
    end
    local scheme = (url:match("^(%a[%w+.-]*):") or ""):lower()
    if scheme == "http" or scheme == "https" or scheme == "ftp" or scheme == "file"
       or scheme == "javascript" or scheme == "data" then return false end
    return true
  end
end

function wf.lockedWebview(slot, w, h, title, html, onMessage, onLoad, onFail, onClose)
  local scr = hs.screen.mainScreen():frame()
  h = math.min(h, scr.h - 40)
  local rect = { x = scr.x + (scr.w - w) / 2, y = scr.y + (scr.h - h) / 2, w = w, h = h }
  local uc = hs.webview.usercontent.new("senti")
  uc:setCallback(function(msg)
    local ok, err = pcall(onMessage, msg)
    if not ok then wf.log("webview: handler error " .. tostring(err)) end
  end)
  local v = hs.webview.new(rect, { javaScriptEnabled = true, javaScriptCanOpenWindowsAutomatically = false,
                                   developerExtrasEnabled = false, privateBrowsing = true }, uc)
  if not v then wf.log("webview: could not create '" .. title .. "'"); if onFail then onFail() end; return nil end
  slot.view, slot.uc, slot.loaded = v, uc, false
  v:windowStyle({ "titled", "closable", "fullSizeContentView" })
  v:titleVisibility("hidden")
  v:windowTitle(title)
  v:allowTextEntry(true)
  v:allowNewWindows(false)
  v:allowGestures(false)
  v:closeOnEscape(true)
  v:deleteOnClose(true)
  v:darkMode(true)
  v:shadow(true)
  v:policyCallback(lockedPolicy(slot))
  v:navigationCallback(function(action)
    if action == "didFinishNavigation" then
      slot.loaded = true
      if onLoad then onLoad() end
    elseif action == "didFailNavigation" or action == "didFailProvisionalNavigation" then
      wf.log("webview: '" .. title .. "' failed to load")
      if onFail and slot.view then slot.view:delete(); onFail() end
    end
  end)
  v:windowCallback(function(action)
    if action == "closing" then
      slot.view, slot.uc, slot.loaded = nil, nil, false
      if onClose then local ok, err = pcall(onClose); if not ok then wf.log("webview: close handler error " .. tostring(err)) end end
    end
  end)
  v:html(html)
  v:show()
  hs.focus()
  local win = v:hswindow(); if win then win:focus() end
  return v
end

local function raise(slot)
  slot.view:show()
  hs.focus()
  local w = slot.view:hswindow(); if w then w:focus() end
end

function wf.openPanel(focus)
  wf.panel.focus = focus
  if wf.panel.view then
    raise(wf.panel)
    wf.refreshKeys(function() wf.panelRefresh(focus) end)
    return
  end
  wf.loadRegistry()
  wf.lockedWebview(wf.panel, PANEL_W, PANEL_H, "Senti AI provider and key", wf.PANEL_HTML, wf.panelMessage,
    function() wf.panelRefresh(wf.panel.focus) end,
    function() wf.promptKeyDialog(wf.panel.focus) end)
  wf.refreshKeys()
end

-- ── Voice check (first run, and the menu) ──────────────────────────────
-- A window that records short takes through senti-voicecheck.sh (Senti's own dictation path,
-- whisper, English), shows what Senti heard, tests the user's names on those same recordings and
-- saves only what the user keeps. The takes live in ~/.cache/senti/voicecheck while the window is
-- open; closing it at any point stops a take and runs the engine's `clear`. Lua owns the flow: the
-- page sends take ids, typed names and the names to keep (wf.validateVC); Lua builds the sentences,
-- clips and fixes itself. Speech and names reach the engine in SENTI_IN, never argv, through a
-- runner whose environment holds nothing else (wf.runScript would add the last window's title).
-- The log gets take ids and counts, never a name or a transcript.
wf.vc = wf.vc or {}
wf.vcQ = wf.vcQ or {}
local VC_W, VC_H = 640, 620
local VC_CAP = 40          -- seconds; the engine has the same cap, this one also ends the take in the UI
local VC_STEP_TAKE = { read1 = "r1", read2 = "r2", question = "q1" }
local VC_STATUS = { heard = true, fix = true, hint = true, ["not-helped"] = true, ["no-room"] = true,
                    ["no-take"] = true, dropped = true, ["not-checked"] = true, spelling = true }

function wf.vcTaking() return wf.vc.take ~= nil end
-- A hotkey dictation while a take is recording would share the microphone and the whisper server
-- with it: refuse it and say why.
-- The speech engine is reloading (a model or language switch, Restart Speech Engine). A dictation
-- now would find no server, fail and lose its audio, so the hold is refused until the reload ends.
-- wf.engineBusy guards the other direction (no reload during a turn).
-- Two separate reasons, counted apart: one finished switch must not end the refusal while another
-- switch or a restart is still running (a restart followed by a language change that reloads
-- nothing did exactly that with a single flag).
wf.engineSwitches, wf.engineRestarting = 0, false
function wf.engineReloading() return wf.engineSwitches > 0 or wf.engineRestarting end
-- A safety net: the refusal can never stay on for ever. 90 s is longer than any reload can take
-- (senti-model.sh waits at most about 60 s for the new server), so it never fires under a live one.
local function engineArm(secs)
  if wf.engineReloadTimer then wf.engineReloadTimer:stop() end
  wf.engineReloadTimer = hs.timer.doAfter(secs, function() wf.engineReloadTimer = nil; wf.engineSwitches = 0; wf.engineRestarting = false end)
end
local function engineSettle()
  if not wf.engineReloading() and wf.engineReloadTimer then wf.engineReloadTimer:stop(); wf.engineReloadTimer = nil end
end
function wf.engineSwitch(args, cb)
  wf.engineSwitches = wf.engineSwitches + 1; engineArm(90)
  local function done() wf.engineSwitches = math.max(0, wf.engineSwitches - 1); engineSettle() end
  local t = hs.task.new(wf.BASH, function(rc, out, err) done(); if cb then cb(rc, out, err) end end, args)
  if not t then done(); return nil end
  t:start(); return t
end
function wf.engineRestartBegin() wf.engineRestarting = true; engineArm(90) end
function wf.engineRestartEnd() wf.engineRestarting = false; engineSettle() end
function wf.engineRefuse()
  if not wf.engineReloading() then return false end
  wf.log("capture refused: the speech engine is reloading")
  wf.notify("The speech engine is restarting.\nTry again in a moment.", 3)
  return true
end
function wf.vcRefuse()
  if not wf.vc.take then return false end
  wf.log("voicecheck: hotkey refused while take " .. tostring(wf.vc.take) .. " is recording")
  wf.notify("The voice check is recording.\nStop that take first, then dictate.", 3)
  return true
end

-- Text from the engine, trimmed to `max` bytes without splitting a UTF-8 character.
local function vcText(v, max)
  if type(v) ~= "string" then return nil end
  v = v:gsub("[%c]", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if #v > max then v = v:sub(1, max):gsub("[\xC0-\xFF][\x80-\xBF]*$", "") end
  return v
end
local function vcEnv(input)
  return { HOME = wf.HOME, PATH = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", SENTI_IN = input or "" }
end

-- One engine call at a time (start, stop, suggest, analyze, save and clear never interleave). A job
-- remembers the window generation it was queued under; a late answer for a closed window is dropped.
function wf.vcRun(args, input, cb)
  wf.vcQ[#wf.vcQ + 1] = { args = args, input = input, cb = cb, gen = wf.vc.gen }
  wf.vcPump()
end
function wf.vcPump()
  if wf.vcCur or #wf.vcQ == 0 then return end
  local job = table.remove(wf.vcQ, 1)
  local function done(code, out)
    if wf.vcCur == job.task then wf.vcCur = nil end
    if job.gen == wf.vc.gen and job.cb then
      local ok, err = pcall(job.cb, code, out or "")
      if not ok then wf.log("voicecheck: handler error " .. tostring(err)) end
    end
    wf.vcPump()
  end
  local t = hs.task.new(wf.BASH, function(code, out) done(code, out) end, job.args)
  if not t then return done(126, "") end
  job.task = t
  t:setEnvironment(vcEnv(job.input))
  wf.vcCur = t
  t:start()
end

-- Delete every take now, outside the queue (window closed, launch, sweep). The engine's `clear`
-- also stops a take still recording; without the engine the folder is removed directly.
function wf.vcClear(why)
  if hs.fs.attributes(wf.VCSH) then
    local t = hs.task.new(wf.BASH, nil, { wf.VCSH, "clear" })
    if t then t:setEnvironment(vcEnv("")); t:start() end
  elseif hs.fs.attributes(wf.VCDIR) then
    local t = hs.task.new("/bin/rm", nil, { "-rf", wf.VCDIR })
    if t then t:start() end
  else
    return
  end
  wf.log("voicecheck: recordings cleared (" .. tostring(why) .. ")")
end

function wf.vcReset()
  local vc = wf.vc
  if vc.capTimer then vc.capTimer:stop() end
  vc.gen = (vc.gen or 0) + 1
  vc.step, vc.lang, vc.engine, vc.sent, vc.err, vc.notice = "hello", nil, nil, nil, nil, nil
  vc.names, vc.idx, vc.heard, vc.take, vc.takePhase, vc.takeAt, vc.stopAsked = {}, 1, {}, nil, nil, nil, nil
  vc.sugg, vc.suggesting, vc.rows, vc.byName, vc.saving, vc.saved, vc.declined = nil, false, nil, nil, false, nil, false
  vc.capTimer, vc.closed = nil, false
end

function wf.vcState()
  local vc = wf.vc
  local st = { step = vc.step, err = vc.err, notice = vc.notice,
               ready = (vc.sent ~= nil and vc.lang ~= nil),
               lang = vc.lang, langName = vc.lang and wf.langName and wf.langName(vc.lang) or vc.lang,
               parakeet = (vc.engine == "parakeet"),
               sentences = vc.sent and vc.sent.read or nil, nameSentence = vc.sent and vc.sent.name or nil,
               names = vc.names, idx = vc.idx, heard = vc.heard, suggestions = vc.sugg,
               suggesting = vc.suggesting, rows = vc.rows, saving = vc.saving, saved = vc.saved,
               declined = vc.declined }
  if vc.take then
    st.take = { id = vc.take, phase = vc.takePhase, cap = VC_CAP,
                elapsed = vc.takeAt and math.max(0, hs.timer.secondsSinceEpoch() - vc.takeAt) or 0 }
  end
  return st
end
function wf.vcPush()
  local v = wf.vc.view
  if not (v and wf.vc.loaded) then return end
  local ok, js = pcall(hs.json.encode, wf.vcState())
  if ok and js then v:evaluateJavaScript("window.senti && window.senti.vc(" .. js .. ")") end
end

-- The take a step may record: r1, r2, q1, or the current name's two takes.
function wf.vcExpected(id)
  local vc = wf.vc
  if VC_STEP_TAKE[vc.step] then return VC_STEP_TAKE[vc.step] == id end
  if vc.step == "nametakes" then return id == ("n" .. vc.idx .. "a") or id == ("n" .. vc.idx .. "b") end
  return false
end

function wf.vcStop(id)
  local vc = wf.vc
  if vc.take ~= id then return end
  if vc.takePhase == "starting" then vc.stopAsked = true; return end
  if vc.takePhase ~= "recording" then return end
  if vc.capTimer then vc.capTimer:stop(); vc.capTimer = nil end
  vc.takePhase = "hearing"
  wf.vcPush()
  wf.vcRun({ wf.VCSH, "stop", id }, "", function(code, out)
    if vc.take ~= id then return end
    vc.take, vc.takePhase, vc.takeAt = nil, nil, nil
    out = (out or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local marker = out:match("^__WF_[%u_]+__$")
    if marker then vc.heard[id] = { marker = marker }
    elseif out == "" then vc.heard[id] = { marker = (code == 0) and "__WF_EMPTY__" or "__WF_TRANSCRIBE_FAILED__" }
    else vc.heard[id] = { text = vcText(out, 2000) } end
    wf.log("voicecheck: take " .. id .. " heard " .. (marker or (#out .. " chars")))
    wf.vcPush()
  end)
end

function wf.vcStart(id)
  local vc = wf.vc
  if vc.take or vc.saving then return end
  if not wf.vcExpected(id) then wf.log("voicecheck: take " .. id .. " is not part of step " .. tostring(vc.step)); return end
  if wf.state ~= "idle" or wf.recorderStarted then
    vc.notice = "dictating"; wf.vcPush(); return
  end
  -- A take during an engine reload would be heard by no server: refuse it like a hold.
  if wf.engineRefuse() then return end
  vc.take, vc.takePhase, vc.takeAt, vc.notice, vc.stopAsked = id, "starting", nil, nil, nil
  vc.heard[id] = nil
  wf.vcPush()
  wf.vcRun({ wf.VCSH, "start", id }, "", function(code)
    if vc.take ~= id then return end
    if code ~= 0 then
      vc.take, vc.takePhase = nil, nil
      vc.heard[id] = { marker = "__WF_START_FAILED__" }
      wf.log("voicecheck: take " .. id .. " could not start (exit " .. tostring(code) .. ")")
      wf.vcPush(); return
    end
    vc.takePhase, vc.takeAt = "recording", hs.timer.secondsSinceEpoch()
    wf.log("voicecheck: take " .. id .. " recording")
    vc.capTimer = hs.timer.doAfter(VC_CAP, function()
      vc.capTimer = nil
      if vc.take == id and vc.takePhase == "recording" then
        wf.log("voicecheck: take " .. id .. " reached " .. VC_CAP .. " s"); wf.vcStop(id)
      end
    end)
    if vc.stopAsked then vc.stopAsked = nil; wf.vcStop(id); return end
    wf.vcPush()
  end)
end

function wf.vcSuggest()
  local vc = wf.vc
  vc.sugg = {}
  if not (vc.heard.q1 and vc.heard.q1.text) then return end
  vc.suggesting = true
  wf.vcRun({ wf.VCSH, "suggest" }, "", function(_, out)
    vc.suggesting = false
    local ok, t = pcall(hs.json.decode, out or "")
    local list = {}
    if ok and type(t) == "table" and type(t.suggestions) == "table" then
      local seen = {}
      for _, n in ipairs(t.suggestions) do
        if #list < 10 and wf.vcValidName(n) and not seen[n:lower()] then list[#list + 1] = n; seen[n:lower()] = true end
      end
    end
    vc.sugg = list
    wf.log("voicecheck: " .. #list .. " name(s) suggested")
    wf.vcPush()
  end)
end

-- analyze: every take that was heard, with its sentence; q1 has no sentence. A name's takes carry
-- the name exactly as listed (the engine matches clip.name against names).
function wf.vcClips()
  local vc = wf.vc
  local clips = {}
  local function heard(id) return vc.heard[id] and vc.heard[id].text end
  if heard("r1") then clips[#clips + 1] = { id = "r1", ref = vc.sent.read[1] } end
  if heard("r2") then clips[#clips + 1] = { id = "r2", ref = vc.sent.read[2] } end
  if heard("q1") then clips[#clips + 1] = { id = "q1" } end
  for i, n in ipairs(vc.names) do
    local ref = vc.sent.name:gsub("{name}", function() return n end)
    for _, s in ipairs({ "a", "b" }) do
      local id = "n" .. i .. s
      if heard(id) then clips[#clips + 1] = { id = id, ref = ref, name = n } end
    end
  end
  return clips
end

function wf.vcAnalyze()
  local vc = wf.vc
  vc.step, vc.rows, vc.byName, vc.err = "testing", nil, nil, nil
  local clips = wf.vcClips()
  local ok, input = pcall(hs.json.encode, { clips = clips, names = vc.names })
  if not ok then vc.step, vc.err = "summary", "analyze"; return end
  wf.log("voicecheck: testing " .. #vc.names .. " name(s) on " .. #clips .. " take(s)")
  wf.vcRun({ wf.VCSH, "analyze" }, input, function(code, out)
    local okj, t = pcall(hs.json.decode, out or "")
    vc.step = "summary"
    if not okj or type(t) ~= "table" or type(t.names) ~= "table" then
      vc.err = (okj and type(t) == "table" and t.error == "english-only") and "english" or "analyze"
      wf.log("voicecheck: testing failed (exit " .. tostring(code) .. ")")
      wf.vcPush(); return
    end
    local rows, byName = {}, {}
    for _, n in ipairs(vc.names) do
      local r = type(t.names[n]) == "table" and t.names[n] or {}
      local row = { name = n, status = VC_STATUS[r.status] and r.status or "unknown",
                    heard = vcText(r.heard, 80), fix = vcText(r.fix, 40), why = vcText(r.why, 80) }
      if row.heard == "" then row.heard = nil end
      if row.status == "fix" and not row.fix then row.status = "hint" end
      rows[#rows + 1] = row; byName[n] = row
    end
    vc.rows, vc.byName = rows, byName
    wf.log("voicecheck: tested " .. #rows .. " name(s)")
    wf.vcPush()
  end)
  wf.vcPush()
end

function wf.vcSave(names)
  local vc = wf.vc
  if vc.step ~= "summary" or not vc.byName or vc.saving then return end
  local accept = {}
  for _, n in ipairs(names) do
    local r = vc.byName[n]
    if r and r.status == "fix" then accept[#accept + 1] = { name = n, fix = r.fix }
    elseif r and r.status == "hint" then accept[#accept + 1] = { name = n } end   -- no fix key at all
  end
  if #accept == 0 then vc.step, vc.saved, vc.declined = "done", 0, true; wf.vcPush(); return end
  local ok, input = pcall(hs.json.encode, { accept = accept })
  if not ok then return end
  vc.saving = true; wf.vcPush()
  wf.vcRun({ wf.VCSH, "save" }, input, function(code, out)
    vc.saving = false
    local okj, t = pcall(hs.json.decode, out or "")
    vc.step = "done"
    if okj and type(t) == "table" and type(t.saved) == "number" then
      vc.saved = math.floor(t.saved)
      wf.log("voicecheck: saved " .. vc.saved .. " of " .. #accept .. " name(s)")
    else
      vc.err = "save"
      wf.log("voicecheck: saving failed (exit " .. tostring(code) .. ")")
    end
    wf.vcPush()
  end)
end

function wf.vcNext()
  local vc = wf.vc
  if vc.take then return end
  local s = vc.step
  if s == "read1" then vc.step = "read2"
  elseif s == "read2" then vc.step = "question"
  elseif s == "question" then vc.step = "names"; wf.vcSuggest()
  elseif s == "nametakes" then
    if vc.idx < #vc.names then vc.idx = vc.idx + 1 else wf.vcAnalyze() end
  else return end
  wf.vcPush()
end

local VC_DO = {
  vc_ready = function() wf.vc.loaded = true; wf.vcPush() end,
  vc_begin = function()
    local vc = wf.vc
    if vc.step ~= "hello" or vc.lang ~= "en" or not vc.sent then return end
    vc.step = "read1"
    if not wf.micOK and hs.fs.attributes(wf.AUTH) then wf.grantMic(false) end   -- the macOS prompt, before the first take
    wf.vcPush()
  end,
  vc_start = function(m) wf.vcStart(m.id) end,
  vc_stop = function(m) wf.vcStop(m.id) end,
  vc_next = function() wf.vcNext() end,
  vc_names = function(m)
    local vc = wf.vc
    if vc.step ~= "names" or vc.take then return end
    vc.names, vc.idx = m.names, 1
    if #m.names == 0 then vc.step, vc.saved, vc.declined = "done", 0, false
    else vc.step = "nametakes" end
    wf.log("voicecheck: " .. #m.names .. " name(s) to record")
    wf.vcPush()
  end,
  vc_save = function(m) wf.vcSave(m.names) end,
  vc_nosave = function()
    local vc = wf.vc
    if vc.step ~= "summary" or vc.saving then return end
    vc.step, vc.saved, vc.declined = "done", 0, true
    wf.vcPush()
  end,
  vc_mic = function() wf.grantMic(false) end,
  vc_close = function()   -- do not rely on delete() firing the window's "closing" callback
    local v = wf.vc.view
    wf.vc.view, wf.vc.uc, wf.vc.loaded = nil, nil, false
    if v then pcall(function() v:delete() end) end
    wf.vcClosed()
  end,
}
function wf.vcMessage(raw)
  local body = raw
  if type(raw) == "table" and raw.body ~= nil then
    if type(raw.frameInfo) == "table" and raw.frameInfo.mainFrame == false then return end
    body = raw.body
  end
  local m, why = wf.validateVC(body)
  if not m then wf.log("voicecheck: dropped a message (" .. tostring(why) .. ")"); return end
  -- A message already in flight when the window closed must not start a take with no window.
  if m.type ~= "vc_close" and (wf.vc.closed or not wf.vc.view) then return end
  VC_DO[m.type](m)
end

-- Closing at any point: stop the take, drop every pending answer, delete the recordings, forget
-- what was heard. Idempotent (the page's Close and the window's close both end here).
function wf.vcClosed()
  local vc = wf.vc
  if vc.closed then return end
  vc.closed = true
  if vc.capTimer then vc.capTimer:stop(); vc.capTimer = nil end
  vc.gen = (vc.gen or 0) + 1
  wf.vcQ = {}
  local cur = wf.vcCur
  if cur then   -- analyze runs python under bash: stop the whole tree, as wf.stopAITask does
    local okP, pid = pcall(function() return cur:pid() end)
    local k = (okP and type(pid) == "number" and pid > 1)
      and hs.task.new(wf.BASH, nil, { "-c", wf.KILL_TREE, "senti-stop", string.format("%d", pid) }) or nil
    if not (k and k:start()) then pcall(function() cur:terminate() end) end
  end
  vc.take, vc.takePhase, vc.takeAt, vc.stopAsked = nil, nil, nil, nil
  vc.heard, vc.names, vc.sugg, vc.rows, vc.byName = {}, {}, nil, nil, nil
  wf.vcClear("window closed")
  if hs.fs.attributes(wf.VCSH) then wf.vcRun({ wf.VCSH, "clear" }) end   -- again, after a task still running ends
  wf.log("voicecheck: window closed")
  if vc.deferKeys then vc.deferKeys = nil; if wf.firstRunKeys then wf.firstRunKeys(wf.keys) end end
end

function wf.openVoiceCheck(auto)
  if wf.vc.view then raise(wf.vc); return end
  if not hs.fs.attributes(wf.VCSH) then
    wf.notify("The voice check is not installed.\nRun install.sh again.", 5, wf.TONE.warn); return
  end
  wf.vcReset()
  local vc = wf.vc
  wf.vcRun({ wf.VCSH, "clear" })   -- anything a crash left behind
  wf.vcRun({ wf.VCSH, "sentences" }, "", function(_, out)
    local ok, t = pcall(hs.json.decode, out or "")
    if ok and type(t) == "table" and type(t.read) == "table" and type(t.read[1]) == "string"
       and type(t.read[2]) == "string" and type(t.name) == "string" and t.name:find("{name}", 1, true) then
      vc.sent = { read = { vcText(t.read[1], 200), vcText(t.read[2], 200) }, name = vcText(t.name, 200) }
    else
      vc.err = "engine"
    end
    wf.vcPush()
  end)
  wf.vcRun({ wf.MODELSH, "current" }, "", function(_, out)
    vc.engine = (out or ""):gsub("%s+", ""); wf.vcPush()
  end)
  wf.vcRun({ wf.MODELSH, "lang", "current" }, "", function(_, out)
    local l = (out or ""):gsub("%s+", "")
    vc.lang = l:match("^[%a%-]+$") and l or "en"
    wf.vcPush()
  end)
  wf.log("voicecheck: window opened" .. (auto and " (first run)" or ""))
  wf.lockedWebview(vc, VC_W, VC_H, "Senti voice check", wf.VOICE_HTML, wf.vcMessage,
    function() wf.vcPush() end, nil, wf.vcClosed)
  if vc.view then vc.view:closeOnEscape(false) end   -- one Esc must not delete every take
end

-- ── "What the last AI request sent" (UI-5) ─────────────────────────────
-- Renders ~/.cache/senti/last-request.json: counts, names and the destination of the
-- last AI call. That file never holds speech, prompt or output text, so neither does
-- this window. The values are untrusted data and reach the page as JSON for textContent.
wf.lastReq = wf.lastReq or {}
function wf.openLastRequest()
  local raw = readFile(wf.LASTREQ, 65536)
  local ok, t = pcall(hs.json.decode, raw or "")
  local reg = wf.registry or wf.loadRegistry()
  local view = wf.lastRequestView((ok and type(t) == "table") and t or nil,
                                  function(p) return (reg.providers[p] or {}).label end)
  local function push()
    local okj, js = pcall(hs.json.encode, view)
    if okj and js and wf.lastReq.view then
      wf.lastReq.view:evaluateJavaScript("window.senti && window.senti.render(" .. js .. ")")
    end
  end
  if wf.lastReq.view then raise(wf.lastReq); push(); return end
  wf.lockedWebview(wf.lastReq, 560, 700, "What the last AI request sent", wf.LASTREQ_HTML,
    function(msg)
      local body = (type(msg) == "table" and msg.body ~= nil) and msg.body or msg
      if type(body) == "table" and body.type == "ready" then wf.lastReq.loaded = true; push()
      elseif type(body) == "table" and body.type == "close" and wf.lastReq.view then wf.lastReq.view:delete() end
    end, push,
    function()   -- no webview: say it in a toast instead
      if view.empty then wf.notify("No AI request yet.") return end
      local lines = {}
      for _, r in ipairs(view.rows) do lines[#lines + 1] = r.k .. ": " .. r.v end
      wf.notify(table.concat(lines, "\n"), 10)
    end)
end

-- Fallback when the panel cannot open: a native secure prompt (secureField = true).
function wf.promptKeyDialog(provider)
  provider = wf.isProvider(provider) and provider or wf.active().provider
  local label = wf.providerLabel(provider)
  hs.focus()
  local button, key = hs.dialog.textPrompt("Add your " .. label .. " API key",
    "Stored in your macOS Keychain, encrypted on disk. Senti sends it only to that provider, and only when you use Prompt, Command or Context. Programs running as your macOS user can still read it.",
    "", "Save", "Cancel", true)
  if button ~= "Save" then return end
  key = (key or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if not wf.validKeyShape(key) then
    wf.notify("That does not look like an API key.\nKeys use letters, digits, dots, dashes and underscores.", nil, wf.TONE.warn)
    return
  end
  wf.saveKey(provider, key)
  key = nil
  wf.notify("Saving and testing your " .. label .. " key…")
end

-- Model picker: writes ai.pref through `senti-key.sh use` (the helper validates and writes
-- it atomically, mode 600). A pin in config.sh or the environment wins over ai.pref, so the
-- picker is read only while one is set.
function wf.useModel(provider, model)
  local a = wf.active()
  if a.pinned then
    wf.notify("The model is pinned in config.local.sh, so the picker cannot change it.", nil, wf.TONE.warn)
    return
  end
  local reg = wf.registry or wf.loadRegistry()
  local info = reg.providers[provider]
  local m = model and wf.findModel(reg, provider, model)
  if model and not m then wf.log("picker: " .. provider .. " has no model " .. model .. " in ai-models.json"); return end
  local text = model or info.default
  if not text then
    wf.notify("No model list is installed for " .. info.label .. ".\nRun install.sh again.", nil, wf.TONE.warn)
    return
  end
  -- Screenshots need a model that reads images: keep the chosen one when it does, else the
  -- provider's default when that does, else let senti-key.sh decide.
  local vision = (m and m.vision) and m.id or nil
  if not vision and info.default then
    local dm = wf.findModel(reg, provider, info.default)
    if dm and dm.vision then vision = info.default end
  end
  local args = { "use", provider, text }
  if vision then args[4] = vision end
  wf.keyTask(args, nil, function(code)
    if code ~= 0 then
      wf.log("picker: senti-key.sh use failed (exit " .. tostring(code) .. ")")
      wf.notify("Senti could not switch the model (senti-key.sh exit " .. tostring(code) .. ").", nil, wf.TONE.warn)
      wf.panelRefresh()
      return
    end
    wf.log("picker: now " .. provider .. " " .. text .. (vision and (" / " .. vision) or ""))
    wf.refreshKeys(function()
      local k = wf.keys and wf.keys.keys[provider]
      local tail = (k and k.present) and "" or ("\nAdd a key for " .. info.label .. " in Senti menu ▸ AI ▸ Provider and Key.")
      wf.notify("Senti writes with " .. text .. " on " .. info.label .. " now." .. tail, nil, wf.TONE.ok)
    end)
  end)
end

-- ── Transcription pipeline ─────────────────────────────────────────────
-- Poll briefly for the async screenshot — a very short utterance can outrun the
-- ~200ms screencapture. cb(true) if it appears within ~1s, else cb(false).
function wf.awaitShot(tries, cb)
  -- A file that exists but is still empty is a capture in progress, not a screenshot.
  if (hs.fs.attributes(wf.SHOT, "size") or 0) > 0 then cb(true); return end
  if tries <= 0 then cb(false); return end
  wf.shotTimer = hs.timer.doAfter(0.25, function() wf.shotTimer = nil; wf.awaitShot(tries - 1, cb) end)   -- on wf.*: never collected
end

-- Run the vision engine; surface failures instead of silently inserting nothing.
function wf.runVision(raw, kind, turn)
  wf.aiStarting()
  wf.hud.show("thinking")
  -- Target hint + session identity ride the env via runScript; argv carries only paths/kind.
  local task
  task = wf.runScript({wf.VISION, "", wf.SHOT, kind}, raw, function(exitCode, out)
    if wf.aiTask == task then wf.aiTask = nil end
    -- Stale: no sweep — a newer turn may be mid-flight on capture.wav / screen.png.
    if wf.staleTurn(turn) then return end
    wf.pending = nil
    wf.setState("idle")
    if exitCode == 0 and not (out or ""):find("%S") then exitCode = 17 end   -- an empty answer is not a result
    if exitCode ~= 0 then
      -- Don't throw the user's words away with the failed request.
      wf.log("vision failed (exit " .. tostring(exitCode) .. ") — words left on the clipboard")
      wf.setPrivateClipboard(raw)
      wf.notify(wf.aiNotice(exitCode, kind, true), 6, wf.TONE.warn)
    else
      -- gsub returns (text, count): passed straight on, the count landed in insert's `exact`
      -- and every screenshot-path result lost its trailing space (since 15 Nov 2026).
      local txt = (out or ""):gsub("%s+$", "")
      wf.insert(txt)
    end
    wf.sweepCache()   -- the screenshot is a picture of your screen; don't let it linger
  end)
  wf.aiTask = task
end

-- A result belongs to the turn that started it. The 'working' watchdog abandons a turn
-- by bumping wf.turn, and its late callback must then do nothing: no paste into whatever
-- app is focused now, and no setState that would wreck a newer recording.
-- The 75 s 'working' watchdog started when transcription began. A long dictation plus a slow
-- model could be abandoned while the request was still inside its own budget, dropping an answer
-- that was on its way. Restart the clock when the AI call starts.
function wf.aiStarting()
  if wf.state == "working" then wf.setState("working") end
end

function wf.staleTurn(turn)
  if turn ~= nil and turn ~= wf.turn then
    wf.log("dropped a late result from an abandoned turn")
    return true
  end
  return false
end

function wf.handleTranscript(raw, turn, clipOnly)
  raw = (raw or ""):gsub("^%s+",""):gsub("%s+$","")
  if wf.staleTurn(turn) then return end
  -- Record the turn against this window's session before acting on it, so the next
  -- dictation in the SAME window can resolve back-references. Fire-and-forget.
  -- Sentinels (__WF_*__) are status, not speech — never store them as a turn.
  if raw ~= "" and not raw:match("^__WF_[%u_]+__$") and wf.sessKey ~= "" then
    -- key/label ride the env (runScript sets SENTI_SKEY/SENTI_SLABEL); argv carries
    -- only the subcommand and mode — window titles stay out of `ps`.
    wf.runScript({wf.SESSION, "note", "", "", tostring(wf.mode or "dictate")}, raw, nil)
  end
  if raw == "__WF_MIC_DEAD__" then
    -- Peak was exactly 0.000000: the mic returned pure silence, which on macOS almost
    -- always means Hammerspoon's Microphone permission is missing/revoked or the input
    -- device is muted — NOT that the user said nothing. Real turns in the log lost 50s
    -- and 78s of speech to this with zero feedback. Name the cause and open the fix.
    wf.setState("idle"); wf.sweepCache()
    pcall(function() hs.sound.getByName("Basso"):play() end)
    wf.notify("Your microphone captured no audio.\nCheck it isn't muted, or re-grant Microphone:\nSenti menu ▸ Troubleshooting ▸ Test Microphone", 5, wf.TONE.warn)
    -- Force a fresh permission probe on the next capture — only if there is a helper to
    -- probe with; without it a probe never answers and hold-to-talk would go dead.
    if hs.fs.attributes(wf.AUTH) then wf.micOK = false end
    return
  end
  if raw == "__WF_SERVER_DOWN__" then
    wf.setState("idle"); wf.sweepCache()
    wf.notify("Whisper engine is not running.\nSenti menu ▸ Restart Speech Engine", 4, wf.TONE.warn)
    return
  end
  if raw == "__WF_TAP__" then   -- a brushed key, not a dictation: nothing to report
    wf.setState("idle"); wf.sweepCache()
    return
  end
  if raw == "__WF_TRANSCRIBE_FAILED__" then
    -- The engine errored or timed out. Not a muted mic: say so, or people go re-grant
    -- a permission that was fine.
    wf.setState("idle"); wf.sweepCache()
    pcall(function() hs.sound.getByName("Basso"):play() end)
    wf.notify("Transcription failed. The whisper engine errored or timed out.\nTry again, or Senti menu ▸ Troubleshooting ▸ Restart Speech Engine", 5, wf.TONE.warn)
    return
  end
  if raw == "" then
    -- NEVER fail silently here. The log shows real turns where the user held the key
    -- for 50s and 78s, waited ~30s for transcription, and got NOTHING back — no sound,
    -- no alert, no text — because this branch just returned. Silent, undiagnosed
    -- failure is the single most-cited complaint about competing dictation tools;
    -- losing a minute of speech with no signal is the worst thing this app can do.
    -- Say what happened. The audio is deleted with the rest of the turn's files: there is
    -- no way to recover it from the app, so keeping it only kept speech on disk.
    -- Except after a brushed key: when key-up beats sox to the file there is no audio
    -- at all, and a hold that short was never a dictation. Long holds still alert.
    if (wf.lastHold or 1) < 0.6 then
      wf.log("transcript: empty after a " .. string.format("%.2f", wf.lastHold) .. "s tap — ignored")
      wf.setState("idle"); wf.sweepCache()
      return
    end
    -- A silent take in which the user clicked: right Command+click or right Option+drag, a shortcut
    -- that used to end in the "mic may be muted" alert and its error sound.
    if wf.clickInHold and (wf.lastHold or 99) < 3 then   -- a short hold only: a long silent take still gets the alert
      wf.log("transcript: empty after a hold with a click — ignored")
      wf.setState("idle"); wf.sweepCache()
      return
    end
    wf.log("transcript: empty (silence/gated) — alerting user")
    wf.setState("idle"); wf.sweepCache()
    pcall(function() hs.sound.getByName("Basso"):play() end)
    wf.notify("Nothing was transcribed.\nThe mic may be muted or the audio was silent.\nSenti menu ▸ Troubleshooting ▸ Test Microphone", 4, wf.TONE.warn)
    return
  end

  if clipOnly then
    wf.setState("idle"); wf.setPrivateClipboard(raw); wf.sweepCache()
    wf.notify("Recording ran 2.5 minutes, so it was stopped.\nThe transcript is on the clipboard.", 5, wf.TONE.warn)
    return
  end
  -- AI modes can outlive the 75s watchdog; keep the words so it (or Esc) can hand them back.
  if wf.mode ~= "verbatim" then wf.pending = { turn = turn, raw = raw } end
  -- Prompt, Command and Context call the active provider with the user's own key. The
  -- cached status can be stale: a key set from Terminal (install.sh suggests
  -- `senti-key.sh set`) never tells this process. So a cached "no key" is never the last
  -- word: re-read the status once, now at key-up (the key-down path spawns nothing for
  -- keys), and decide on the answer. Only then say so and hand the words back on the
  -- clipboard, rather than typing them as if the mode had worked (and never paste raw
  -- speech over a Command selection).
  if wf.mode ~= "verbatim" and not wf.hasAIKey() then
    wf.refreshKeys(function()
      if wf.staleTurn(turn) then return end
      if wf.hasAIKey() then wf.log("keys: status re-read, a key is there now"); wf.runAIMode(raw, turn); return end
      wf.pending = nil
      wf.setState("idle"); wf.setPrivateClipboard(raw); wf.sweepCache()
      local locked = wf.keys and wf.keys.keychain == "unavailable"
      wf.log("ai mode " .. tostring(wf.mode) .. ": no key for " .. wf.active().provider .. (locked and " (the Keychain is locked or unavailable)" or "") .. ", words left on the clipboard")
      wf.notify(wf.noticeFor(locked and 19 or 10, wf.providerLabel(wf.active().provider), nil, "prompt"), 6, wf.TONE.warn)
    end)
    return
  end
  wf.runAIMode(raw, turn)
end

-- The mode dispatch after the key gate (verbatim included).
function wf.runAIMode(raw, turn)
  if wf.mode == "context" then
    wf.awaitShot(4, function(has)
      if wf.staleTurn(turn) then return end
      if has then wf.runVision(raw, "context", turn)
      else
        wf.pending = nil
        wf.setState("idle"); wf.sweepCache()
        wf.setPrivateClipboard(raw)              -- never drop what was said
        wf.log("context: no screenshot — Screen Recording not granted; " .. #raw .. " chars on the clipboard")
        wf.notify("Context mode needs Screen Recording.\nSystem Settings ▸ Privacy ▸ Screen Recording →\nenable Hammerspoon, then relaunch it.\nWhat you said is on the clipboard.", 6, wf.TONE.warn)
        hs.execute("/usr/bin/open 'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'")
      end
    end)
  elseif wf.mode == "command" then
    wf.runCommand(raw, turn)           -- raw = the spoken instruction
  elseif wf.mode == "prompt" then
    local function textPath()                    -- no screen → text-only prompt path
      wf.aiStarting()
      wf.hud.show("thinking")
      local task
      task = wf.runScript({wf.PROMPTS}, raw, function(exitCode, stdout)
        if wf.aiTask == task then wf.aiTask = nil end
        if wf.staleTurn(turn) then return end
        wf.pending = nil
        wf.setState("idle"); wf.sweepCache()
        if exitCode ~= 0 then
          wf.setPrivateClipboard(raw)
          wf.notify(wf.aiNotice(exitCode, "prompt", false), 6, wf.TONE.warn)
          return
        end
        wf.insert(stdout)
      end)
      wf.aiTask = task
    end
    -- "Use Screenshots in Prompt" off: no capture was taken, so don't wait a second for
    -- a file that will never come.
    if not wf.shotThisTurn then wf.log("prompt: screenshot off, text path"); textPath(); return end
    wf.awaitShot(4, function(has)
      if wf.staleTurn(turn) then return end
      if has then wf.runVision(raw, "prompt", turn)   -- screen context → context-aware prompt
      else textPath() end
    end)
  else
    wf.setState("idle")
    local snip = wf.snippet(raw)
    if snip then wf.log("snippet: " .. #snip .. " chars"); wf.insert(snip, true)   -- counts only, never the text
    else wf.insert(raw) end
    wf.sweepCache()
  end
end

-- Start the recorder FIRST at key-down, before the window reads, the context prefetch, the
-- screenshot and the pill are built: every millisecond spent on those was audio not recorded,
-- and the first word is the one that gets lost. Only when the mic is known good (or there is no
-- helper to ask); otherwise wf.record() starts it once permission is settled.
function wf.earlyStart()
  if wf.state ~= "idle" or wf.recorderStarted or wf.vcTaking() then return end
  if not (wf.micOK or not hs.fs.attributes(wf.AUTH)) then return end
  wf.keyDownAt = hs.timer.secondsSinceEpoch()
  wf.recorderStarted = true
  hs.task.new(wf.BASH, nil, {wf.DICTATE, "start"}):start()
end

function wf.record()
  wf.recStartedAt = hs.timer.secondsSinceEpoch()
  local fw = hs.window.focusedWindow()
  wf.focusAtStart = fw and fw:id() or nil
  wf.focusHeadAtStart = wf.titleHead(fw)
  wf.setState("recording")
  wf.log("record: mode="..tostring(wf.mode))
  if wf.recorderStarted then wf.recorderStarted = nil                 -- earlyStart already did it
  else wf.keyDownAt = wf.recStartedAt; hs.task.new(wf.BASH, nil, {wf.DICTATE, "start"}):start() end
  wf.firstAudioLogged = nil
  wf.clickInHold = nil
  wf.watchHold()
end

-- A key-up the event tap never delivered left the recording running until the 150 s watchdog.
-- While a hold key is down, check 4 times a second that it still is.
local HOLD_FLAG = { [61] = "alt", [54] = "cmd", [63] = "fn" }
function wf.watchHold()
  if wf.holdPoll then wf.holdPoll:stop(); wf.holdPoll = nil end
  local flag = wf.held and HOLD_FLAG[wf.held]
  if not flag then return end
  local misses, seen = 0, false
  wf.holdPoll = hs.timer.doEvery(0.25, function()
    if wf.state ~= "recording" or wf.held == nil then wf.holdPoll:stop(); wf.holdPoll = nil; return end
    local ok, m = pcall(hs.eventtap.checkKeyboardModifiers)
    if not ok or type(m) ~= "table" then return end
    if m[flag] then seen = true; misses = 0; return end
    -- Fail safe: if this Mac never reports the key as down (Fn on some keyboards, or under
    -- secure input), the watch has no evidence and must not end anything.
    if not seen then return end
    misses = misses + 1
    if misses < 2 then return end              -- two readings in a row, so a flicker cannot end a take
    wf.holdPoll:stop(); wf.holdPoll = nil
    wf.log("hold: key " .. tostring(wf.held) .. " is up but no key-up arrived; ending the recording")
    wf.held = nil; wf.endCapture()
  end)
end

-- Prompt for / open the mic permission. `andThenRecord` = record once granted.
function wf.grantMic(andThenRecord)
  if not hs.fs.attributes(wf.AUTH) then   -- hs.task on a missing binary fails silently
    wf.notify("The microphone helper is missing.\nInstall Xcode Command Line Tools, then re-run install.sh", 5, wf.TONE.warn)
    return
  end
  hs.task.new(wf.AUTH, function(_, out)
    out = (out or ""):gsub("%s+","")
    if out == "AUTHORIZED" then
      wf.micOK = true; wf.log("mic AUTHORIZED")
      if andThenRecord then wf.record() end
    elseif out == "DENIED" or out == "RESTRICTED" then
      wf.log("mic "..out)
      wf.notify("Microphone is blocked for Hammerspoon.\nSystem Settings ▸ Privacy & Security ▸\nMicrophone → turn ON Hammerspoon", 5, wf.TONE.warn)
      hs.execute("/usr/bin/open 'x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone'")
    else
      wf.notify("Requesting microphone access…")
    end
  end, {"--request"}):start()
end

function wf.beginCapture(m)
  if wf.state ~= "idle" then wf.log("beginCapture ignored: state="..wf.state); return end
  if wf.vcRefuse() then return end
  if wf.engineRefuse() then return end
  wf.earlyStart()
  wf.mode = m
  -- Which app is the user in? That tells prompt mode which model this prompt is
  -- headed for, so it can tailor to that model. Read it at capture time, before
  -- any focus change, and it costs nothing — no extra API call, no latency.
  local ok, app = pcall(function() return hs.application.frontmostApplication() end)
  wf.targetHint = (ok and app and app:name()) or ""
  -- Session identity: the focused WINDOW, not the app. Three Claude Code terminals are
  -- all "Terminal" but are three different pieces of work. The window title already
  -- contains the project and what that session is doing, so we get working context with
  -- no screenshot, no API call, and nothing leaving the Mac.
  local ok2, win = pcall(function() return hs.window.focusedWindow() end)
  if ok2 and win then
    wf.sessKey   = tostring(win:id() or "")
    wf.sessLabel = tostring(win:title() or "")
  else
    wf.sessKey, wf.sessLabel = "", ""
  end
  -- Prompt mode assembles ~220ms of context (target KB + vault digest + session memory).
  -- Start it NOW, while the user is still speaking, so the live call reads a warm file
  -- instead of paying for three bash spawns at the exact moment they're waiting.
  -- Fire-and-forget: if it doesn't finish in time, the shared functions just build
  -- inline as before. Everything it needs (sessKey/sessLabel/targetHint) is set above.
  if m == "prompt" or m == "command" then wf.runScript({wf.CTXPRE}, "", nil) end
  -- No helper (checked now, not at load: it can vanish or appear after a re-install):
  -- record anyway — a denied mic still shows up as an all-zero clip.
  if wf.micOK or not hs.fs.attributes(wf.AUTH) then wf.record(); return end
  -- First use: check permission without prompting; act on the result.
  -- The probe is async. If a hold key started this and is released before the probe
  -- answers, recording now would start a capture no key can end — so don't.
  local heldAtStart = wf.held
  if wf.recorderStarted then      -- cannot happen today (same test as earlyStart); never leave a recorder behind
    wf.recorderStarted = nil
    hs.task.new(wf.BASH, nil, {wf.DICTATE, "cancel"}):start()
  end
  hs.task.new(wf.AUTH, function(_, out)
    out = (out or ""):gsub("%s+","")
    wf.log("mic probe: "..out)
    if out == "AUTHORIZED" then
      wf.micOK = true
      if heldAtStart ~= nil and wf.held ~= heldAtStart then
        wf.log("mic probe answered after key-up — not recording")
      elseif wf.state == "idle" and not wf.vcTaking() then
        wf.record()
      end
    elseif out == "NOTDETERMINED" then
      -- No recording will start, so let go of the key now; a lost key-up would
      -- otherwise leave wf.held set and swallow the next press as its "release".
      if heldAtStart ~= nil and wf.held == heldAtStart then wf.held = nil end
      wf.notify("Allow the microphone prompt,\nthen hold ⌥ again to dictate", 4)
      wf.grantMic(false)   -- triggers the macOS prompt
    else  -- DENIED / RESTRICTED
      if heldAtStart ~= nil and wf.held == heldAtStart then wf.held = nil end
      wf.grantMic(false)   -- shows the Settings guidance + opens the pane
    end
  end, {"--probe"}):start()
end

function wf.endCapture(clipOnly)
  if wf.state ~= "recording" then wf.log("endCapture ignored: state="..wf.state); return end
  wf.turn = (wf.turn or 0) + 1
  local turn = wf.turn
  wf.lastHold = hs.timer.secondsSinceEpoch() - (wf.recStartedAt or 0)
  wf.setState("working")
  wf.log("endCapture: transcribing")
  -- MUST go through runScript: senti-dictate.sh reads SENTI_SLABEL to build the
  -- whisper vocabulary hint (project name → correct identifier transcription). A bare
  -- hs.task.new carries no Senti env, so the hint silently loses its best term.
  wf.runScript({wf.DICTATE, "stop"}, "", function(_, stdout) wf.handleTranscript(stdout, turn, clipOnly) end)
end

-- Snapshot the screen now (for prompt + context modes), then start capturing.
-- Prompt mode skips the capture entirely when "Use Screenshots in Prompt" is off; Context
-- mode always captures (the screen is what it is for). Decided once per turn, at key-down.
-- Capture the FOCUSED WINDOW, not the whole display. With several windows on screen the
-- model wrote about the biggest one (9 of 9 runs on 15 Nov 2026), not the one with the
-- cursor, so prompts came back on the wrong topic. A window too small to carry context
-- (a palette, a dialog), or no window at all, falls back to the main display.
function wf.shotArgs()
  local ok, id = pcall(function()
    local w = hs.window.focusedWindow()
    if not w then return nil end
    local f = w:frame()
    if not f or f.w < 480 or f.h < 320 then return nil end
    return w:id()
  end)
  if ok and type(id) == "number" and id > 0 then
    return { "-x", "-o", "-l", tostring(math.floor(id)), wf.SHOT }   -- -o: no window shadow
  end
  return { "-x", "-m", wf.SHOT }
end

function wf.snapAndCapture(mode)
  if wf.state ~= "idle" then return end
  if wf.vcRefuse() then return end   -- before the screenshot and the early recorder
  if wf.engineRefuse() then return end
  wf.earlyStart()
  os.remove(wf.SHOT)   -- clear any stale shot so a failed capture can't reuse an old screen
  -- Context always needs the screen. Prompt, and Command (which becomes a prompt when nothing
  -- is selected), follow the "Use Screenshots in Prompt" switch.
  wf.shotThisTurn = (mode == "context") or (wf.prefs and wf.prefs.prompt_screen ~= false)
  if wf.shotThisTurn then
    hs.task.new("/usr/sbin/screencapture", nil, wf.shotArgs()):start()
  end
  wf.beginCapture(mode)
end

-- ── Spoken language ────────────────────────────────────────────────────
-- Sent with every transcription request, so a change needs no model reload unless the Fast
-- (English only) model was in use. Any other Whisper code works through WF_LANG in
-- config.local.sh, which also overrides this menu.
wf.LANGS = { { "en", "English" }, { "auto", "Detect automatically" }, { "es", "Spanish" }, { "fr", "French" },
             { "de", "German" }, { "pt", "Portuguese" }, { "it", "Italian" }, { "nl", "Dutch" }, { "pl", "Polish" },
             { "tr", "Turkish" }, { "ru", "Russian" }, { "ar", "Arabic" }, { "hi", "Hindi" }, { "ja", "Japanese" },
             { "ko", "Korean" }, { "zh", "Chinese" } }
function wf.langName(code)
  for _, l in ipairs(wf.LANGS) do if l[1] == code then return l[2] end end
  return tostring(code)
end
function wf.setLang(code)
  if wf.engineBusy() then return end           -- a language change can reload the server (Fast is English only)
  wf.engineSwitch({ wf.MODELSH, "lang", code }, function(rc, out)
    local now = (out or ""):gsub("%s+", "")
    if rc ~= 0 or now == "" then wf.notify("Could not change the language.", 4, wf.TONE.warn); return end
    wf.log("language: " .. now)
    if now ~= code then
      wf.notify("Language stays " .. wf.langName(now) .. ":\nWF_LANG is set in config.local.sh.", 6, wf.TONE.warn)
    elseif code == "auto" then
      wf.notify("Senti now detects the language.\nThis adds 0.3 to 0.8 s to each dictation.", 5, wf.TONE.ok)
    else
      wf.notify("Dictation language: " .. wf.langName(code), 3, wf.TONE.ok)
    end
  end)
end
function wf.langMenu(cur)
  local m, listed = {}, false
  for _, l in ipairs(wf.LANGS) do
    if l[1] == cur then listed = true end
    m[#m + 1] = { title = (l[1] == "auto") and "Detect Automatically" or l[2], checked = (l[1] == cur),
                  tooltip = (l[1] == "auto") and "0.3 to 0.8 s slower: whisper detects the language on every dictation." or nil,
                  fn = function() wf.setLang(l[1]) end }
    if l[1] == "auto" then m[#m + 1] = { title = "-" } end
  end
  if not listed then table.insert(m, 1, { title = cur .. " (Set in config.local.sh)", checked = true, disabled = true }) end
  m[#m + 1] = { title = "-" }
  m[#m + 1] = { title = "Other Languages: WF_LANG in config.local.sh", disabled = true }
  return m
end

-- ── Menu bar ───────────────────────────────────────────────────────────
-- One quiet status line, the one thing people reach for (the last result), three groups of
-- settings, and the rest behind Troubleshooting. A line appears only when it changes what you
-- do: a stopped engine or dead hotkeys become actions, a rival dictation tool or secure input
-- become warnings, and nothing says "all clear" twice. Titles use title case and native
-- checkmarks; the technical detail lives in tooltips.
local function restartEngine()
  if wf.engineBusy() then return end
  hs.execute("/bin/launchctl kickstart -k gui/$(id -u)/io.senti.server")
  wf.notify("Whisper engine restarting…")
  -- Hold dictation off until the new server answers (asked once a second, about 30 s at most).
  wf.engineRestartBegin()
  -- Pressed again while the first restart is still polling: only the newest poll chain may end
  -- the refusal (the older one used to end it after its own few remaining polls).
  wf.engineRestartGen = (wf.engineRestartGen or 0) + 1
  local gen = wf.engineRestartGen
  local function poll(left)
    if not wf.engineRestarting or gen ~= wf.engineRestartGen then return end
    local t = hs.task.new(wf.BASH, function(_, out)
      if gen ~= wf.engineRestartGen then return end   -- a poll already running when Restart was pressed again
      if (out or ""):gsub("%s+", "") == "up" or left <= 0 then wf.engineRestartEnd(); return end
      wf.engineWaitTimer = hs.timer.doAfter(1, function() wf.engineWaitTimer = nil; poll(left - 1) end)   -- on wf.*: never collected
    end, { wf.DICTATE, "server" })
    if t then t:start() else wf.engineRestartEnd() end
  end
  wf.engineWaitTimer = hs.timer.doAfter(1.5, function() wf.engineWaitTimer = nil; poll(28) end)
end
local function rearmHotkeys() wf.armTap(); wf.notify("Hotkeys re-armed", 2, wf.TONE.ok) end

-- The AI submenu: what Senti writes with, the picker, and what the last request sent. Built from
-- the cached status and registry, so opening the menu spawns nothing for keys.
local function aiMenu()
  local reg = wf.registry or wf.loadRegistry()
  local a = wf.active()
  local label = wf.providerLabel(a.provider)
  local items = {
    { title = (a.text_model or "No model set") .. " on " .. label .. (a.pinned and " (Pinned)" or ""), disabled = true,
      tooltip = a.pinned and ((a.source == "env") and "Pinned in the environment." or "Pinned in config.local.sh.") or nil },
  }
  local wfor = wf.writtenFor()
  if wfor then items[#items + 1] = { title = "Written for " .. wfor, disabled = true } end
  items[#items + 1] = { title = "-" }
  items[#items + 1] = { title = "Provider and Key…", fn = function() wf.openPanel() end }
  local provs = {}
  for _, p in ipairs(wf.PROVIDERS) do
    local info = reg.providers[p]
    local k = wf.keys and wf.keys.keys[p]
    local have = k and k.present
    provs[#provs + 1] = {
      title = info.label .. (info.available and "" or " (New)") .. "  "
              .. (have and ("(Key …" .. (k.last4 or "") .. ")") or (wf.keys and "(Needs a Key)" or "(Key Status Unknown)")),
      checked = (a.provider == p), disabled = a.pinned,
      fn = function() if have then wf.useModel(p, nil) else wf.openPanel(p) end end }
  end
  items[#items + 1] = { title = "Provider", menu = provs }
  local models = {}
  if a.pinned then
    models[1] = { title = (a.source == "env") and "Pinned in the Environment" or "Pinned in config.local.sh", disabled = true }
    models[2] = { title = "-" }
  end
  for _, m in ipairs(wf.modelsFor(reg, a.provider)) do
    models[#models + 1] = { title = m.id .. "    " .. wf.priceLine(m),
      checked = (a.text_model == m.id), disabled = a.pinned,
      tooltip = m.role .. ". " .. (wf.costEstimate(m) or ""),
      fn = function() wf.useModel(a.provider, m.id) end }
  end
  if #wf.modelsFor(reg, a.provider) == 0 then models[#models + 1] = { title = "No Model List Installed", disabled = true } end
  items[#items + 1] = { title = "Model", menu = models }
  local have = wf.keys and wf.keys.keys[a.provider] and wf.keys.keys[a.provider].present
  items[#items + 1] = { title = "Test Key", disabled = not have, fn = function() wf.testKey(a.provider, true) end }
  items[#items + 1] = { title = "-" }
  items[#items + 1] = { title = "Use Screenshots in Prompt", checked = (wf.prefs.prompt_screen ~= false),
    tooltip = "On: right Command also sends a downscaled screenshot so the prompt fits what is on screen. Off: text only.",
    fn = function()
      wf.prefs.prompt_screen = not (wf.prefs.prompt_screen ~= false); wf.savePrefs()
      wf.log("prefs: prompt_screen=" .. (wf.prefs.prompt_screen and "1" or "0"))
      wf.notify(wf.prefs.prompt_screen and "Prompt mode will read a screenshot again."
                or "Prompt mode will not take a screenshot. Context mode still does.", nil, wf.TONE.ok)
    end }
  items[#items + 1] = { title = "Show Last AI Request…", fn = function() wf.openLastRequest() end }
  items[#items + 1] = { title = "-" }
  items[#items + 1] = { title = "Enter Key in a Plain Dialog…", fn = function() wf.promptKeyDialog() end }
  return items
end

-- Dictation: the speech model, the language, and the two dictation settings.
local function dictationMenu(curModel, curLang, hasParakeet)
  local en = (curLang == "en")
  local items = {
    { title = "Accurate", checked = (curModel == "accurate"), tooltip = "Whisper large-v3-turbo. The default.", fn = function()
        if wf.engineBusy() then return end
        wf.notify("Switching to Accurate model…")
        wf.engineSwitch({wf.MODELSH, "accurate"}, function() wf.notify("Accurate mode on", 2) end)
      end },
    { title = en and "Fast (English Only)" or ("Fast (English Only, Not Used for " .. wf.langName(curLang) .. ")"),
      checked = (curModel == "fast"),
      tooltip = en and "Whisper base.en: quicker, English only." or ("Whisper base.en is English only, so " .. wf.langName(curLang) .. " uses Accurate."),
      fn = function()
        if wf.engineBusy() then return end
        wf.notify("Switching to Fast model…")
        wf.engineSwitch({wf.MODELSH, "fast"}, function() wf.notify("Fast mode on", 2) end)
      end },
    (function()
      if not hasParakeet then return { title = "Parakeet (Not Installed)", disabled = true, tooltip = "An optional download: see the README." } end
      return { title = "Parakeet", checked = (curModel == "parakeet"), tooltip = "About 0.4 s, 25 languages, no vocabulary hint. Whisper stays loaded as the fallback.", fn = function()
        if wf.engineBusy() then return end
        wf.notify("Switching to Parakeet…")
        wf.engineSwitch({wf.MODELSH, "parakeet"}, function(rc) wf.notify(rc == 0 and "Parakeet on. Whisper stays loaded as the fallback." or "Parakeet is not available.", 4) end)
      end }
    end)(),
    { title = "-" },
    { title = "Language: " .. ((curLang == "auto") and "Detect Automatically" or wf.langName(curLang)), menu = wf.langMenu(curLang) },
    { title = "-" },
    { title = "Mute Sound While Recording", checked = (wf.prefs and wf.prefs.mute_recording) and true or false,
      fn = function()
        wf.prefs.mute_recording = not wf.prefs.mute_recording; wf.savePrefs()
        if not wf.prefs.mute_recording then wf.unmute() end
        wf.log("prefs: mute_recording=" .. (wf.prefs.mute_recording and "1" or "0"))
        wf.notify(wf.prefs.mute_recording and "Sound is muted while you record,\nand restored when you stop." or "Senti will not mute sound while recording.", 4, wf.TONE.ok)
      end },
    { title = "Edit Snippets…", fn = function() hs.execute("/usr/bin/open -t " .. wf.shq(wf.SNIPPETS)) end },
  }
  return items
end

-- Keyboard Shortcuts: a reference card, one sentence per gesture.
local function shortcutsMenu()
  local fnCmd = wf.prefs and wf.prefs.fn_command
  return {
    { title = fnCmd and "Hold Right ⌥ to Dictate" or "Hold Right ⌥ or Fn to Dictate", disabled = true },
    { title = "Hold Right ⌘ to Write a Prompt", disabled = true },
    fnCmd and { title = "Hold Fn to Edit Selected Text", disabled = true, tooltip = "With nothing selected, Fn writes a prompt, like right ⌘." }
          or  { title = "Press ⌃⌥C to Edit Selected Text", disabled = true, tooltip = "Select text, press ⌃⌥C, say the change, press ⌃⌥C again. With nothing selected it writes a prompt, like right ⌘." },
    { title = "-" },
    { title = "Press ⌃⌥D, ⌃⌥P or ⌃⌥C to Go Hands-Free", disabled = true, tooltip = "The same three modes without holding a key. Press again to stop." },
    { title = "Press ⌃⌥V to Reply Using the Screen", disabled = true },
    { title = "Press ⌃⌥L to Paste the Last Result", disabled = true },
    { title = "Press Esc to Cancel", disabled = true },
  }
end

-- Test Microphone: request authorization (prompts on first use), then record 1.2 s to check the signal.
function wf.testMic()
  hs.task.new(wf.AUTH, function(_, aout)
    aout = (aout or ""):gsub("%s+","")
    if aout ~= "AUTHORIZED" then
      wf.grantMic(false); return
    end
    wf.micOK = true
    wf.notify("Recording 1.2s… say something", 2)
    hs.task.new(wf.BASH, function(_, out)
      local amp = tonumber((out or ""):match("[%d%.]+")) or 0
      if (out or ""):find("NO_MIC") or amp < 0.005 then
        wf.notify(string.format("Very low signal (peak %.4f).\nCheck your input device / mic isn't muted.", amp), 5, wf.TONE.warn)
      else
        wf.notify(string.format("Microphone works (peak %.2f). You're set!", amp), 3, wf.TONE.ok)
      end
    end, {wf.DICTATE, "mictest"}):start()
  end, {"--request"}):start()
end

-- Troubleshooting: permissions, the engine, the hotkeys, the log.
local function troubleshootingMenu()
  return {
    { title = "Test Microphone…", fn = function() wf.testMic() end },
    { title = "Allow Screen Recording…", tooltip = "Context mode, and screenshots in Prompt mode.", fn = function()
        hs.execute("/usr/sbin/screencapture -x -m " .. wf.shq(wf.SHOT) .. " 2>/dev/null")  -- nudges the prompt
        wf.notify("System Settings ▸ Privacy ▸ Screen Recording →\nenable Hammerspoon, then relaunch it", 5, wf.TONE.warn)
        hs.execute("/usr/bin/open 'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'")
      end },
    { title = "Turn On Hotkeys Again", fn = rearmHotkeys },
    { title = "Restart Speech Engine", fn = restartEngine },
    { title = "-" },
    { title = "Write Diagnostics to Log", fn = function()
        wf.diagToLog(); wf.notify("Diagnostics written to senti.log", 3, wf.TONE.ok)
      end },
    { title = "Open Log", fn = function() hs.execute("/usr/bin/open " .. wf.shq(wf.LOG)) end },
  }
end

if wf.bar then pcall(function() wf.bar:delete() end) end   -- this file run twice in one Lua state: never 2 icons
wf.bar = hs.menubar.new()
local function menu()
  -- Re-read the key status in the background each time the menu opens, so a key set or
  -- cleared from Terminal shows up by the next open (this one is built from the cache).
  wf.refreshKeys()
  -- One process for the engine state, model, language and Parakeet (it was 4 on every open).
  local st = hs.execute(wf.BASH .. " " .. wf.shq(wf.MODELSH) .. " menu") or ""
  local sUp, curModel, curLang, sPk = st:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
  local serverUp = (sUp == "up")
  local tapOn = wf.flagWatcher and wf.flagWatcher:isEnabled()
  curModel = curModel or ""
  if not curLang or curLang == "" then curLang = "en" end
  local hasParakeet = (sPk == "yes")
  local items = {}
  local function add(t) items[#items + 1] = t end
  if not serverUp then
    add({ title = "Speech Engine Stopped", disabled = true })
    add({ title = "Restart Speech Engine", fn = restartEngine })
  end
  if not tapOn then
    add({ title = "Hotkeys Are Off", disabled = true })
    add({ title = "Turn On Hotkeys", fn = rearmHotkeys })
  end
  -- Ready only with the microphone checked: permission not granted yet, or a recording that came back
  -- silent (a muted or missing input), both leave micOK unset. Test Microphone covers both.
  if wf.micOK ~= true then
    add({ title = "Microphone Needs a Check", disabled = true })
    add({ title = "Test Microphone…", fn = function() wf.testMic() end })
  end
  if serverUp and tapOn and wf.micOK == true then add({ title = "Senti: Ready", disabled = true }) end
  local rival = wf.keyClash()
  if rival then
    add({ title = rival .. " Uses the Same Keys", fn = function()
      wf.notify(rival .. " and Senti both listen to Fn and right ⌘.\nOne press drives both. Quit one, or change its shortcuts.", 7, wf.TONE.warn)
    end })
  end
  if wf.secureInput() then
    add({ title = "Secure Input Is On", tooltip = "Esc cannot cancel a recording while it is on.", fn = function()
      local who = wf.secureInputApp()
      wf.notify((who and (who .. " has") or "An app has") .. " secure keyboard entry on (a password field, or\nTerminal's Secure Keyboard Entry). Holding a key still dictates, but Esc cannot cancel.", 7)
    end })
  end
  add({ title = "-" })
  local n = wf.lastLength()
  add({ title = "Paste Last Result", disabled = (n == 0), tooltip = (n > 0) and (n .. " characters, kept for 5 minutes. ⌃⌥L") or "Nothing kept.",
        fn = function() wf.pasteLast() end })
  add({ title = "-" })
  add({ title = "Dictation", menu = dictationMenu(curModel, curLang, hasParakeet) })
  add({ title = "AI", menu = aiMenu() })
  add({ title = "Keyboard Shortcuts", menu = shortcutsMenu() })
  add({ title = "-" })
  add({ title = "Voice Check…", disabled = not hs.fs.attributes(wf.VCSH), fn = function() wf.openVoiceCheck(false) end })
  add({ title = "Troubleshooting", menu = troubleshootingMenu() })
  add({ title = "-" })
  add({ title = "Quit Senti", fn = function() hs.application.get("Hammerspoon"):kill() end })
  return items
end
if wf.bar then wf.bar:setMenu(menu) end

-- ── Hold-to-talk event tap (kept on wf.* so GC can't kill it) ───────────
-- Device-dependent modifier bits (IOKit IOLLEvent.h): NX_DEVICERALTKEYMASK, NX_DEVICERCMDKEYMASK.
wf.SIDE_BIT = { [61] = 0x40, [54] = 0x10 }   -- right ⌥, right ⌘
function wf.sideKeyStillDown(e, code)
  local bit = wf.SIDE_BIT[code]
  if not bit then return false end
  local ok, down = pcall(function()
    return (math.tointeger(e:getRawEventData().CGEventData.flags) & bit) ~= 0
  end)
  return ok and down == true
end

-- Switching the speech model or restarting the engine reloads the server. During a recording or a
-- working turn that fails the transcription in flight and the words are lost, so refuse until idle.
-- The voice check uses the engine between takes too (hearing, testing names, suggesting): a
-- restart or a model or language change then turns its results into wrong verdicts.
function wf.engineBusy()
  local vcBusy = wf.vcTaking() or wf.vcCur ~= nil or #(wf.vcQ or {}) > 0
  if wf.state == "idle" and not vcBusy then return false end
  if wf.state == "idle" then
    wf.notify("The voice check is using the speech engine.\nChange it when the check finishes.", 3)
  else
    wf.notify("Senti is busy.\nChange the engine when this one finishes.", 3)
  end
  return true
end

-- A hold key pressed while the last turn is still working used to do nothing at all: no recording,
-- no word of why, and its modifier then made the finished result wait and miss its paste.
-- Only a key that stays down ALONE for 0.4 s counts: right Option+e for an accent, Fn+Delete or a
-- right Command shortcut typed in another app while Senti works is not an attempt to dictate.
function wf.busyCancel()
  if wf.busyTimer then wf.busyTimer:stop(); wf.busyTimer = nil end
end
function wf.busyPress()
  if wf.busyTimer then return end
  wf.busyTimer = hs.timer.doAfter(0.4, function()
    wf.busyTimer = nil
    if wf.state ~= "working" then return end
    local now = hs.timer.secondsSinceEpoch()
    if wf.busyAt and now - wf.busyAt < 2 then return end
    wf.busyAt = now
    wf.log("tap: hold key pressed while working; ignored")
    wf.notify("Senti is still writing the last one.\nLet go, and speak again when it lands.", 3)
  end)
end

function wf.armTap()
  if wf.flagWatcher then wf.flagWatcher:stop() end
  wf.flagWatcher = hs.eventtap.new({hs.eventtap.event.types.flagsChanged}, function(e)
    local ok, err = pcall(function()
      local code, flags = e:getKeyCode(), e:getFlags()
      -- Release of the held key. flags.alt / flags.cmd are the left+right UNION, so with
      -- the other-side key down a release looked like "still down" and the capture never
      -- ended. Read the right-side device bit instead; Fn has none, so for it (or if the
      -- raw flags are unavailable) the next event for the held key is its release.
      if wf.held ~= nil and code == wf.held then
        if wf.sideKeyStillDown(e, code) then return end
        wf.held = nil; wf.log("tap: key " .. code .. " up"); wf.endCapture()
      elseif code == wf.HOLD_VERBATIM then
        if flags.alt == true and wf.held == nil and wf.state == "idle" then
          wf.held = code; wf.heldAt = hs.timer.secondsSinceEpoch(); wf.log("tap: right⌥ down"); wf.beginCapture("verbatim")
        elseif flags.alt == true and wf.held == nil and wf.state == "working" then wf.busyPress()
        elseif flags.alt ~= true then wf.busyCancel()
        end
      elseif code == wf.HOLD_PROMPT then
        if flags.cmd == true and wf.held == nil and wf.state == "idle" then
          wf.held = code; wf.heldAt = hs.timer.secondsSinceEpoch(); wf.log("tap: right⌘ down"); wf.snapAndCapture("prompt")
        elseif flags.cmd == true and wf.held == nil and wf.state == "working" then wf.busyPress()
        elseif flags.cmd ~= true then wf.busyCancel()
        end
      elseif code == wf.HOLD_FN then
        if flags.fn == true and wf.held == nil and wf.state == "idle" then
          -- Fn dictates, fully local, like right ⌥ (since 9 Dec 2026: as Command, Fn with nothing selected
          -- sent speech and a screenshot to the AI provider). ui.pref fn_command=1 restores Command.
          wf.held = code; wf.heldAt = hs.timer.secondsSinceEpoch(); wf.log("tap: Fn down")
          if wf.prefs and wf.prefs.fn_command then wf.snapAndCapture("command") else wf.beginCapture("verbatim") end
        elseif flags.fn == true and wf.held == nil and wf.state == "working" then wf.busyPress()
        elseif flags.fn ~= true then wf.busyCancel()
        end
      end
    end)
    if not ok then wf.log("tap ERROR: " .. tostring(err)) end
    return false   -- never swallow the key
  end)
  wf.flagWatcher:start()
  wf.log("armTap: eventtap started, enabled=" .. tostring(wf.flagWatcher:isEnabled()))
end
wf.armTap()

-- Watchdog: macOS disables an event tap if a callback ever stalls; re-arm it.
if wf.watchdog then wf.watchdog:stop() end
wf.watchdog = hs.timer.doEvery(5, function()
  if wf.flagWatcher and not wf.flagWatcher:isEnabled() then
    wf.log("watchdog: tap was disabled — re-arming")
    wf.flagWatcher:start()
  end
  -- The Esc tap follows the state: on while recording or working, off otherwise.
  if wf.escTap then
    local busy = (wf.state == "recording" or wf.state == "working")
    if busy and not wf.escTap:isEnabled() then wf.escTap:start()
    elseif not busy and wf.escTap:isEnabled() then wf.escTap:stop() end
  end
end)

-- ── Hands-free toggles (Carbon hotkeys; retained by Hammerspoon) ────────
if wf.hkV then wf.hkV:delete() end
if wf.hkP then wf.hkP:delete() end
wf.hkV = hs.hotkey.bind(TOGGLE_VERBATIM[1], TOGGLE_VERBATIM[2], function()
  wf.log("toggle ⌃⌥D")
  if wf.state == "recording" then wf.endCapture() else wf.beginCapture("verbatim") end
end)
wf.hkP = hs.hotkey.bind(TOGGLE_PROMPT[1], TOGGLE_PROMPT[2], function()
  wf.log("toggle ⌃⌥P")
  if wf.state == "recording" then wf.endCapture() else wf.snapAndCapture("prompt") end
end)
if wf.hkC then wf.hkC:delete() end
wf.hkC = hs.hotkey.bind(TOGGLE_COMMAND[1], TOGGLE_COMMAND[2], function()
  wf.log("toggle ⌃⌥C")
  if wf.state == "recording" then wf.endCapture() else wf.snapAndCapture("command") end
end)
if wf.hkL then wf.hkL:delete() end
-- On release, so Control and Option are on their way up before Cmd+V is sent.
wf.hkL = hs.hotkey.bind(PASTE_LAST[1], PASTE_LAST[2], nil, function() wf.log("paste last ⌃⌥L"); wf.pasteLast() end)
if wf.lockWatcher then wf.lockWatcher:stop() end
pcall(function()
  wf.lockWatcher = hs.caffeinate.watcher.new(function(ev)
    if ev == hs.caffeinate.watcher.screensDidLock then wf.forgetLast() end
  end)
  wf.lockWatcher:start()
end)
if wf.hkVi then wf.hkVi:delete() end
wf.hkVi = hs.hotkey.bind(TOGGLE_CONTEXT[1], TOGGLE_CONTEXT[2], function()
  wf.log("toggle ⌃⌥V (context)")
  if wf.state == "recording" then wf.endCapture() else wf.snapAndCapture("context") end
end)

-- ── Diagnostics ─────────────────────────────────────────────────────────
-- Returns the state string. Callable via `hs -c 'return wf.diag()'` only when the
-- ipc opt-in above is enabled; otherwise reach it through wf.diagToLog() (menu item
-- + startup), which needs no open port.
-- Secure input (a password field, or Terminal's "Secure Keyboard Entry") hides ordinary key
-- presses from every other app. Hold-to-talk still works, because modifier keys are still
-- reported, but Esc cannot cancel and a shortcut cannot be told from dictation while it is on.
function wf.secureInput()
  local ok, on = pcall(hs.eventtap.isSecureInputEnabled)
  return ok and on == true
end

-- Which app holds secure input: the window server publishes its pid in the IO registry.
-- Asked only when the user clicks the menu line (one ioreg run), never on a hot path.
function wf.secureInputApp()
  local ok, name = pcall(function()
    local out = hs.execute("/usr/sbin/ioreg -l -w 0 -d 4 | /usr/bin/grep -o 'kCGSSessionSecureInputPID\"=[0-9]*' | /usr/bin/head -1")
    local pid = tonumber((out or ""):match("=(%d+)"))
    local app = pid and hs.application.applicationForPID(pid)
    return app and app:name() or nil
  end)
  return ok and name or nil
end

function wf.diag()
  return string.format(
    "state=%s | tap=%s | accessibility=%s | hotkeys=%d | server=%s | ipc=%s | secure-input=%s",
    wf.state,
    wf.flagWatcher and tostring(wf.flagWatcher:isEnabled()) or "nil",
    tostring(hs.accessibilityState()),
    #hs.hotkey.getHotkeys(),
    hs.execute(wf.BASH .. " " .. wf.shq(wf.DICTATE) .. " server"):gsub("%s+",""),
    io.open(wf.HOME .. "/.cache/senti/allow-ipc") and "ON(dev)" or "off",
    tostring(wf.secureInput()))
end
function wf.diagToLog() wf.log("diag: " .. wf.diag()) end

-- ── Panel page (inline so install.sh needs no change; rendered by hs.webview) ──
-- Text is set with textContent only, never innerHTML with data, and the CSP blocks every
-- network request. Copy follows the workspace rules: plain sentences, no dashes.
wf.PANEL_HTML = [==[
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
<title>Senti AI provider and key</title>
<style>
:root {
  color-scheme: dark;
  --bg: #0B0B0E;
  --rail: #111116;
  --raise: #18181F;
  --raise-2: #20202A;
  --line: rgba(255,255,255,0.08);
  --line-2: rgba(255,255,255,0.16);
  --text: #FFFFFF;
  --blue: #4C9BFF;
  --blue-strong: #1668FF;
  --blue-deep: #0A2FA8;
  --warn: #FA9E3D;
  --ease: cubic-bezier(0.23, 1, 0.32, 1);
  --mono: ui-monospace, "SF Mono", Menlo, monospace;
}
* { box-sizing: border-box; margin: 0; }
html, body { height: 100%; }
body {
  background: var(--bg); color: var(--text);
  font: 13px/1.45 -apple-system, system-ui, sans-serif;
  -webkit-font-smoothing: antialiased; overflow: hidden;
  display: grid; grid-template-rows: auto 1fr auto;
  user-select: none; -webkit-user-select: none; cursor: default;
}
::selection { background: rgba(76,155,255,0.45); color: #fff; }
button { font: inherit; color: inherit; background: none; border: 0; padding: 0; cursor: default; }
:focus { outline: none; }
:focus-visible { outline: 2px solid var(--blue); outline-offset: 2px; border-radius: 6px; }

/* Header sits under the traffic lights (fullSizeContentView). */
.head { padding: 38px 28px 16px; border-bottom: 1px solid var(--line); }
h1 { font-size: 20px; font-weight: 600; letter-spacing: -0.015em; line-height: 1.15; text-wrap: balance; }
.lede { margin-top: 6px; text-wrap: pretty; }
.lede b { font-weight: 600; }
.alert { margin-top: 10px; padding: 8px 12px; border-radius: 8px; background: rgba(250,158,61,0.12); box-shadow: inset 0 0 0 1px rgba(250,158,61,0.45); }

.split { display: grid; grid-template-columns: 216px 1fr; min-height: 0; }

/* Provider rail: a list, not cards. */
.railwrap { background: var(--rail); border-right: 1px solid var(--line); display: flex; flex-direction: column; justify-content: space-between; min-height: 0; }
.rail { padding: 14px 10px; display: flex; flex-direction: column; gap: 2px; }
.railnote { padding: 0 20px 18px; text-wrap: pretty; }
.nw { white-space: nowrap; font-family: var(--mono); font-size: 13px; }
.prov { display: grid; grid-template-columns: 32px 1fr; gap: 10px; align-items: center; text-align: left;
  padding: 10px; border-radius: 10px; min-height: 52px; transition: background-color 150ms ease; }
.prov:hover { background: var(--raise); }
.prov[aria-current="true"] { background: var(--raise-2); }
.prov:active .mark { transform: scale(0.96); }
.mark { width: 32px; height: 32px; border-radius: 9px; display: grid; place-items: center;
  background: var(--raise-2); box-shadow: inset 0 0 0 1px var(--line-2);
  font-weight: 600; font-size: 13px; letter-spacing: -0.02em; transition: transform 120ms var(--ease); }
.prov[aria-current="true"] .mark { background: #2A2A36; }
.prov .mark.inuse { background: var(--blue-strong); box-shadow: none; }
.pname { display: flex; align-items: center; gap: 6px; font-weight: 600; font-size: 13px; }
.pstate { display: flex; align-items: center; gap: 6px; margin-top: 1px; font-variant-numeric: tabular-nums; }
.badge { font-size: 13px; font-weight: 500; line-height: 18px; padding: 0 6px; border-radius: 5px;
  box-shadow: inset 0 0 0 1px var(--line-2); }
.badge.blue { color: var(--blue); box-shadow: inset 0 0 0 1px rgba(76,155,255,0.45); }

/* Status glyphs: shape and label always, colour never alone. */
.glyph { width: 14px; height: 14px; flex: none; }
.glyph .ok { fill: var(--blue); }
.glyph .bad { fill: var(--warn); }
.glyph .ring { fill: none; stroke: var(--blue); stroke-width: 1.6; }
.glyph .ringw { fill: none; stroke: var(--warn); stroke-width: 1.6; }
.glyph .tick { fill: none; stroke: #0B0B0E; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
.glyph .bar { fill: #0B0B0E; }
.glyph .q { fill: var(--blue); }
.glyph .none { fill: none; stroke: #fff; stroke-width: 1.4; stroke-dasharray: 2 2.2; }

.detail { overflow-y: auto; padding: 22px 28px 24px; display: flex; flex-direction: column; gap: 26px; }
.detail::-webkit-scrollbar { width: 8px; }
.detail::-webkit-scrollbar-thumb { background: rgba(255,255,255,0.14); border-radius: 4px; }

.ktitle { display: flex; align-items: baseline; justify-content: space-between; gap: 12px; }
h2 { font-size: 15px; font-weight: 600; letter-spacing: -0.01em; }
.newnote { margin-top: 4px; }

.field { margin-top: 12px; display: flex; gap: 8px; }
.input { flex: 1; min-width: 0; height: 36px; padding: 0 12px; border-radius: 8px;
  background: var(--raise); color: #fff; border: 1px solid var(--line-2);
  font: 500 13px/1 var(--mono); letter-spacing: 0.02em;
  user-select: text; -webkit-user-select: text; cursor: text;
  transition: border-color 150ms ease, background-color 150ms ease; }
.input::placeholder { color: rgba(255,255,255,0.62); font-family: -apple-system, system-ui, sans-serif; letter-spacing: 0; font-weight: 400; }
.input:hover { border-color: rgba(255,255,255,0.24); }
.input:focus { border-color: var(--blue); background: #1B1B23; outline: none; }
.input[aria-invalid="true"] { border-color: var(--warn); }
.input:disabled { opacity: 0.6; }

.btn { height: 36px; padding: 0 14px; border-radius: 8px; font-weight: 600; white-space: nowrap;
  background: var(--raise-2); box-shadow: inset 0 0 0 1px var(--line-2);
  display: inline-flex; align-items: center; gap: 8px;
  transition: transform 120ms var(--ease), background-color 150ms ease; }
.btn:hover:not(:disabled) { background: #2A2A36; }
.btn:active:not(:disabled) { transform: scale(0.97); }
.btn.primary { background: var(--blue-strong); box-shadow: none; }
.btn.primary:hover:not(:disabled) { background: #2C77FF; }
.btn:disabled { opacity: 0.55; }
.btn.danger { background: rgba(250,158,61,0.14); box-shadow: inset 0 0 0 1px rgba(250,158,61,0.5); }

/* The pill's bars, small: the one shape Senti uses for "working". */
.bars { display: inline-flex; gap: 2px; align-items: center; height: 12px; }
.bars i { width: 2px; height: 12px; border-radius: 1px; background: #fff; transform-origin: center;
  animation: bar 900ms ease-in-out infinite; }
.bars i:nth-child(2) { animation-delay: -750ms; } .bars i:nth-child(3) { animation-delay: -600ms; }
.bars i:nth-child(4) { animation-delay: -450ms; } .bars i:nth-child(5) { animation-delay: -300ms; }
@keyframes bar { 0%, 100% { transform: scaleY(0.3); } 50% { transform: scaleY(1); } }

.status { margin-top: 10px; display: grid; grid-template-columns: 14px 1fr; align-items: start; gap: 8px; min-height: 20px; font-variant-numeric: tabular-nums; }
.status > .glyph, .status > .bars { margin-top: 3px; }
.smsg { text-wrap: pretty; }
.status .stext { font-weight: 600; }
.status[data-state="rejected"] .stext, .status[data-state="invalid"] .stext { color: var(--warn); }
.status[data-state="connected"] .stext { color: var(--blue); }
.status .sdetail { margin-left: 6px; }
.status .swap { transition: opacity 160ms ease; }

.store { margin-top: 14px; padding: 11px 14px; border-radius: 10px; background: var(--raise);
  display: grid; grid-template-columns: 16px 1fr; gap: 10px; max-width: 51ch; text-wrap: pretty; }
.store svg { margin-top: 2px; }
.store .lock { fill: none; stroke: var(--blue); stroke-width: 1.5; stroke-linecap: round; stroke-linejoin: round; }

.links { margin-top: 12px; display: flex; gap: 18px; align-items: center; min-height: 24px; }
.link { font-weight: 600; color: var(--blue); display: inline-flex; gap: 4px; align-items: center; min-height: 24px; border-radius: 4px; }
.link:hover { text-decoration: underline; text-underline-offset: 3px; }
.link.warnlink { color: var(--warn); }
.link svg { stroke: currentColor; fill: none; stroke-width: 1.6; stroke-linecap: round; stroke-linejoin: round; }
.confirm { display: inline-flex; gap: 8px; align-items: center; }
.confirm .btn { height: 28px; padding: 0 10px; }

.mhead { display: flex; align-items: baseline; justify-content: space-between; gap: 12px; }
.mnote { margin-top: 6px; max-width: 62ch; text-wrap: pretty; }
.models { margin-top: 10px; display: flex; flex-direction: column; border-top: 1px solid var(--line);
  /* OpenRouter lists 13 models: the list scrolls in place so the key and Test controls stay put. */
  max-height: 336px; overflow-y: auto; overscroll-behavior: contain; scrollbar-width: thin;
  -webkit-mask-image: linear-gradient(to bottom, #000 calc(100% - 24px), transparent); }
.models:not(:has(.model:nth-child(7))) { -webkit-mask-image: none; }
.models:focus-visible { outline: 2px solid var(--blue-strong); outline-offset: 2px; }
.model { display: grid; grid-template-columns: 18px minmax(0, 1fr) auto; gap: 12px; text-align: left; align-items: start;
  padding: 11px 10px; border-bottom: 1px solid var(--line); transition: background-color 150ms ease; }
.model:hover:not(:disabled) { background: var(--raise); }
.model[aria-checked="true"] { background: var(--raise-2); }
.model:disabled { opacity: 0.55; }
.radio { width: 16px; height: 16px; margin-top: 1px; border-radius: 50%; box-shadow: inset 0 0 0 1.5px rgba(255,255,255,0.4);
  display: grid; place-items: center; transition: box-shadow 150ms ease; }
.model[aria-checked="true"] .radio { box-shadow: inset 0 0 0 5px var(--blue-strong); }
.mline { display: flex; gap: 10px; align-items: baseline; flex-wrap: wrap; }
.mid { font: 600 13px/1.4 var(--mono); letter-spacing: -0.01em; overflow-wrap: anywhere; min-width: 0; }
.mline { min-width: 0; }
.mrole { font-weight: 400; }
.mmain { min-width: 0; }
.mrole2 { display: block; margin-top: 1px; }
.mnum { text-align: right; font-variant-numeric: tabular-nums; white-space: nowrap; }
.mnum span { display: block; }
.mnum .mcost { margin-top: 1px; }
.tag { font-size: 13px; font-weight: 500; color: var(--blue); }

.empty { padding: 14px; border-radius: 10px; background: var(--raise); margin-top: 10px; max-width: 62ch; }

.foot { border-top: 1px solid var(--line); padding: 12px 28px; display: grid; grid-template-columns: 1fr 1fr; gap: 20px; background: var(--rail); }
.fcell { min-width: 0; }
.flabel { font-weight: 600; display: block; }
.fval { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.fval .mono { font-family: var(--mono); font-weight: 600; }

.sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; }

@media (prefers-reduced-motion: reduce) {
  * { transition-duration: 0ms !important; }
  .bars i { animation: none; transform: scaleY(0.6); }
  .bars i:nth-child(2n) { transform: scaleY(1); }
}
</style>
</head>
<body>
<header class="head">
  <h1>AI provider and key</h1>
  <p class="lede">Dictation needs no key and stays on your Mac. A key turns on <b>Prompt</b>, <b>Command</b> and <b>Context</b>.</p>
  <p class="alert" id="alert" role="alert" hidden></p>
</header>

<div class="split">
  <aside class="railwrap" aria-label="Providers">
    <nav class="rail" id="rail" aria-label="Provider list"></nav>
    <p class="railnote">Senti is open source. <span class="nw">senti-key.sh</span> in the repo is the only code that reads or writes these keys.</p>
  </aside>

  <main class="detail" id="detail">
    <section aria-labelledby="ktitle">
      <div class="ktitle">
        <h2 id="ktitle">API key</h2>
        <span id="kbadge"></span>
      </div>
      <p class="newnote" id="newnote" hidden></p>
      <div class="field">
        <label class="sr" for="key" id="keylabel">API key</label>
        <input class="input" id="key" type="password" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false" maxlength="512" aria-describedby="sline store">
        <button class="btn" id="action" type="button">Test key</button>
      </div>
      <div class="status" id="sline" role="status" aria-live="polite"></div>
      <div class="store" id="store">
        <svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true"><rect class="lock" x="3" y="7" width="10" height="7" rx="1.6"/><path class="lock" d="M5.2 7V5.2a2.8 2.8 0 0 1 5.6 0V7"/></svg>
        <p id="storetext"></p>
      </div>
      <div class="links" id="links"></div>
    </section>

    <section aria-labelledby="mtitle">
      <div class="mhead"><h2 id="mtitle">Model</h2></div>
      <p class="mnote" id="mnote"></p>
      <div class="models" id="models" role="radiogroup" aria-labelledby="mtitle" tabindex="0"></div>
    </section>
  </main>
</div>

<footer class="foot">
  <div class="fcell"><span class="flabel">Senti writes with</span><span class="fval" id="writes"></span></div>
  <div class="fcell"><span class="flabel">Written for</span><span class="fval" id="written"></span></div>
</footer>

<script>
(function () {
  "use strict";
  var S = null;            // last state from Lua (never holds a key)
  var view = null;         // provider shown in the detail pane
  var local = {};          // per-provider UI-only state: {typed, invalid, confirm}
  var pasteTimer = null;

  function post(msg) {
    try { window.webkit.messageHandlers.senti.postMessage(msg); } catch (e) {}
  }
  function el(tag, cls, text) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }
  function svg(markup) {   // static, authored markup only, never data
    var t = document.createElement("template"); t.innerHTML = markup.trim(); return t.content.firstChild;
  }
  var GLYPH = {
    connected: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ok" cx="7" cy="7" r="7"/><path class="tick" d="M4 7.2l2 2 4-4.4"/></svg>',
    rejected: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="bad" cx="7" cy="7" r="7"/><rect class="bar" x="6.1" y="3.2" width="1.8" height="4.8" rx="0.9"/><circle class="bar" cx="7" cy="10.2" r="1"/></svg>',
    invalid: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="bad" cx="7" cy="7" r="7"/><rect class="bar" x="6.1" y="3.2" width="1.8" height="4.8" rx="0.9"/><circle class="bar" cx="7" cy="10.2" r="1"/></svg>',
    unverified: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ring" cx="7" cy="7" r="6.2"/><circle class="q" cx="7" cy="7" r="2.2"/></svg>',
    network: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ringw" cx="7" cy="7" r="6.2"/><path class="ringw" d="M3.2 10.8l7.6-7.6"/></svg>',
    keychain: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ringw" cx="7" cy="7" r="6.2"/><path class="ringw" d="M3.2 10.8l7.6-7.6"/></svg>',
    error: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ringw" cx="7" cy="7" r="6.2"/><path class="ringw" d="M3.2 10.8l7.6-7.6"/></svg>',
    saved: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ring" cx="7" cy="7" r="6.2"/></svg>',
    none: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="none" cx="7" cy="7" r="6"/></svg>'
  };
  function bars() { var b = el("span", "bars"); b.setAttribute("aria-hidden", "true"); for (var i = 0; i < 5; i++) b.appendChild(el("i")); return b; }
  // Every change of the provider shown goes through here, so a key typed or pasted under
  // one provider can never be saved or tested under another.
  function setView(id) {
    if (id === view) return;
    clearTimeout(pasteTimer); pasteTimer = null;
    var input = document.getElementById("key");
    if (input) input.value = "";
    if (view) { var o = L(view); o.typed = false; o.invalid = false; o.confirm = false; }
    view = id;
  }
  function prov(id) { if (!S) return null; for (var i = 0; i < S.providers.length; i++) if (S.providers[i].id === id) return S.providers[i]; return null; }
  function L(id) { return local[id] || (local[id] = { typed: false, invalid: false, confirm: false }); }
  function shapeOK(k) { return /^[A-Za-z0-9._-]{8,512}$/.test(k); }

  function railState(p) {
    if (p.busy === "saving") return ["saved", "Saving"];
    if (p.busy === "testing") return ["saved", "Testing"];
    if (!p.present) return p.unknown ? ["none", "Status unknown"] : ["none", "Needs a key"];
    var t = p.test || "saved";
    var label = { connected: "Connected", unverified: "Could not verify", rejected: "Rejected", network: "No network", keychain: "Keychain locked", error: "Test failed", saved: "Saved, not tested" }[t] || "Saved";
    return [t, label];
  }

  function renderRail() {
    var rail = document.getElementById("rail");
    rail.textContent = "";
    S.providers.forEach(function (p) {
      var b = el("button", "prov"); b.type = "button";
      b.setAttribute("aria-current", p.id === view ? "true" : "false");
      var m = el("span", "mark" + (p.id === S.active.provider && p.present ? " inuse" : ""), p.mono);
      m.setAttribute("aria-hidden", "true");
      var txt = el("span");
      var nm = el("span", "pname", p.label);
      if (p.isNew) nm.appendChild(el("span", "badge", "New"));
      var rs = railState(p);
      var st = el("span", "pstate");
      if (p.busy) st.appendChild(bars()); else st.appendChild(svg(GLYPH[rs[0]] || GLYPH.none));
      st.appendChild(el("span", null, rs[1] + (p.present && p.last4 && !p.busy ? "  …" + p.last4 : "")));
      txt.appendChild(nm); txt.appendChild(st);
      b.appendChild(m); b.appendChild(txt);
      b.setAttribute("aria-label", p.label + ", " + rs[1] + (p.id === S.active.provider ? ", in use" : ""));
      b.addEventListener("click", function () { if (view !== p.id) { setView(p.id); renderAll(); } });
      rail.appendChild(b);
    });
  }

  function renderKey(p) {
    var lo = L(p.id);
    document.getElementById("ktitle").textContent = p.label + " API key";
    document.getElementById("keylabel").textContent = p.label + " API key";
    var kb = document.getElementById("kbadge"); kb.textContent = "";
    if (p.id === S.active.provider && p.present) kb.appendChild(el("span", "badge blue", "In use"));
    var nn = document.getElementById("newnote");
    if (p.isNew) { nn.hidden = false; nn.textContent = "New in Senti 1.1 and tested offline. The first live check with a real key is still to come."; }
    else { nn.hidden = true; nn.textContent = ""; }

    var input = document.getElementById("key");
    input.placeholder = p.present
      ? "Saved, ending …" + (p.last4 || "") + ". Paste a new key to replace it."
      : "Paste your " + p.label + " key";
    input.disabled = !!p.busy;
    input.setAttribute("aria-invalid", lo.invalid ? "true" : "false");

    var btn = document.getElementById("action");
    btn.textContent = ""; btn.className = "btn";
    if (p.busy) {
      btn.disabled = true; btn.appendChild(bars());
      btn.appendChild(el("span", null, p.busy === "saving" ? "Saving" : "Testing"));
    } else if (lo.typed) {
      btn.disabled = false; btn.className = "btn primary"; btn.appendChild(el("span", null, "Save and test"));
    } else {
      btn.disabled = !p.present; btn.appendChild(el("span", null, "Test key"));
    }

    var s = document.getElementById("sline"); s.textContent = "";
    var state, text, detail = "";
    if (lo.invalid) { state = "invalid"; text = "That does not look like a key"; detail = "Keys use letters, digits, dots, dashes and underscores, 8 to 512 characters."; }
    else if (p.busy === "saving") { state = "saving"; text = "Saving to your Keychain"; }
    else if (p.busy === "testing") { state = "testing"; text = "Asking " + p.host; detail = "A free list request. No prompt is sent."; }
    else if (!p.present && p.unknown) { state = "none"; text = "Key status unknown"; detail = "Dictation still works."; }
    else if (!p.present) { state = "none"; text = "No key saved"; detail = "Dictation still works."; }
    else {
      var rs = railState(p); state = rs[0]; text = rs[1];
      detail = p.testDetail || "";
    }
    s.setAttribute("data-state", state);
    if (state === "saving" || state === "testing") s.appendChild(bars());
    else s.appendChild(svg(GLYPH[state] || GLYPH.none));
    var msg = el("span", "smsg");
    msg.appendChild(el("span", "stext", text));
    if (detail) msg.appendChild(el("span", "sdetail", detail));
    s.appendChild(msg);

    var where = p.source === "file"
      ? "Stored in ~/.config/senti/" + p.id + "-key, readable only by your macOS account, because the Keychain was not available."
      : (p.present ? "Stored in your macOS Keychain, encrypted on disk." : "Saved keys go into your macOS Keychain, encrypted on disk.");
    document.getElementById("storetext").textContent = where +
      " Senti sends it only to that provider, at " + p.host + ", and only when you use Prompt, Command or Context. Programs running as your macOS user can still read it.";

    var links = document.getElementById("links"); links.textContent = "";
    var gk = el("button", "link"); gk.type = "button";
    gk.appendChild(el("span", null, "Get a key"));
    gk.appendChild(svg('<svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true"><path d="M4 2h6v6M10 2L3 9"/></svg>'));
    gk.setAttribute("aria-label", "Get a key from " + p.label + " (opens your browser)");
    gk.addEventListener("click", function () { post({ type: "getkey", provider: p.id }); });
    links.appendChild(gk);
    if (p.present && !p.busy) {
      if (lo.confirm) {
        var c = el("span", "confirm");
        c.appendChild(el("span", null, "Remove the " + p.label + " key?"));
        var yes = el("button", "btn danger", "Remove"); yes.type = "button";
        yes.addEventListener("click", function () { lo.confirm = false; post({ type: "clear", provider: p.id }); });
        var no = el("button", "btn", "Keep"); no.type = "button";
        no.addEventListener("click", function () { lo.confirm = false; renderAll(); });
        c.appendChild(yes); c.appendChild(no); links.appendChild(c);
        setTimeout(function () { no.focus(); }, 0);
      } else {
        var rm = el("button", "link warnlink", "Remove key"); rm.type = "button";
        rm.addEventListener("click", function () { lo.confirm = true; renderAll(); });
        links.appendChild(rm);
      }
    }
  }

  function renderModels(p) {
    var list = document.getElementById("models"); list.textContent = "";
    var note = document.getElementById("mnote");
    var a = S.active;
    var models = p.models || [];
    if (a.pinned) note.textContent = a.pinSource === "env"
      ? "Pinned by SENTI_PROVIDER or SENTI_MODEL in the environment, so the list is read only."
      : "Pinned in config.local.sh, so the list is read only. Remove WF_AI_PROVIDER and WF_TEXT_MODEL there to pick here.";
    else if (!p.present) note.textContent = "Add a key above to use these models.";
    else note.textContent = "US dollars per 1M tokens" + (S.checked ? ", checked " + S.checked : "") + ". Per prompt is an estimate from the measured median of a Prompt rewrite: about 1,700 tokens in and 40 out, without a screenshot" + (p.id === "openai" ? "." : ", before thinking tokens.");
    if (!models.length) {
      list.appendChild(el("p", "empty", "No model list is installed. Run install.sh again to add ai-models.json."));
      return;
    }
    models.forEach(function (m) {
      var on = (a.provider === p.id && a.text === m.id);
      var r = el("button", "model"); r.type = "button";
      r.setAttribute("role", "radio"); r.setAttribute("aria-checked", on ? "true" : "false");
      r.disabled = !!(a.pinned || !p.present || p.busy);
      r.appendChild(el("span", "radio"));
      var body = el("span", "mmain");
      var l1 = el("span", "mline");
      l1.appendChild(el("span", "mid", m.id));
      if (m.isDefault) l1.appendChild(el("span", "tag", "Default"));
      if (m.vision) l1.appendChild(el("span", "tag", "Screenshots"));
      body.appendChild(l1);
      body.appendChild(el("span", "mrole2", m.role));
      var nums = el("span", "mnum");
      nums.appendChild(el("span", null, m.price || "Price not listed"));
      if (m.cost) nums.appendChild(el("span", "mcost", m.cost + " per prompt"));
      r.appendChild(body); r.appendChild(nums);
      r.setAttribute("aria-label", m.id + ", " + m.role + ", " + (m.price || "") + (m.cost ? ", about " + m.cost + " per prompt" : ""));
      r.addEventListener("click", function () { if (!on) post({ type: "use", provider: p.id, model: m.id }); });
      list.appendChild(r);
    });
  }

  function renderFoot() {
    var w = document.getElementById("writes"); w.textContent = "";
    var a = S.active, ap = prov(a.provider);
    if (a.text) { w.appendChild(el("span", "mono", a.text)); w.appendChild(document.createTextNode(" on " + (ap ? ap.label : a.provider))); }
    else w.textContent = ap ? ap.label : "Not set";
    if (ap && !ap.present) w.appendChild(document.createTextNode(ap.unknown ? ", key status unknown" : ", needs a key"));
    document.getElementById("written").textContent = S.writtenFor || "Any app (no model-specific notes in the last prompt)";
  }

  function renderAll() {
    if (!S) return;
    if (!prov(view)) setView(S.focus || S.active.provider || "openai");
    var p = prov(view);
    var al = document.getElementById("alert");
    al.hidden = !S.statusError; al.textContent = S.statusError || "";
    renderRail(); renderKey(p); renderModels(p); renderFoot();
  }

  window.senti = {
    render: function (state) {
      if (!state || !Array.isArray(state.providers)) return;
      S = state;
      if (state.focus && state.refocus) setView(state.focus);
      state.providers.forEach(function (p) { if (p.busy === null) p.busy = undefined; if (p.saved) { L(p.id).typed = false; L(p.id).invalid = false; } });
      renderAll();
    }
  };

  function submit(viaPaste, forProvider) {
    if (forProvider && forProvider !== view) return;   // the user moved on; drop it
    var input = document.getElementById("key"), p = prov(view);
    if (!p || p.busy) return;
    var k = input.value.trim();
    if (!k) { if (!viaPaste && p.present) post({ type: "test", provider: p.id }); return; }
    var lo = L(p.id);
    if (!shapeOK(k)) { lo.invalid = true; renderAll(); return; }
    lo.invalid = false; lo.typed = false;
    input.value = "";                 // the key leaves the page now; Lua never sends it back
    p.busy = "saving";
    post({ type: "save", provider: p.id, key: k });
    k = null;
    renderAll();
  }

  document.addEventListener("DOMContentLoaded", function () {
    var input = document.getElementById("key");
    input.addEventListener("input", function () {
      var lo = L(view); lo.typed = input.value.length > 0; lo.invalid = false; renderAll();
    });
    input.addEventListener("paste", function () {
      clearTimeout(pasteTimer);
      var pastedFor = view;
      pasteTimer = setTimeout(function () { pasteTimer = null; submit(true, pastedFor); }, 500);
    });
    input.addEventListener("keydown", function (e) {
      if (e.key === "Enter") { e.preventDefault(); clearTimeout(pasteTimer); submit(false); }
    });
    document.getElementById("action").addEventListener("click", function () { clearTimeout(pasteTimer); submit(false); });
    // No page context menu, except on the key field, where right-click Paste is a fallback
    // for Command V.
    document.addEventListener("contextmenu", function (e) { if (e.target !== input) e.preventDefault(); });
    document.addEventListener("dragover", function (e) { e.preventDefault(); });
    document.addEventListener("drop", function (e) { e.preventDefault(); });
    post({ type: "ready" });
  });
})();
</script>
</body>
</html>
]==]

-- "What the last AI request sent" page: same tokens and lockdown as the key panel.
wf.LASTREQ_HTML = [==[
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
<title>What the last AI request sent</title>
<style>
:root { color-scheme: dark; --bg: #0B0B0E; --rail: #111116; --raise: #18181F; --line: rgba(255,255,255,0.08);
  --blue: #4C9BFF; --mono: ui-monospace, "SF Mono", Menlo, monospace; }
* { box-sizing: border-box; margin: 0; }
html, body { height: 100%; }
body { background: var(--bg); color: #fff; font: 13px/1.45 -apple-system, system-ui, sans-serif;
  -webkit-font-smoothing: antialiased; display: grid; grid-template-rows: auto 1fr auto; overflow: hidden;
  user-select: none; -webkit-user-select: none; cursor: default; }
::selection { background: rgba(76,155,255,0.45); }
.head { padding: 38px 28px 16px; border-bottom: 1px solid var(--line); }
h1 { font-size: 20px; font-weight: 600; letter-spacing: -0.015em; line-height: 1.15; }
.lede { margin-top: 6px; text-wrap: pretty; }
main { overflow-y: auto; padding: 18px 28px 22px; }
main::-webkit-scrollbar { width: 8px; }
main::-webkit-scrollbar-thumb { background: rgba(255,255,255,0.14); border-radius: 4px; }
dl { display: grid; grid-template-columns: 112px 1fr; }
dt, dd { padding: 9px 0; border-bottom: 1px solid var(--line); }
dt { font-weight: 600; }
dd { font-variant-numeric: tabular-nums; overflow-wrap: anywhere; }
h2 { font-size: 15px; font-weight: 600; letter-spacing: -0.01em; margin-top: 24px; }
.sub { margin-top: 4px; }
ul { list-style: none; padding: 0; margin-top: 10px; border-top: 1px solid var(--line); }
li { display: grid; grid-template-columns: 1fr auto; gap: 16px; padding: 9px 0; border-bottom: 1px solid var(--line); }
li .note { display: block; font-family: var(--mono); overflow-wrap: anywhere; }
li .n { font-variant-numeric: tabular-nums; white-space: nowrap; text-align: right; }
.empty { display: grid; place-items: center; height: 100%; text-align: center; padding: 24px; }
.empty .bars { display: inline-flex; gap: 3px; align-items: center; height: 18px; margin-bottom: 14px; }
.empty .bars i { width: 3px; border-radius: 2px; background: var(--blue); }
.empty h2 { margin-top: 0; }
.empty p { margin-top: 6px; max-width: 40ch; text-wrap: pretty; }
.foot { border-top: 1px solid var(--line); padding: 12px 28px; background: var(--rail); text-wrap: pretty; }
.foot code { font-family: var(--mono); white-space: nowrap; }
</style>
</head>
<body>
<header class="head">
  <h1>What the last AI request sent</h1>
  <p class="lede">The destination, the model and how much of each source went with it. Senti keeps counts and names here, never the text.</p>
</header>
<main id="main" aria-live="polite"></main>
<footer class="foot">Read from <code>~/.cache/senti/last-request.json</code>, which the next AI request overwrites. Dictation never writes to it.</footer>
<script>
(function () {
  "use strict";
  function el(tag, cls, text) { var n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; return n; }
  window.senti = {
    render: function (v) {
      var m = document.getElementById("main"); m.textContent = "";
      if (!v || v.empty) {
        var e = el("div", "empty"), inner = el("div");
        var b = el("span", "bars"); b.setAttribute("aria-hidden", "true");
        [6, 12, 18, 12, 6].forEach(function (h) { var i = el("i"); i.style.height = h + "px"; b.appendChild(i); });
        inner.appendChild(b);
        inner.appendChild(el("h2", null, "No AI request yet"));
        inner.appendChild(el("p", null, "Hold right Command to turn a rough idea into a prompt. Afterwards this window shows what went with it."));
        e.appendChild(inner); m.appendChild(e); return;
      }
      var dl = el("dl");
      (v.rows || []).forEach(function (r) { dl.appendChild(el("dt", null, r.k)); dl.appendChild(el("dd", null, r.v)); });
      m.appendChild(dl);
      var parts = Array.isArray(v.parts) ? v.parts : [];
      m.appendChild(el("h2", null, "What went with it"));
      m.appendChild(el("p", "sub", parts.length ? "Sizes only. The words themselves are not stored." : "No parts were recorded for this request."));
      if (parts.length) {
        var ul = el("ul");
        parts.forEach(function (p) {
          var li = el("li"), left = el("span");
          left.appendChild(el("span", null, p.label));
          if (p.note) left.appendChild(el("span", "note", p.note));
          li.appendChild(left); li.appendChild(el("span", "n", p.chars || ""));
          ul.appendChild(li);
        });
        m.appendChild(ul);
      }
    }
  };
  document.addEventListener("contextmenu", function (e) { e.preventDefault(); });
  document.addEventListener("DOMContentLoaded", function () {
    try { window.webkit.messageHandlers.senti.postMessage({ type: "ready" }); } catch (e) {}
  });
})();
</script>
</body>
</html>
]==]

-- The voice check page: same tokens and lockdown as the key panel. Lua pushes its state through
-- window.senti.vc(<json>); every value from Lua reaches the page through textContent only.
wf.VOICE_HTML = [==[
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
<title>Senti voice check</title>
<style>
:root {
  color-scheme: dark;
  --bg: #0B0B0E;
  --rail: #111116;
  --raise: #18181F;
  --raise-2: #20202A;
  --line: rgba(255,255,255,0.08);
  --line-2: rgba(255,255,255,0.16);
  --text: #FFFFFF;
  --blue: #4C9BFF;
  --blue-strong: #1668FF;
  --warn: #FA9E3D;
  --ease: cubic-bezier(0.23, 1, 0.32, 1);
}
* { box-sizing: border-box; margin: 0; }
html, body { height: 100%; }
body {
  background: var(--bg); color: var(--text);
  font: 13px/1.45 -apple-system, system-ui, sans-serif;
  -webkit-font-smoothing: antialiased; overflow: hidden;
  display: grid; grid-template-rows: auto 1fr auto;
  user-select: none; -webkit-user-select: none; cursor: default;
}
button { font: inherit; color: inherit; background: none; border: 0; padding: 0; cursor: default; }
:focus { outline: none; }
:focus-visible { outline: 2px solid var(--blue); outline-offset: 2px; border-radius: 6px; }
[tabindex="-1"]:focus-visible { outline: none; }

.head { padding: 38px 32px 18px; border-bottom: 1px solid var(--line); }
.steps { display: flex; align-items: center; gap: 12px; margin-bottom: 12px; font-variant-numeric: tabular-nums; }
.segs { display: flex; gap: 4px; }
.segs i { width: 28px; height: 4px; border-radius: 2px; background: var(--raise-2); }
.segs i.on { background: var(--blue-strong); }
.segs i.now { background: var(--blue); }
h1 { font-size: 20px; font-weight: 600; letter-spacing: -0.015em; line-height: 1.2; text-wrap: balance; }
.lede { margin-top: 6px; max-width: 62ch; text-wrap: pretty; }

.main { overflow-y: auto; padding: 24px 32px; display: flex; flex-direction: column; gap: 20px; }
.main::-webkit-scrollbar { width: 8px; }
.main::-webkit-scrollbar-thumb { background: rgba(255,255,255,0.14); border-radius: 4px; }
p { max-width: 62ch; text-wrap: pretty; }
b { font-weight: 600; }

.list { display: flex; flex-direction: column; gap: 10px; padding: 0; list-style: none; }
.list li { display: grid; grid-template-columns: 24px 1fr; gap: 12px; align-items: center; }
.num { width: 24px; height: 24px; border-radius: 12px; background: var(--raise-2); display: grid; place-items: center;
  font-weight: 600; font-variant-numeric: tabular-nums; }
.list li span:last-child { font-size: 15px; }

.note { padding: 12px 14px; border-radius: 10px; background: var(--raise); display: grid; grid-template-columns: 16px 1fr; gap: 10px; max-width: 62ch; }
.note svg { margin-top: 2px; }
.note .lock { fill: none; stroke: var(--blue); stroke-width: 1.5; stroke-linecap: round; stroke-linejoin: round; }
.note.warn { background: rgba(250,158,61,0.12); box-shadow: inset 0 0 0 1px rgba(250,158,61,0.45); }
.note.warn .ic { fill: var(--warn); }
.note .ttl { font-weight: 600; display: block; }
.note .acts { margin-top: 10px; display: flex; gap: 8px; flex-wrap: wrap; }

.say { font-size: 20px; line-height: 1.4; font-weight: 500; letter-spacing: -0.01em; padding: 18px 20px; border-radius: 12px;
  background: var(--raise); max-width: 62ch; text-wrap: pretty; }
.say .nm { color: var(--blue); font-weight: 600; }

.rec { display: flex; align-items: center; gap: 16px; flex-wrap: wrap; }
.btn { height: 36px; padding: 0 14px; border-radius: 8px; font-weight: 600; white-space: nowrap;
  background: var(--raise-2); box-shadow: inset 0 0 0 1px var(--line-2);
  display: inline-flex; align-items: center; justify-content: center; gap: 8px;
  transition: transform 120ms var(--ease), background-color 150ms ease; }
.btn:hover:not(:disabled) { background: #2A2A36; }
.btn:active:not(:disabled) { transform: scale(0.97); }
.btn:disabled { opacity: 0.55; }
.btn.big { height: 44px; padding: 0 18px; font-size: 14px; }
.btn.primary { background: var(--blue-strong); box-shadow: none; }
.btn.primary:hover:not(:disabled) { background: #2C77FF; }
.btn.stop { background: #FFFFFF; color: #0B0B0E; box-shadow: none; }
.btn.stop:hover:not(:disabled) { background: #E6E6EA; }
.btn.ghost { background: none; box-shadow: none; color: var(--blue); padding: 0 8px; }
.btn.ghost:hover:not(:disabled) { background: var(--raise); }
.btn.recbtn { min-width: 132px; height: 48px; font-size: 15px; border-radius: 10px; }
.dot { width: 10px; height: 10px; border-radius: 5px; background: #fff; }
.sq { width: 10px; height: 10px; border-radius: 2px; background: #0B0B0E; }
.timer { font-size: 20px; font-weight: 600; font-variant-numeric: tabular-nums; letter-spacing: -0.01em; }
.rechint { display: flex; flex-direction: column; gap: 2px; }
kbd { font: 600 13px/1 -apple-system, system-ui, sans-serif; padding: 3px 6px; border-radius: 5px; box-shadow: inset 0 0 0 1px var(--line-2); }

.bars { display: inline-flex; gap: 2px; align-items: center; height: 14px; }
.bars i { width: 2px; height: 14px; border-radius: 1px; background: #fff; transform-origin: center; animation: bar 900ms ease-in-out infinite; }
.bars i:nth-child(2) { animation-delay: -750ms; } .bars i:nth-child(3) { animation-delay: -600ms; }
.bars i:nth-child(4) { animation-delay: -450ms; } .bars i:nth-child(5) { animation-delay: -300ms; }
@keyframes bar { 0%, 100% { transform: scaleY(0.3); } 50% { transform: scaleY(1); } }
.rec .bars { height: 20px; } .rec .bars i { height: 20px; width: 3px; }

.heard { display: flex; flex-direction: column; gap: 8px; max-width: 62ch; }
.hlabel { font-weight: 600; }
.htext { font-size: 16px; line-height: 1.5; padding-left: 14px; border-left: 2px solid var(--line-2); overflow-wrap: anywhere; user-select: text; -webkit-user-select: text; }
.htext mark { background: none; color: var(--warn); text-decoration: underline wavy var(--warn); text-underline-offset: 4px; }
.verdict { display: grid; grid-template-columns: 14px 1fr; gap: 8px; align-items: start; }
.verdict .glyph { margin-top: 2px; }
.glyph { width: 14px; height: 14px; flex: none; }
.glyph .ok { fill: var(--blue); }
.glyph .bad { fill: var(--warn); }
.glyph .tick { fill: none; stroke: #0B0B0E; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
.glyph .bar { fill: #0B0B0E; }
.glyph .ring { fill: none; stroke: #fff; stroke-width: 1.4; }
.glyph .dash { stroke: #fff; stroke-width: 1.6; stroke-linecap: round; }

.takes { display: flex; flex-direction: column; border-top: 1px solid var(--line); max-width: 62ch; }
.take { display: grid; grid-template-columns: 64px 1fr auto; gap: 12px; align-items: start; padding: 12px 0; border-bottom: 1px solid var(--line); min-height: 52px; }
.take .tl { font-weight: 600; padding-top: 2px; }
.take .tb { min-width: 0; display: flex; flex-direction: column; gap: 4px; }
.take .tt { font-size: 15px; overflow-wrap: anywhere; user-select: text; -webkit-user-select: text; }
.take .ts { display: flex; gap: 6px; align-items: center; font-variant-numeric: tabular-nums; }

.addrow { display: flex; gap: 8px; max-width: 62ch; }
.input { flex: 1; min-width: 0; height: 44px; padding: 0 14px; border-radius: 8px; background: var(--raise); color: #fff;
  border: 1px solid var(--line-2); font: 15px/1 -apple-system, system-ui, sans-serif;
  user-select: text; -webkit-user-select: text; cursor: text; transition: border-color 150ms ease; }
.input::placeholder { color: rgba(255,255,255,0.62); }
.input:focus { border-color: var(--blue); outline: none; }
.input[aria-invalid="true"] { border-color: var(--warn); }
.addgrp { display: flex; flex-direction: column; gap: 8px; }
.ferr { color: var(--warn); font-weight: 600; display: flex; gap: 6px; align-items: center; }
.ferr:empty { display: none; }
.chips { display: flex; flex-wrap: wrap; gap: 8px; list-style: none; padding: 0; max-width: 62ch; }
.chip { display: inline-flex; align-items: center; gap: 4px; height: 36px; padding: 0 4px 0 12px; border-radius: 18px;
  background: var(--raise-2); font-size: 14px; font-weight: 500; max-width: 100%; }
.chip.sug { background: none; box-shadow: inset 0 0 0 1.5px var(--blue); }
.chip .cn { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.chip .x { width: 28px; height: 28px; border-radius: 14px; display: grid; place-items: center; flex: none; }
.chip .x:hover { background: rgba(255,255,255,0.12); }
.chip .x svg { stroke: #fff; stroke-width: 1.8; stroke-linecap: round; }
.count { font-variant-numeric: tabular-nums; }
.wait { display: flex; align-items: center; gap: 10px; }

.rows { display: flex; flex-direction: column; border-top: 1px solid var(--line); max-width: 62ch; list-style: none; padding: 0; }
.row { display: grid; grid-template-columns: 24px 1fr; gap: 12px; padding: 12px 0; border-bottom: 1px solid var(--line); align-items: start; }
.row .rn { font-size: 15px; font-weight: 600; overflow-wrap: anywhere; }
.row .ro { margin-top: 2px; overflow-wrap: anywhere; }
.row .ro.warn { color: var(--warn); }
.row .g { padding-top: 3px; display: grid; place-items: center; }
.row label { display: block; }
.cb { appearance: none; -webkit-appearance: none; width: 24px; height: 24px; margin: -1px 0 0; border-radius: 6px;
  box-shadow: inset 0 0 0 1.5px rgba(255,255,255,0.5); display: grid; place-items: center; transition: background-color 120ms ease; }
.cb:checked { background: var(--blue-strong); box-shadow: none; }
.cb:checked::after { content: ""; width: 11px; height: 6px; border: solid #fff; border-width: 0 0 2px 2px; transform: translateY(-1px) rotate(-45deg); }
.cb:focus-visible { outline: 2px solid var(--blue); outline-offset: 2px; }

.foot { border-top: 1px solid var(--line); padding: 14px 32px; display: flex; gap: 10px; align-items: center; background: var(--rail); min-height: 72px; }
.foot .sp { flex: 1; }
.sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; }

@media (prefers-reduced-motion: reduce) {
  * { transition-duration: 0ms !important; }
  .bars i { animation: none; transform: scaleY(0.6); }
  .bars i:nth-child(2n) { transform: scaleY(1); }
}
</style>
</head>
<body>
<header class="head" id="head"></header>
<main class="main" id="main"></main>
<footer class="foot" id="foot"></footer>
<div class="sr" id="live" role="status" aria-live="polite"></div>
<script>
(function () {
  "use strict";
  var S = null, prevStep = null, prevIdx = null, gotAt = 0;
  var names = [], suggApplied = false, typed = "", nameErr = "";
  var checked = {}, checkedInit = false;
  var NAME_RE = /^[A-Za-z0-9][A-Za-z0-9 .'\-]*$/;

  function post(m) { try { window.webkit.messageHandlers.senti.postMessage(m); } catch (e) {} }
  function el(tag, cls, text) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }
  function svg(markup) { var t = document.createElement("template"); t.innerHTML = markup.trim(); return t.content.firstChild; }  // static markup only
  function arr(x) { return Array.isArray(x) ? x : []; }
  function obj(x) { return (x && typeof x === "object" && !Array.isArray(x)) ? x : {}; }
  function btn(id, label, cls, onClick, disabled) {
    var b = el("button", "btn" + (cls ? " " + cls : ""), label);
    b.type = "button"; b.id = id; if (disabled) b.disabled = true;
    b.addEventListener("click", onClick); return b;
  }
  function say(t) { var l = document.getElementById("live"); l.textContent = ""; setTimeout(function () { l.textContent = t; }, 30); }
  var G = {
    ok: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ok" cx="7" cy="7" r="7"/><path class="tick" d="M4 7.2l2 2 4-4.4"/></svg>',
    bad: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="bad" cx="7" cy="7" r="7"/><rect class="bar" x="6.1" y="3.2" width="1.8" height="4.8" rx="0.9"/><circle class="bar" cx="7" cy="10.2" r="1"/></svg>',
    none: '<svg class="glyph" viewBox="0 0 14 14" aria-hidden="true"><circle class="ring" cx="7" cy="7" r="6.2"/><path class="dash" d="M4.6 7h4.8"/></svg>',
    lock: '<svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true"><rect class="lock" x="3" y="7" width="10" height="7" rx="1.6"/><path class="lock" d="M5.2 7V5.2a2.8 2.8 0 0 1 5.6 0V7"/></svg>',
    warn: '<svg width="16" height="16" viewBox="0 0 14 14" aria-hidden="true"><circle class="ic" cx="7" cy="7" r="7"/><rect fill="#0B0B0E" x="6.1" y="3.2" width="1.8" height="4.8" rx="0.9"/><circle fill="#0B0B0E" cx="7" cy="10.2" r="1"/></svg>',
    x: '<svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true"><path d="M1.5 1.5l7 7M8.5 1.5l-7 7"/></svg>'
  };
  function bars() { var b = el("span", "bars"); b.setAttribute("aria-hidden", "true"); for (var i = 0; i < 5; i++) b.appendChild(el("i")); return b; }
  function fmt(s) { s = Math.max(0, Math.floor(s)); return Math.floor(s / 60) + ":" + (s % 60 < 10 ? "0" : "") + (s % 60); }

  // ── words: what Senti heard against the sentence ─────────────────────
  function norm(w) { return w.toLowerCase().replace(/[^a-z0-9']/g, ""); }
  function diff(ref, hyp) {   // LCS over normalised words: which heard words are not in the sentence, which sentence words are missing
    var Rraw = ref.split(/\s+/).filter(function (w) { return norm(w); }), R = Rraw.map(norm), Hraw = hyp.split(/\s+/).filter(Boolean), H = Hraw.map(norm);
    var n = R.length, m = H.length, L = [], i, j;
    for (i = 0; i <= n; i++) { L.push(new Array(m + 1).fill(0)); }
    for (i = n - 1; i >= 0; i--) for (j = m - 1; j >= 0; j--) L[i][j] = R[i] === H[j] ? L[i + 1][j + 1] + 1 : Math.max(L[i + 1][j], L[i][j + 1]);
    var keep = new Array(m).fill(false), missing = []; i = 0; j = 0;
    while (i < n && j < m) {
      if (R[i] === H[j]) { keep[j] = true; i++; j++; }
      else if (L[i + 1][j] >= L[i][j + 1]) { missing.push(Rraw[i].replace(/[.,!?;:]+$/, "")); i++; } else j++;
    }
    while (i < n) missing.push(Rraw[i++].replace(/[.,!?;:]+$/, ""));
    return { words: Hraw.map(function (w, k) { return { w: w, ok: keep[k] || H[k] === "" }; }), missing: missing };
  }
  function heardText(text, ref) {
    var p = el("p", "htext");
    if (!ref) { p.textContent = text; return { node: p, bad: 0, missing: [] }; }
    var d = diff(ref, text), bad = 0;
    d.words.forEach(function (x, k) {
      if (k) p.appendChild(document.createTextNode(" "));
      if (x.ok) p.appendChild(document.createTextNode(x.w));
      else { bad++; var mk = el("mark", null, x.w); mk.appendChild(el("span", "sr", " (differs)")); p.appendChild(mk); }
    });
    return { node: p, bad: bad, missing: d.missing };
  }
  function hasName(text, name) {
    var esc = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    return new RegExp("(^|[^\\w-])" + esc + "($|[^\\w-])").test(text || "");
  }

  // ── marker copy ──────────────────────────────────────────────────────
  var MARK = {
    __WF_MIC_DEAD__: ["Senti hears no sound.", "macOS may be blocking the microphone for Hammerspoon, or the input is muted.", true],
    __WF_TAP__: ["That was too short.", "Record again and say the whole thing.", false],
    __WF_SERVER_DOWN__: ["The speech engine is not running.", "Choose Restart Speech Engine in the Senti menu, then record again.", false],
    __WF_TRANSCRIBE_FAILED__: ["Senti could not hear that take.", "Record again.", false],
    __WF_EMPTY__: ["Senti heard nothing.", "Speak a little closer to the microphone and record again.", false],
    __WF_START_FAILED__: ["The recording did not start.", "Record again. If it keeps failing, choose Troubleshooting ▸ Restart Speech Engine in the Senti menu.", false]
  };
  function markNote(marker) {
    var c = MARK[marker] || ["Senti could not hear that take.", "Record again.", false];
    var n = el("div", "note warn"); n.setAttribute("role", "alert");
    n.appendChild(svg(G.warn));
    var b = el("div"); b.appendChild(el("span", "ttl", c[0])); b.appendChild(el("span", null, c[1]));
    if (c[2]) { var a = el("div", "acts"); a.appendChild(btn("mic", "Check microphone access", "", function () { post({ type: "vc_mic" }); })); b.appendChild(a); }
    n.appendChild(b); return n;
  }
  function notice() {
    if (S.notice !== "dictating") return null;
    var n = el("div", "note warn"); n.setAttribute("role", "alert"); n.appendChild(svg(G.warn));
    n.appendChild(el("span", null, "Senti is dictating right now. Record again when it finishes.")); return n;
  }

  // ── the record control ───────────────────────────────────────────────
  function recControl(id, label) {
    var t = S.take && S.take.id === id ? S.take : null, wrap = el("div", "rec");
    var busyOther = S.take && !t;
    if (!t) {
      var hh = obj(S.heard)[id], again = !!(hh && hh.text);   // once heard, Next is the one primary action
      var b = btn("rec", "", (again ? "" : "primary ") + "recbtn", function () { post({ type: "vc_start", id: id }); }, busyOther);
      b.appendChild(el("span", "dot")); b.appendChild(document.createTextNode(label || "Record")); b.dataset.rec = id;
      wrap.appendChild(b);
      var h = el("span", "rechint"), hl = el("span");
      hl.appendChild(document.createTextNode("Press ")); hl.appendChild(el("kbd", null, "Space")); hl.appendChild(document.createTextNode(" to start and stop."));
      h.appendChild(hl);
      wrap.appendChild(h);
    } else if (t.phase === "starting") {
      var s = btn("rec", "Starting", "recbtn", function () { post({ type: "vc_stop", id: id }); }); s.dataset.rec = id;
      wrap.appendChild(s);
    } else if (t.phase === "recording") {
      var st = btn("rec", "", "stop recbtn", function () { post({ type: "vc_stop", id: id }); });
      st.appendChild(el("span", "sq")); st.appendChild(document.createTextNode("Stop")); st.dataset.rec = id;
      wrap.appendChild(st); wrap.appendChild(bars());
      var tw = el("span", "rechint"); var tm = el("span", "timer", fmt(t.elapsed)); tm.id = "timer";
      tm.setAttribute("aria-label", "Recording time"); tw.appendChild(tm);
      tw.appendChild(el("span", null, "Recording. It stops by itself at " + fmt(t.cap || 40) + "."));
      wrap.appendChild(tw);
    } else {
      var hb = btn("rec", "Listening back", "recbtn", function () {}, true); wrap.appendChild(hb);
      wrap.appendChild(bars());
    }
    return wrap;
  }
  function heardBlock(id, ref) {
    var h = obj(S.heard)[id];
    if (!h || (S.take && S.take.id === id)) return null;
    if (!h.text) return markNote(h.marker);
    var box = el("section", "heard"); box.setAttribute("aria-label", "What Senti heard");
    box.appendChild(el("span", "hlabel", "Senti heard:"));
    var r = heardText(h.text, ref); box.appendChild(r.node);
    if (ref) {
      var v = el("div", "verdict");
      if (!r.bad && !r.missing.length) { v.appendChild(svg(G.ok)); v.appendChild(el("span", null, "Every word matches the sentence.")); }
      else {
        v.appendChild(svg(G.bad));
        var msg = r.bad ? (r.bad === 1 ? "1 word differs from the sentence. It is underlined." : r.bad + " words differ from the sentence. They are underlined.") : "";
        if (r.missing.length) msg += (msg ? " " : "") + "Missing: " + r.missing.slice(0, 6).join(", ") + (r.missing.length > 6 ? ", and more" : "") + ".";
        v.appendChild(el("span", null, msg));
      }
      box.appendChild(v);
    }
    return box;
  }

  // ── names ────────────────────────────────────────────────────────────
  function cleanName(v) { return v.replace(/\s+/g, " ").trim(); }
  function nameProblem(v) {
    if (!v) return "Type a name first.";
    if (v.length > 40) return "Keep it to 40 characters.";
    if (!NAME_RE.test(v)) return "Use letters, digits, spaces and . ' - only, starting with a letter or digit.";
    if (v.split(" ").length > 4) return "Keep it to 4 words.";
    for (var i = 0; i < names.length; i++) if (names[i].n.toLowerCase() === v.toLowerCase()) return "That name is already in the list.";
    if (names.length >= 10) return "You can add up to 10 names.";
    return "";
  }
  function addName() {
    var v = cleanName(typed), p = nameProblem(v);
    if (p) { nameErr = p; render(); focusId("name"); return; }
    names.push({ n: v, sug: false }); typed = ""; nameErr = ""; render(); focusId("name");
    say(v + " added. " + names.length + " of 10 names.");
  }

  // ── screens ──────────────────────────────────────────────────────────
  var STEP_NO = { read1: 1, read2: 1, question: 2, names: 3, nametakes: 3, testing: 4, summary: 4 };
  function header(title, lede) {
    var h = document.getElementById("head"); h.textContent = "";
    var no = STEP_NO[S.step];
    if (no && !S.err) {
      var row = el("div", "steps"), segs = el("span", "segs"); segs.setAttribute("aria-hidden", "true");
      for (var i = 1; i <= 4; i++) segs.appendChild(el("i", i < no ? "on" : (i === no ? "now" : "")));
      row.appendChild(segs); row.appendChild(el("span", null, "Step " + no + " of 4")); h.appendChild(row);
    }
    var t = el("h1", null, title); t.id = "title"; t.tabIndex = -1; h.appendChild(t);
    if (lede) h.appendChild(el("p", "lede", lede));
  }
  function foot(left, right) {
    var f = document.getElementById("foot"); f.textContent = "";
    (left || []).forEach(function (b) { f.appendChild(b); });
    f.appendChild(el("span", "sp"));
    (right || []).forEach(function (b) { f.appendChild(b); });
  }
  function close() { post({ type: "vc_close" }); }
  function closeBtn(primary) { return btn("close", "Close", "big" + (primary ? " primary" : ""), close); }

  function scrHello(m) {
    if (S.ready && S.lang !== "en") {
      header("Let Senti hear you", "The voice check works in English only.");
      m.appendChild(el("p", null, "Senti's language is set to " + (S.langName || S.lang) + ". To run the voice check, choose English under Dictation ▸ Language in the Senti menu, and open Voice check again from the same menu."));
      foot([], [closeBtn(true)]); return;
    }
    header("Let Senti hear you", "About 2 minutes. Senti learns how you say the names you use.");
    var ol = el("ol", "list");
    [["1", "Read 2 sentences aloud."], ["2", "Answer 1 question about your work."], ["3", "Say each name you use, twice."]].forEach(function (x) {
      var li = el("li"); li.appendChild(el("span", "num", x[0])); li.appendChild(el("span", null, x[1])); ol.appendChild(li);
    });
    m.appendChild(ol);
    m.appendChild(el("p", null, "Senti then tests each name on your own recordings, and you choose what to keep."));
    var n = el("div", "note"); n.appendChild(svg(G.lock));
    n.appendChild(el("span", null, "The recordings stay on this Mac and are deleted when this window closes. Nothing is sent anywhere."));
    m.appendChild(n);
    if (S.parakeet) m.appendChild(el("p", null, "The voice check works in English with the whisper engine. It uses whisper for these takes; Dictation stays on Parakeet."));
    var start = btn("start", S.ready ? "Start" : "Getting ready", "big primary", function () { post({ type: "vc_begin" }); }, !S.ready);
    foot([btn("later", "Not now", "big", close)], [start]);
  }

  function scrTake(m, id, title, lede, ref, nextLabel, allowSkip) {
    header(title, lede);
    if (ref) { var q = el("p", "say", ref); q.id = "sentence"; m.appendChild(q); }
    m.appendChild(recControl(id, obj(S.heard)[id] ? "Record again" : "Record"));
    var nt = notice(); if (nt) m.appendChild(nt);
    var hb = heardBlock(id, ref); if (hb) m.appendChild(hb);
    var h = obj(S.heard)[id], ok = h && h.text && !S.take;
    var right = [btn("next", nextLabel, "big primary", function () { post({ type: "vc_next" }); }, !ok)];
    var left = [];
    if (allowSkip && !ok) left.push(btn("skip", "Skip this question", "big ghost", function () { post({ type: "vc_next" }); }, !!S.take));
    foot(left, right);
  }

  function scrNames(m) {
    header("Names Senti should know", "Add up to 10 names you say often: products, people, places, tools. Senti will ask you to say each one twice.");
    if (!suggApplied && Array.isArray(S.suggestions) && !S.suggesting) {
      suggApplied = true;
      S.suggestions.forEach(function (s) {
        if (names.length < 10 && !names.some(function (x) { return x.n.toLowerCase() === s.toLowerCase(); })) names.push({ n: s, sug: true });
      });
    }
    if (S.suggesting) {
      var w = el("div", "wait"); w.appendChild(bars()); w.appendChild(el("span", null, "Looking for names in your answer")); m.appendChild(w);
    }
    var grp = el("div", "addgrp"), row = el("div", "addrow");
    var lab = el("label", "sr", "Add a name"); lab.htmlFor = "name"; grp.appendChild(lab);
    var inp = el("input", "input"); inp.id = "name"; inp.type = "text"; inp.maxLength = 60; inp.placeholder = "Type a name, then press Return";
    inp.autocomplete = "off"; inp.setAttribute("autocorrect", "off"); inp.spellcheck = false; inp.value = typed;
    inp.setAttribute("aria-describedby", "nerr ncount");
    if (nameErr) inp.setAttribute("aria-invalid", "true");
    inp.disabled = names.length >= 10;
    inp.addEventListener("input", function () { typed = inp.value; var g = document.getElementById("next"); if (g && !names.length) g.disabled = !cleanName(typed) || !!S.suggesting; if (nameErr) { nameErr = ""; var e = document.getElementById("nerr"); e.textContent = ""; inp.removeAttribute("aria-invalid"); } });
    inp.addEventListener("keydown", function (e) { if (e.key === "Enter") { e.preventDefault(); addName(); } });
    row.appendChild(inp); row.appendChild(btn("add", "Add", "big", addName, names.length >= 10));
    grp.appendChild(row);
    var err = el("p", "ferr"); err.id = "nerr"; err.setAttribute("role", "alert");
    if (nameErr) { err.appendChild(svg(G.bad)); err.appendChild(el("span", null, nameErr)); }
    grp.appendChild(err);
    var c = el("p", "count", names.length + " of 10 names" + (names.length >= 10 ? ". The list is full." : "")); c.id = "ncount"; grp.appendChild(c);
    m.appendChild(grp);
    if (names.length) {
      var ul = el("ul", "chips"); ul.setAttribute("aria-label", "Names to record");
      names.forEach(function (x, i) {
        var li = el("li", "chip" + (x.sug ? " sug" : ""));
        li.appendChild(el("span", "cn", x.n)); li.title = x.n;
        if (x.sug) li.appendChild(el("span", "sr", " (heard in your answer)"));
        var b = el("button", "x"); b.type = "button"; b.id = "rm" + i; b.setAttribute("aria-label", "Remove " + x.n); b.appendChild(svg(G.x));
        b.addEventListener("click", function () { names.splice(i, 1); render(); focusId(names.length ? "rm" + Math.min(i, names.length - 1) : "name"); say(x.n + " removed."); });
        li.appendChild(b); ul.appendChild(li);
      });
      m.appendChild(ul);
      if (names.some(function (x) { return x.sug; })) m.appendChild(el("p", null, "Names with a blue outline are ones Senti heard in your answer. Remove any you do not use."));
    }
    var go = btn("next", names.length ? "Record " + (names.length === 1 ? "1 name" : names.length + " names") : "Record names", "big primary",
      function () {
        if (cleanName(typed)) { var p = nameProblem(cleanName(typed)); if (p) { nameErr = p; render(); focusId("name"); return; } names.push({ n: cleanName(typed), sug: false }); typed = ""; }
        post({ type: "vc_names", names: names.map(function (x) { return x.n; }) });
      }, (!names.length && !cleanName(typed)) || S.suggesting);
    foot([btn("skip", "Skip names", "big ghost", function () { post({ type: "vc_names", names: [] }); })], [go]);
  }

  function scrNameTakes(m) {
    var list = arr(S.names), i = S.idx || 1, name = list[i - 1] || "";
    header("Say the sentence, with " + name, "Name " + i + " of " + list.length + ". Say it twice, the way you would in a sentence.");
    var tpl = S.nameSentence || "Next I want to talk about {name} with you.", at = tpl.indexOf("{name}");
    var q = el("p", "say"); q.id = "sentence";
    q.appendChild(document.createTextNode(tpl.slice(0, at))); q.appendChild(el("span", "nm", name)); q.appendChild(document.createTextNode(tpl.slice(at + 6)));
    m.appendChild(q);
    var ids = ["n" + i + "a", "n" + i + "b"], H = obj(S.heard);
    var next = !H[ids[0]] ? ids[0] : (!H[ids[1]] ? ids[1] : null);
    var recId = (S.take && ids.indexOf(S.take.id) >= 0) ? S.take.id : next;
    if (recId) m.appendChild(recControl(recId, recId === ids[0] ? "Record take 1" : "Record take 2"));
    var nt = notice(); if (nt) m.appendChild(nt);
    var box = el("div", "takes"); box.setAttribute("aria-label", "Takes");
    ids.forEach(function (id, k) {
      var r = el("div", "take"), h = H[id], live = S.take && S.take.id === id;
      r.appendChild(el("span", "tl", "Take " + (k + 1)));
      var b = el("div", "tb");
      if (live) b.appendChild(el("span", null, S.take.phase === "hearing" ? "Listening back" : "Recording"));
      else if (!h) b.appendChild(el("span", null, "Not recorded yet"));
      else if (!h.text) { var c = MARK[h.marker] || ["Senti could not hear that take.", "Record again."]; var s = el("span", "ts"); s.appendChild(svg(G.bad)); s.appendChild(el("span", null, c[0] + " " + c[1])); b.appendChild(s); }
      else {
        b.appendChild(el("span", "tt", h.text));
        var ok = hasName(h.text, name), v = el("span", "ts");
        v.appendChild(svg(ok ? G.ok : G.bad)); v.appendChild(el("span", null, ok ? "Written as " + name + "." : "Not written as " + name + ". The test will try to fix that."));
        b.appendChild(v);
      }
      r.appendChild(b);
      if (h && !live && !S.take && next === null) r.appendChild(btn("again" + k, "Record again", "", function () { post({ type: "vc_start", id: id }); }));
      else r.appendChild(el("span"));
      box.appendChild(r);
    });
    m.appendChild(box);
    var mic = (H[ids[0]] && H[ids[0]].marker === "__WF_MIC_DEAD__") || (H[ids[1]] && H[ids[1]].marker === "__WF_MIC_DEAD__");
    if (mic) m.appendChild(markNote("__WF_MIC_DEAD__"));
    var done = H[ids[0]] && H[ids[1]] && !S.take;
    var last = i >= list.length;
    foot([], [btn("next", last ? "Test the names" : "Next name", "big primary", function () { post({ type: "vc_next" }); }, !done)]);
  }

  function scrTesting(m) {
    header("Testing on your recordings", "This can take a few minutes.");
    var w = el("div", "wait"); w.appendChild(bars()); w.appendChild(el("span", null, "Senti is listening to your takes again.")); m.appendChild(w);
    m.appendChild(el("p", null, "For each name, Senti adds it to its vocabulary, listens to that name's takes again, and checks that none of your other recordings got worse."));
    m.appendChild(el("p", null, "Closing the window stops the test. Nothing is saved until you choose to."));
    foot([], [btn("close", "Stop and close", "big", close)]);
  }

  var OUT = {
    heard: function () { return "Senti already writes it."; },
    fix: function (r) { return "Will write " + r.name + " when it hears “" + (r.heard || r.fix) + "”."; },
    hint: function (r) { return "Will listen for " + r.name + "."; },
    "not-helped": function () { return "Senti could not learn this one from these takes."; },
    spelling: function (r) { return "Senti wrote it two ways" + (r.heard ? " (“" + r.heard + "” when you read it)" : "") + ". Check the spelling; nothing is saved for it."; },
    "no-room": function () { return "Your vocabulary is full (12 names)."; },
    dropped: function (r) { return "Left out: it made another recording worse" + (r.why ? " (" + r.why + ")" : "") + "."; },
    "not-checked": function () { return "Not checked (took too long)."; },
    "no-take": function () { return "Not tested: Senti did not hear both takes of this name."; },
    unknown: function () { return "Not tested."; }
  };
  function scrSummary(m) {
    if (S.err) {
      header(S.err === "english" ? "The voice check works in English only" : "Testing did not finish", "Nothing was saved.");
      m.appendChild(el("p", null, S.err === "english" ? "Senti's language changed while the test ran. Choose English under Dictation ▸ Language in the Senti menu and run the voice check again." : "Close this window and run the voice check again from the Senti menu. If it keeps failing, choose Troubleshooting ▸ Restart Speech Engine first."));
      foot([], [closeBtn(true)]); return;
    }
    var rows = arr(S.rows);
    if (!checkedInit) { checkedInit = true; rows.forEach(function (r) { if (r.status === "fix" || r.status === "hint") checked[r.name] = true; }); }
    var can = rows.filter(function (r) { return r.status === "fix" || r.status === "hint"; });
    header("What Senti learned", can.length ? "Choose what to keep. Saved names apply from your next dictation." : "Nothing here needs saving.");
    var ul = el("ul", "rows");
    rows.forEach(function (r, k) {
      var li = el("li", "row"), pick = r.status === "fix" || r.status === "hint";
      var text = el("div"), nm = el("span", "rn", r.name), out = el("p", "ro" + ((r.status === "dropped" || r.status === "not-helped" || r.status === "spelling") ? " warn" : ""), (OUT[r.status] || OUT.unknown)(r));
      out.id = "ro" + k;
      if (pick) {
        var cb = el("input", "cb"); cb.type = "checkbox"; cb.id = "cb" + k; cb.checked = !!checked[r.name];
        cb.setAttribute("aria-describedby", "ro" + k);
        cb.addEventListener("change", function () { checked[r.name] = cb.checked; render(); focusId("cb" + k); });
        var gc = el("span", "g"); gc.appendChild(cb); li.appendChild(gc);
        var lb = el("label"); lb.htmlFor = "cb" + k; lb.appendChild(nm);
        text.appendChild(lb); text.appendChild(out); li.appendChild(text);
      } else {
        var gs = el("span", "g"); gs.appendChild(svg(r.status === "heard" ? G.ok : (r.status === "dropped" || r.status === "not-helped") ? G.bad : G.none));
        li.appendChild(gs); text.appendChild(nm); text.appendChild(out); li.appendChild(text);
      }
      ul.appendChild(li);
    });
    m.appendChild(ul);
    if (can.length) m.appendChild(el("p", null, "Saved names go into replacements.txt, where you can change or remove them later. Senti can still mishear a name, especially in a noisy room."));
    var n = can.filter(function (r) { return checked[r.name]; }).length;
    if (!can.length) { foot([], [btn("save", "Continue", "big primary", function () { post({ type: "vc_nosave" }); })]); return; }
    var save = btn("save", S.saving ? "Saving" : (n ? "Save " + (n === 1 ? "1 name" : n + " names") : "Save"), "big primary", function () {
      post({ type: "vc_save", names: can.filter(function (r) { return checked[r.name]; }).map(function (r) { return r.name; }) });
    }, !n || S.saving);
    foot([btn("nosave", "Don’t save", "big", function () { post({ type: "vc_nosave" }); }, S.saving)], [save]);
  }

  function scrDone(m) {
    var title = "Voice check done", lede;
    if (S.err === "save") { title = "The names may not have been saved"; lede = "Senti could not confirm the save. Open replacements.txt to check, or run the voice check again."; }
    else if (S.saved > 0) lede = "Saved " + (S.saved === 1 ? "1 name" : S.saved + " names") + ". Senti uses them from your next dictation.";
    else if (S.declined) lede = "Nothing was saved.";
    else lede = "No names to test, so nothing was saved.";
    header(title, lede);
    var n = el("div", "note"); n.appendChild(svg(G.lock));
    n.appendChild(el("span", null, "Your recordings are deleted when you close this window. You can run the voice check again from the Senti menu."));
    m.appendChild(n);
    foot([], [closeBtn(true)]);
  }

  function scrError(m) {
    header("The voice check could not start", "Its engine did not answer.");
    m.appendChild(el("p", null, "Run install.sh again, then open Voice check from the Senti menu."));
    foot([], [closeBtn(true)]);
  }

  function focusId(id) { var n = document.getElementById(id); if (n) n.focus(); }
  function render() {
    if (!S) return;
    var active = document.activeElement && document.activeElement.id;
    var selS = null, selE = null;
    if (active === "name") { var ni = document.getElementById("name"); selS = ni.selectionStart; selE = ni.selectionEnd; }
    var m = document.getElementById("main"); m.textContent = "";
    if (S.err === "engine") scrError(m);
    else if (S.step === "hello") scrHello(m);
    else if (S.step === "read1") scrTake(m, "r1", "Read this sentence aloud", "Speak the way you normally do.", arr(S.sentences)[0], "Next", false);
    else if (S.step === "read2") scrTake(m, "r2", "And this one", "Speak the way you normally do.", arr(S.sentences)[1], "Next", false);
    else if (S.step === "question") scrTake(m, "q1", "What do you work on?", "Say it the way you would tell a colleague, with the names of the products, people or tools you use.", null, "Next", true);
    else if (S.step === "names") scrNames(m);
    else if (S.step === "nametakes") scrNameTakes(m);
    else if (S.step === "testing") scrTesting(m);
    else if (S.step === "summary") scrSummary(m);
    else scrDone(m);
    var moved = S.step !== prevStep || S.idx !== prevIdx;
    if (moved) { prevStep = S.step; prevIdx = S.idx; m.scrollTop = 0; focusId("title"); }
    else if (active) {
      var n = document.getElementById(active);
      if (n && !n.disabled) { n.focus(); if (active === "name" && selS != null) n.setSelectionRange(selS, selE); }
      else if (active === "rec" || active === "next") focusId(document.getElementById("next") && !document.getElementById("next").disabled ? "next" : "rec");
    }
  }
  function announce(old, nu) {
    if (!old) return;
    var ot = old.take, nt = nu.take;
    if (nt && nt.phase === "recording" && !(ot && ot.phase === "recording")) say("Recording.");
    if (ot && !nt) {
      var h = obj(nu.heard)[ot.id];
      if (h && h.text) say("Senti heard: " + h.text); else if (h) say((MARK[h.marker] || ["Senti could not hear that take."])[0]);
    }
    if (nu.step === "summary" && old.step !== "summary") say("Testing finished.");
  }

  window.senti = {
    vc: function (state) {
      var old = S; S = state || {}; gotAt = Date.now();
      if (S.step !== "summary") { checkedInit = false; checked = {}; }
      render(); announce(old, S);
    }
  };
  setInterval(function () {
    var t = document.getElementById("timer");
    if (t && S && S.take && S.take.phase === "recording") t.textContent = fmt((S.take.elapsed || 0) + (Date.now() - gotAt) / 1000);
  }, 250);
  document.addEventListener("keydown", function (e) {
    if (e.key !== " " || e.repeat) return;
    var tg = e.target, tag = tg && tg.tagName;
    if (tag === "INPUT" || tag === "TEXTAREA" || tag === "BUTTON" || tag === "SELECT") return;
    var r = document.getElementById("rec");
    if (r && !r.disabled) { e.preventDefault(); r.click(); }
  });
  document.addEventListener("contextmenu", function (e) { if (!e.target || e.target.id !== "name") e.preventDefault(); });
  document.addEventListener("dragover", function (e) { e.preventDefault(); });
  document.addEventListener("drop", function (e) { e.preventDefault(); });
  document.addEventListener("DOMContentLoaded", function () { post({ type: "vc_ready" }); });
})();
</script>
</body>
</html>
]==]

-- ── Launch/appearance ──────────────────────────────────────────────────
hs.autoLaunch(true)
hs.dockIcon(false)
-- Hide Hammerspoon's OWN menu bar icon. Senti runs inside Hammerspoon, so by
-- default the user sees two icons — Hammerspoon's hammer next to Senti's — and
-- the hammer opens a console that has nothing to do with this product. Only
-- MJShowDockIconKey was ever set, which is why the hammer survived. Setting it
-- here rather than via `defaults write` keeps it declarative: a fresh install on
-- another Mac gets the same result without a manual step.
hs.menuIcon(false)
wf.setState("idle")
wf.diagToLog()    -- diagnostics without an open ipc port
wf.sweepCache()   -- clear anything a previous session left behind (e.g. after a crash)
-- Backstop: a turn that errors out mid-flight never reaches its completion callback,
-- so sweep periodically too. Cheap (a handful of os.remove calls) and it means audio
-- and screenshots can't outlive the turn that created them by more than a minute.
if wf.sweeper then wf.sweeper:stop() end
wf.sweeper = hs.timer.doEvery(60, function()
  if wf.state == "idle" then wf.sweepCache() end
end)
-- Session files are transcripts of your speech. Expire them on the same principle as
-- the cache: keep them long enough to be useful within a work session, not forever.
if wf.sessSweeper then wf.sessSweeper:stop() end
wf.sessSweeper = hs.timer.doEvery(1800, function()
  wf.runScript({wf.SESSION, "sweep"}, "", nil)
end)
wf.runScript({wf.SESSION, "sweep"}, "", nil)   -- and once at launch
wf.loadRegistry()
-- Voice check takes left by a crash or a reload with the window open: delete them now.
if hs.fs.attributes(wf.VCDIR) then wf.vcClear("launch") end
-- First run: the voice check opens once, on a fresh install only (see wf.freshInstall), BEFORE the
-- key panel; the key panel's own first-run check then waits until the voice check window closes.
if wf.freshInstall and not wf.prefs.voicecheck_seen and hs.fs.attributes(wf.VCSH) then
  wf.prefs.voicecheck_seen = true; wf.savePrefs()
  wf.vc.autoPending = true
  wf.vcAutoTimer = hs.timer.doAfter(1.5, function()
    wf.vcAutoTimer = nil; wf.vc.autoPending = nil
    wf.openVoiceCheck(true)
    if not wf.vc.view and wf.vc.deferKeys then wf.vc.deferKeys = nil; wf.firstRunKeys(wf.keys) end
  end)
end
-- async; wf.keys stays nil (turns allowed) until it answers. On the first run with no key
-- anywhere, open the key panel once; dictation works without it, so it never reopens.
function wf.firstRunKeys(st)
  if not st or wf.prefs.panel_seen then return end
  if wf.vc.view or wf.vc.autoPending then wf.vc.deferKeys = true; return end
  for _, p in ipairs(wf.PROVIDERS) do if st.keys[p].present then return end end
  wf.prefs.panel_seen = true; wf.savePrefs()
  wf.firstRunTimer = hs.timer.doAfter(1.5, function() wf.firstRunTimer = nil; wf.openPanel() end)
end
wf.refreshKeys(wf.firstRunKeys)
wf.unmute()   -- a mute left behind by a crash or a reload mid-recording
wf.log("=== init.lua loaded ===")
-- Warm the JXA bridge (the first call costs about 90 ms, later ones about 20) off the paste path.
wf.jxaWarm = hs.timer.doAfter(5, function() pcall(hs.osascript.javascript, "1") end)
-- Say it once per launch, after the "ready" toast has cleared. On wf.* so GC keeps the timer.
wf.clashTimer = hs.timer.doAfter(8, function()
  local rival = wf.keyClash()
  if rival then
    wf.log("key clash: " .. rival .. " is running; it binds Fn and right Command by default")
    wf.notify(rival .. " is running and uses the same keys as Senti (Fn, right ⌘).\nOne press drives both. Quit one, or change its shortcuts.", 8, wf.TONE.warn)
  end
end)

-- Accessibility is what lets Senti see the hold keys and type. Without it the hotkeys
-- do nothing and nothing says why, so ask macOS to show its prompt and say it here too.
if not hs.accessibilityState() then
  wf.log("startup: Accessibility not granted")
  hs.accessibilityState(true)   -- shows the system prompt for Hammerspoon
  wf.notify("Senti needs Accessibility to type.\nSystem Settings ▸ Privacy & Security ▸\nAccessibility → turn ON Hammerspoon", 8, wf.TONE.warn)
elseif not hs.fs.attributes(wf.AUTH) then
  -- hs.task on a missing binary fails silently, so the probe below would never answer.
  wf.notify("Senti is ready, but its microphone helper is missing.\nInstall Xcode Command Line Tools, then re-run install.sh", 6, wf.TONE.warn)
else
-- Startup mic-permission probe (no prompt); nudge once if not yet authorized.
hs.task.new(wf.AUTH, function(_, out)
  out = (out or ""):gsub("%s+","")
  wf.log("startup mic probe: "..out)
  if out == "AUTHORIZED" then
    wf.micOK = true
    -- With fn_command=1 Fn is Command, which can send speech and a screenshot: never call that dictation.
    wf.notify((wf.prefs and wf.prefs.fn_command) and "Senti is ready. Hold right ⌥ to dictate." or "Senti is ready. Hold right ⌥ or Fn to dictate.", 3, wf.TONE.ok)
  else
    wf.notify("One step left: Senti menu ▸ Troubleshooting ▸ Test Microphone", 5, wf.TONE.warn)
  end
end, {"--probe"}):start()
end
