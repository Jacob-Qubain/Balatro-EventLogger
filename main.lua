----------------------------------------------------------------------
-- EVENT LOGGER
--
-- No UI. Records every decision in a Balatro run to two files per run
-- in <Balatro save folder>/BalatroRunData/ (the folder players zip up and
-- send back):
--
--   <seed>_<date>_<time>.txt    one readable line per event, for people
--   <seed>_<date>_<time>.jsonl  one JSON object per event, for programs:
--                               what happened, plus a snapshot of the game
--                               state at that moment (money, hand, deck,
--                               jokers, hands/discards left, score...)
--
-- Two things to know before editing the hooks:
--
-- 1. Most game actions are exposed as G.FUNCS.<name> - a normal Lua
--    global function, callable/overridable at runtime. Use hook_func()
--    for these.
-- 2. A few (selling a card, for example) are methods on a class table
--    instead (Card:sell_card()), not routed through G.FUNCS at all.
--    Use hook_method() for these.
--
-- How to find which one something is: search the game's own .lua
-- files (functions/button_callbacks.lua, card.lua, game.lua, etc.)
-- for the action's name. `function Class:name(...)` -> hook_method
-- with Class and "name". `G.FUNCS.name = function(...)` -> hook_func
-- with G.FUNCS and "name". Lovely writes the patched game source to
-- Mods/lovely/dump, which is the easiest place to search.
----------------------------------------------------------------------

EventLogger = {}
EventLogger.VERSION = "2.3.0"
-- Bump when the shape of the .jsonl records changes, so readers can tell
-- old logs from new ones.
EventLogger.SCHEMA = 1

-------------------
-- FILE OUTPUT --
-------------------

-- The chosen filenames are stored inside G.GAME, which Balatro writes into
-- its own save file. So continuing a run - after quitting or a crash -
-- picks the same files back up. Every time the game saves, we also store
-- how long each log was at that moment; on continue, anything logged after
-- that point is trimmed off, since the game rolled those actions back and
-- you'll redo them. That keeps the logs free of duplicates.
--
-- Everything goes in one folder inside Balatro's save folder:
--   macOS    ~/Library/Application Support/Balatro/BalatroRunData
--   Windows  %AppData%\Balatro\BalatroRunData
-- with a README telling the player what it is and how to send it.
EventLogger.LOG_DIR = "BalatroRunData"
love.filesystem.createDirectory(EventLogger.LOG_DIR)

local DATA_README = [[
This folder holds your Balatro run logs, written by the Event Logger mod.

Each run has two files named <seed>_<date>_<time>:
  .txt    a readable list of every decision you made
  .jsonl  the same events with the game state at each decision, for analysis

To share your data: zip this whole folder (BalatroRunData) and send the zip back.

The logs contain only Balatro gameplay: cards, jokers, shop items, money,
scores, the game and mod versions, and the names of other installed mods.
player_id.txt is a random code that keeps your runs together. It isn't
linked to your name or account. Delete it to get a new one.
]]

