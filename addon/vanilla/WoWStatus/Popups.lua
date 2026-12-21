-- In-game group updates. Custom channels discover peers; addon whispers carry data.
WoWStatusPopups = {}
local P = WoWStatusPopups
local A, S = WoWStatusAdapter, WoWStatusSafe
local T = WoWStatusLocale.T
local Z, W = WoWStatusSettings, WoWStatusWire
local prefs, root, getCharacter, notify, toast, active
local incoming, outgoing = {}, {}
local nextSend = 0
-- When the next notification may show: a second after the last one goes, but
-- never later than a second after its full duration (the old fixed cadence).
local nextDisplay, displayed, displayedAt = 0, false, 0
local pacing = {} -- Throttles in a row on this prefix: see W.retryWait.
local joinedByAddon, syncPending = {}, false
-- Chat channel numbers. The game gives a joined channel the lowest free number
-- and no API can ask for a particular one. The client joins General, Trade and
-- the zone channels a moment after this addon loads, so joining a group channel
-- at once would take /1 or /2 from them. A group channel therefore waits for the
-- client's own channels to fill the low numbers: first for a free slot at
-- PREFERRED_SLOT or above, then, once PREFERRED_WAIT has passed, for one at
-- REQUIRED_SLOT, and after REQUIRED_WAIT it takes whatever is free rather than
-- leaving friend sharing broken, because a player can turn General and Trade
-- off and those numbers would then never be taken. Discovery, rosters and
-- sending do not depend on the number; only the player's own typing does.
local PREFERRED_SLOT, PREFERRED_WAIT = 5, 15
local REQUIRED_SLOT, REQUIRED_WAIT = 3, 60
local syncStart
local frame = CreateFrame("Frame")
local PREFIX = "WSTATUS1"
local ADDON_PREFIX = "WoWStatus"
local ADDON_NAME = (...) or "WoWStatus" -- client-supplied folder/TOC name, not the comm prefix
local rosterRequested,rosterCache,knownPeers,pendingRoster={},{},{},nil
-- Members each update already reached, by event (weak: never saved). A friend in
-- two shared groups gets one whisper, not one per group; receivers also dedupe.
local deliveredTo=setmetatable({}, {__mode="k"})
-- GUIDs that channel rosters gave for members, by sender key (bounded).
local rosterGuids,rosterGuidCount={},0
local rosterBusy=false
-- Received updates from a sender not yet in the group's roster wait here while
-- the roster loads. One sender may hold only a few queued or waiting updates.
-- The roster cache is keyed on member count and kept for 30 seconds, so a member
-- who replaced another at the same size appears only once it expires; a refresh
-- can then take a few more 5-second request and read windows.
local unverified, lastVerify = {}, nil
local MAX_QUEUED_PER_SENDER, VERIFY_SECONDS, MAX_UNVERIFIED = 4, 60, 32
-- While a changed roster reloads, members from the last complete read still
-- count, but only for this long after that read.
local LAST_ROSTER_SECONDS = 120
-- Freshness of a live update, in realm time (issues #7 and #9): receivers accept
-- stamps at most LIVE_WINDOW seconds old or LIVE_AHEAD seconds ahead (see
-- late()), and the sender keeps delivering an update to every peer until then:
-- one whisper a second, so three updates to three groups of 20 take three
-- minutes. prefs.seen keeps an update for both together, so a replay the window
-- accepts is still a duplicate. Clients before #9 accept only two minutes.
local LIVE_WINDOW, LIVE_AHEAD = 600, 300
-- Read the running version from this addon's TOC so status never drifts from releases.
-- Retail removed the global GetAddOnMetadata; Classic clients may only have one of the two.
local function metadataVersion(lookup)
    local version = S.stringCall(lookup, ADDON_NAME, "Version")
    version = version and S.trim(version)
    if version and version ~= "" and #version <= 64 and not version:find(S.CONTROL_OR_PIPE) then return version end
end
local function tocVersion()
    return metadataVersion(type(C_AddOns) == "table" and C_AddOns.GetAddOnMetadata)
        or metadataVersion(GetAddOnMetadata) or "unknown"
end
P.runtimeVersion=tocVersion()

local function realm()
    local value = A.realmName()
    return value and S.stripSpace(value) or ""
end
-- Whisper targets of the last few seconds. The server answers an addon whisper
-- to someone who is not (or no longer) online with a "No player named ... is
-- currently playing" chat line; those lines are hidden for these targets only,
-- and the target stops counting as recently heard. Your own whispers still show
-- the message, unless the addon whispered the same name in those seconds.
local whispers = {}
local WHISPER_ECHO = 10
local function whisperKey(name)
    local short = S.string(name) and name:match("^([^-]+)")
    return short and S.lowerASCII(S.stripSpace(short)) or nil
end
function P.whispered(target)
    local key = whisperKey(target)
    if not key then return end
    local now, count = S.now(), 0
    for k, at in pairs(whispers) do
        if now - at > WHISPER_ECHO then whispers[k] = nil else count = count + 1 end
    end
    if count < 256 or whispers[key] then whispers[key] = now end
end
-- ERR_CHAT_PLAYER_NOT_FOUND_S is the client's "No player named '<name>' is
-- currently playing." line with a format placeholder for the name; the pattern
-- is built from the client's own string, so it follows the client's language.
local notFound
local function notFoundPattern()
    if notFound == nil then
        local text = S.string(ERR_CHAT_PLAYER_NOT_FOUND_S)
        notFound = text and ("^" .. text:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"):gsub("%%%%s", "(.+)") .. "$") or false
    end
    return notFound or nil
end
function P.filterNotFound(message)
    local pattern = notFoundPattern()
    local text = S.string(message)
    if not pattern or not text then return false end
    local name = text:match(pattern)
    local key = whisperKey(name)
    local at = key and whispers[key]
    if not at or S.now() - at > WHISPER_ECHO then return false end
    S.debug("whisper bounced (hidden): " .. text)
    for group, known in pairs(knownPeers) do
        for k in pairs(known) do if whisperKey(k) == key then known[k] = nil end end
    end
    return true
end
do
    local addFilter = (ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter) or ChatFrame_AddMessageEventFilter
    if addFilter then
        pcall(addFilter, "CHAT_MSG_SYSTEM", function(_, _, message) return P.filterNotFound(message) end)
    end
end
-- WoW Forever requires a first and last name ("Edith Aateigen"); names without
-- one there come from older versions that only knew the first name. True when a
-- name is complete for this edition.
function P.fullName(name)
    if not A.full_names then return true end
    local short = S.string(name) and name:match("^([^-]+)")
    return short ~= nil and S.trim(short):find(" ", 1, true) ~= nil
end
-- The GUID a channel roster gave for this member, if any.
function P.guidFor(name)
    local key=P.senderKey(name)
    return key and rosterGuids[key] or nil
end
-- A character's name and realm as other players see them: "Name-Realm".
-- WoW Forever's UnitName gives only a first name ("Edith") while chat and
-- channel rosters use the full name ("Edith Aateigen"); the full name is learnt
-- from a roster entry carrying this character's GUID (chat_name). The realm is
-- the normalized one, as in senderKey, saved at login (normalized_realm).
function P.characterName(character)
    local identity = character.identity
    local name = S.string(character.chat_name) or identity.name
    local realmName = S.string(character.normalized_realm) or identity.realm
    return name .. "-" .. S.stripSpace(realmName)
end
function P.ownName()
    local character = getCharacter and getCharacter()
    return character and S.string(character.chat_name) or A.playerName()
end
-- Learns this character's full chat name from a roster entry with its GUID.
local function learnName(name)
    local character = getCharacter and getCharacter()
    local short = S.string(name) and name:match("^([^-]+)")
    if not character or not short or character.chat_name == short then return end
    character.chat_name = short
    if WoWStatusJournal and WoWStatusJournal.selfRenamed then WoWStatusJournal.selfRenamed() end
    -- A list sent before this had only the first name, which members drop: send again.
    if WoWStatusRoster and WoWStatusRoster.changed then WoWStatusRoster.changed() end
end
-- This character's full chat name straight from the game's GUID lookup, which
-- in the live Forever client gives "Edith Aateigen" where UnitName gives "Edith".
-- Learnt at login, so the character list goes out at once instead of waiting for
-- a complete channel roster read (which some clients never managed).
function P.learnOwnName()
    if not GetPlayerInfoByGUID then return false end
    local guid = S.stringCall(UnitGUID, "player")
    if not guid then return false end
    local ok, _, _, _, _, _, name = pcall(GetPlayerInfoByGUID, guid)
    name = ok and S.string(name)
    if not name or name:find(S.CONTROL_OR_PIPE) or #name > 48 then return false end
    -- Only a longer form of the game's own name: never someone else's.
    local first = A.playerName()
    if first and S.lowerASCII(name):sub(1, #first) ~= S.lowerASCII(first) then return false end
    learnName(name)
    return true
end
-- Whether a name (and the GUID a roster gives) is this character. The realm in
-- a name need not match GetNormalizedRealmName: WoW Forever names its realm
-- internally ("CAMWOWEU5Realm1PvE"), so a full-name comparison alone kept you in
-- your own roster, whispered you ("No player named ...") and counted you online.
function P.isSelf(name, guid)
    local own = S.stringCall(UnitGUID, "player")
    guid = S.string(guid)
    if guid and own then return guid == own end
    name = S.string(name)
    if not name then return false end
    local short = name:match("^([^-]+)")
    for _, player in ipairs({P.ownName() or "", A.playerName() or ""}) do
        if player ~= "" and (P.senderKey(name) == P.senderKey(player .. "-" .. realm())
            or (short and S.lowerASCII(S.stripSpace(short)) == S.lowerASCII(S.stripSpace(player)))) then
            return true
        end
    end
    return false
end
function P.senderKey(sender)
    sender = S.string(sender)
    if type(sender) ~= "string" or #sender == 0 or #sender > 120 or sender:find(S.CONTROL_OR_PIPE) then return nil end
    if not sender:find("-", 1, true) then sender = sender .. "-" .. realm() end
    return S.lowerASCII(S.stripSpace(sender))
end
-- An event's nonce is "<epoch>-<sequence>-<random>". Epoch and sequence keep a
-- character's IDs unique; the random tail makes the next one unpredictable, so a
-- relay can't claim it in advance (issue #3). Receivers accept any [%w-] nonce.
function P.newNonce(character)
    return character.epoch .. "-" .. character.sequence .. "-"
        .. string.format("%04x%04x", math.random(0, 65535), math.random(0, 65535))
end
-- Events from before random tails derive the old "<epoch>-<sequence>" form from
-- their "<guid>:<epoch>:<sequence>" ID.
function P.eventNonce(event)
    if type(event.nonce) == "string" then return event.nonce end
    if type(event.id) ~= "string" then return nil end
    local epoch, sequence = event.id:match(":(%d+%-%d+):(%d+)$")
    return epoch and epoch .. "-" .. sequence or nil
end
-- Whether popups should wait: the player's own combat state where the client
-- reports it. The UI lockdown flag is only a fallback; WoW Forever can report a
-- lockdown outside combat, which held every popup until it expired.
local function combat()
    if UnitAffectingCombat then
        local fighting = S.call(UnitAffectingCombat, "player")
        if fighting ~= nil then return fighting == true end
    end
    return InCombatLockdown and InCombatLockdown() and true or false
end
-- Quiet mode (off by default): notifications wait while you are in the kinds of
-- instance ticked (battlegrounds and arenas, raids, dungeons) and show afterwards.
function P.quietSettings()
    if not prefs then return {} end
    prefs.quiet = type(prefs.quiet) == "table" and prefs.quiet or {pvp=true, raid=true, party=true}
    return prefs.quiet
end
function P.setQuiet(key, value)
    if not prefs or (key ~= "enabled" and key ~= "pvp" and key ~= "raid" and key ~= "party") then return false end
    P.quietSettings()[key] = value == true
    return true
end
local INSTANCE = {pvp="pvp", arena="pvp", raid="raid", party="party", scenario="party"}
function P.quiet()
    local quiet = P.quietSettings()
    if not quiet.enabled or not IsInInstance then return false end
    local ok, inside, kind = pcall(IsInInstance)
    local group = ok and S.value(inside) and INSTANCE[S.string(kind) or ""]
    return group ~= nil and group ~= false and quiet[group] == true
end
-- Quiet hours (#180, off by default): a daily window on the local clock,
-- account-wide, with settings of its own beside quiet mode. Friends' updates
-- that arrive in it go to the activity log only and are never queued, and
-- popups still waiting when it begins are dropped (they are logged), so nothing
-- pops up afterwards. Times
-- are minutes after midnight; a window may cross midnight, and equal start and
-- end means no quiet hours at all.
P.QUIET_STEP = 30
local DAY = 24 * 60
local function minuteOfDay(value, default)
    value = tonumber(value)
    if value and value == math.floor(value) and value >= 0 and value < DAY then return value end
    return default
end
-- Checked on every read (a few comparisons), so a bad value written into the
-- saved table by hand can never reach the tick.
function P.quietHours()
    if not prefs then return {start = Z.default("quiet_hours_start"), stop = Z.default("quiet_hours_stop")} end
    local value = type(prefs.quiet_hours) == "table" and prefs.quiet_hours or {}
    prefs.quiet_hours = value
    value.enabled = Z.get("quiet_hours_enabled", root)
    value.start, value.stop = Z.get("quiet_hours_start", root), Z.get("quiet_hours_stop", root)
    return value
end
-- key: "enabled" (true/false), or "start"/"stop" (minutes after midnight).
function P.setQuietHours(key, value)
    if not prefs then return false end
    P.quietHours() -- Stores the other values repaired too.
    if key == "enabled" then value = value == true
    elseif key ~= "start" and key ~= "stop" then return false end
    return Z.set("quiet_hours_" .. key, value, root)
end
-- Move start or end by steps of QUIET_STEP minutes, wrapping round midnight.
function P.shiftQuietHours(key, steps)
    local hours = P.quietHours()
    if key ~= "start" and key ~= "stop" or not tonumber(steps) then return false end
    return P.setQuietHours(key, (hours[key] + math.floor(tonumber(steps)) * P.QUIET_STEP) % DAY)
end
-- "22:00" for 1320.
function P.clockText(minute)
    minute = minuteOfDay(minute, 0)
    return string.format("%02d:%02d", math.floor(minute / 60), minute % 60)
end
-- "22:30" or "7:05" to minutes after midnight, or nil.
function P.parseClock(text)
    local hour, minute = S.trim(tostring(text or "")):match("^(%d%d?):(%d%d)$")
    hour, minute = tonumber(hour), tonumber(minute)
    if not hour or hour > 23 or minute > 59 then return nil end
    return hour * 60 + minute
end
-- Whether a minute of the day falls inside the window [start, stop).
function P.inQuietHours(minute, start, stop)
    if start == stop then return false end
    if start < stop then return minute >= start and minute < stop end
    return minute >= start or minute < stop
end
-- The local clock's minute of the day, or nil where the client cannot tell.
-- Read at most once a second: the popup tick runs several times a second.
local clockAt, clockMinute
local function localMinute()
    local now = date and S.localNow()
    if not now then return nil end
    if now == clockAt then return clockMinute end
    local ok, hour, minute = pcall(function() return tonumber(date("%H", now)), tonumber(date("%M", now)) end)
    clockAt, clockMinute = now, ok and hour and minute and minuteOfDay(hour * 60 + minute) or nil
    return clockMinute
end
P.localMinute = localMinute
-- "Quiet hours until 07:00" while they are on, else nil: an indicator, so a
-- silent evening does not look like a broken addon.
function P.quietHoursText()
    if not P.quietHoursActive() then return nil end
    return WoWStatusLocale.T("Quiet hours until") .. " " .. P.clockText(prefs.quiet_hours.stop)
end
function P.quietHoursActive()
    local hours = P.quietHours()
    if not hours.enabled then return false end
    local minute = localMinute()
    return minute ~= nil and P.inQuietHours(minute, hours.start, hours.stop)
end
-- A sound per kind of notification, from the game's own sounds (sound kit IDs).
-- Nothing plays unless chosen; "/wstatus popup sound on" makes the chime the default.
P.SOUNDS = {{"None", 0}, {"Soft chime", 850}, {"Level-up fanfare", 888}, {"Quest complete", 878},
    {"Ready check", 8960}, {"Raid warning", 8959}, {"Alarm", 12889}}
P.SOUND_KINDS = {{"level", "Level-ups"}, {"death", "Deaths"}, {"loot", "Armor"}, {"zone", "New zones"},
    {"dungeon", "Dungeons and raids"}, {"join", "Group joins"}, {"big", "Big moments"}, {"other", "Everything else"}}
-- Some kinds follow another sound until the player picks one of their own (#181):
-- dungeons and joins follow "Everything else", where they used to belong, so an
-- earlier choice keeps covering them; big moments (raid firsts, level caps) play
-- their ordinary kind's sound. The picker shows that as "Same as usual".
P.SOUND_USUAL = -1
P.SOUND_FOLLOWS = {dungeon = "other", join = "other", big = true}
local function soundKind(item)
    if item.level then return "level" end
    local kind = item.kind
    if kind == "dungeon" or kind == "raid" then return "dungeon" end
    if kind == "introduction" then return "join" end
    return (kind == "death" or kind == "loot" or kind == "zone") and kind or "other"
end
-- The player's own pick for a kind; nil while it is unpicked or "Same as usual"
-- (a negative number can only come from hand-edited saved settings).
local function chosenSound(kind)
    local id = prefs and type(prefs.sounds) == "table" and S.number(prefs.sounds[kind])
    return id and id >= 0 and id or nil
end
-- The sound kit a kind plays (0 for none). An unpicked big moment has nil, no
-- sound of its own: P.soundFor plays the moment's ordinary kind instead.
function P.sound(kind)
    local chosen = chosenSound(kind)
    if chosen then return chosen end
    local follows = P.SOUND_FOLLOWS[kind]
    if type(follows) == "string" then return P.sound(follows) end
    if follows then return nil end
    return prefs and prefs.sound and 850 or 0
end
-- What the settings show for a kind: its pick, or "Same as usual" while it follows another.
function P.soundChoice(kind)
    return chosenSound(kind) or (P.SOUND_FOLLOWS[kind] and P.SOUND_USUAL) or P.sound(kind)
end
function P.setSound(kind, id)
    if not prefs then return false end
    prefs.sounds = type(prefs.sounds) == "table" and prefs.sounds or {}
    id = tonumber(id) or 0
    -- "Same as usual" is no choice at all: nothing is saved for it.
    prefs.sounds[kind] = id ~= P.SOUND_USUAL and id or nil
    return true
end
-- What picking a sound for a kind lets the player hear: an unpicked big moment
-- sounds like a big level-up, so it plays the Level-ups sound.
function P.previewSound(kind)
    if kind == "big" then return P.soundFor({level = 60}) end
    return P.sound(kind)
end
function P.soundFor(item)
    if type(item) ~= "table" then return 0 end
    local big = chosenSound("big")
    if big and P.bigEvent(item) then return big end
    return P.sound(soundKind(item))
end
function P.soundName(id, kind)
    if id == P.SOUND_USUAL then
        return P.SOUND_FOLLOWS[kind] == "other" and "Same as Everything else" or "Same as usual"
    end
    for _, entry in ipairs(P.SOUNDS) do if entry[2] == id then return entry[1] end end
    return tostring(id)
end
function P.playSound(id)
    id = tonumber(id)
    if id and id > 0 and PlaySound then pcall(PlaySound, id) end
end
local function groupMode(character)
    character = character or (getCharacter and getCharacter())
    return character and next(WoWStatusGroups.selected(character)) ~= nil
end
local function receiving()
    return prefs and (groupMode() or prefs.receive)
end
local function wantedPopup(item)
    if item.preview and item.key ~= "local-notice" then return true end
    return WoWStatusSharing.wants(getCharacter(), item.source_kind or item.kind or "level")
end
local function canShare(character, event)
    if not (prefs and character and character.settings.enabled
        and (groupMode(character) or prefs.broadcast)) then return false end
    if not event then return true end
    if event.kind == "discovery" or event.kind == "lfg" then return false end
    if event.kind == "dungeon" and event.data.source ~= "game_api" then return false end
    local category=WoWStatusSharing.category(event.kind)
    if not character.settings.collection[category] then return false end
    if not WoWStatusSharing.wants(character, event.kind) then return false end
    if event.kind == "level" and not character.settings.fields.level then return false end
    if event.kind == "zone" and not character.settings.fields.zone then return false end
    if event.kind == "equipment" then return false end
    if event.kind == "loot" and not WoWStatusLoot.allowed(character.settings,WoWStatusLoot.eventInfo(event.data)) then return false end
    if event.kind == "quest" and not character.settings.fields.quests then return false end
    if event.kind == "profession" and not character.settings.fields.professions then return false end
    return true
end
local function channels()
    local result = {}
    if not prefs then return result end
    local character = getCharacter()
    local groups = WoWStatusGroups.selected(character)
    for id in pairs(groups) do
        if WoWStatusGroups.valid(id) then result[WoWStatusGroups.channel(id):lower()] = id end
    end
    if not next(result) and prefs.legacy_channel then result[prefs.channel:lower()] = "legacy" end
    return result
end
-- The client's channel number when the player is in the named channel right now.
local function inChannel(name)
    if not GetChannelName then return nil end
    local id, actual = S.call(GetChannelName, name)
    if type(id) ~= "number" or id < 1 or type(actual) ~= "string" or actual:lower() ~= name:lower() then return nil end
    return id
end
local function joined(group)
    if not prefs then return nil end
    local name = group and WoWStatusGroups.channel(group) or prefs.channel
    if not channels()[name:lower()] then return nil end
    return inChannel(name)
end
P.joinedChannel = joined
-- The roster arrives asynchronously after selection. Restoring the old UI
-- selection immediately can leave an empty roster forever on one client.
local function displayInfo(index)
    local ok,name,header,_,_,count=pcall(GetChannelDisplayInfo,index)
    if not ok or S.value(header)~=false then return nil end
    return S.string(name),S.number(count) or 0
end
local function readRoster(index,count)
    local getter=C_ChatInfo and C_ChatInfo.GetChannelRosterInfo or GetChannelRosterInfo
    local result,seen,read={}, {},0
    local first=A.playerName()
    first=first and not first:find(" ",1,true) and S.lowerASCII(first) or nil
    local candidates,learnt={},false
    for i=1,math.min(count,64) do
        local name,_,_,guid=S.call(getter,index,i)
        local target=S.string(name);local key=target and P.senderKey(target)
        if key then
            read=read+1
            if S.string(guid) and not P.isSelf(target,guid) and not rosterGuids[key] and rosterGuidCount<512 then
                rosterGuids[key]=S.string(guid);rosterGuidCount=rosterGuidCount+1
            end
            if P.isSelf(target,guid) then
                if S.string(guid) then learnName(target);learnt=true end
            elseif not seen[key] then
                seen[key]=true;result[#result+1]=target
                -- Without GUIDs: "Edith Aateigen" when the game calls this character "Edith".
                local short=target:match("^([^-]+)")
                if first and short and S.lowerASCII(short):sub(1,#first+1)==first.." " then candidates[#candidates+1]=target end
            end
        end
    end
    -- Exactly one such member in a complete read is this character; two could be
    -- anyone, so nothing is learnt then.
    if not learnt and #candidates==1 and count>0 and read>=math.min(count,64) then
        learnName(candidates[1])
        for i,target in ipairs(result) do if target==candidates[1] then table.remove(result,i);break end end
    end
    return result,count>0 and read>=math.min(count,64)
end
-- Blizzard's channel list owns selection; the old getter is not present on
-- every client. Track native selection calls, including the user's changes.
local rosterSelection
if hooksecurefunc and SetSelectedDisplayChannel then
    pcall(hooksecurefunc,"SetSelectedDisplayChannel",function(index) rosterSelection=S.number(index) end)
end
local function selectedChannel()
    local selected=S.number(S.call(GetSelectedDisplayChannel)) or rosterSelection
    if selected then return selected end
    local list=ChannelFrame and S.call(ChannelFrame.GetList,ChannelFrame)
    return list and S.number(S.call(list.GetSelectedChannelIDAndSupportsText,list))
end
local function releaseRoster()
    local request=pendingRoster;pendingRoster=nil
    if request and request.previous and request.previous~=request.index
        and selectedChannel()==request.index then S.call(SetSelectedDisplayChannel,request.previous) end
end
-- Debug: what the game answered for a group's member list (logged when it changes).
local rosterNotes={}
local function rosterNote(group,text)
    if rosterNotes[group]~=text then rosterNotes[group]=text;S.debug("member list "..tostring(group):sub(1,4).."…: "..text) end
end
P.rosterNote=rosterNote
local function advanceRoster()
    if not pendingRoster then return end
    local request=pendingRoster
    local name,count=displayInfo(request.index)
    if not name or name:lower()~=WoWStatusGroups.channel(request.group):lower() then
        rosterNote(request.group,"channel moved from list row "..tostring(request.index).." ("..tostring(name)..")")
        releaseRoster();return
    end
    local peers,complete=readRoster(request.index,count)
    rosterNote(request.group,"list row "..request.index..", game count "..tostring(count)..", names read "..#peers
        ..(complete and "" or " (incomplete)"))
    if complete then rosterCache[request.group]={peers=peers,count=count,at=S.now()};releaseRoster()
    elseif S.now()-request.at>=5 then releaseRoster() end
end
function P.notePeer(group,target)
    if not group or not WoWStatusGroups.contains(getCharacter(),group) then return end
    local key=P.senderKey(target)
    if not key or P.isSelf(target) then return end
    knownPeers[group]=knownPeers[group] or {}
    local count,oldest,oldestAt=0,nil,math.huge
    for k,item in pairs(knownPeers[group]) do
        count=count+1;if item.at<oldestAt then oldest,oldestAt=k,item.at end
    end
    if count>=64 and not knownPeers[group][key] and oldest then knownPeers[group][oldest]=nil end
    local vouched=knownPeers[group][key] and knownPeers[group][key].vouched
    knownPeers[group][key]={name=target,at=S.now(),vouched=vouched}
end
-- When the game shows this character alone in a group's channel (WoW Forever
-- did, while friends in it kept messaging), members who message us with the
-- group's ID are trusted as members for 30 minutes after each message: their
-- lists and updates are taken, and ours are sent to them. With a normal member
-- list the check stays as strict as before.
local VOUCHED_SECONDS=1800
local function lonely(group)
    local cached=rosterCache[group]
    return cached~=nil and (cached.count or 0)<=1
end
-- Also trusted: a member whose character list already came through this group
-- (WoW Forever's member lists went wrong for some and not others).
local function knownMember(group,sender)
    return WoWStatusRoster and WoWStatusRoster.knownMember and WoWStatusRoster.knownMember(group,sender) or false
end
function P.vouch(group,sender)
    sender=S.string(sender)
    if not group or not sender or not WoWStatusGroups.contains(getCharacter(),group) then return false end
    if not lonely(group) and not knownMember(group,sender) then return false end
    local key=P.senderKey(sender)
    if not key or P.isSelf(sender) then return false end
    local known=knownPeers[group] and knownPeers[group][key]
    if not (known and known.vouched) then
        S.debug("member list "..tostring(group):sub(1,4).."…: trusting "..sender
            ..(lonely(group) and " (the game shows you alone in the channel)" or " (their list came through this group)"))
    end
    P.notePeer(group,sender)
    knownPeers[group][key].vouched=true
    return true
end
local function withKnown(group,roster)
    local result,seen={},{}
    for _,name in ipairs(roster or {}) do local key=P.senderKey(name);if key then seen[key]=true;result[#result+1]=name end end
    local now=S.now()
    for key,item in pairs(knownPeers[group] or {}) do
        if now-item.at>(item.vouched and VOUCHED_SECONDS or 300) then knownPeers[group][key]=nil
        elseif not seen[key] and #result<64 then seen[key]=true;result[#result+1]=item.name end
    end
    return result
end
-- Group members online across all joined groups, without requesting a roster:
-- the last complete roster read plus recently heard peers, or else the
-- channel's member count without you. Used by the status line (#62).
function P.character() return getCharacter and getCharacter() or nil end
-- A roster read is never refreshed by this count, so it is trusted only while
-- the channel still has the member count it was read at: members who logged
-- off must not stay "online". Where the channel is visible, its count without
-- you is the ceiling for that group.
local function channelMembers(group)
    if not GetNumDisplayChannels or not GetChannelDisplayInfo then return nil end
    local total=S.number(S.call(GetNumDisplayChannels)) or 0
    for index=1,math.min(total,128) do
        local name,members=displayInfo(index)
        if name and name:lower()==WoWStatusGroups.channel(group):lower() then return members end
    end
end
function P.onlineCount()
    if not prefs or not getCharacter then return 0 end
    local seen,count,fallback={},0,0
    for group in pairs(WoWStatusGroups.selected(getCharacter())) do
        local cached,members=rosterCache[group],channelMembers(group)
        local names
        if members then
            local others=math.max(0,members-1)
            if cached and cached.count==members then names=cached.peers
            else names={};fallback=math.max(fallback,others) end
            -- Recently heard members count only while the channel has room for them.
            local known=withKnown(group,names)
            names={}
            for i=1,math.min(#known,others) do names[i]=known[i] end
        else
            names=withKnown(group,cached and cached.peers)
        end
        for _,name in ipairs(names) do
            local key=P.senderKey(name)
            if key and not seen[key] then seen[key]=true;count=count+1 end
        end
    end
    return math.max(count,fallback)
end
function P.peers(group)
    if not GetNumDisplayChannels or not GetChannelDisplayInfo then return withKnown(group,{}) end
    if rosterBusy then return withKnown(group,rosterCache[group] and rosterCache[group].peers) end
    rosterBusy=true;advanceRoster()
    local count=S.number(S.call(GetNumDisplayChannels)) or 0
    for index=1,math.min(count,128) do
        local name,members=displayInfo(index)
        if name and name:lower()==WoWStatusGroups.channel(group):lower() then
            local cached=rosterCache[group]
            if cached and cached.count==members and S.now()-cached.at<30 then rosterBusy=false;return withKnown(group,cached.peers) end
            if not SetSelectedDisplayChannel then
                local peers,complete=readRoster(index,members)
                if complete then rosterCache[group]={peers=peers,count=members,at=S.now()} end
                rosterBusy=false;return withKnown(group,peers)
            end
            local now=S.now()
            if not pendingRoster and (not rosterRequested[group] or now-rosterRequested[group]>=5) then
                rosterRequested[group]=now
                pendingRoster={group=group,index=index,at=now,previous=selectedChannel()}
                S.call(SetSelectedDisplayChannel,index);rosterSelection=index;advanceRoster()
            end
            cached=rosterCache[group];rosterBusy=false
            return withKnown(group,cached and cached.count==members and cached.peers or {})
        end
    end
    rosterBusy=false
    rosterNote(group,"channel not in the game's chat channel list ("..count.." rows)")
    return withKnown(group,{})
end
-- logged: commit already wrote this update to the log.
local function remember(item, logged)
    if item.preview then return end
    item.flavour=WoWStatusFlavour.text(item)
    if WoWStatusJournal and not logged then WoWStatusJournal.received(item) end
    prefs.activity = prefs.activity or {}
    table.insert(prefs.activity, 1, {sender = item.sender, level = item.level,
        kind = item.kind or "level", text = item.text, flavour=item.flavour, automatic = item.automatic, nonce = item.nonce, original_at = item.at, quality=item.quality, class_id=item.class_id, equip_loc=item.equip_loc, item_id=item.item_id, at = S.now(), group_id = item.group_id})
    while #prefs.activity > 200 do table.remove(prefs.activity) end
end
-- Channels this addon joined, kept in SavedVariables: /reload restarts module
-- state while the game keeps the channels joined (issue #20). On load, keep only
-- group channels the player is in right now; the game drops them at logout, so
-- entries from earlier sessions or characters cannot outlive their channel. The
-- client's channel limit bounds what survives.
local function savedChannels(saved)
    local result = {}
    if type(saved) ~= "table" then return result end
    for name, flag in pairs(saved) do
        local id = flag == true and WoWStatusGroups.channelId(name)
        if id and name == WoWStatusGroups.channel(id):lower() and (not GetChannelName or inChannel(name)) then
            result[name] = true
        end
    end
    return result
end
-- Keep only the queued popups for which keep(item) is true, and hide the one on
-- screen when it fails.
local function dropQueued(keep)
    if #incoming > 0 then
        local kept = {}
        for _, item in ipairs(incoming) do if keep(item) then table.insert(kept, item) end end
        incoming = kept
    end
    if active and not keep(active) then
        active = nil
        if toast then toast:Hide() end
    end
end
function P.groupsChanged()
    if not prefs then return end
    prefs.legacy_channel = false
    releaseRoster();rosterCache,rosterRequested={},{}
    for group in pairs(knownPeers) do if not WoWStatusGroups.contains(getCharacter(),group) then knownPeers[group]=nil end end
    local allowed = channels()
    for name in pairs(joinedByAddon) do
        if not allowed[name] then
            if LeaveChannelByName then pcall(LeaveChannelByName, name) end
            joinedByAddon[name] = nil
        end
    end
    dropQueued(function(item)
        return item.preview or (item.group_id ~= nil and WoWStatusGroups.contains(getCharacter(), item.group_id))
    end)
    local kept = {}
    for _, item in ipairs(unverified) do
        if WoWStatusGroups.contains(getCharacter(), item.group) then table.insert(kept, item) end
    end
    unverified = kept
    kept = {}
    for _, item in ipairs(outgoing) do
        if item.group_id and WoWStatusGroups.contains(getCharacter(), item.group_id) then table.insert(kept, item) end
    end
    outgoing, syncPending, syncStart = kept, true, nil
    local history = {}
    for _, item in ipairs(prefs.activity or {}) do
        if item.group_id and WoWStatusGroups.contains(getCharacter(), item.group_id) then table.insert(history, item) end
    end
    prefs.activity = history
    if WoWStatusJournal then WoWStatusJournal.groupsChanged() end
end
-- Seconds since this join started waiting for the client's own channels. A
-- group added later waits the same way, and waits at all only while the low
-- numbers are still free.
-- Game uptime (S.uptime) keeps counting while the PC clock may jump.
local function waited()
    local now = S.uptime()
    if not syncStart then syncStart = now end
    local since = now - syncStart
    -- A clock that went backwards (another edition's stub, or the PC clock after a
    -- correction) must not look like a long wait.
    if since < 0 then syncStart = now; return 0 end
    return since
end
-- The lowest channel number a group channel may take right now.
local function slotFloor()
    local since = waited()
    if since < PREFERRED_WAIT then return PREFERRED_SLOT end
    if since < REQUIRED_WAIT then return REQUIRED_SLOT end
    return 1
end
-- True when every number below floor already belongs to a channel this addon
-- did not join, so taking the next free one cannot push the player's own
-- channels aside. An unreadable channel list counts as free and keeps waiting
-- until the deadlines above give up.
local function lowSlotsTaken(floor)
    if not GetChannelName then return true end
    for i = 1, floor - 1 do
        local _, name = S.call(GetChannelName, i)
        name = S.string(name)
        if not name or joinedByAddon[name:lower()] then return false end
    end
    return true
end
local function syncGroups()
    if not syncPending or combat() then return end
    local floor = slotFloor()
    -- Still pending: the next tick tries again, and the deadlines above make
    -- sure the wait ends.
    if floor > 1 and not lowSlotsTaken(floor) then return end
    syncPending = false
    for id in pairs(WoWStatusGroups.selected(getCharacter())) do
        if WoWStatusGroups.valid(id) and not joined(id) and JoinTemporaryChannel then
            local name = WoWStatusGroups.channel(id)
            local ok = pcall(JoinTemporaryChannel, name)
            if ok then joinedByAddon[name:lower()] = true end
        end
    end
end
local loggedStatus
local function status(state, event, target)
    prefs.last_send = {state = state, at = S.now(), event_id = event and event.id or nil, target = target}
    local line = state .. " " .. tostring(event and event.kind) .. " " .. tostring(target)
    if line ~= loggedStatus then loggedStatus = line; S.debug("live send status: " .. line) end
end
local function clear()
    incoming, outgoing, unverified, active, lastVerify = {}, {}, {}, nil, nil
    nextSend, pacing = 0, {}
    if toast then toast:Hide() end
end
-- Transitional aliases for the log and equipment queues.
P.sendResult, P.retryWait = W.sendResult, W.retryWait
local function pruneSeen(now)
    local count, oldest, oldestAt = 0, nil, math.huge
    for key, at in pairs(prefs.seen) do
        if type(at) ~= "number" or now - at > LIVE_WINDOW + LIVE_AHEAD or at > now + LIVE_AHEAD then prefs.seen[key] = nil
        else
            count = count + 1
            if at < oldestAt then oldest, oldestAt = key, at end
        end
    end
    if count >= 512 and oldest then prefs.seen[oldest] = nil end

end

function P.init(database, getter, reporter)
    database.popups = database.popups or {
        receive = true, broadcast = true, sound = false, channel = "WStatusFriends",
        trusted = {}, seen = {},
    }
    prefs, root, getCharacter, notify = database.popups, database, getter, reporter
    rosterRequested,rosterCache,knownPeers,pendingRoster={},{},{},nil;rosterBusy=false
    prefs.trusted, prefs.seen = prefs.trusted or {}, prefs.seen or {}
    prefs.level_claims = prefs.level_claims or {}
    prefs.channel = prefs.channel or "WStatusFriends"
    joinedByAddon = savedChannels(prefs.joined_channels)
    prefs.joined_channels = joinedByAddon
    local activity={}
    for _, item in ipairs(prefs.activity or {}) do
        -- Retired kinds (discovery, lfg) were removed once by WoWStatusMigrations.
        if (item.kind~="dungeon" or item.automatic)
            and (item.kind~="loot" or WoWStatusLoot.allowed(getter().settings,item)) then
            table.insert(activity,item)
        end
    end
    prefs.activity = activity
    if not database.in_game_primary then
        prefs.receive, prefs.broadcast = true, true
        database.in_game_primary = true
    end
    local register = C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix or RegisterAddonMessagePrefix
    if register then pcall(register, ADDON_PREFIX) end
    clear()
    pruneSeen(S.now())
    syncPending, syncStart = true, nil
    syncGroups()
end

local function invalidLogData(group,sender)
    if group~="legacy" and WoWStatusJournal then WoWStatusJournal.reportInvalid(group,sender) end
    return false
end
local function queuedFrom(key, event)
    local count, held = 0, {[event or false] = true}
    for _, item in ipairs(incoming) do
        if item.key == key and not item.preview and item.kind ~= "guard" then count = count + 1 end
    end
    -- The same event can wait once per shared group; it counts once, and a
    -- further copy of the given event adds nothing.
    for _, item in ipairs(unverified) do
        local event = item.level or item.nonce
        if item.key == key and not held[event] then held[event] = true; count = count + 1 end
    end
    return count
end
local function noteReceive(state, c, now)
    prefs.last_receive = {state=state, sender=c.sender, kind=c.kind or "level", at=now}
end
-- Packet timestamps outside the freshness window are dropped. The latest drop
-- is kept apart from last_receive, so /wstatus popup status can say why (issue
-- #7) even before the sender's roster entry loads, and no sender can hide the
-- last real update behind a drop.
local function late(sender, kind, at, now)
    local reason, realm = S.outside(at, LIVE_WINDOW, LIVE_AHEAD)
    if reason then
        prefs.last_dropped = {state="rejected_"..reason, sender=sender, kind=kind or "level", at=now,
            offset=at-realm, pc_clock=S.realmTime()==nil or nil}
    end
    return reason ~= nil
end
-- Labs (#236): live milestones from friends less than ten minutes apart make a
-- combo. Built only from updates already received; nothing is sent or saved.
WoWStatusFeatures.register("combo", "Hype combo banner",
    "When friends hit milestones within ten minutes of each other, the banner says Combo x2, x3 and names them.")
local COMBO_WINDOW, COMBO_NAMES = 600, 4
local combo = {count = 0, names = {}, last = nil}
function P.comboReset() combo = {count = 0, names = {}, last = nil} end
-- Counts one live milestone and returns {count, names} once there are two.
local function comboNote(item, now)
    if not WoWStatusFeatures.enabled("combo") or item.kind == "introduction" or P.isSelf(item.sender) then return nil end
    if not combo.last or now - combo.last > COMBO_WINDOW then combo = {count = 0, names = {}, last = nil} end
    combo.last, combo.count = now, combo.count + 1
    local name = (item.sender:match("^[^-]+") or item.sender)
    local present = false
    for _, n in ipairs(combo.names) do if n == name then present = true end end
    if not present and #combo.names < COMBO_NAMES then combo.names[#combo.names + 1] = name end
    if combo.count < 2 then return nil end
    return {count = combo.count, names = table.concat(combo.names, ", ")}
end
P.comboNote = comboNote
-- Store a validated update from a known peer (or a trusted legacy sender): log
-- it, then queue its popup unless the log already had it.
local function commit(c, now)
    if not WoWStatusSharing.wants(getCharacter(), c.kind or "level") then
        noteReceive("category_disabled", c, now)
        return false, "announcement category disabled"
    end
    pruneSeen(now)
    local item = {sender=c.sender, key=c.key, kind=c.kind, level=c.level, count=c.level and 1 or nil, text=c.text,
        automatic=c.automatic, received_at=now, at=c.at, nonce=c.nonce, group_id=c.group~="legacy" and c.group or nil}
    for k,v in pairs(c.loot or {}) do item[k]=v end
    local duplicate = c.key .. ":" .. (c.level or c.nonce)
    local logged = false
    if WoWStatusJournal and WoWStatusJournal.contains(WoWStatusJournal.eventID(c.sender,c.nonce)) then
        -- A relay's claim on this ID with other content is not a duplicate: the
        -- live data replaces it in the log, even if the popup is dropped below.
        if not WoWStatusJournal.received(item) then
            prefs.seen[duplicate]=now
            noteReceive("already_in_log", c, now)
            return false
        end
        logged = true
    end
    local claims = c.level and prefs.level_claims[c.key]
    -- A muted friend (#169) takes no popup slot, so a full queue cannot keep
    -- their update out of the log.
    local muted = WoWStatusMutes and WoWStatusMutes.popupsMuted(c.sender)
    if prefs.seen[duplicate] or (claims and claims.levels[c.level]) or (not muted and #incoming >= 128) then return false end
    if not muted and queuedFrom(c.key) >= MAX_QUEUED_PER_SENDER then noteReceive("sender_queue_full", c, now); return false end
    prefs.seen[duplicate] = now
    if c.level then
        if not claims then
            local count, oldest, oldestAt = 0, nil, math.huge
            for senderKey, value in pairs(prefs.level_claims) do
                count = count + 1
                if value.at < oldestAt then oldest, oldestAt = senderKey, value.at end
            end
            if count >= 512 and oldest then prefs.level_claims[oldest] = nil end
            claims = {levels = {}, at = now}
            prefs.level_claims[c.key] = claims
        end
        claims.levels[c.level], claims.at = true, now
    end
    remember(item, logged)
    -- Quiet hours: logged, never queued, so it can never pop up later. c.quiet
    -- marks an update that arrived in them and waited for the roster past their end.
    if c.quiet or P.quietHoursActive() then noteReceive("quiet_hours", c, now); return false, "logged only (quiet hours)" end
    -- A muted friend (#169): logged above as usual, only the popup is skipped.
    if muted then noteReceive("muted", c, now); return false, "muted: logged without a popup" end
    -- Past a friend's achievement cap (#165) it is logged, only the popup is skipped.
    if c.kind == "achievement" and not WoWStatusAchievements.admit(c.key, c.nonce) then
        noteReceive("achievement_cap", c, now); return false, "logged without a popup (achievement cap)"
    end
    noteReceive("queued", c, now)
    item.combo = comboNote(item, now)
    table.insert(incoming, item)
    return true
end
-- Members of the group's channel: only they may show popups or sync the log.
-- When the member count changes, P.peers lists nobody until the new roster
-- loads, so members from a recent complete read also count: one login or
-- logout must not hold everybody's popups.
-- WoW Forever: full names are unique across its internal realms, and a sender
-- or roster name may come with or without one ("Archduke Franz" or
-- "Archduke Franz-CAMWOWEU5Realm7PvE"). Membership there compares the name
-- alone; adding this account's realm to a bare sender name rejected members on
-- other internal realms as "not a member".
local function nameOnly(key) return key and key:match("^([^-]+)") or nil end
local function memberKeys(group)
    local keys = {}
    local current = P.peers(group)
    local cached = rosterCache[group]
    local recent = cached and S.now() - cached.at < LAST_ROSTER_SECONDS and cached.peers or {}
    for _, list in ipairs({current, recent}) do
        for _, name in ipairs(list) do
            local key = P.senderKey(name)
            if key then
                keys[key] = true
                if A.full_names then keys[nameOnly(key)] = true end
            end
        end
    end
    return keys
end
P.memberKeys = memberKeys
-- Whether a sender key is in a member list from memberKeys (see nameOnly).
local function listed(keys, key)
    return key ~= nil and (keys[key] == true or (A.full_names == true and keys[nameOnly(key)] == true))
end
function P.isPeer(group, key)
    return listed(memberKeys(group), key)
end
-- Whether the group channel's member count differs from the last complete
-- roster read, or there is none. Only then is reading the roster again worth it:
-- a read selects the channel in the chat UI for a moment.
local function rosterChanged(group)
    local cached = rosterCache[group]
    if not cached or not GetNumDisplayChannels or not GetChannelDisplayInfo then return true end
    local count = S.number(S.call(GetNumDisplayChannels)) or 0
    for index = 1, math.min(count, 128) do
        local name, members = displayInfo(index)
        if name and name:lower() == WoWStatusGroups.channel(group):lower() then return members ~= cached.count end
    end
    return false
end
-- Whether a complete roster read taken since the given time lacks this peer,
-- and it was not heard in the channel lately either: it has left. A channel over
-- 64 members is read only in part, so its roster proves nothing.
local function departed(group, target, since)
    local cached, key = rosterCache[group], P.senderKey(target)
    if not key or not cached or cached.at < since or cached.count > 64 then return false end
    for _, name in ipairs(withKnown(group, cached.peers)) do
        if P.senderKey(name) == key then return false end
    end
    return true
end
-- Rosters load asynchronously, so a member who joined moments ago can be
-- missing: their updates wait here, in arrival order, instead of being dropped.
local function verifyPending(now, members)
    if #unverified == 0 then return end
    local waiting = unverified
    members, unverified, lastVerify = members or {}, {}, now
    for _, c in ipairs(waiting) do
        if WoWStatusGroups.contains(getCharacter(), c.group) then
            members[c.group] = members[c.group] or memberKeys(c.group)
            if listed(members[c.group], c.key) then commit(c, now)
            elseif now < c.expires then table.insert(unverified, c)
            else noteReceive("rejected_unknown_sender", c, now) end
        end
    end
end
-- Delivery confirmations: a member who gets a live update answers "WSACK <nonce>"
-- (older versions ignore it). A sender that hears nothing tries once more, and a
-- member on a confirming version who still never answers is shown as not reached.
P.ACK_WAIT = 20 -- Seconds; the first confirming version is WoWStatusRoster.ACK_VERSION.
local function acknowledge(c)
    if not c.nonce or c.group == "legacy" or A.chatRestricted() then return end
    local send = C_ChatInfo and C_ChatInfo.SendAddonMessage or SendAddonMessage
    if send then pcall(send, ADDON_PREFIX, c.group .. " WSACK " .. c.nonce, "WHISPER", c.sender) end
end
local function admit(c, now)
    local members = c.group ~= "legacy" and memberKeys(c.group)
    local member = members and listed(members, c.key)
    if member then acknowledge(c) end
    if not members or member then
        verifyPending(now, members and {[c.group] = members}) -- Earlier updates that waited go first.
        local queued, why = commit(c, now)
        P.tick()
        return queued, why
    end
    if queuedFrom(c.key, c.level or c.nonce) >= MAX_QUEUED_PER_SENDER then noteReceive("sender_queue_full", c, now); return false end
    if #unverified >= MAX_UNVERIFIED then noteReceive("rejected_unknown_sender", c, now); return false end
    c.expires, c.quiet = now + VERIFY_SECONDS, P.quietHoursActive() or nil
    table.insert(unverified, c)
    noteReceive("verifying_sender", c, now)
    return false, "sender not in member list yet (" .. tostring(c.key) .. ")"
end
local receiveUpdate
-- Live updates; the debug log notes each with its result (no group name).
function P.receive(text, sender, channel)
    local result, why = receiveUpdate(text, sender, channel)
    -- Only addon packets: channel chat passes here too and is never logged.
    if type(text) == "string" and text:find("^WSTATUS%d") then
        S.debug("live " .. text:sub(1, 80) .. " from " .. tostring(sender) .. ": "
            .. (result and "shown" or ("dropped" .. (why and (" (" .. why .. ")") or ""))))
    end
    return result
end
receiveUpdate = function(text, sender, channel)
    text, sender, channel = S.string(text), S.string(sender), S.string(channel)
    if not receiving() then return false, "receiving off" end
    if type(text) ~= "string" or #text > 220 or type(channel) ~= "string" then return false, "bad packet" end
    local group = channels()[channel:lower()]
    if not group then return false, "group not selected on this character" end
    local key = P.senderKey(sender)
    if not key then return false, "bad sender" end
    if P.isSelf(sender) then return false, "taken for yourself (own name " .. tostring(P.ownName()) .. ")" end
    if group == "legacy" and not prefs.trusted[key] then return false, "legacy" end
    local client, kind, atText, nonce, encoded = text:match("^WSTATUS3 ([%w%-]+) (%a+) (%d+) ([%w%-]+) ([a-f0-9]+)$")
    local raw, automatic, armor, extended = false, false, false, false
    if not client then
        client,kind,atText,nonce,encoded=text:match("^WSTATUS8 ([%w%-]+) (%a+) (%d+) ([%w%-]+) (.+)$")
        raw,extended=client~=nil,client~=nil
    end
    if not client then
        client,kind,atText,nonce,encoded = text:match("^WSTATUS4 ([%w%-]+) (%a+) (%d+) ([%w%-]+) (.+)$")
        raw = client ~= nil
    end
    if not client then
        client,kind,atText,nonce,encoded = text:match("^WSTATUS5 ([%w%-]+) (%a+) (%d+) ([%w%-]+) (.+)$")
        raw,automatic = client~=nil,client~=nil
    end
    if not client then
        client,kind,atText,nonce,encoded=text:match("^WSTATUS7 ([%w%-]+) (%a+) (%d+) ([%w%-]+) (.+)$")
        raw,armor=client~=nil,client~=nil
    end
    if client then
        local allowed = {raid=true,epicmount=true,recap=true,introduction=true,loot=true, death=true, zone=true, quest=true, profession=true, dungeon=true, mount=true, reputation=true, unlock=true, pvp=true, battleground=true,
            achievement=WoWStatusAchievements and WoWStatusAchievements.available() or nil}
        if extended~=(kind=="raid" or kind=="epicmount" or kind=="recap") then return false end
        local at, now = tonumber(atText), S.now()
        if client ~= A.client_id or not allowed[kind] or #nonce > 64 or #encoded > (raw and 120 or 96)
            or (not raw and #encoded % 2 ~= 0) then return false end
        if late(sender, kind, at, now) then return false, "too old or ahead (clock)" end
        local detail = raw and encoded or encoded:gsub("..", function(pair) return string.char(tonumber(pair, 16)) end)
        if detail:find(S.CONTROL_OR_PIPE) then return invalidLogData(group,sender) end
        local lootInfo
        if armor and kind~="loot" then return false end
        if kind=="loot" then
            if not armor then return false end
            local quality,class,slot,id,name=detail:match("^(%d) (%d+) ([A-Z_]+) (%d+) (.+)$")
            lootInfo={quality=tonumber(quality),class_id=tonumber(class),equip_loc=slot,item_id=tonumber(id)}
            if not lootInfo.item_id or not name or not WoWStatusLoot.allowed(getCharacter().settings,lootInfo) then return false end
            detail="Equipped "..name
        end
        if automatic and kind~="dungeon" then return false end
        -- Achievements (#165) carry only a whitelisted ID; the name shown is this
        -- client's own. An unknown or malformed ID is dropped without a word.
        local achievement
        if kind=="achievement" then
            if not raw then return false end -- Only the WSTATUS4 form carries achievements.
            local AC=WoWStatusAchievements
            achievement=AC.id(detail)
            local shown=achievement and AC.text(achievement)
            if not shown then return false, "unknown achievement" end
            detail=shown
        end
        if kind=="dungeon" then
            if not automatic then return false end -- Old manual reports used WSTATUS4.
            local id,name=detail:match("^(%d+) (.+)$")
            id=tonumber(id)
            if not id or id<1 or id>1000000000 or #name>80 then return false end
            detail="First clear: " .. name
        end
        -- Ignore older addon versions' per-quest and per-skill spam.
        if kind == "quest" and not detail:match("^Completed %d+ quests!$") then return false end
        if kind == "profession" and detail:match(": %d+ / %d+") then return false end
        -- Check the text as it will be shown, after the loot and dungeon conversions.
        if WoWStatusJournal and not WoWStatusJournal.validText(kind,detail) then return invalidLogData(group,sender) end
        return admit({sender=sender, key=key, group=group, kind=kind, text=detail,
            automatic=automatic, at=at, nonce=nonce, loot=lootInfo or (achievement and {achievement_id=achievement})}, now)
    end
    local client, levelText, atText, nonce = text:match("^WSTATUS2 ([%w%-]+) LEVEL (%d+) (%d+) ([%w%-]+)$")
    if not client and A.client_id == "classic-era" then
        levelText, atText, nonce = text:match("^" .. PREFIX .. " LEVEL (%d+) (%d+) ([%w%-]+)$")
        if levelText then client = "classic-era" end
    end
    if client ~= A.client_id then return false end
    local level, at, now = tonumber(levelText), tonumber(atText), S.now()
    if not at or not nonce or #nonce > 64 then return false end
    if late(sender, nil, at, now) then return false end
    if not level or level < 2 or level > A.max_level then return invalidLogData(group,sender) end
    return admit({sender=sender, key=key, group=group, level=level, at=at, nonce=nonce}, now)
end

-- Big banners (#61): max level and every 10th level get a larger toast.
-- Successful first raid encounters and proven Classic epic mounts also qualify.
function P.bigMoment(item)
    if not prefs or not Z.get("big_banners", root) then return false end
    return P.bigEvent(item)
end
-- The same moments, whatever the banner setting: they can also have a sound of their own.
function P.bigEvent(item)
    if type(item) ~= "table" then return false end
    if item.kind=="raid" or item.kind=="epicmount" then return true end
    local level = S.number(item.level)
    return level ~= nil and level > 0 and (level % 10 == 0 or level == A.max_level)
end
local function anchor(frame, drop)
    local position = prefs and prefs.popup_position
    frame:ClearAllPoints()
    if type(position) == "table" and type(position.point) == "string" and type(position.x) == "number"
        and type(position.y) == "number" then
        frame:SetPoint(position.point, UIParent, position.relative or position.point, position.x, position.y - drop)
    else
        frame:SetPoint("TOP", 0, -170 - drop)
    end
end
-- Movable popups: unlocking shows a drag handle; the position is account-wide.
function P.setUnlocked(value)
    if not prefs then return end
    prefs.popup_unlocked = value == true
    if toast then toast.handle:SetShown(prefs.popup_unlocked) end
    if prefs.popup_unlocked then P.preview("level") end
end
function P.resetPosition()
    if not prefs then return end
    prefs.popup_position = nil
    if toast then anchor(toast, 0) end
end
-- Re-apply the size of a visible toast after a theme change.
function P.restyle()
    if toast and toast:IsShown() then
        toast:SetScale((toast.big and 1.35 or 1) * (WoWStatusTheme and WoWStatusTheme.scale(true) or 1))
    end
end
function P.setBigBanners(value) if prefs then Z.set("big_banners", value ~= false, root) end end
-- How long a notification stays (#159): 3 to 20 seconds, or 0 to stay until it is
-- dismissed. Account-wide; 6 (the old fixed length) is the default.
P.DURATIONS = {3, 4, 5, 6, 8, 10, 12, 15, 20, 0}
local DURATION = Z.entry("popup_duration")
P.DURATION_MIN, P.DURATION_MAX, P.DURATION_DEFAULT = DURATION.min, DURATION.max, DURATION.default
function P.duration() return Z.get("popup_duration", prefs and root) end
-- False for a value out of range; the old duration stays.
function P.setDuration(value)
    return prefs ~= nil and Z.set("popup_duration", value, root)
end
function P.durationLabel(value)
    value = value or P.duration()
    if value == 0 then return T("Until dismissed") end
    return WoWStatusLocale.F("%d seconds", value)
end
-- Seconds a notification stays and its fade-out at the end (a twelfth of it, so
-- half a second at the default 6). Until dismissed: forever, without a fade.
function P.lifetime(seconds)
    seconds = seconds or P.duration()
    if seconds == 0 then return math.huge, 0 end
    return seconds, seconds / 12
end
-- Reduce motion (#184): no slide-in, no fade and a steady glow, for players who
-- find moving or pulsing elements hard to bear. Account-wide, off by default.
P.STEADY_GLOW = .5
-- Seconds a toast takes to slide in when motion is not reduced.
P.ENTRANCE = .22
function P.reduceMotion() return prefs ~= nil and Z.get("reduce_motion", root) end
-- Settles a toast at once: fully visible, in place, with a glow that does not pulse.
local function steady(frame)
    frame:SetAlpha(1); anchor(frame, 0); frame.glow:SetAlpha(P.STEADY_GLOW)
end
-- A toast on screen settles on its next frame (its OnUpdate applies the still values).
function P.setReduceMotion(value)
    if not prefs then return end
    Z.set("reduce_motion", value == true, root)
    -- Turned off: a toast already shown keeps its place instead of sliding in again.
    if not P.reduceMotion() and toast and toast:IsShown() then toast.age = math.max(toast.age or 0, P.ENTRANCE) end
end
function P.options()
    return {unlocked = prefs and prefs.popup_unlocked == true, big_banners = not prefs or Z.get("big_banners", root),
        reduce_motion = P.reduceMotion()}
end

-- Reaction whispers offered on a friend's notification: a real chat whisper,
-- sent only when you click, at most once per notification.
local POSITIVE = {profession=true, dungeon=true, raid=true, mount=true, epicmount=true, reputation=true,
    unlock=true, pvp=true, quest=true, zone=true, loot=true, first=true, achievement=true}
-- A congratulation that says what for, whispered as written (or in Nynorsk).
P.CONGRATS = {loot="Congrats on the new gear!", quest="Congrats on all those quests!",
    profession="Congrats on the new profession rank!", dungeon="Congrats on the clear!", raid="Congrats on the boss kill!",
    mount="Congrats on the new mount!", epicmount="Congrats on the epic mount!",
    reputation="Congrats on the new reputation!", unlock="Congrats on the new ability!",
    pvp="Congrats on the promotion!", first="Congrats on the record!"}
function P.reactions(item)
    if type(item) ~= "table" or not S.string(item.sender) then return {} end
    -- Sample previews have nobody to whisper; record notices name a real friend.
    if item.preview and item.key ~= "local-notice" then return {} end
    if P.isSelf(item.sender) or not P.senderKey(item.sender) then return {} end
    local level = S.number(item.level)
    if level then return {"GZ!", "Congrats on level " .. level .. "!"} end
    -- A Hardcore death is permanent: paying respects only, no teasing (#163).
    if WoWStatusProgress.hardcoreDeath(item) then return {"F"} end
    if item.kind == "death" then return {"F", "Git Good"} end
    if item.kind == "introduction" then return {"Welcome!"} end
    if item.kind == "zone" then
        -- "Enjoy Stranglethorn Vale!" from the notification's "Entered Stranglethorn Vale".
        local zone = S.string(item.text) and S.trim(item.text:match("^Entered (.+)$") or "")
        if zone and zone ~= "" and #zone <= 48 and not zone:find(S.CONTROL_OR_PIPE) then return {"Enjoy " .. zone .. "!"} end
        return {"Congrats!"}
    end
    if POSITIVE[item.kind] then return {P.CONGRATS[item.kind] or "Congrats!"} end
    return {}
end
-- Clicks in the first 1.5 seconds are ignored: a click meant for something else
-- must not dismiss a notification that just appeared, or whisper a reaction.
P.CLICK_GUARD = 1.5
local function guarded() return toast ~= nil and toast.shownAt ~= nil and S.uptime() - toast.shownAt < P.CLICK_GUARD end
-- The log entry for a notification (or the entry itself), where a reaction is
-- remembered, so the notification and the log never whisper the same update twice.
local function entryOf(item)
    if type(item) ~= "table" or item.preview or not WoWStatusJournal or not WoWStatusJournal.entry then return nil end
    if item.id and item.client then return item end
    local id = item.nonce and WoWStatusJournal.eventID(item.sender, item.nonce)
    return id and WoWStatusJournal.entry(id) or nil
end
-- A reaction button's key in the voices' reaction banks, and its level or zone.
local function reactionKey(reaction)
    if reaction == "GZ!" then return "gz" end
    if reaction == "F" then return "f" end
    if reaction == "Git Good" then return "gitgood" end
    if reaction == "Welcome!" then return "welcome" end
    if reaction == "Congrats!" then return "congrats" end
    local level = reaction:match("^Congrats on level ([0-9]+)!$")
    if level then return "level", level end
    local zone = reaction:match("^Enjoy (.+)!$")
    if zone then return "enjoy", zone end
    for kind, text in pairs(P.CONGRATS) do
        if text == reaction then return "congrats_" .. kind end
    end
end
P.reactionKey = reactionKey
-- The text a reaction whispers, kept for that notification: a line in the chosen
-- reaction voice, or Classic: in Nynorsk a random line for GZ!, F and
-- "Enjoy <zone>!", else the translation.
function P.reactionText(item, reaction)
    if type(item) ~= "table" or type(reaction) ~= "string" then return reaction end
    item.reactionTexts = item.reactionTexts or {}
    local chosen = item.reactionTexts[reaction]
    if chosen then return chosen end
    -- For a Hardcore death "F" whispers only its plain, respectful wording: the
    -- voices' and the random Nynorsk lines include jokes about corpse runs (#163).
    local plain = WoWStatusProgress.hardcoreDeath(item)
    local key, value = reactionKey(reaction)
    local voiced = key and not plain and WoWStatusPersonalities and WoWStatusPersonalities.reactionLine(key, value)
    if voiced then
        item.reactionVoiced = item.reactionVoiced or {}
        item.reactionVoiced[reaction] = true
        item.reactionTexts[reaction] = voiced
        return voiced
    end
    local pools = not plain and WoWStatusLocale.lang() == "nn" and WoWStatusLocale.POOLS or {}
    local zone = reaction:match("^Enjoy (.+)!$")
    local pool = zone and pools.Enjoy or pools[reaction]
    if type(pool) == "table" and #pool > 0 then
        chosen = pool[math.random(#pool)]
        if zone then
            local at = chosen:find("{zone}", 1, true)
            chosen = chosen:sub(1, at - 1) .. zone .. chosen:sub(at + 6)
        end
    else chosen = T(reaction) end
    item.reactionTexts[reaction] = chosen
    return chosen
end
-- Nynorsk buttons describe the action, independently of the chosen whisper.
-- Keep the message translations separate: received reactions still recognise them.
local REACTION_ACTIONS = {gz="Congratulate", f="Pay respects", gitgood="Tease a little",
    welcome="Welcome them", level="Celebrate the level", enjoy="Wish a good journey"}
function P.reactionLabel(item, reaction)
    local text = P.reactionText(item, reaction)
    if WoWStatusLocale.lang() == "nn" then
        local key = reactionKey(reaction)
        local action = REACTION_ACTIONS[key] or (key and key:match("^congrats") and "Congratulate")
        if action then return T(action) end
    end
    if type(item) == "table" and item.reactionVoiced and item.reactionVoiced[reaction] then return T(reaction) end
    return text
end
local reactionButtons
function P.react(item, text)
    local entry = entryOf(item)
    if type(item) ~= "table" or item.reacted or (entry and entry.reacted) then return false end
    local send = A.chatSender and A.chatSender()
    if not send or A.chatRestricted() then return false end
    item.reacted = text
    -- Realm time, like received reactions, so the Reactions page orders both alike.
    if entry then entry.reacted, entry.reacted_at = text, WoWStatusSafe.now() end
    -- Reacted from the log while the notification is still up: its buttons go too.
    if entry and active and active ~= item and entryOf(active) == entry then
        active.reacted = text
        if toast and toast:IsShown() then reactionButtons() end
    end
    -- Send the chosen whisper; the button describes its intent. Chosen before the
    -- redraw, so the log and the Reactions page show the words actually sent.
    item.whispered = P.reactionText(item, text)
    if entry then entry.whispered = item.whispered end
    if WoWStatusJournal and WoWStatusJournal.redraw then WoWStatusJournal.redraw() end
    local sent = pcall(send, item.whispered, "WHISPER", nil, item.sender) == true
    -- Hear what you sent; never in quiet hours, like friends' reactions (#180).
    if sent and WoWStatusVoices and not P.quietHoursActive() then WoWStatusVoices.sent(item.whispered) end
    return sent
end
-- Reaction buttons sit top right beside the heading. Long ones (such as
-- "Enjoy Stranglethorn Vale!") get a row along the bottom instead, and the
-- notification grows to make room.
local TOAST_HEIGHT, BESIDE_HEADING, COUNTDOWN_ROOM = 124, 300, 36
-- During the click guard the buttons are greyed out and count down: "GZ! (1.2)".
local function guardButtons()
    if not toast or not toast.reactions then return end
    local left = toast.shownAt and P.CLICK_GUARD - (S.uptime() - toast.shownAt) or 0
    for _, button in ipairs(toast.reactions) do
        if button:IsShown() and button.reaction then
            if left > 0 then
                button:SetText((button.label or T(button.reaction)) .. string.format(" (%.1f)", left))
                if button.Disable then button:Disable() end
                button.waiting = true
            elseif button.waiting then
                button:SetText(button.label or T(button.reaction))
                if button.Enable then button:Enable() end
                button.waiting = nil
            end
        end
    end
end
reactionButtons = function()
    local item = toast.item
    local entry = entryOf(item)
    local list = item and not item.reacted and not (entry and entry.reacted) and P.reactions(item) or {}
    for i = #toast.reactions, 1, -1 do toast.reactions[i]:Hide() end
    local widths, total = {}, 0
    for i = 1, #list do
        local button = toast.reactions[i]
        if not button then
            button = CreateFrame("Button", nil, toast, "UIPanelButtonTemplate")
            button:SetSize(86, 24)
            button:SetScript("OnClick", function(self)
                if guarded() then return end
                local shown = toast.item
                if shown and P.react(shown, self.reaction) then
                    -- Reacted: the notification closes (the log card notes the whisper).
                    if GameTooltip and GameTooltip.GetOwner and GameTooltip:GetOwner() == toast then GameTooltip:Hide() end
                    P.dismiss() -- The next one follows on the next tick.
                    return
                end
                reactionButtons()
            end)
            toast.reactions[i] = button
        end
        local text = P.reactionLabel(item, list[i])
        button.reaction, button.label = list[i], text
        button:SetText(text)
        -- Wide enough for its text, never narrower than 86.
        local label = button.GetFontString and button:GetFontString()
        local measured = label and label.GetStringWidth and S.number(label:GetStringWidth())
        widths[i] = math.max(86, math.max(measured or 0, #text * 6) + 24 + COUNTDOWN_ROOM)
        total = total + widths[i] + (i > 1 and 4 or 0)
    end
    -- Beside the heading; else one row along the bottom; else one row each.
    local bottom, stacked = total > BESIDE_HEADING, total > 536
    toast.reactionRow = #list > 0 and (stacked and "stacked" or bottom and "bottom" or "top") or nil
    local rows = stacked and #list or bottom and 1 or 0
    local captionHeight = toast.detail:IsShown() and S.number(S.call(toast.detail.GetStringHeight, toast.detail)) or 0
    local bodyHeight = math.max(TOAST_HEIGHT, 84 + (captionHeight or 14) + 12)
    toast:SetSize(560, bodyHeight + (rows > 0 and rows * 28 + 6 or 0))
    local x = -12
    for i = #list, 1, -1 do
        local button = toast.reactions[i]
        button:SetSize(math.min(bottom and 536 or 260, widths[i]), 24)
        button:ClearAllPoints()
        if stacked then button:SetPoint("BOTTOMRIGHT", -12, 8 + (#list - i) * 28)
        elseif bottom then button:SetPoint("BOTTOMRIGHT", x, 8)
        else button:SetPoint("TOPRIGHT", x, -10) end
        x = x - (button.GetWidth and button:GetWidth() or widths[i]) - 4
        button:Show()
    end
    -- Short headings ("LEVEL UP!") sit beside top-row buttons.
    toast.heading:SetWidth((#list > 0 and not bottom) and math.max(120, 438 + x + 12) or 438)
    guardButtons()
end
-- Whether the mouse is over the visible notification (or one of its buttons).
function P.hovered()
    return toast ~= nil and toast:IsShown() and MouseIsOver ~= nil and MouseIsOver(toast) == true
end
-- The Hold key binding (#159): hover-to-pause for a controller or the keyboard.
-- It holds while the key is down; a new notification needs a new press. A press
-- holds for at most HOLD_LIMIT seconds, so a lost key-up (alt-tab, the game
-- menu) cannot keep a notification and the queue behind it forever.
P.HOLD_LIMIT = 60
local holding, heldSince = false, 0
function P.hold(down)
    holding = down == true and toast ~= nil and toast:IsShown()
    heldSince = S.uptime()
end
function P.holding()
    if holding and S.uptime() - heldSince > P.HOLD_LIMIT then holding = false end
    return holding
end
function P.held()
    return P.hovered() or (P.holding() and toast ~= nil and toast:IsShown())
end
-- Hide the shown notification; the next queued one follows on the next tick.
-- A click and the Dismiss key binding (a controller button) both land here.
function P.dismiss()
    if not (toast and toast:IsShown()) then return false end
    toast:Hide(); active = nil; holding = false
    displayed, nextDisplay = false, 0 -- Advance on the next tick, without dropping queued entries.
    return true
end
local function show(item, now)
    if not toast then
        toast = CreateFrame("Frame", "WoWStatusLevelPopup", UIParent)
        toast:SetSize(560, 124)
        anchor(toast, 0)
        toast:SetFrameStrata("DIALOG")
        toast:EnableMouse(true)
        toast:SetMovable(true)
        toast:RegisterForDrag("LeftButton")
        toast:SetScript("OnDragStart", function(self)
            if not prefs.popup_unlocked then return end
            self.dragging, self.moved = true, true
            self:StartMoving()
        end)
        toast:SetScript("OnDragStop", function(self)
            if not self.dragging then return end
            self:StopMovingOrSizing()
            self.dragging = false
            if self.GetPoint then
                local point, _, relative, x, y = self:GetPoint(1)
                if type(point) == "string" and type(x) == "number" and type(y) == "number" then
                    prefs.popup_position = {point=point, relative=relative, x=x, y=y}
                end
            end
        end)
        -- Hovering armor shows the item's tooltip with its stats.
        toast:SetScript("OnEnter", function(self) WoWStatusPresentation.itemTooltip(self, self.item, "ANCHOR_TOP") end)
        toast:SetScript("OnLeave", function(self)
            if GameTooltip and GameTooltip.GetOwner and GameTooltip:GetOwner() == self then GameTooltip:Hide() end
        end)
        toast:SetScript("OnMouseUp",function(self,button)
            if self.moved then self.moved = false; return end -- The end of a drag, not a click.
            if guarded() then return end
            -- Any click dismisses the toast (it does not open the log).
            if button=="LeftButton" or button=="RightButton" then P.dismiss() end
        end)
        local bg = toast:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints(); bg:SetColorTexture(.025, .035, .065, .96)
        toast.bg = bg
        if WoWStatusTheme then WoWStatusTheme.attach(toast, bg, true) end
        toast.accent = toast:CreateTexture(nil, "OVERLAY")
        toast.accent:SetPoint("TOPLEFT"); toast.accent:SetSize(560, 3)
        toast.icon = toast:CreateTexture(nil, "ARTWORK")
        toast.icon:SetPoint("TOPLEFT", 18, -22); toast.icon:SetSize(64, 64)
        toast.glow = toast:CreateTexture(nil, "OVERLAY")
        toast.glow:SetTexture("Interface\\Buttons\\UI-ActionButton-Border")
        toast.glow:SetPoint("CENTER", toast.icon, "CENTER"); toast.glow:SetSize(112, 112)
        toast.glow:SetBlendMode("ADD")
        toast.heading = toast:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        toast.heading:SetPoint("TOPLEFT", 104, -14); toast.heading:SetWidth(438)
        toast.heading:SetJustifyH("LEFT")
        toast.message = toast:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
        toast.message:SetPoint("TOPLEFT", 104, -38); toast.message:SetWidth(438)
        toast.message:SetJustifyH("LEFT")
        toast.detail = toast:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        toast.detail:SetPoint("TOPLEFT", 104, -84); toast.detail:SetWidth(438)
        toast.detail:SetWordWrap(true)
        toast.detail:SetJustifyH("LEFT")
        toast.handle = toast:CreateTexture(nil, "OVERLAY")
        toast.handle:SetPoint("BOTTOMLEFT", toast, "TOPLEFT"); toast.handle:SetSize(560, 10)
        toast.handle:SetColorTexture(1, .82, .25, .8)
        toast.handle:SetShown(prefs.popup_unlocked == true)
        toast.reactions = {}
        toast:SetScript("OnUpdate", function(self, elapsed)
            guardButtons()
            if self.dragging then return end -- Hold still and stay visible while being moved.
            -- While the mouse is over it (or its buttons), or the Hold binding is down, it
            -- stays and does not count down.
            -- Reduce motion has no entrance to wait for.
            local still = P.reduceMotion()
            if P.held() and (still or (self.age or 0) > P.ENTRANCE) then
                self.age = math.min(self.age or 0, 1)
                if still then steady(self) else self:SetAlpha(1); anchor(self, 0) end
                return
            end
            self.age = (self.age or 0) + elapsed
            local life, tail = self.life or 6, self.tail or .5
            -- Reduce motion: shown and hidden at once, without sliding or pulsing.
            local entrance = still and 1 or math.min(1, self.age / P.ENTRANCE)
            local fade = (still or tail <= 0) and 1 or math.max(0, math.min(1, (life - self.age) / tail))
            self:SetAlpha(entrance * fade)
            anchor(self, (1 - entrance) * 12)
            self.glow:SetAlpha(still and P.STEADY_GLOW or .5 + .3 * math.sin(self.age * 7))
            if self.age >= life then self:Hide(); active = nil end
        end)
    end
    local alias = not item.preview and prefs.trusted[item.key]
    local name = item.sender:match("^[^-]+") or item.sender
    -- Medal notices name a real friend; preview names never match a friend's list.
    if WoWStatusRoster and WoWStatusRoster.displayName then name = WoWStatusRoster.displayName(item.sender) end
    if type(alias) == "string" and alias ~= "" then name = alias .. "’s " .. name end
    if item.own then name = T("You") end
    name = name:gsub("|", "||")
    local texture, r, g, b, heading = WoWStatusPresentation.theme(item)
    local big = P.bigMoment(item)
    if big and item.level then
        local level = S.number(item.level)
        heading = level == A.max_level and "MAXIMUM LEVEL!" or ("LEVEL " .. level .. "!")
    end
    if item.combo and not item.preview then heading = T("COMBO") .. " x" .. item.combo.count .. "!" end
    toast:SetScale((big and 1.35 or 1) * (WoWStatusTheme and WoWStatusTheme.scale(true) or 1))
    toast.big, toast.item = big, item
    toast.handle:SetShown(prefs.popup_unlocked == true)
    toast.icon:SetTexture(texture)
    toast.glow:SetVertexColor(r,g,b)
    toast.accent:SetColorTexture(r,g,b,1)
    toast.heading:SetTextColor(r,g,b); toast.heading:SetText(T(heading))
    toast.message:SetHeight(42)
    local detail = item.level and ("reached level " .. item.level .. "!"
        .. ((item.count or 1) > 1 and (" (" .. item.count .. " recorded level-ups)") or ""))
        or ((item.text or "Shared an update"):gsub("|", "||"))
    local bgStats
    if item.kind == "battleground" then detail, bgStats = WoWStatusBattlegrounds.parts(detail) end
    detail = WoWStatusPresentation.colourItem(item, T(detail))
    toast.message:SetText(name .. ((item.level or item.kind=="guard") and " " or " — ") .. detail)
    local flavour=bgStats or WoWStatusFlavour.text(item)
    if item.combo and not item.preview then flavour = item.combo.names:gsub("|", "||") end
    toast.detail:SetText(flavour)
    toast.detail:SetShown(flavour~="")
    toast.shownAt = S.uptime()
    reactionButtons()
    toast.age = 0
    toast.life, toast.tail = P.lifetime()
    holding = false
    -- The log card offers the same reactions for a minute after this.
    local entry = not item.preview and entryOf(item)
    if entry and not entry.owner then entry.shown_at = S.now() end
    if P.reduceMotion() then steady(toast) else toast:SetAlpha(0) end
    toast:Show()
    -- The toast's OnUpdate hides it on time; tick() is the fallback (see there).
    item.hide_at = now + toast.life
    active, displayed, displayedAt = item, true, now
    if not item.preview then prefs.last_receive={state="displayed",sender=item.sender,kind=item.kind or "level",at=now} end
    P.playSound(P.soundFor(item))
end


-- A local-only notice (for example a new First). Never logged, sent or opened in the log.
-- Notices wait for the next tick, so they follow the update that caused them.
local notices = {}
function P.notice(item)
    -- Quiet hours: a notice about a friend is skipped; the Records page has it.
    if not prefs or #incoming + #notices >= 128 then return false end
    if not wantedPopup(item) then return false end
    if P.quietHoursActive() and not P.isSelf(item.sender) then return false end
    if item.sender and WoWStatusMutes and WoWStatusMutes.popupsMuted(item.sender) then return false end
    item.preview, item.key, item.received_at = true, "local-notice", S.now()
    table.insert(notices, item)
    return true
end
-- The player's own milestones, shown to themselves: friends react to them in
-- whispers, which make no sense without knowing what was announced. Only what is
-- shared with the group, and not what the player cannot miss or the game already
-- announces with a window of its own (deaths, match results, achievements).
local OWN_KINDS = {level=true, quest=true, profession=true, zone=true, loot=true, dungeon=true, raid=true,
    mount=true, epicmount=true, reputation=true, unlock=true, pvp=true}
function P.ownMilestones() return prefs ~= nil and Z.get("own_milestones", root) end
function P.setOwnMilestones(value)
    if not prefs then return end
    Z.set("own_milestones", value == true, root)
    if value then return end
    -- Turned off: those waiting or on screen go too.
    for i = #notices, 1, -1 do if notices[i].own then table.remove(notices, i) end end
    dropQueued(function(item) return not item.own end)
end
function P.own(character, event)
    if not event or not OWN_KINDS[event.kind] or not P.ownMilestones() then return false end
    if event.data.synthetic or not canShare(character, event) or not WoWStatusJournal then return false end
    -- The log entry has the same facts and caption as the card in the log.
    local nonce = P.eventNonce(event)
    local e = nonce and WoWStatusJournal.entry(WoWStatusJournal.eventID(P.ownName(), nonce))
    if not e then return false end
    local item = {sender=e.sender, own=true, kind=e.kind, level=e.level, text=e.text, quality=e.quality,
        class_id=e.class_id, equip_loc=e.equip_loc, item_id=e.item_id, flavour=WoWStatusFlavour.text(e)}
    if not P.notice(item) then return false end
    -- Ahead of the records this milestone just set.
    local at = #notices
    while at > 1 and notices[at - 1].kind == "first" and P.isSelf(notices[at - 1].sender) do
        notices[at], notices[at - 1] = notices[at - 1], item
        at = at - 1
    end
    return true
end
-- A friend muted just now (#169) loses the popups and record notices already
-- waiting, and the one on screen goes away. Their log entries stay.
local function mutedItem(item)
    return (not item.preview or item.key == "local-notice") and WoWStatusMutes.popupsMuted(item.sender)
end
function P.dropMuted()
    if not WoWStatusMutes then return end
    for _, list in ipairs({incoming, notices}) do
        for i = #list, 1, -1 do if mutedItem(list[i]) then table.remove(list, i) end end
    end
    if active and mutedItem(active) then P.dismiss() end
end

function P.preview(kind, sample)
    if not prefs then return end
    local samples = {
        introduction="Joined the WoW Status group", loot="Equipped Robe of the Archmage",
        death="Died — total tracked deaths: 15",
        zone="Entered Stranglethorn Vale", quest="Completed 100 quests!",
        profession="Tailoring: Expert (225 max)",
        profession_learned="Learned Blacksmithing (Apprentice)",
        dungeon="First clear: The Deadmines", mount="First mount: Brown Horse",
        reputation="Exalted with Ironforge", unlock="Unlocked Bear Form", pvp="Promoted to Sergeant",
    }
    if A.classicProfessionTitles==false then
        samples.profession="Learned Inscription"
        samples.profession_learned="Learned Inscription"
    end
    if A.pvpText then samples.pvp=A.pvpText("",101) end
    if kind ~= "level" and not samples[kind] then return end
    if #incoming >= 128 then notify("Notification queue is full; wait for previews to finish."); return end
    table.insert(incoming, {sender="Previewlock",key="local-preview",kind=kind=="profession_learned" and "profession" or kind,text=samples[kind],
        level=kind=="level" and 33 or nil,quality=kind=="loot" and 4 or nil,received_at=S.now(),preview=true,sample=sample})
    P.tick()
end

-- A sample for a changed setting (#159): earlier samples, waiting or shown, make
-- way, so trying several values does not queue a sample for each.
function P.sample(kind)
    if not prefs then return end
    for i = #incoming, 1, -1 do
        if incoming[i].sample then table.remove(incoming, i) end
    end
    if active and active.sample then P.dismiss() end
    P.preview(kind, true)
end

local function tick()
    if not prefs then return end
    for _, item in ipairs(notices) do table.insert(incoming, item) end
    notices = {}
    local now = S.now()
    syncGroups()
    if not receiving() then
        unverified = {}
        dropQueued(function(item) return item.preview end)
    end
    if now ~= lastVerify then verifyPending(now) end -- At most once a second.
    -- Quiet hours: commit queues nothing in them; what was queued or on screen
    -- when they began leaves too (it is in the log), so nothing pops up hours
    -- later. Settings previews and the player's own notices stay.
    if P.quietHoursActive() then
        dropQueued(function(item) return item.preview and (item.key ~= "local-notice" or P.isSelf(item.sender)) end)
    end
    if active and not active.preview and not (active.group_id
        and WoWStatusGroups.contains(getCharacter(), active.group_id)) and not prefs.trusted[active.key] then
        active = nil
        if toast then toast:Hide() end
    end
    -- Combat only holds what is shown. Sending carries on: addon messages are not
    -- combat-protected, and holding them let queued updates expire unsent.
    -- Quiet mode holds them too, the player's own milestones included (previews
    -- from the settings still show).
    local function exempt(item) return item and item.preview and not item.own end
    local quietNow = P.quiet() and not exempt(active) and not exempt(incoming[1])
    if combat() or quietNow then
        if active then
            table.insert(incoming, 1, active)
            active = nil
            if toast then toast:Hide() end
        end
    else
        -- Held (and on screen): OnUpdate restarts the countdown from a second, so
        -- the fallback moves too.
        if active and toast:IsVisible() and P.held() then active.hide_at = math.max(active.hide_at, now + toast.life) end
        -- S.now() counts whole seconds, so while the toast's own countdown runs (it is
        -- visible and counting), that decides, for up to two seconds more. Else (UI
        -- hidden, or a countdown that stopped) this hides it.
        local counting = toast and (toast.age or 0) > 0 and toast:IsVisible() and toast.age < toast.life
        if active and now >= active.hide_at and (not counting or now >= active.hide_at + 2) then
            active = nil; if toast then toast:Hide() end
        end
        if displayed and not active then
            displayed, nextDisplay = false, math.min(now + 1, displayedAt + toast.life + 1)
        end
        if (receiving() or (#incoming > 0 and incoming[1].preview)) and not active and #incoming > 0 and now >= nextDisplay then
            local item = table.remove(incoming, 1)
            if (item.preview or (item.group_id and WoWStatusGroups.contains(getCharacter(), item.group_id))
                or prefs.trusted[item.key]) and wantedPopup(item)
                and (item.kind~="guard" or canShare(getCharacter())) then show(item, now) end
        end
    end
    P.checkDeliveries(now)
    if #outgoing == 0 or now < nextSend then return end
    local item, character = outgoing[1], getCharacter()
    -- Every target is tried until receivers would drop the packet as stale,
    -- however many whispers are queued ahead of it (#9).
    if not canShare(character, item.event) or S.now() - item.at > LIVE_WINDOW
        or (item.group_id and not WoWStatusGroups.contains(character, item.group_id)) then
        table.remove(outgoing, 1)
        status("cancelled_or_expired", item.event)
        return
    end
    if not joined(item.group_id) then status("not_joined", item.event); return end
    if A.chatRestricted() then status("chat_restricted", item.event); return end
    local send, args
    if item.group_id then
        send = C_ChatInfo and C_ChatInfo.SendAddonMessage or SendAddonMessage
        if not send then status("unsupported_addon_whispers", item.event); return end
        if not item.targets then
            local targets = P.peers(item.group_id)
            -- Shown alone in the channel: send to the friends whose lists arrived
            -- recently instead of waiting (offline ones simply do not get it).
            if #targets == 0 and lonely(item.group_id) and WoWStatusRoster and WoWStatusRoster.recentMembers then
                targets = WoWStatusRoster.recentMembers(item.group_id)
                item.fromLists = #targets > 0 or nil -- The member list cannot say who left.
                if #targets > 0 then S.debug("member list empty: sending to " .. #targets .. " friends from their lists") end
            end
            if #targets == 0 then status("waiting_for_group_peers", item.event); return end
            item.targets, item.target, item.since, item.checked = targets, 1, now, now
        elseif now - item.checked >= 10 then
            -- The list is taken at the first send and can be minutes old by the
            -- last, or partial while the roster was loading: when the member
            -- count changes, read the roster again and add peers not yet listed.
            item.checked = now
            if rosterChanged(item.group_id) then
                local listed = {}
                for _, name in ipairs(item.targets) do listed[P.senderKey(name) or name] = true end
                for _, name in ipairs(P.peers(item.group_id)) do
                    local key = P.senderKey(name)
                    if key and not listed[key] and #item.targets < 64 then listed[key] = true; item.targets[#item.targets + 1] = name end
                end
            end
        end
        -- Skip a peer that a newer complete roster read no longer lists, or that this
        -- update already reached through another shared group.
        local function reached(target)
            local delivered = item.event and deliveredTo[item.event]
            return delivered ~= nil and delivered[P.senderKey(target) or ""] == true
        end
        local function left(target) return not item.fromLists and departed(item.group_id, target, item.since) end
        while left(item.targets[item.target]) or reached(item.targets[item.target]) do
            local gone = left(item.targets[item.target])
            item.unsure = nil -- A pending retry was for that peer.
            if item.target == #item.targets then
                table.remove(outgoing, 1)
                -- Peers reached through another group leave the last status as it was.
                if gone then status("remaining_peers_left", item.event) end
                return
            end
            item.target = item.target + 1
        end
        args = {ADDON_PREFIX, item.group_id .. " " .. item.message, "WHISPER", item.targets[item.target]}
    else
        send = A.chatSender()
        if not send then status("unsupported_api", item.event); return end
        args = {item.message, "CHANNEL", nil, tostring(joined(item.group_id))}
    end
    local unpackArgs = unpack or table.unpack
    if args[3] == "WHISPER" then P.whispered(args[4]) end
    local result, wait = W.attempt(send, item, pacing, now, unpackArgs(args, 1, 4))
    S.debug("live send " .. tostring(item.event and item.event.kind) .. " to " .. tostring(args[4]) .. ": " .. tostring(result))
    -- A throttled whisper goes to the same target again after a pause; only a
    -- send that went out or failed moves on to the next target.
    if wait then
        nextSend = now + wait
        status(result .. "_retrying", item.event, args[4])
        return
    end
    nextSend = now + 1
    if item.targets and item.target < #item.targets then item.target = item.target + 1
    else table.remove(outgoing, 1) end
    if result == "sent" and item.event and args[3] == "WHISPER" then
        deliveredTo[item.event] = deliveredTo[item.event] or {}
        deliveredTo[item.event][P.senderKey(args[4]) or ""] = true
        P.awaitDelivery(item, args[4], now)
    end
    if result == "sent" then status("attempted_no_receipt", item.event, args[4])
    elseif result == "offline" then status("peer_offline", item.event, args[4])
    else
        status("blocked_or_uncertain", item.event, args[4])
        if not item.warned then
            item.warned = true -- Once per update, not once per peer.
            notify("In-game update blocked/uncertain; see /wstatus popup status.")
        end
    end
end

-- Sent live updates waiting for a confirmation: {nonce, target, key, group, message, at, tries}.
local pending = {}
function P.pendingDeliveries() return pending end
local function supportsAcks(target)
    local R = WoWStatusRoster
    local version = R and R.versionOf and R.versionOf(target)
    return version ~= nil and R.ACK_VERSION ~= nil and (version == R.ACK_VERSION or R.isNewer(version, R.ACK_VERSION))
end
function P.awaitDelivery(item, target, now)
    local nonce = item.event and P.eventNonce(item.event)
    local key = P.senderKey(target)
    if not nonce or not key or not item.group_id then return end
    if #pending >= 200 then table.remove(pending, 1) end
    table.insert(pending, {nonce=nonce, target=target, key=key, group=item.group_id, message=item.message, event=item.event, at=now, tries=1})
end
function P.delivered(sender, nonce)
    local key = P.senderKey(sender)
    if not key then return false end
    for i = #pending, 1, -1 do
        if pending[i].key == key and pending[i].nonce == nonce then table.remove(pending, i) end
    end
    if WoWStatusRoster and WoWStatusRoster.reached then WoWStatusRoster.reached(sender) end
    S.debug("live update confirmed by " .. tostring(sender))
    return true
end
function P.checkDeliveries(now)
    for i = #pending, 1, -1 do
        local item = pending[i]
        if not canShare(getCharacter(), item.event) then
            table.remove(pending, i)
        elseif now - item.at >= P.ACK_WAIT then
            if not supportsAcks(item.target) then
                table.remove(pending, i) -- Older versions never confirm.
            elseif item.tries < 2 then
                item.tries, item.at = 2, now
                local send = C_ChatInfo and C_ChatInfo.SendAddonMessage or SendAddonMessage
                if send and not A.chatRestricted() then
                    P.whispered(item.target)
                    pcall(send, ADDON_PREFIX, item.group .. " " .. item.message, "WHISPER", item.target)
                end
                S.debug("live update not confirmed by " .. item.target .. ": sent again")
            else
                table.remove(pending, i)
                if WoWStatusRoster and WoWStatusRoster.unreached then WoWStatusRoster.unreached(item.target) end
                S.debug("live update never confirmed by " .. item.target)
            end
        end
    end
end
local ticking = false
function P.tick()
    if ticking then return end
    ticking = true
    local ok, problem = pcall(tick)
    ticking = false
    if not ok then error(problem) end
end

local function eventText(event)
    local data = event.data or {}
    if event.kind=="raid" or event.kind=="epicmount" or event.kind=="recap"
        or event.kind == "dungeon" or event.kind == "mount" or event.kind == "reputation"
        or event.kind == "unlock" or event.kind == "pvp" then return data.text end
    if event.kind == "introduction" then return "Joined the WoW Status group" end
    if event.kind == "achievement" then return WoWStatusAchievements.text(data.achievement_id) end
    if event.kind == "quest" then
        return data.completed and ("Completed " .. data.completed .. " quests!") or nil
    end
    if event.kind == "profession" and data.learned then
        local title=data.title or (A.classicProfessionTitles~=false and WoWStatusProgress.professionTitle(data.max_skill))
        return "Learned " .. (data.name or "Profession") .. (title and (" ("..title..")") or "")
    end
    if event.kind == "profession" then return (data.name or "Profession") .. ": " .. (data.title or WoWStatusProgress.professionTitle(data.max_skill)) .. " (" .. (data.max_skill or "?") .. " max)" end
    if event.kind == "death" and data.hardcore == true then return WoWStatusProgress.HARDCORE_DEATH end
    if event.kind == "death" then return data.total_deaths and ("Total deaths: " .. data.total_deaths) or "Died" end
    if event.kind == "session" then return data.state == "addon_loaded" and "Started a session" or "Ended a session" end
    if event.kind == "battleground" then
        return WoWStatusBattlegrounds.text(data)
    end
    if event.kind == "zone" then return "Entered " .. (data.zone or "a new zone") end
    if event.kind == "loot" or event.kind == "equipment" then
        local item = data.item and data.item:match("%[([^%]]+)%]") or "an item"
        return (event.kind=="loot" and not data.first_equip and "Looted " or "Equipped ") .. item
    end
end
P.canShare = canShare
P.eventText = eventText
function P.broadcast(character, event)
    if not event or event.kind == "session" or event.kind == "equipment" or not canShare(character, event) or event.data.synthetic then return end
    local nonce = P.eventNonce(event)
    if not nonce then return end
    local text
    if event.kind=="loot" then
        local info=WoWStatusLoot.eventInfo(event.data)
        if not WoWStatusLoot.allowed(character.settings,info) then return end
        local name=info.name or (info.item or ""):match("%[([^%]]+)%]") or "Armor"
        name=name:gsub(S.CONTROL_OR_PIPE," ")
        name=S.cut(name,72)
        text="WSTATUS7 "..A.client_id.." loot "..event.at.." "..nonce.." "..info.quality.." "..info.class_id.." "..info.equip_loc.." "..info.item_id.." "..name
    elseif event.kind == "dungeon" then
        local id,name=event.data.instance_id,event.data.name
        if type(id)~="number" or id<1 or id>1000000000 or type(name)~="string" or #name>80 or name:find(S.CONTROL_OR_PIPE) then return end
        text="WSTATUS5 " .. A.client_id .. " dungeon " .. event.at .. " " .. nonce .. " " .. id .. " " .. name
    elseif event.kind == "achievement" then
        -- The ID alone: receivers name it from their own client (#165).
        local id=WoWStatusAchievements.id(event.data.achievement_id)
        if not id then return end
        text="WSTATUS4 " .. A.client_id .. " achievement " .. event.at .. " " .. nonce .. " " .. id
    elseif event.kind == "level" then
        if event.data.level < 2 or event.data.level > A.max_level then return end
        text = "WSTATUS2 " .. A.client_id .. " LEVEL " .. event.data.level .. " " .. event.at .. " " .. nonce
    else
        if event.kind == "loot" and (event.data.quality or 0) < Z.get("loot_quality", character) then return end
        local detail = eventText(event)
        if not detail then return end
        detail = S.stripEscapes(detail):gsub(S.CONTROL_OR_PIPE, " ")
        if not detail:find("[^ ]") then return end
        local extended=event.kind=="raid" or event.kind=="epicmount" or event.kind=="recap"
        local modern = extended or event.kind == "introduction" or event.kind == "dungeon" or event.kind == "mount" or event.kind == "reputation"
            or event.kind == "unlock" or event.kind == "pvp" or event.kind == "battleground"
        local limit = modern and 120 or 48
        detail = S.cut(detail, limit)
        -- Never send a text that updated receivers would reject and report as invalid.
        if WoWStatusJournal and not WoWStatusJournal.validText(event.kind, detail) then
            status("invalid_text", event); return
        end
        local encoded = modern and detail or detail:gsub(".", function(char) return string.format("%02x", char:byte()) end)
        text = (extended and "WSTATUS8 " or modern and "WSTATUS4 " or "WSTATUS3 ") .. A.client_id .. " " .. event.kind .. " " .. event.at .. " " .. nonce .. " " .. encoded
    end
    if #text > 220 then return end
    -- Updates stay queued for up to LIVE_WINDOW; a full queue says so.
    local groups, full = WoWStatusGroups.selected(character), false
    local items = {}
    for id in pairs(groups) do
        if event.group_ids and event.group_ids[id] then items[#items + 1] = {message = text, at = event.at, event = event, group_id = id} end
    end
    if not next(groups) and prefs.legacy_channel then items[#items + 1] = {message = text, at = event.at, event = event} end
    -- Achievements (#165): only a send that will be queued uses the session cap.
    -- Past it the event stays in the log, which friends catch up quietly.
    if event.kind == "achievement" and #items > 0 and #outgoing < 32 and not WoWStatusAchievements.spend() then
        status("session_cap", event); return
    end
    for _, item in ipairs(items) do
        if #outgoing < 32 then table.insert(outgoing, item) else full = true end
    end
    status(full and "send_queue_full" or #outgoing > 0 and "queued" or "no_group_selected", event)
    P.tick()
end

function P.privacyChanged()
    if not prefs then return end
    local kept = {}
    for _, item in ipairs(outgoing) do
        if canShare(getCharacter(), item.event) then table.insert(kept, item) end
    end
    outgoing = kept
    for i = #pending, 1, -1 do
        if not canShare(getCharacter(), pending[i].event) then table.remove(pending, i) end
    end
    dropQueued(wantedPopup)
    for i = #notices, 1, -1 do if not wantedPopup(notices[i]) then table.remove(notices, i) end end
    kept = {}
    for _, item in ipairs(unverified) do
        if WoWStatusSharing.wants(getCharacter(), item.kind or "level") then kept[#kept+1] = item end
    end
    unverified = kept
    if not canShare(getCharacter()) and prefs.last_send then status("disabled_by_character_privacy") end
end

function P.showActivity()
    if WoWStatusJournal then WoWStatusJournal.show() end
end

-- "185 s behind realm time" for a difference of -185 seconds; pcClock: it was
-- measured on this PC's clock, without realm time.
local function realmOffset(seconds, pcClock)
    return math.abs(seconds).." s "..(seconds<0 and "behind" or "ahead of")
        ..(pcClock and " this PC's clock" or " realm time")
end
function P.command(text)
    if not prefs then return end
    local command, rest = text:match(S.SPLIT_WORD)
    if groupMode() and (command == "on" or command == "off" or command == "send") then
        notify("Group membership automatically enables updates. Remove a group in /wstatus groups to leave it.")
        return
    end
    if command == "on" then prefs.receive = true; notify("Popup reception enabled for your selected group IDs. Use /wstatus groups to choose them.")
    elseif command == "off" then
        prefs.receive, prefs.broadcast = false, false
        clear()
        status("disabled")
        notify("Popup reception and broadcasts are off.")
    elseif command == "send" and (rest == "on" or rest == "off") then
        prefs.broadcast = rest == "on"
        if not prefs.broadcast then outgoing, nextSend, pacing = {}, 0, {} end
        notify(prefs.broadcast and "Broadcasts enabled for shared characters with level collection. Group updates use addon whispers; both players must be reachable in WoW."
            or "Popup broadcasts disabled.")
    elseif command == "sound" and (rest == "on" or rest == "off") then
        prefs.sound = rest == "on"
        notify("Popup sound " .. rest .. ".")
    elseif command == "channel" and rest:match("^WStatus[%w]+$") and #rest <= 30 then
        if next(WoWStatusGroups.selected(getCharacter())) then
            notify("Group IDs control popup channels. Edit /wstatus groups instead."); return
        end
        clear()
        prefs.channel, prefs.legacy_channel = rest, true
        notify("Channel selected. Join it yourself with /join " .. rest .. ". Everyone must choose the same channel.")
    elseif command == "trust" or command == "untrust" then
        local sender, alias = rest:match(S.SPLIT_WORD)
        local key = P.senderKey(sender)
        if not key or #alias > 40 or alias:find(S.CONTROL_OR_PIPE) then notify("Use trust Character-Realm [optional friend label]."); return end
        if command == "trust" then
            local count = 0
            for _ in pairs(prefs.trusted) do count = count + 1 end
            if count >= 200 and not prefs.trusted[key] then notify("Trust list is full."); return end
            prefs.trusted[key] = alias ~= "" and alias or true
        else prefs.trusted[key] = nil end
        notify("Trust preference updated for " .. sender .. ".")
        P.tick()
    elseif command == "test" then
        if not receiving() then notify("Join a group first, or use /wstatus popup on for a local preview."); return end
        if #incoming < 20 then
            table.insert(incoming, {sender = "Preview", key = "local-preview", level = 25,
                received_at = S.now(), preview = true})
            P.tick()
        end
    elseif command == "status" then
        notify("Runtime "..P.runtimeVersion.." · "..A.display_name.." · "..(A.realmName() or "unknown realm")
            .." · "..(S.stringCall(UnitFactionGroup,"player") or "unknown faction"))
        notify((groupMode() and "Group updates: automatic" or ("Legacy popups: receive=" .. tostring(prefs.receive) .. ", broadcast=" .. tostring(prefs.broadcast)))
            .. ", sound=" .. tostring(prefs.sound) .. ", channel=" .. prefs.channel
            .. ", groups=" .. WoWStatusGroups.text(getCharacter()) .. ".")
        for id in pairs(WoWStatusGroups.selected(getCharacter())) do
            local peers=P.peers(id)
            notify("Group "..id..": joined="..tostring(joined(id)~=nil)..", discovered peers="..#peers
                ..(pendingRoster and pendingRoster.group==id and " (roster loading)" or ""))
            if #peers>0 then notify("Peer names: "..table.concat(peers,", ")) end
        end
        notify("Last broadcast: " .. (prefs.last_send and prefs.last_send.state or "none")
            ..(prefs.last_send and prefs.last_send.target and (" to "..prefs.last_send.target) or "")
            .."; updates still sending="..#outgoing)
        local received=prefs.last_receive
        notify("Last received: "..(received and (received.kind.." from "..received.sender.." — "..received.state) or "none")
            .."; popup queue="..#incoming.."; awaiting roster="..#unverified.."; in combat="..tostring(combat() and true or false))
        local dropped=prefs.last_dropped
        if type(dropped)=="table" and type(dropped.offset)=="number" and type(dropped.at)=="number" then
            local ago=math.max(0,S.now()-dropped.at)
            notify("Last dropped: "..tostring(dropped.kind).." from "..tostring(dropped.sender).." — "..tostring(dropped.state)
                .." (stamped "..realmOffset(dropped.offset,dropped.pc_clock)..", "
                ..(ago<120 and (ago.." s") or (math.floor(ago/60).." min")).." ago)")
        end
        local offset=S.clockOffset()
        -- Within a minute of a whole number of half hours: a time zone mix-up, on
        -- this PC or in the game's realm clock (#25 checks GetServerTime).
        local halves=offset and math.floor((math.abs(offset)+60)/1800)
        local zone=halves and halves>=1 and math.abs(math.abs(offset)-halves*1800)<=60
        notify("Clock: "..(not offset and "realm time unavailable; using this PC's clock"
            or math.abs(offset)<=1 and "this PC matches realm time"
            or ("this PC is "..realmOffset(offset)))
            ..(zone and " (check the PC's time zone)" or "")..".")
    else
        notify("Popup commands: on | off | send on/off | sound on/off | channel WStatusNAME")
        notify("Trust: trust Character-Realm [friend label] | untrust Character-Realm. Test: test. Diagnostics: status.")
    end
end

frame:RegisterEvent("CHAT_MSG_CHANNEL")
frame:RegisterEvent("CHAT_MSG_ADDON")
frame:RegisterEvent("CHANNEL_ROSTER_UPDATE")
frame:RegisterEvent("PLAYER_REGEN_ENABLED")
frame:RegisterEvent("PLAYER_REGEN_DISABLED")
frame:SetScript("OnEvent", function(_, event, ...)
    if not prefs or not getCharacter then return end
    if event == "CHAT_MSG_ADDON" then
        local prefix, text, distribution, sender = ...
        prefix, text, distribution = S.string(prefix), S.string(text), S.string(distribution)
        if prefix ~= ADDON_PREFIX or distribution ~= "WHISPER" or not text or #text > 243 then return end
        local group, message = text:match("^([a-f0-9]+) (.+)$")
        local ack = message and message:match("^WSACK ([%w%-]+)$")
        if ack and group and WoWStatusGroups.contains(getCharacter(), group) then
            if #ack <= 64 then P.delivered(S.string(sender), ack) end
        elseif group and WoWStatusGroups.valid(group) and WoWStatusGroups.contains(getCharacter(), group) then
            P.vouch(group, S.string(sender))
            P.receive(message, sender, WoWStatusGroups.channel(group))
        else
            S.debug("live update for another group from " .. tostring(S.string(sender)))
        end
    elseif event == "CHAT_MSG_CHANNEL" then
        local text, sender, _, _, _, _, _, _, channel = ...
        channel,sender=S.string(channel),S.string(sender)
        local group=channel and channels()[channel:lower()]
        if group then P.notePeer(group,sender) end
        P.receive(text, sender, channel)
        P.tick()
    else P.tick() end
end)
local accumulated = 0
frame:SetScript("OnUpdate", function(_, elapsed)
    accumulated = accumulated + elapsed
    if accumulated >= .25 then accumulated = 0; P.tick() end
end)