-- Random id for this player, made once and kept in player_id.txt, so runs
-- from different contributors can be kept apart without knowing who they are.
local function load_player_id()
  local path = EventLogger.LOG_DIR .. "/player_id.txt"
  local existing = love.filesystem.getInfo(path) and love.filesystem.read(path)
  existing = existing and existing:match("^%s*([%w%-]+)%s*$")
  if existing then return existing end
  local chars = "abcdefghjkmnpqrstuvwxyz23456789"
  local id = "p-"
  for _ = 1, 8 do
    local i = love.math.random(1, #chars)
    id = id .. chars:sub(i, i)
  end
  love.filesystem.write(path, id .. "\n")
  return id
end
EventLogger.PLAYER_ID = load_player_id()
love.filesystem.write(EventLogger.LOG_DIR .. "/README.txt", DATA_README)

-- Per-run logger state, stored in G.GAME so it's saved with the run:
--   file / jfile   = this run's .txt / .jsonl paths
--   bytes / jbytes = their lengths at the last game save (the resume point)
--   seq            = number of the last JSON event written
--   next_uid       = next id to hand out to a card (see EventLogger.uid)
--   seen           = shop/pack items already logged, so a reloaded shop isn't re-listed
function EventLogger.state()
  return G.GAME and G.GAME.eventlogger
end

-- True while a run's logs are open for writing (false on the main menu).
EventLogger.active = false

-- Errors in logging code are reported once each in Balatro's console
-- instead of crashing the game or spamming the log.
EventLogger.reported = {}
function EventLogger.report(msg)
  msg = tostring(msg)
  if EventLogger.reported[msg] then return end
  EventLogger.reported[msg] = true
  if sendInfoMessage then sendInfoMessage("[EventLogger] " .. msg) else print("[EventLogger] " .. msg) end
end

function EventLogger.file_size(path)
  local info = love.filesystem.getInfo(path)
  return info and info.size or 0
end

-------------------
-- JSON ENCODING --
-------------------

-- Small encoder for the .jsonl file. Keys are sorted so the output is
-- stable; tables with a __tostring metatable (big-number mods, game
-- objects) are written as strings instead of being walked.
local JSON_ESC = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
                   ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

local function json_string(s)
  return '"' .. (s:gsub('[%c"\\]', function(c)
    return JSON_ESC[c] or string.format("\\u%04x", c:byte())
  end)) .. '"'
end

local function is_array(t)
  local n = #t
  if n == 0 then return next(t) == nil end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" then return false end
    count = count + 1
  end
  return count == n
end

local function json_encode(v, depth, seen)
  local tv = type(v)
  if v == nil then
    return "null"
  elseif tv == "boolean" then
    return v and "true" or "false"
  elseif tv == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "null" end
    if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%d", v) end
    return string.format("%.10g", v)
  elseif tv == "string" then
    return json_string(v)
  elseif tv == "table" then
    local mt = getmetatable(v)
    if mt and mt.__tostring then return json_string(tostring(v)) end
    if depth > 8 or seen[v] then return "null" end
    seen[v] = true
    local out = {}
    if is_array(v) then
      for i = 1, #v do out[i] = json_encode(v[i], depth + 1, seen) end
      seen[v] = nil
      return "[" .. table.concat(out, ",") .. "]"
    end
    local items = {}
    for k, val in pairs(v) do
      local tk, tval = type(k), type(val)
      if (tk == "string" or tk == "number") and tval ~= "function" and tval ~= "userdata" and tval ~= "thread" then
        items[#items + 1] = { tostring(k), val }
      end
    end
    table.sort(items, function(a, b) return a[1] < b[1] end)
    for i, kv in ipairs(items) do out[i] = json_string(kv[1]) .. ":" .. json_encode(kv[2], depth + 1, seen) end
    seen[v] = nil
    return "{" .. table.concat(out, ",") .. "}"
  end
  return "null"
end

function EventLogger.json(v)
  return json_encode(v, 0, {})
end

-------------------------------
-- GENERIC HOOK HELPERS --
-------------------------------

-- Runs fn(...) and reports (rather than raises) any error, so a bug in
-- the logger can never take the game down with it.
local function safe(fn, ...)
  if not fn then return nil end
  local ok, res = pcall(fn, ...)
  if ok then return res end
  EventLogger.report("hook error: " .. tostring(res))
  return nil
end

local function pack(...) return { n = select("#", ...), ... } end

-- Wraps table[name] (a G.FUNCS-style global function). `before(...)` runs
-- with the original call's arguments before the real function runs and
-- may return a value to hand to `after`; `after(captured, result, ...)`
-- runs afterward with whatever `before` returned, the real function's
-- first return value, and the original arguments again. Either callback
-- can be nil.
function EventLogger.hook_func(table_ref, name, before, after)
  local original = table_ref and table_ref[name]
  if not original then
    EventLogger.report("HOOK MISSING: " .. name .. " (nothing wrapped)")
    return
  end
  table_ref[name] = function(...)
    local captured = safe(before, ...)
    local r = pack(original(...))
    safe(after, captured, r[1], ...)
    return unpack(r, 1, r.n)
  end
end

-- Same idea, but for a method on a class table (e.g. Card), where the
-- first argument is always `self`.
function EventLogger.hook_method(class_ref, name, before, after)
  local original = class_ref and class_ref[name]
  if not original then
    EventLogger.report("HOOK MISSING: " .. name .. " (nothing wrapped)")
    return
  end
  class_ref[name] = function(self, ...)
    local captured = safe(before, self, ...)
    local r = pack(original(self, ...))
    safe(after, captured, r[1], self, ...)
    return unpack(r, 1, r.n)
  end
end

-- Runs fn once all currently queued game events (card draws, etc.) have finished.
function EventLogger.after_queue(fn)
  G.E_MANAGER:add_event(Event({
    func = function()
      safe(fn)
      return true
    end
  }))
end

------------------------
-- CARD DESCRIPTIONS --
------------------------

-- Stable id per card for the whole run, so identical cards (six Kings of
-- Diamonds) can be told apart. Balatro's own sort_id restarts every time
-- the game launches, so we keep our own: stored on the card, carried
-- through the save file by the Card:save/Card:load hooks below. If a copy
-- effect duplicates a card together with its id, the copy gets a new one.
EventLogger.uid_owner = setmetatable({}, { __mode = "v" })
function EventLogger.uid(card)
  if not card then return nil end
  local id = card.el_uid
  if id then
    local owner = EventLogger.uid_owner[id]
    if owner == nil then
      EventLogger.uid_owner[id] = card
      return id
    elseif owner == card then
      return id
    end
  end
  local st = EventLogger.state()
  if not st then return nil end
  st.next_uid = (st.next_uid or 0) + 1
  card.el_uid = st.next_uid
  EventLogger.uid_owner[card.el_uid] = card
  return card.el_uid
end

EventLogger.hook_method(Card, "save", nil,
  function(captured, result, self)
    if type(result) == "table" and self.el_uid then result.el_uid = self.el_uid end
  end
)
EventLogger.hook_method(Card, "load", nil,
  function(captured, result, self, cardTable)
    if type(cardTable) == "table" and cardTable.el_uid then self.el_uid = cardTable.el_uid end
  end
)

-- Best-effort readable name for a joker/consumable/voucher/booster.
-- Tries the localized display name first, falls back to the internal name.
function EventLogger.card_name(card)
  if not card then return "?" end
  local center = card.config and card.config.center
  if center and center.key and center.set and localize then
    local ok, loc = pcall(localize, { type = "name_text", key = center.key, set = center.set })
    if ok and type(loc) == "string" and loc ~= "" and not loc:find("ERROR") then
      return loc
    end
  end
  return (card.ability and card.ability.name) or (center and center.name) or "?"
end

local function is_playing_card(card)
  local set = card and card.ability and card.ability.set
  return (set == "Default" or set == "Enhanced") and card.base and card.base.suit ~= nil
end

-- Readable name for a playing card, e.g. "Ace of Spades (Glass, foil, Red Seal)".
function EventLogger.playing_card_name(card)
  if not card then return "?" end
  if not (card.base and card.base.value and card.base.suit) then
    return EventLogger.card_name(card)
  end
  local name = card.base.value .. " of " .. card.base.suit
  local extras = {}
  local center = card.config and card.config.center
  if center and center.set == "Enhanced" then
    extras[#extras + 1] = (EventLogger.card_name(card):gsub(" Card$", ""))
  end
  if card.edition and card.edition.type then extras[#extras + 1] = card.edition.type end
  if card.seal then extras[#extras + 1] = card.seal .. " Seal" end
  if card.debuff then extras[#extras + 1] = "debuffed" end
  if card.facing == "back" then extras[#extras + 1] = "face down" end
  if #extras > 0 then name = name .. " (" .. table.concat(extras, ", ") .. ")" end
  return name
end

-- Any card, for the text log: playing cards by rank/suit, everything else
-- by name with its edition, e.g. "Blueprint [negative]".
function EventLogger.any_name(card)
  if is_playing_card(card) then return EventLogger.playing_card_name(card) end
  local s = EventLogger.card_name(card)
  if card and card.edition and card.edition.type then s = s .. " [" .. card.edition.type .. "]" end
  return s
end

-- "A, B, C" from a list of cards using the given naming function.
function EventLogger.list(cards, namer)
  namer = namer or EventLogger.any_name
  local names = {}
  for _, c in ipairs(cards or {}) do names[#names + 1] = namer(c) end
  return #names > 0 and table.concat(names, ", ") or "(none)"
end

-- Cards sorted left-to-right as they appear on screen.
function EventLogger.sorted_by_position(cards)
  local copy = {}
  for i, c in ipairs(cards or {}) do copy[i] = c end
  table.sort(copy, function(a, b) return (a.T and a.T.x or 0) < (b.T and b.T.x or 0) end)
  return copy
end

-- Numbers/strings/booleans from a table, one level deep (joker counters
-- such as Ride the Bus's mult or Ice Cream's chips live in ability.extra).
local function plain_values(t)
  if type(t) ~= "table" then
    local tt = type(t)
    return (tt == "number" or tt == "string" or tt == "boolean") and t or nil
  end
  local out, any = {}, false
  for k, v in pairs(t) do
    local tv = type(v)
    if type(k) == "string" and (tv == "number" or tv == "string" or tv == "boolean") then
      out[k] = v
      any = true
    end
  end
  return any and out or nil
end

-- Structured description of a card for the .jsonl file. Only fields that
-- apply are included.
function EventLogger.card_data(card)
  if not card then return nil end
  local d = { id = EventLogger.uid(card) }
  local ab = card.ability or {}
  local center = card.config and card.config.center
  if card.edition and card.edition.type then d.edition = card.edition.type end
  if card.debuff then d.debuffed = true end
  if is_playing_card(card) then
    d.type = "playing"
    d.rank = card.base.value
    d.suit = card.base.suit
    if center and center.set == "Enhanced" then d.enhancement = center.key end
    if card.seal then d.seal = card.seal end
    if card.facing == "back" then d.face_down = true end
    if (ab.perma_bonus or 0) ~= 0 then d.bonus_chips = ab.perma_bonus end
    return d
  end
  d.key = center and center.key
  d.name = EventLogger.card_name(card)
  d.set = ab.set
  if ab.set == "Joker" then
    d.type = "joker"
    d.rarity = center and center.rarity
    d.sell_value = card.sell_cost
    if ab.eternal then d.eternal = true end
    if ab.perishable then d.perishable_rounds_left = ab.perish_tally end
    if ab.rental then d.rental = true end
    local values = {}
    if type(ab.mult) == "number" and ab.mult ~= 0 then values.mult = ab.mult end
    if type(ab.x_mult) == "number" and ab.x_mult ~= 1 then values.x_mult = ab.x_mult end
    if type(ab.t_chips) == "number" and ab.t_chips ~= 0 then values.chips = ab.t_chips end
    if ab.extra ~= nil then values.extra = plain_values(ab.extra) end
    if next(values) then d.values = values end
  elseif ab.consumeable then
    d.type = "consumable"
    d.sell_value = card.sell_cost
  elseif ab.set == "Voucher" then
    d.type = "voucher"
  elseif ab.set == "Booster" then
    d.type = "pack"
  else
    d.type = string.lower(tostring(ab.set or "other"))
  end
  return d
end

function EventLogger.cards_data(cards)
  local out = {}
  for _, c in ipairs(cards or {}) do out[#out + 1] = EventLogger.card_data(c) end
  return out
end

-- Shop/pack item with its price.
local function item_data(card, with_cost)
  local d = EventLogger.card_data(card)
  if d and with_cost then d.cost = card.cost end
  return d
end

----------------------
-- STATE SNAPSHOTS --
----------------------

local STATE_NAMES
local function state_name(s)
  if not STATE_NAMES then
    STATE_NAMES = {}
    for k, v in pairs(G.STATES or {}) do STATE_NAMES[v] = k end
  end
  return STATE_NAMES[s] or tostring(s)
end

-- Sorts cards by rank then suit, so the draw pile's contents can be
-- recorded without revealing the order the cards will come out in.
local RANK_ORDER = { ["2"] = 2, ["3"] = 3, ["4"] = 4, ["5"] = 5, ["6"] = 6, ["7"] = 7, ["8"] = 8, ["9"] = 9,
                     ["10"] = 10, Jack = 11, Queen = 12, King = 13, Ace = 14 }
local function hidden_order(cards)
  local copy = {}
  for i, c in ipairs(cards or {}) do copy[i] = c end
  table.sort(copy, function(a, b)
    local ra = RANK_ORDER[a.base and a.base.value or ""] or 0
    local rb = RANK_ORDER[b.base and b.base.value or ""] or 0
    if ra ~= rb then return ra > rb end
    local sa, sb = tostring(a.base and a.base.suit), tostring(b.base and b.base.suit)
    if sa ~= sb then return sa < sb end
    return (EventLogger.uid(a) or 0) < (EventLogger.uid(b) or 0)
  end)
  return copy
end

-- What the player can see at this moment. `full` adds the bigger pieces
-- (remaining deck, hand levels, vouchers, tags) for decision points.
function EventLogger.snapshot(full)
  local g = G.GAME
  local s = {
    phase = state_name(G.STATE),
    money = g.dollars,
    ante = g.round_resets and g.round_resets.ante,
    round = g.round,
  }
  local cr = g.current_round
  if cr then
    s.hands_left = cr.hands_left
    s.discards_left = cr.discards_left
    s.reroll_cost = cr.reroll_cost
  end
  if g.facing_blind and g.blind and (g.blind.chips or 0) > 0 then
    s.blind = {
      name = g.blind.name,
      key = g.blind.config and g.blind.config.blind and g.blind.config.blind.key,
      target = g.blind.chips,
      boss = g.blind.boss and true or nil,
      disabled = g.blind.disabled and true or nil,
    }
    s.score = g.chips
  end
  if G.hand then
    s.hand = EventLogger.cards_data(EventLogger.sorted_by_position(G.hand.cards))
    s.hand_size = G.hand.config and G.hand.config.card_limit
  end
  if G.deck then s.deck_count = #G.deck.cards end
  if G.jokers then
    s.jokers = EventLogger.cards_data(G.jokers.cards)
    s.joker_slots = G.jokers.config and G.jokers.config.card_limit
  end
  if G.consumeables then
    s.consumables = EventLogger.cards_data(G.consumeables.cards)
    s.consumable_slots = G.consumeables.config and G.consumeables.config.card_limit
  end
  if full then
    if G.deck then s.deck = EventLogger.cards_data(hidden_order(G.deck.cards)) end
    if G.discard then s.discard_pile = EventLogger.cards_data(G.discard.cards) end
    local levels = {}
    for name, h in pairs(g.hands or {}) do
      levels[name] = { level = h.level, chips = h.chips, mult = h.mult, played = h.played }
    end
    s.hand_levels = levels
    local vouchers = {}
    for k, v in pairs(g.used_vouchers or {}) do if v then vouchers[#vouchers + 1] = k end end
    table.sort(vouchers)
    s.vouchers = vouchers
    local tags = {}
    for _, t in ipairs(g.tags or {}) do tags[#tags + 1] = { key = t.key, name = t.name } end
    s.tags = tags
    s.interest_cap = g.interest_cap
    s.skips = g.skips
  end
  return s
end

---------------------
-- WRITING EVENTS --
---------------------

-- Writes one event: a readable line to the .txt (when `text` is given)
-- and a JSON record to the .jsonl. `data` holds what happened; the state
-- snapshot is added automatically, in full when `full` is true.
function EventLogger.event(kind, text, data, full)
  local st = EventLogger.state()
  if not (EventLogger.active and st and st.file) then return end
  local g = G.GAME
  local ante = g.round_resets and g.round_resets.ante
  if text then
    local ok, err = pcall(function()
      local prefix = "[" .. os.date("%H:%M:%S") .. "]" .. (ante and (" [Ante " .. ante .. "]") or "")
        .. " [$" .. tostring(g.dollars) .. "]"
      love.filesystem.append(st.file, prefix .. " " .. text .. "\n")
    end)
    if not ok then EventLogger.report("text log error: " .. tostring(err)) end
  end
  if st.jfile then
    st.seq = (st.seq or 0) + 1
    local record = {
      seq = st.seq,
      kind = kind,
      time = os.date("%Y-%m-%dT%H:%M:%S"),
      clock = love.timer and love.timer.getTime() or nil,
      data = data,
    }
    local ok, snap = pcall(EventLogger.snapshot, full)
    record.state = ok and snap or { error = tostring(snap) }
    local ok2, line = pcall(EventLogger.json, record)
    if ok2 then
      love.filesystem.append(st.jfile, line .. "\n")
    else
      EventLogger.report("json log error: " .. tostring(line))
    end
  end
end

-- Kept for anything that still wants to write a plain line.
function EventLogger.log(line)
  EventLogger.event("note", line, { text = line })
end

--------------------------------------------------------
-- EVENT SUBSCRIPTIONS - add/remove/edit freely below --
--------------------------------------------------------

-- Blind details from the prototype table (G.P_BLINDS), for the choice screen.
local function blind_option(slot)
  local rr = G.GAME.round_resets
  local key = rr.blind_choices and rr.blind_choices[slot]
  local proto = key and G.P_BLINDS and G.P_BLINDS[key]
  if not proto then return nil end
  local target
  pcall(function()
    target = get_blind_amount(rr.ante) * proto.mult * G.GAME.starting_params.ante_scaling
  end)
  local tag_key = rr.blind_tags and rr.blind_tags[slot]
  local tag = tag_key and G.P_TAGS and G.P_TAGS[tag_key]
  return {
    slot = slot,
    key = key,
    name = proto.name,
    target = target,
    reward = proto.dollars,
    status = rr.blind_states and rr.blind_states[slot],
    skip_tag = tag_key and { key = tag_key, name = tag and tag.name or tag_key } or nil,
  }
end

-- Selecting (playing) a blind.
EventLogger.hook_func(G.FUNCS, "select_blind", nil,
  function(captured, result, e)
    local blind = e and e.config and e.config.ref_table
    local slot = G.GAME.blind_on_deck
    EventLogger.cashout_rows = {}
    EventLogger.event("select_blind", "SELECT BLIND " .. ((blind and blind.name) or ""),
      { slot = slot, blind = blind and blind.name, key = blind and blind.key }, true)
  end
)

-- The blind being set up for play: its target score and reward. The game
-- does this in Blind:set_blind, a few queued events after select_blind, and
-- fills in name/chips/dollars synchronously there. Calls with no blind (the
-- reset at run start) or with `reset` aren't a new blind, and a continued
-- round is restored with Blind:load instead, so neither is logged.
EventLogger.hook_method(Blind, "set_blind", nil,
  function(captured, result, self, blind, reset)
    if reset or not (blind and blind.name and blind.name ~= "") then return end
    EventLogger.event("blind_start",
      "BLIND " .. tostring(self.name) .. ": score " .. tostring(self.chips) .. " to win, reward $" .. tostring(self.dollars),
      {
        blind = self.name,
        key = blind.key,
        target = self.chips,
        reward = self.dollars,
        boss = self.boss and true or false,
        full_deck = EventLogger.cards_data(hidden_order(G.playing_cards)),
      }, true)
  end
)

-- Skipping a blind, and the tag it pays out.
EventLogger.hook_func(G.FUNCS, "skip_blind",
  function(e)
    local slot = G.GAME.blind_on_deck or "Small"
    return blind_option(slot) or { slot = slot }
  end,
  function(opt)
    if not opt then return end
    local tag = opt.skip_tag and opt.skip_tag.name
    EventLogger.event("skip_blind", "SKIP BLIND " .. tostring(opt.name or opt.slot) .. (tag and (" for " .. tag) or ""),
      { slot = opt.slot, blind = opt.name, key = opt.key, tag = opt.skip_tag }, true)
  end
)

-- Director's Cut / Retcon boss reroll.
if G.FUNCS.reroll_boss then
  EventLogger.hook_func(G.FUNCS, "reroll_boss",
    function() return G.GAME.round_resets.blind_choices and G.GAME.round_resets.blind_choices.Boss end,
    function(old_key)
      EventLogger.after_queue(function()
        local new = blind_option("Boss")
        EventLogger.event("reroll_boss", "REROLL BOSS -> " .. tostring(new and new.name),
          { from = old_key, to = new }, true)
      end)
    end
  )
end

-- Drawing cards to hand. The actual draws happen in queued events, so we
-- snapshot the hand before and diff it once the queue has caught up.
EventLogger.hook_func(G.FUNCS, "draw_from_deck_to_hand",
  function(e)
    local before = {}
    for _, c in ipairs(G.hand and G.hand.cards or {}) do before[c] = true end
    return before
  end,
  function(before)
    if not before then return end
    EventLogger.after_queue(function()
      local drawn = {}
      for _, c in ipairs(G.hand and G.hand.cards or {}) do
        if not before[c] then drawn[#drawn + 1] = c end
      end
      if #drawn == 0 then return end
      EventLogger.event("draw",
        "DRAW " .. EventLogger.list(drawn) .. "\n"
          .. "        HAND " .. EventLogger.list(EventLogger.sorted_by_position(G.hand.cards)),
        { cards = EventLogger.cards_data(drawn) })
    end)
  end
)

-- Playing a hand. Logged before the real function moves the cards out, so
-- the snapshot shows the hand the choice was made from.
EventLogger.hook_func(G.FUNCS, "play_cards_from_highlighted",
  function(e)
    if (G.play and G.play.cards[1]) or not (G.hand and G.hand.highlighted[1]) then return end
    local cards = EventLogger.sorted_by_position(G.hand.highlighted)
    local ok, hand_type = pcall(G.FUNCS.get_poker_hand_info, cards)
    hand_type = ok and hand_type or nil
    EventLogger.event("play",
      "PLAY" .. (hand_type and (" [" .. tostring(hand_type) .. "]") or "") .. " " .. EventLogger.list(cards),
      { cards = EventLogger.cards_data(cards), hand_type = hand_type }, true)
  end
)

-- The result of a played hand. Balatro works the score out synchronously
-- inside evaluate_play (the animations are queued), so right afterwards
-- the globals hand_chips and mult hold the final values and
-- SMODS.last_hand_score the points it added.
EventLogger.hook_func(G.FUNCS, "evaluate_play", nil,
  function()
    local score = SMODS and SMODS.last_hand_score
    if score == nil and hand_chips and mult then score = hand_chips * mult end
    local before = G.GAME.chips or 0
    local target = G.GAME.blind and G.GAME.blind.chips
    local total = (type(score) == "number" and type(before) == "number") and (before + math.floor(score)) or nil
    local scoring = SMODS and SMODS.last_hand and SMODS.last_hand.scoring_hand
    EventLogger.event("score",
      "SCORE " .. tostring(G.GAME.last_hand_played) .. ": " .. tostring(hand_chips) .. " chips x "
        .. tostring(mult) .. " mult = " .. tostring(score)
        .. " (" .. tostring(total) .. " / " .. tostring(target) .. ")",
      {
        hand_type = G.GAME.last_hand_played,
        chips = hand_chips,
        mult = mult,
        score = score,
        total_before = before,
        total_after = total,
        target = target,
        scoring_cards = EventLogger.cards_data(scoring),
      })
  end
)

-- Discarding. `hook` is set when the game forces the discard (The Hook blind).
EventLogger.hook_func(G.FUNCS, "discard_cards_from_highlighted",
  function(e, hook)
    if not (G.hand and G.hand.highlighted[1]) then return end
    local cards = EventLogger.sorted_by_position(G.hand.highlighted)
    EventLogger.event("discard", (hook and "FORCED DISCARD " or "DISCARD ") .. EventLogger.list(cards),
      { cards = EventLogger.cards_data(cards), forced = hook and true or false }, not hook)
  end
)

-- End of a round: won, lost, or saved (Mr. Bones). end_round decides in a
-- queued event, so read the result once that has run.
EventLogger.hook_func(_G, "end_round", nil,
  function()
    EventLogger.cashout_rows = {}
    EventLogger.after_queue(function()
      local g = G.GAME
      local score, target = g.chips or 0, g.blind and g.blind.chips or 0
      local result = score >= target and "won" or (G.STATE == G.STATES.GAME_OVER and "lost" or "saved")
      EventLogger.event("round_end",
        "ROUND " .. string.upper(result) .. " " .. tostring(g.blind and g.blind.name) .. ": "
          .. tostring(score) .. " / " .. tostring(target),
        {
          result = result,
          blind = g.blind and g.blind.name,
          score = score,
          target = target,
          hands_left = g.current_round and g.current_round.hands_left,
          discards_left = g.current_round and g.current_round.discards_left,
        })
    end)
  end
)

-- Each line of the cash-out screen (blind reward, hands left, interest,
-- jokers, tags) goes through add_round_eval_row; collect them for CASH OUT.
EventLogger.cashout_rows = {}
EventLogger.hook_func(_G, "add_round_eval_row",
  function(config)
    if type(config) ~= "table" or config.name == "bottom" then return end
    local row = { name = config.name, dollars = config.dollars }
    if config.card then row.source = EventLogger.card_name(config.card) end
    if config.disp then row.count = config.disp end
    table.insert(EventLogger.cashout_rows, row)
  end
)

EventLogger.hook_func(G.FUNCS, "cash_out",
  function() return G.GAME.dollars end,
  function(before)
    local rows = EventLogger.cashout_rows or {}
    EventLogger.cashout_rows = {}
    EventLogger.after_queue(function()
      local parts = {}
      for _, r in ipairs(rows) do
        parts[#parts + 1] = tostring(r.source or r.name) .. " $" .. tostring(r.dollars)
      end
      local earned = (type(before) == "number") and (G.GAME.dollars - before) or nil
      EventLogger.event("cash_out",
        "CASH OUT +$" .. tostring(earned) .. (#parts > 0 and (" (" .. table.concat(parts, ", ") .. ")") or "")
          .. " now $" .. tostring(G.GAME.dollars),
        { earned = earned, rows = rows, money = G.GAME.dollars })
    end)
  end
)

-- Buying a joker/consumable/playing card from the shop. The money is taken
-- inside a queued event, so read the price up front. Returns false when
-- there's no room, in which case nothing was bought.
EventLogger.hook_func(G.FUNCS, "buy_from_shop",
  function(e)
    local card = e and e.config and e.config.ref_table
    if not card then return end
    return { card = card, data = item_data(card, true), cost = card.cost,
             use = e.config.id == "buy_and_use" }
  end,
  function(captured, result)
    if captured and result ~= false then
      -- "Buy & use" also logs a USE line afterward via the use_card hook.
      EventLogger.event("buy", "BUY " .. EventLogger.any_name(captured.card) .. " for $" .. tostring(captured.cost),
        { item = captured.data, cost = captured.cost, and_use = captured.use }, true)
    end
  end
)

-- Vouchers and booster packs are bought through use_card, as are
-- consumable uses and picks from opened packs.
EventLogger.hook_func(G.FUNCS, "use_card",
  function(e)
    local card = e and e.config and e.config.ref_table
    if not card then return end
    local name = EventLogger.any_name(card)
    local targets = (G.hand and G.hand.highlighted[1]) and EventLogger.sorted_by_position(G.hand.highlighted) or nil
    local on = targets and (" on " .. EventLogger.list(targets)) or ""
    local target_data = targets and EventLogger.cards_data(targets) or nil
    if card.area == G.shop_vouchers then
      EventLogger.event("buy", "BUY Voucher " .. name .. " for $" .. tostring(card.cost),
        { item = item_data(card, true), cost = card.cost }, true)
    elseif card.area == G.shop_booster then
      EventLogger.event("buy", "BUY " .. name .. " for $" .. tostring(card.cost),
        { item = item_data(card, true), cost = card.cost }, true)
    elseif card.area and card.area == G.pack_cards then
      local consumable = card.ability and card.ability.consumeable
      EventLogger.event("pick", "PICK FROM PACK " .. name .. (consumable and on or ""),
        { item = item_data(card), targets = consumable and target_data or nil }, true)
    elseif card.ability and card.ability.consumeable then
      EventLogger.event("use", "USE " .. name .. on, { item = item_data(card), targets = target_data }, true)
    end
  end
)

EventLogger.hook_func(G.FUNCS, "skip_booster", nil,
  function() EventLogger.event("skip_pack", "SKIP PACK", {}, true) end
)

EventLogger.hook_func(G.FUNCS, "reroll_shop",
  function()
    return G.GAME.current_round.reroll_cost
  end,
  function(cost)
    EventLogger.event("reroll", "REROLL for $" .. tostring(cost), { cost = cost }, true)
  end
)

-- Selling a card. Class-method style: Card:sell_card() is a method on
-- the Card class, not a G.FUNCS entry.
EventLogger.hook_method(Card, "sell_card",
  function(self)
    local st = EventLogger.state()
    if st then st.sold = st.sold or {}; st.sold[EventLogger.uid(self)] = true end
    EventLogger.event("sell", "SELL " .. EventLogger.any_name(self) .. " for $" .. tostring(self.sell_cost),
      { item = item_data(self), price = self.sell_cost }, true)
  end
)

-------------------------------------------------------------
-- RUN TRACKING - which files to write to, and resuming
-------------------------------------------------------------

-- Trims `path` back to `bytes` long (the last save point).
local function trim_to(path, bytes)
  if not (path and bytes) then return 0 end
  local size = EventLogger.file_size(path)
  if size > bytes then
    love.filesystem.write(path, love.filesystem.read(path, bytes) or "")
    return size - bytes
  end
  return 0
end

-- Game, loader and mod versions, so a log can be traced to the exact
-- setup that produced it (mods that change gameplay change the data).
local function environment()
  local env = { mod_version = EventLogger.VERSION, schema = EventLogger.SCHEMA,
                game_version = G.VERSION, smods_version = MODDED_VERSION }
  local mods = {}
  if SMODS and SMODS.Mods then
    for id, m in pairs(SMODS.Mods) do
      if type(m) == "table" and m.can_load and not m.disabled then
        mods[#mods + 1] = { id = tostring(m.id or id), name = m.name, version = m.version and tostring(m.version) }
      end
    end
    table.sort(mods, function(a, b) return a.id < b.id end)
  end
  env.mods = mods
  env.player_id = EventLogger.PLAYER_ID
  env.profile = G.SETTINGS and G.SETTINGS.profile
  return env
end

-- Balatro keeps one saved run per profile (1-3), and starting a new run
-- overwrites it, so an unfinished run can never be continued once its profile
-- starts another. BalatroRunData/current_run_<profile>.txt names the log of the
-- run that profile's save holds, and is cleared when that run is won or lost.
-- If a new run starts while it still names a run, that run was abandoned: its
-- log gets a final run_end event saying so.
local function pointer_path()
  return EventLogger.LOG_DIR .. "/current_run_" .. tostring(G.SETTINGS and G.SETTINGS.profile or 1) .. ".txt"
end

local function set_current_run(jfile)
  love.filesystem.write(pointer_path(), jfile and (jfile .. "\n") or "")
end

local function close_abandoned_run(new_jfile)
  local path = pointer_path()
  local old = love.filesystem.getInfo(path) and love.filesystem.read(path)
  old = old and old:match("^%s*(.-)%s*$")
  if not old or old == "" or old == new_jfile or not love.filesystem.getInfo(old) then return end
  local content = love.filesystem.read(old) or ""
  local last_line = content:match("([^\n]+)\n*$") or ""
  local last_seq = tonumber(last_line:match('"seq":(%d+),"state"')) or 0
  local record = {
    seq = last_seq + 1, kind = "run_end", time = os.date("%Y-%m-%dT%H:%M:%S"),
    data = { outcome = "abandoned", reason = "a new run was started on the same profile, replacing this run's save",
             replaced_by = new_jfile },
  }
  love.filesystem.append(old, EventLogger.json(record) .. "\n")
  local txt = old:gsub("%.jsonl$", "") .. ".txt"
  if love.filesystem.getInfo(txt) then
    love.filesystem.append(txt, "[" .. os.date("%H:%M:%S") .. "] === RUN ABANDONED (a new run replaced its save) ===\n")
  end
end

EventLogger.hook_method(Game, "start_run",
  function()
    -- Every card in the new (or reloaded) run is a fresh object; forget the
    -- previous run's cards so reloaded cards keep their saved ids.
    EventLogger.active = false
    EventLogger.uid_owner = setmetatable({}, { __mode = "v" })
  end,
  function(captured, result, self, args)
    EventLogger.last = {}
    EventLogger.cashout_rows = {}
    local g = G.GAME
    local st = EventLogger.state()
    local resumed = args and args.savetext
    if st and st.file and resumed then
      -- Continuing a run: drop anything logged after the last save.
      local legacy = not st.jfile
      st.jfile = st.jfile or st.file:gsub("%.txt$", "") .. ".jsonl"
      -- Runs started before 2.1 logged to runs/; move them into LOG_DIR so
      -- everything a player sends back is in one folder.
      if st.file:sub(1, #EventLogger.LOG_DIR + 1) ~= EventLogger.LOG_DIR .. "/" then
        for _, key in ipairs({ "file", "jfile" }) do
          local old = st[key]
          local new = EventLogger.LOG_DIR .. "/" .. (old:match("([^/]+)$") or old)
          if love.filesystem.getInfo(old) then
            love.filesystem.write(new, love.filesystem.read(old) or "")
            love.filesystem.remove(old)
          end
          st[key] = new
        end
      end
      local dropped = trim_to(st.file, st.bytes)
      local jdropped = legacy and 0 or trim_to(st.jfile, st.jbytes)
      set_current_run(st.jfile)
      EventLogger.active = true
      EventLogger.event("run_continue", "=== CONTINUED RUN ===",
        { dropped_text_bytes = dropped, dropped_json_bytes = jdropped,
          structured_log_started_mid_run = legacy or nil, environment = environment() }, true)
    else
      -- New run (or a run started before this mod version): new files.
      local seed = tostring(g.pseudorandom and g.pseudorandom.seed or "noseed"):gsub("[^%w]", "")
      local base = EventLogger.LOG_DIR .. "/" .. seed .. "_" .. os.date("%Y-%m-%d_%H-%M-%S")
      st = { file = base .. ".txt", jfile = base .. ".jsonl", seen = {}, seq = 0 }
      g.eventlogger = st
      local ok, err = pcall(close_abandoned_run, st.jfile)
      if not ok then EventLogger.report("couldn't mark the previous run abandoned: " .. tostring(err)) end
      set_current_run(st.jfile)
      EventLogger.active = true
      local deck = g.selected_back and g.selected_back.name or "?"
      local deck_key
      pcall(function() deck_key = g.selected_back.effect.center.key end)
      EventLogger.event("run_start",
        "=== " .. (resumed and "RUN (logging started mid-run)" or "NEW RUN") .. " ===\n"
          .. "        Seed " .. seed .. " | Deck " .. deck .. " | Stake " .. tostring(g.stake)
          .. (g.challenge and (" | Challenge " .. tostring(g.challenge)) or "")
          .. (g.seeded and " | seeded" or ""),
        {
          seed = seed,
          seeded = g.seeded and true or false,
          deck = deck,
          deck_key = deck_key,
          stake = g.stake,
          challenge = g.challenge,
          win_ante = g.win_ante,
          started_mid_run = resumed and true or nil,
          environment = environment(),
        }, true)
    end
    st.seen = st.seen or {}
    st.bytes = EventLogger.file_size(st.file)
    st.jbytes = EventLogger.file_size(st.jfile)
    EventLogger.log_hand_on_resume = resumed and true or nil
  end
)

-- Record the resume point every time the game saves the run.
EventLogger.hook_func(_G, "save_run",
  function()
    local st = EventLogger.state()
    if st and st.file then
      st.bytes = EventLogger.file_size(st.file)
      if st.jfile then st.jbytes = EventLogger.file_size(st.jfile) end
    end
  end
)

-------------------------------------------------------------
-- PER-FRAME WATCHERS - things with no single function to hook
-------------------------------------------------------------

-- New shop items (on entering the shop, after rerolls), booster pack
-- contents, the blind choice screen, and changes to jokers, consumables,
-- tags, vouchers and hand levels come from many places, so they're found
-- by checking a few times a second.
EventLogger.last = {}

local function item_key(c)
  local center = c.config and c.config.center
  return tostring(center and center.key or "?") .. "#" .. tostring(EventLogger.uid(c))
end

-- Items in `areas` not logged yet this shop visit / pack.
local function new_items(st, areas)
  local cards = {}
  for _, area in ipairs(areas) do
    for _, c in ipairs(area and area.cards or {}) do
      local key = item_key(c)
      if not st.seen[key] then
        st.seen[key] = true
        cards[#cards + 1] = c
      end
    end
  end
  return cards
end

-- Logs `kind` when signature(value) changes (not on the first look, unless
-- the value isn't empty then).
local function watch_value(kind, value, signature, emit)
  local sig = signature(value)
  local prev = EventLogger.last[kind]
  if sig ~= prev then
    EventLogger.last[kind] = sig
    if prev ~= nil or (sig ~= "" and sig ~= "(none)") then emit(value, sig) end
  end
end

-- Every number/string/flag a Joker keeps in its ability table, flattened
-- (extra.chips for Ice Cream, extra.h_size for Turtle Bean, mult for Popcorn,
-- x_mult for Ramen, extra for Seltzer's hands left...). Only changes are logged,
-- so values that never change cost nothing.
local function joker_values(card)
  local ab, out = card.ability or {}, {}
  local function add(prefix, t)
    for k, v in pairs(t) do
      local tv = type(v)
      if type(k) == "string" and (tv == "number" or tv == "string" or tv == "boolean") then out[prefix .. k] = v end
    end
  end
  add("", ab)
  if type(ab.extra) == "table" then add("extra.", ab.extra) end
  return out
end

local function fmt_value(v)
  if type(v) == "number" and v ~= math.floor(v) then return string.format("%.2f", v) end
  return tostring(v)
end

-- Logs each Joker whose values changed since the last look (food Jokers
-- running down, scaling Jokers growing, countdowns), and each Joker that left
-- without being sold (eaten, destroyed, gone extinct).
local function watch_joker_values(st)
  local prev, now = EventLogger.last.joker_values, {}
  for _, c in ipairs(G.jokers.cards) do
    local id = EventLogger.uid(c)
    local entry = { name = EventLogger.card_name(c), values = joker_values(c) }
    now[id] = entry
    local before = prev and prev[id]
    if before then
      local changes, parts, keys = {}, {}, {}
      for k, v in pairs(entry.values) do if before.values[k] ~= v then keys[#keys + 1] = k end end
      for k in pairs(before.values) do if entry.values[k] == nil then keys[#keys + 1] = k end end
      table.sort(keys)
      for _, k in ipairs(keys) do
        local from, to = before.values[k], entry.values[k]
        changes[k] = { from = from, to = to }
        parts[#parts + 1] = k:gsub("^extra%.", "") .. " " .. fmt_value(from) .. " -> " .. fmt_value(to)
      end
      if #keys > 0 then
        EventLogger.event("joker_value", "JOKER " .. entry.name .. ": " .. table.concat(parts, ", "),
          { joker = EventLogger.card_data(c), changes = changes })
      end
    end
  end
  if prev then
    for id, entry in pairs(prev) do
      if not now[id] then
        if st.sold and st.sold[id] then
          st.sold[id] = nil
        else
          EventLogger.event("joker_gone", "JOKER GONE " .. entry.name .. " (destroyed, not sold)",
            { id = id, name = entry.name, last_values = entry.values })
        end
      end
    end
  end
  EventLogger.last.joker_values = now
end

-- Hand size, hands and discards per round, and slots, which Jokers (Turtle
-- Bean, Juggler, Troubadour, Merry Andy...), Vouchers, Boss Blinds (The
-- Manacle) and Spectral cards change.
local function watch_limits()
  local g = G.GAME
  local rr = g.round_resets or {}
  local now = {
    hand_size = G.hand and G.hand.config and G.hand.config.card_limit,
    hands_per_round = rr.hands,
    discards_per_round = rr.discards,
    joker_slots = G.jokers and G.jokers.config and G.jokers.config.card_limit,
    consumable_slots = G.consumeables and G.consumeables.config and G.consumeables.config.card_limit,
  }
  local labels = { hand_size = "HAND SIZE", hands_per_round = "HANDS PER ROUND", discards_per_round = "DISCARDS PER ROUND",
                   joker_slots = "JOKER SLOTS", consumable_slots = "CONSUMABLE SLOTS" }
  local prev = EventLogger.last.limits
  if prev then
    for _, k in ipairs({ "hand_size", "hands_per_round", "discards_per_round", "joker_slots", "consumable_slots" }) do
      if prev[k] ~= nil and now[k] ~= nil and prev[k] ~= now[k] then
        EventLogger.event("limit_change", labels[k] .. " " .. tostring(prev[k]) .. " -> " .. tostring(now[k]),
          { limit = k, from = prev[k], to = now[k] })
      end
    end
  end
  EventLogger.last.limits = now
end

function EventLogger.watch()
  local st = EventLogger.state()
  if not (EventLogger.active and st and st.file and G.STAGE == G.STAGES.RUN) then return end
  local g = G.GAME

  -- Forget seen items once we're definitely out of the shop/pack.
  if (G.STATE == G.STATES.BLIND_SELECT or G.STATE == G.STATES.SELECTING_HAND) and next(st.seen) then
    st.seen = {}
  end

  -- Blind choice screen: what's on offer before select/skip.
  if G.STATE == G.STATES.BLIND_SELECT and G.blind_select and g.blind_on_deck then
    local rr = g.round_resets
    local key = tostring(rr.ante) .. ":" .. tostring(g.blind_on_deck) .. ":" .. tostring(rr.blind_choices and rr.blind_choices.Boss)
    if st.choice_key ~= key then
      st.choice_key = key
      local options = {}
      local parts = {}
      for _, slot in ipairs({ "Small", "Big", "Boss" }) do
        local o = blind_option(slot)
        if o then
          options[#options + 1] = o
          parts[#parts + 1] = tostring(o.name) .. " (" .. tostring(o.target) .. ", $" .. tostring(o.reward)
            .. (o.skip_tag and (", skip: " .. o.skip_tag.name) or "") .. ")"
        end
      end
      EventLogger.event("blind_choice", "BLIND CHOICE (up next: " .. tostring(g.blind_on_deck) .. ") " .. table.concat(parts, ", "),
        { on_deck = g.blind_on_deck, options = options }, true)
    end
  end

  -- Shop contents
  if G.STATE == G.STATES.SHOP then
    local items = new_items(st, { G.shop_jokers, G.shop_vouchers, G.shop_booster })
    if #items > 0 then
      local labels, data = {}, {}
      for i, c in ipairs(items) do
        labels[i] = EventLogger.any_name(c) .. " ($" .. tostring(c.cost) .. ")"
        data[i] = item_data(c, true)
      end
      EventLogger.event("shop", "SHOP " .. table.concat(labels, ", "), { items = data }, true)
    end
  end

  -- Opened booster pack contents
  if G.pack_cards and G.pack_cards.cards then
    local items = new_items(st, { G.pack_cards })
    if #items > 0 then
      EventLogger.event("pack_open", "PACK CONTENTS " .. EventLogger.list(items),
        { items = EventLogger.cards_data(items) }, true)
    end
  end

  -- Joker lineup and consumables
  if G.jokers and G.jokers.cards then
    watch_value("jokers", G.jokers.cards, function(v) return EventLogger.list(v) end,
      function(v, sig) EventLogger.event("jokers", "JOKERS " .. sig, { jokers = EventLogger.cards_data(v) }) end)
  end
  if G.consumeables and G.consumeables.cards then
    watch_value("consumables", G.consumeables.cards, function(v) return EventLogger.list(v) end,
      function(v, sig) EventLogger.event("consumables", "CONSUMABLES " .. sig, { consumables = EventLogger.cards_data(v) }) end)
  end

  -- Tags waiting to trigger
  watch_value("tags", g.tags or {}, function(v)
      local names = {}
      for _, t in ipairs(v) do names[#names + 1] = tostring(t.name or t.key) end
      return table.concat(names, ", ")
    end,
    function(v, sig)
      local data = {}
      for _, t in ipairs(v) do data[#data + 1] = { key = t.key, name = t.name } end
      EventLogger.event("tags", "TAGS " .. (sig ~= "" and sig or "(none)"), { tags = data })
    end)

  -- Vouchers redeemed (bought, or from tags)
  watch_value("vouchers", g.used_vouchers or {}, function(v)
      local keys = {}
      for k, on in pairs(v) do if on then keys[#keys + 1] = k end end
      table.sort(keys)
      return table.concat(keys, ",")
    end,
    function(v, sig) EventLogger.event("vouchers", "VOUCHERS " .. sig, { vouchers = sig }) end)

  -- Poker hand levels (planets, Space Joker, Burnt Joker...)
  if g.hands then
    local prev = EventLogger.last.hand_levels
    local now = {}
    for name, h in pairs(g.hands) do now[name] = h.level end
    if prev then
      for name, level in pairs(now) do
        if prev[name] and prev[name] ~= level then
          local h = g.hands[name]
          EventLogger.event("hand_level", "HAND LEVEL " .. name .. " " .. tostring(prev[name]) .. " -> " .. tostring(level),
            { hand = name, from = prev[name], to = level, chips = h.chips, mult = h.mult })
        end
      end
    end
    EventLogger.last.hand_levels = now
  end

  -- Joker values (food Jokers, scaling, countdowns) and hand size / slots
  if G.jokers and G.jokers.cards then watch_joker_values(st) end
  watch_limits()

  -- After continuing mid-round the hand is restored, not drawn, so show it once.
  if EventLogger.log_hand_on_resume and G.STATE == G.STATES.SELECTING_HAND and G.hand and G.hand.cards[1] then
    EventLogger.log_hand_on_resume = nil
    EventLogger.event("hand", "HAND " .. EventLogger.list(EventLogger.sorted_by_position(G.hand.cards)), {}, true)
  elseif EventLogger.log_hand_on_resume and G.STATE ~= G.STATES.SELECTING_HAND and G.STATE ~= G.STATES.DRAW_TO_HAND then
    EventLogger.log_hand_on_resume = nil
  end

  -- End of run
  if G.STATE ~= EventLogger.last.state then
    EventLogger.last.state = G.STATE
    if G.STATE == G.STATES.GAME_OVER and not st.over_logged then
      st.over_logged = true
      EventLogger.event("game_over", "=== GAME OVER ===",
        { ante = g.round_resets.ante, round = g.round, blind = g.blind and g.blind.name,
          score = g.chips, target = g.blind and g.blind.chips }, true)
      -- after a win, endless mode can still end in game over; the run stays won
      if not st.won_logged then
        EventLogger.event("run_end", nil, { outcome = "lost", ante = g.round_resets.ante, round = g.round })
        set_current_run(nil)
      end
    end
  end
  if g.won and not st.won_logged then
    st.won_logged = true
    EventLogger.event("run_won", "=== RUN WON ===", { ante = g.round_resets.ante, round = g.round }, true)
    EventLogger.event("run_end", nil, { outcome = "won", ante = g.round_resets.ante, round = g.round })
    set_current_run(nil)
  end
end

EventLogger.next_watch = 0
EventLogger.hook_method(Game, "update", nil,
  function()
    local now = love.timer.getTime()
    if now < EventLogger.next_watch then return end
    EventLogger.next_watch = now + 0.1
    local ok, err = pcall(EventLogger.watch)
    if not ok then EventLogger.report("watch error: " .. tostring(err)) end
  end
)

-- Leaving a run (back to the main menu) closes its logs.
if Game.main_menu then
  EventLogger.hook_method(Game, "main_menu", function() EventLogger.active = false end)
end
