--- === Zyt ===
---
--- Work or private: a menu-bar clock that knows which one is running. Every
--- half minute, and whenever another application comes to the front, it looks
--- at the frontmost window, asks the rules, and keeps the answer as a segment.
--- Locks, sleep and idle time end a segment; the rows go to a CSV that
--- `zyt week` turns into a booking proposal.
---
--- Everything that decides anything lives in `zyt/` and is tested there. This
--- file is the adapter: Hammerspoon on one side, those modules on the other.

local obj = {}
obj.__index = obj

obj.name = "Zyt"
obj.version = "1.0.0"
obj.author = "Sebastian Winterberger"
obj.license = "MIT"
obj.homepage = "https://github.com/sapn95/zyt"

obj.spoonPath = debug.getinfo(1, "S").source:match("^@(.*/)")
package.path = obj.spoonPath .. "?.lua;" .. obj.spoonPath .. "?/init.lua;" .. package.path

local rules = require("zyt.rules")
local classify = require("zyt.classify")
local repo = require("zyt.repo")
local tracker = require("zyt.tracker")
local totals = require("zyt.totals")
local learned = require("zyt.learned")
local files = require("zyt.files")
local meetings = require("zyt.meetings")
local transcript = require("zyt.transcript")
local guard = require("zyt.guard")

local HOME = os.getenv("HOME")

local function xdg(variable, fallback)
  local value = os.getenv(variable)
  if value and value ~= "" then
    return value
  end
  return HOME .. fallback
end

--- Zyt.configPath
--- Variable
--- The rules file. Set it before `:start()` to move it.
obj.configPath = xdg("XDG_CONFIG_HOME", "/.config") .. "/zyt/rules.json"

--- Zyt.statePath
--- Variable
--- Where the rows, the open segment and the tools' context notes live.
obj.statePath = xdg("XDG_STATE_HOME", "/.local/state") .. "/zyt"

-- How often the page asks the browser to read it again. `BOARD_REFRESH_SECONDS`
-- in scripts/zyt writes that number into the page and has to stay the same one:
-- a reload with no rewrite behind it shows nothing new, and a rewrite nobody
-- reloads is invisible (ADR 0015).
local BOARD_REFRESH_SECONDS = 300

-- The file is rewritten twice as often as it is asked for. The two clocks have
-- no phase relation: a reload landing a moment before a rewrite would show the
-- drawing from before it and then nothing new for a whole interval after it. At
-- half the interval a reload never finds a file older than half of one,
-- whichever order the two come in.
local BOARD_REWRITE_SECONDS = BOARD_REFRESH_SECONDS / 2

--- Zyt.cli
--- Variable
--- The command the menu runs for the report: the checkout's own script when
--- the Spoon is linked from one, otherwise whatever `zyt` is on the PATH.
obj.cli = "zyt"

--- Zyt.cwdOf
--- Variable
--- Per application, a function that returns its working directory, for the
--- terminals whose title does not say. iTerm2 is answered over AppleScript.
obj.cwdOf = nil

--- Zyt.paneOf
--- Variable
--- Per application, a function that returns the id of the pane it has in front,
--- matched against the pane a chat says it was opened in. iTerm2 is answered
--- over AppleScript; a terminal that keeps that to itself is left out and its
--- chats are told apart by what they work on
--- ([ADR 0012](../docs/adr/0012-the-pane-in-front-is-the-chat.md)).
obj.paneOf = nil

obj.logger = hs.logger.new("zyt", "info")
obj.running = false
obj.override = nil
obj.locked = false
obj.asleep = false

--- Per chat, the class the person named when they were asked whose time it
--- was. In memory only, and kept for as long as the chat is one: a chat is
--- asked about once, and an answer about this conversation is not a rule about
--- the repository it happens to be in.
obj.said = {}

--- Per session, the name its transcript gave it and where that file is. In
--- memory only, and reread from time to time: a name moves with the
--- conversation it is about.
obj.titles = {}

--- Where the coding tool keeps its transcripts, one directory per checkout a
--- session was started in.
obj.transcripts = HOME .. "/.claude/projects"

-- ---------------------------------------------------------------------------
-- Files

local function readFile(path)
  local file = io.open(path, "r")
  if not file then
    return nil
  end
  local text = file:read("a")
  file:close()
  return text
end

local function readJSON(path)
  local text = readFile(path)
  if not text then
    return nil
  end
  local ok, decoded = pcall(hs.json.decode, text)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function ensureDirectory(path)
  local built = ""
  for part in path:gmatch("[^/]+") do
    built = built .. "/" .. part
    if not hs.fs.attributes(built, "mode") then
      hs.fs.mkdir(built)
    end
  end
end

-- The writing itself is in zyt/files.lua, where a write that fails can be
-- staged and specced. A caller that gets nil back still has the file it had,
-- and has something to say.
local function writeAtomically(path, contents)
  return files.replace(path, contents, files.fs)
end

local function appendLine(path, line, header)
  local size = hs.fs.attributes(path, "size") or 0
  local text = line .. "\n"
  if size == 0 then
    text = header .. "\n" .. text
  end
  return files.append(path, text, files.fs)
end

local function isoLocal(t)
  local zone = os.date("%z", t)
  return os.date("%Y-%m-%dT%H:%M:%S", t) .. zone:sub(1, 3) .. ":" .. zone:sub(4, 5)
end

local clock = { iso = isoLocal }

function obj:complain(message)
  self.logger.e(message)
  hs.alert.show("zyt: " .. message, 4)
end

-- ---------------------------------------------------------------------------
-- Rules

function obj:loadRules()
  local raw = {}
  local text = readFile(self.configPath)
  if text then
    local ok, decoded = pcall(hs.json.decode, text)
    if ok and type(decoded) == "table" then
      raw = decoded
    else
      self:complain("the rules file is not valid JSON: " .. self.configPath)
    end
  end
  local normalised, err = rules.normalise(raw, HOME)
  if not normalised then
    self:complain(err)
    normalised = rules.normalise({}, HOME)
  end
  self.rules = normalised
  if self.state then
    self.state.rules = normalised
  end
  if self.running then
    self:armTimer()
  end
end

-- What a repeating timer calls. The error it would have raised goes to the
-- console under this Spoon's name, with the line it came from.
function obj:guarded(what, body)
  return guard.guarded(body, function(err)
    self.logger.e(what .. " failed: " .. err)
  end)
end

function obj:armTimer()
  if self.timer then
    self.timer:stop()
  end
  -- Not `doEvery`. That is a timer Hammerspoon stops for good the first time
  -- its callback raises, and the tick is what notices that somebody has gone:
  -- without it a segment only moves when another application comes to the
  -- front, and the minutes away are counted. The third argument is
  -- `continueOnError`, so a tick that raises is one tick lost and not all of
  -- them.
  local tick = self:guarded("the tick", function()
    self:tick()
  end)
  self.timer = hs.timer.new(self.rules.tickSeconds, tick, true):start()
end

-- ---------------------------------------------------------------------------
-- Observing

local function focused()
  local window = hs.window.focusedWindow()
  local app = window and window:application() or hs.application.frontmostApplication()
  return app and app:name() or "", window and window:title() or "", app and app:bundleID() or nil
end

local function idleIsShort(idle)
  return type(idle) == "number" and idle < 120
end

local COLOURS = {
  work = { red = 0.20, green = 0.45, blue = 0.85 },
  private = { red = 0.55, green = 0.35, blue = 0.75 },
  other = { red = 0.35, green = 0.35, blue = 0.38 },
}

-- How much of a transcript is read to find the name a chat goes by, and how
-- long that answer is kept before the file is read again. The name changes as a
-- conversation goes on, and a chat that has just started has none yet.
--
-- The tool rewrites the name on every exchange, so the end of the file is where
-- it is. Measured over the seventeen transcripts on this machine that carry a
-- name somebody typed in: the newest of them sat 28.9 KB from the end at the
-- worst, in a file of 37 MB, always within a hundred bytes of the newest name
-- the tool made up. A quarter of a megabyte is that with room to spare, and a
-- name that fell out of it would come back on the next exchange.
-- The least time between two rounds of asking the calendar, however often
-- something asks for one.
local SYNC_FLOOR = 300
-- What `zyt meetings` exits with when Entra or Graph gave no answer at all
-- (EXIT_UNREACHABLE in scripts/zyt). No network is no fault of the calendar,
-- and the next round asks again.
local SYNC_UNREACHABLE = 75

local TRANSCRIPT_TAIL = 256 * 1024
local TITLE_SECONDS = 300

-- How many lines of a kind are worth trying. The newest is the answer unless it
-- was half written when it was read, and the one before it is then.
local TITLE_TRIES = 3

-- How much of a chat's name one row holds. Measured rather than guessed: the
-- panel is 420 points wide, and at 13 point a row of fifty characters ends
-- about fifteen points short of its own edge.
local CHAT_LABEL_CHARS = 50

-- The row that answers nothing. A session id is a UUID, so this cannot be one.
local LATER = "zyt:later"

--- The last part of a remote's path, which is what people call a repository.
local function shortRepo(remote)
  if type(remote) ~= "string" then
    return "?"
  end
  return (remote:gsub("%.git$", "")):match("([^/:]+)$") or remote
end

--- The repository a remote names, with its owner when the remote gives one. In
--- a list of chats the owner is often the whole answer: two checkouts of the
--- same name under different owners are a reason to be asked at all.
local function repoLabel(remote)
  if type(remote) ~= "string" then
    return "?"
  end
  local path = remote:gsub("%.git$", "")
  return path:match("([^/:]+/[^/]+)$") or shortRepo(remote)
end

local function applescript(script)
  local ok, out = hs.osascript.applescript(script)
  if ok and type(out) == "string" and out ~= "" then
    return out
  end
  return nil
end

local function iterm2Path()
  return applescript(
    'tell application "iTerm2" to tell current session of current window to get variable named "session.path"'
  )
end

--- Which pane of iTerm2 is in front, by the same id it puts in the environment
--- of every shell it opens there. A chat opened in that pane wrote the id into
--- its note, so the two meet and the chat in front is known (ADR 0012).
local function iterm2Pane()
  return applescript('tell application "iTerm2" to tell current session of current window to get unique ID')
end

function obj:note(name)
  local decoded = readJSON(self.statePath .. "/" .. name .. ".json")
  if not decoded or type(decoded.at) ~= "number" then
    return nil
  end
  return {
    age = os.time() - decoded.at,
    at = decoded.at,
    remote = decoded.remote,
    source = decoded.source,
    bundle = decoded.bundle,
    pane = decoded.pane,
  }
end

--- The last note any tool left: what some session is working on right now.
function obj:signal()
  return self:note("context")
end

--- The last prompt the person typed: the chat they are talking to.
function obj:chat()
  return self:note("chat")
end

--- Every chat that has been typed into, one note per session, newest prompt
--- first. A session that has only ever worked is not a chat anybody is looking
--- at and has no `promptAt`, so it is left out here; the busy sessions are what
--- `signal` is for.
---
--- The shared note counts too, for as long as nothing hosted in the same
--- application has spoken for the same prompt: a prompt that carries no session
--- id of its own leaves only that one, and dropping it would hand the window to
--- some other application's session. An older session note of that application
--- is a different chat and does not speak for it.
--- A session id, if it is one: it becomes part of a path, and what is in the
--- note came from a file somebody else wrote.
local function isSessionName(session)
  return type(session) == "string" and session:match("^[%w][%w%.%-_]*$") ~= nil
end

--- The transcript of one session, wherever the tool filed it. The directory is
--- named after where the session started, which is not where it ended up
--- working, so the directories are searched rather than worked out.
local function transcriptPath(root, session)
  local ok, iterator, directoryObject = pcall(hs.fs.dir, root)
  if not ok or not iterator then
    return nil
  end
  for name in iterator, directoryObject do
    if name ~= "." and name ~= ".." then
      local candidate = ("%s/%s/%s.jsonl"):format(root, name, session)
      if hs.fs.attributes(candidate, "mode") == "file" then
        return candidate
      end
    end
  end
  return nil
end

--- The name a chat has given itself, out of the end of its transcript: what the
--- tool calls the conversation, or failing that the last thing typed into it.
--- The core picks the lines and this decodes them, because they are JSON.
local function titleIn(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local size = file:seek("end")
  file:seek("set", math.max(0, size - TRANSCRIPT_TAIL))
  local text = file:read("a")
  file:close()
  for _, candidate in ipairs(transcript.naming(text, TITLE_TRIES)) do
    local ok, decoded = pcall(hs.json.decode, candidate.line)
    if ok and type(decoded) == "table" then
      local named = decoded[candidate.key]
      -- A name of nothing but spaces is no name: it would take the place of the
      -- one underneath it and leave the row with nothing to say.
      if type(named) == "string" and named:match("%S") then
        return named
      end
    end
  end
  return nil
end

--- What a chat calls itself, for the rows of a list of them. The hook writes it
--- into the note on every prompt, and this is for the notes that have none: a
--- chat that has been read but not typed into since the Spoon last started, and
--- every note written before there were titles. Found once and kept for
--- `TITLE_SECONDS`, because the name moves with the conversation.
function obj:titleOf(session, now)
  if not isSessionName(session) then
    return nil
  end
  local found = self.titles[session]
  -- An answer about another directory of transcripts is no answer about this
  -- one, and the path it holds is a path in there.
  if found and found.root ~= self.transcripts then
    found = nil
  end
  if found and now - found.at < TITLE_SECONDS then
    return found.title
  end
  local path = (found and found.path) or transcriptPath(self.transcripts, session)
  local title = path and titleIn(path) or nil
  if not title and path then
    -- The path it had is where the file was. A session that came back under
    -- another directory, or one whose transcript has been tidied away, is worth
    -- looking for again rather than being nameless from here on.
    local again = transcriptPath(self.transcripts, session)
    if again and again ~= path then
      path = again
      title = titleIn(again)
    end
  end
  self.titles[session] = { root = self.transcripts, path = path, title = title, at = now }
  return title
end

function obj:chats()
  local directory = self.statePath .. "/sessions"
  local out = {}
  local now = os.time()
  -- The iterator needs the directory object it comes with; called without it,
  -- it raises "directory metatable expected, got nil" on the first step. A
  -- directory that is not there at all is what the pcall is for.
  local ok, iterator, directoryObject = pcall(hs.fs.dir, directory)
  if ok and iterator then
    for name in iterator, directoryObject do
      if name:sub(-5) == ".json" then
        local decoded = readJSON(directory .. "/" .. name)
        if decoded and type(decoded.promptAt) == "number" then
          -- A note too old to be a chat is not worth a file to read.
          local fresh = decoded.source == "claude-code" and now - decoded.promptAt <= self.rules.chatSeconds
          out[#out + 1] = {
            age = now - decoded.promptAt,
            promptAt = decoded.promptAt,
            promptOrder = decoded.promptOrder,
            remote = decoded.remote,
            -- The note first, since the hook wrote it at the prompt and it
            -- costs nothing; the transcript for the chats that have not been
            -- typed into since.
            title = decoded.title or (fresh and self:titleOf(decoded.session, now)) or nil,
            source = decoded.source,
            bundle = decoded.bundle,
            pane = decoded.pane,
            session = decoded.session,
          }
        end
      end
    end
  end
  local shared = self:chat()
  if shared then
    local spokenFor = false
    for _, chat in ipairs(out) do
      spokenFor = spokenFor or (chat.bundle == shared.bundle and chat.promptAt >= shared.at)
    end
    if not spokenFor then
      shared.promptAt = shared.at
      out[#out + 1] = shared
    end
  end
  table.sort(out, function(a, b)
    return a.promptAt > b.promptAt
  end)
  return out
end

function obj:observe(now)
  local app, title, bundle = focused()
  -- `idleTime` asks IOKit and raises when it cannot. No answer is read as no
  -- idle time, which the next tick puts right.
  local measured, idle = pcall(hs.host.idleTime)
  if not measured then
    idle = nil
  end
  local signal = self:signal()
  local away, awaySince = tracker.presence(self.state, now, {
    idle = idle,
    app = app,
    locked = self.locked,
    asleep = self.asleep,
    working = signal ~= nil and signal.age <= self.rules.signalSeconds,
  })
  if away then
    return { away = true, awaySince = awaySince, app = app }
  end
  -- Looked at while a pin is running too. A pin says whose time it is and
  -- nothing else, and the menu is built from what was last seen: it names the
  -- answer it offers to forget and lists the chats of the window in front, and
  -- both would otherwise be whatever happened to be there when the pin went on.
  local obs, key, remote = self:look(app, title, bundle, idle, signal)
  if self.override then
    return { class = self.override, source = "manual", app = app }
  end
  local class, source, unsure = classify.decide(self.rules, obs)
  self:askWhose(now, obs, unsure)
  if not class then
    class, source = self:recall(now, obs, key, remote)
  end
  return { class = class, source = source, app = app }
end

--- What is in front, in the shape the pure core reads, plus the key an answer
--- about it would be filed under and the repository it is about. `seen` is
--- brought up to date on the way, because the menu is put together between
--- ticks out of whatever was seen last.
function obj:look(app, title, bundle, idle, signal)
  local cwdOf = self.cwdOf[app]
  local paneOf = self.paneOf[app]
  local chats = self:chats()
  local obs = {
    app = app,
    bundle = bundle,
    title = title,
    idle = idle,
    cwd = cwdOf and cwdOf() or nil,
    pane = paneOf and paneOf() or nil,
    signal = signal,
    chats = chats,
    resolve = self.resolve,
  }
  -- The chat in front is what an answer about a chat belongs to, and it is
  -- worked out before the rules run: the answer is one of the things they read.
  local inFront = classify.chatInFront(self.rules, obs)
  obs.inFront = inFront
  obs.said = inFront and self.said[inFront.session or ""] or nil
  local key, remote = self:about(obs)
  self.seen = {
    app = app,
    bundle = bundle,
    chat = inFront and inFront.session or nil,
    chatAbout = inFront and (classify.chatLabel(inFront, CHAT_LABEL_CHARS) or repoLabel(inFront.remote)) or nil,
    key = key,
    about = remote and shortRepo(remote) or app,
  }
  return obs, key, remote
end

--- What an answer about the window in front would be filed under, and the
--- repository it is about when there is one. Worked out on every tick and not
--- only when a question is due, because the menu offers to forget this one
--- answer and has to be able to say whose it is.
function obj:about(obs)
  local remote
  if self.rules.apps[obs.app or ""] == "repo" then
    remote = classify.repositoryOf(self.rules, obs)
  end
  return learned.key(remote, obs.app), remote
end

--- A question about a chat is filed under that chat, so that each one is asked
--- about once and an answered chat is never asked about again.
local CHAT_PREFIX = "chat:"

local function chatKey(session)
  return CHAT_PREFIX .. (session or "")
end

local function isChatKey(key)
  return type(key) == "string" and key:sub(1, #CHAT_PREFIX) == CHAT_PREFIX
end

--- Zyt:say(session, class)
--- Method
--- Take the person's word for whose time the chat in front is. Not written
--- down: it is an answer about this conversation, and the next one in the same
--- checkout can be the other class.
function obj:say(session, class)
  self.said[session or ""] = class
  self:dismiss()
  self:tick()
end

--- What the person answered the last time this window came up, or a fresh
--- question when nothing is known yet. Nil while the answer is pending: the
--- tracker keeps whatever was running (ADR 0002).
function obj:recall(now, obs, key, remote)
  local answer = learned.lookup(self.learned, key)
  if answer == "work" or answer == "private" then
    return answer, "learned"
  end
  if answer == nil and key and self.rules.prompt.enabled and idleIsShort(obs.idle) then
    if learned.due(self.asked, key, now, self.rules.prompt.cooldownSeconds) then
      local shown = self:ask("whose time is this?", remote and repoLabel(remote) or obs.app, {
        { id = "work", label = "Work", colour = COLOURS.work },
        { id = "private", label = "Private", colour = COLOURS.private },
        { id = "inherit", label = "Don't ask", colour = COLOURS.other },
      }, function(id)
        self:answer(key, id)
      end, key)
      -- The cooldown counts from a question somebody saw. Another panel being
      -- up already is not an answer, and next tick is soon enough to try again.
      if shown then
        self.asked[key] = now
      end
    end
  end
  return nil
end

--- Several chats are open in this application, they are not all of one class,
--- and nothing on screen says which of them is being read. The question is
--- whose time the chat in front is, it names that chat, and it is asked once:
--- the answer belongs to the conversation and holds for as long as it is the
--- one in front. A chat nobody has been asked about yet is the only reason this
--- comes up, so a new one is a question and the ones already answered are not.
---
--- Called on every tick, whether the question is open or not: `unsure` says it
--- is, and the panel belongs to this method either way.
function obj:askWhose(now, obs, unsure)
  -- Keyed by the chat it is about, the way the answer itself is, so that an
  -- answered chat is never asked about again and a chat that has just appeared
  -- is asked about even though another one was answered a minute ago.
  local session = obs.inFront and obs.inFront.session or nil
  if type(session) ~= "string" then
    unsure = false
  end
  local key = chatKey(session)
  local standing = self.prompt ~= nil and self.prompt.about == key
  -- A question about the chats of one application is a question about the
  -- window in front. With another application there it cannot change what is
  -- being recorded, and a chat it was about may have ended while it stood: it
  -- goes, and the cooldown stays, because a question somebody saw and walked
  -- away from is the Later row by other means.
  if not standing and self.prompt and isChatKey(self.prompt.about) then
    self:dismiss()
  end
  if not unsure then
    -- The question has stopped being one. Somebody typed into one of the chats,
    -- named a pane or answered it, and a panel left standing is asking for an
    -- answer that has been given.
    if standing then
      self:dismiss()
    end
    return
  end
  if not self.rules.prompt.enabled then
    return
  end
  -- A panel standing for this question is kept current, and neither gate below
  -- holds it back. Somebody at the keyboard and a cooldown are what it takes to
  -- ask; keeping one honest while it waits takes nothing.
  if not standing then
    if not idleIsShort(obs.idle) then
      return
    end
    if not learned.due(self.asked, key, now, self.rules.prompt.cooldownSeconds) then
      return
    end
  end
  -- The chat it is about is what the panel says, so the answer is about a
  -- conversation the person recognises rather than about an editor.
  local about = classify.chatLabel(obs.inFront, CHAT_LABEL_CHARS) or repoLabel(obs.inFront.remote)
  local shown = self:ask("whose time is this?", ("%s · %s"):format(obs.app or "?", about), {
    { id = "work", label = "Work", colour = COLOURS.work },
    { id = "private", label = "Private", colour = COLOURS.private },
    { id = LATER, label = "Later", colour = COLOURS.other },
  }, function(id)
    if id == LATER then
      self:dismiss()
    else
      self:say(session, id)
    end
  end, key)
  -- The cooldown counts from a question somebody saw. It is what keeps a Later,
  -- or a panel nobody looked at, from coming back at once. An answer does not
  -- need it: the chat it was about has stopped being a question.
  if shown then
    self.asked[key] = now
  end
end

-- ---------------------------------------------------------------------------
-- Answers

function obj:loadLearned()
  self.learned = {}
  self.asked = {}
  local text = readFile(self.statePath .. "/learned.json")
  if text then
    local ok, decoded = pcall(hs.json.decode, text)
    if ok and type(decoded) == "table" then
      self.learned = decoded
    end
  end
end

function obj:saveLearned()
  local ok, err = writeAtomically(self.statePath .. "/learned.json", hs.json.encode(self.learned, true))
  if not ok then
    self:complain("could not save the answers: " .. tostring(err))
  end
end

--- Zyt:forget([key, session])
--- Method
--- Drop one answer, or all of them. With a `key` it is the answer filed under
--- that key, and with it the answer about the chat in front and the cooldowns
--- on both: those are answers about the same window, and forgetting one while
--- keeping the other would leave it classified by whichever was kept. With no
--- arguments every answer goes.
function obj:forget(key, session)
  if key then
    self.learned[key] = nil
    self.asked[key] = nil
    self.said[session or ""] = nil
    self.asked[chatKey(session)] = nil
    self:saveLearned()
  else
    self.learned = {}
    self.asked = {}
    self.said = {}
    os.remove(self.statePath .. "/learned.json")
  end
  self:tick()
end

--- Zyt:ask(headline, what, choices, answered, about)
--- Method
--- A small panel under the menu bar, one row per choice, each
--- `{ id, label, colour, class }`, `class` naming what the colour stands for
--- where it can change under one id. It stays until it is answered, and nothing
--- changes while it is up. `about` is the key the question is about; a question that
--- loses the panel to another one has its cooldown dropped, so it can be asked
--- again. Returns true when it showed: one panel is up at a time, and a question
--- that lost the place was never asked.
function obj:ask(headline, what, choices, answered, about)
  if #choices == 0 then
    return false
  end
  -- What is being asked: the key, and every row the way it will be drawn. The
  -- id alone is not the row. A session that moved to another checkout keeps its
  -- id and changes both name and colour, and the panel would go on offering the
  -- repository it left.
  local asking = { tostring(about) }
  for _, choice in ipairs(choices) do
    asking[#asking + 1] = table.concat({ tostring(choice.id), tostring(choice.label), tostring(choice.class) }, "\t")
  end
  local question = table.concat(asking, "\n")
  if self.prompt then
    -- The same question again leaves the panel where it is. Anything else takes
    -- the place: nothing clears a panel on a timer any more, so a question left
    -- standing about a window nobody is at would otherwise be the last one ever
    -- asked, and a chat opened since belongs in the list it is offering.
    if self.prompt.question == question then
      return false
    end
    -- The question that loses the panel keeps its turn. Its cooldown was spent
    -- on a panel nobody answered, and half an hour is a long time to hold a
    -- window against an answer it never got.
    if self.prompt.about ~= nil then
      self.asked[self.prompt.about] = nil
    end
    self:dismiss()
  end
  local screen = hs.screen.mainScreen():frame()
  -- A row each, the full width of the panel. Side by side the rows shared the
  -- width between them, and a repository name is longer than a third of 380
  -- points: the labels were cut off before they could be read.
  local w, pad, row, gap, top = 420, 14, 30, 6, 52
  local h = top + #choices * row + (#choices - 1) * gap + pad
  local canvas = hs.canvas.new({ x = screen.x + screen.w - w - 12, y = screen.y + 6, w = w, h = h })
  canvas:appendElements({
    type = "rectangle",
    action = "fill",
    fillColor = { red = 0.13, green = 0.13, blue = 0.15, alpha = 0.96 },
    roundedRectRadii = { xRadius = 10, yRadius = 10 },
  }, {
    type = "text",
    text = "zyt · " .. headline,
    textSize = 12,
    textColor = { white = 0.7 },
    frame = { x = pad, y = 8, w = w - 2 * pad, h = 18 },
  }, {
    type = "text",
    text = what or "",
    textSize = 14,
    textColor = { white = 1 },
    frame = { x = pad, y = 26, w = w - 2 * pad, h = 22 },
  })
  for index, choice in ipairs(choices) do
    local y = top + (index - 1) * (row + gap)
    canvas:appendElements({
      id = choice.id,
      type = "rectangle",
      action = "fill",
      frame = { x = pad, y = y, w = w - 2 * pad, h = row },
      fillColor = { white = 1, alpha = 0.1 },
      roundedRectRadii = { xRadius = 6, yRadius = 6 },
      trackMouseUp = true,
    }, {
      -- The class is still the blue and the purple of the board and the
      -- menu bar, now a dot beside the name instead of the whole button.
      type = "rectangle",
      action = "fill",
      frame = { x = pad + 9, y = y + 10, w = 11, h = 11 },
      fillColor = choice.colour,
      roundedRectRadii = { xRadius = 3, yRadius = 3 },
    }, {
      type = "text",
      text = choice.label,
      textSize = 13,
      textColor = { white = 1 },
      frame = { x = pad + 30, y = y + 6, w = w - 2 * pad - 40, h = 20 },
    })
  end
  canvas:mouseCallback(function(_, event, id)
    if event == "mouseUp" then
      answered(id)
    end
  end)
  canvas:clickActivating(false)
  canvas:level(hs.canvas.windowLevels.floating)
  canvas:show()
  self.prompt = { canvas = canvas, question = question, about = about }
  -- A question that takes itself off the screen is one the person watched
  -- vanish half read, and then the class is decided by nobody. It waits.
  -- `prompt.seconds` above zero puts the old behaviour back.
  if self.rules.prompt.seconds > 0 then
    self.prompt.timer = hs.timer.doAfter(self.rules.prompt.seconds, function()
      self:dismiss()
    end)
  end
  return true
end

function obj:dismiss()
  local prompt = self.prompt
  if not prompt then
    return
  end
  self.prompt = nil
  if prompt.timer then
    prompt.timer:stop()
  end
  prompt.canvas:delete()
end

function obj:answer(key, answer)
  learned.remember(self.learned, key, answer)
  self:saveLearned()
  self:dismiss()
  self:tick()
end

-- ---------------------------------------------------------------------------
-- Segments

function obj:append(row)
  local ok, err = appendLine(self.statePath .. "/intervals.csv", tracker.csv(row), tracker.header)
  if not ok then
    self:complain("could not write a row: " .. tostring(err))
  end
  self.rows = nil
  return ok
end

function obj:persistOpen()
  local path = self.statePath .. "/open.json"
  if self.state.open then
    local ok, err = writeAtomically(path, hs.json.encode(self.state.open))
    -- Every tick comes through here. A disk that is full is said once and not
    -- every half minute; the first write that works again clears it.
    if not ok and not self.openUnwritten then
      self:complain("could not write the running segment: " .. tostring(err))
    end
    self.openUnwritten = not ok
  else
    os.remove(path)
  end
end

function obj:readOpen()
  local text = readFile(self.statePath .. "/open.json")
  if not text then
    return nil
  end
  local ok, decoded = pcall(hs.json.decode, text)
  return ok and decoded or nil
end

function obj:closeNow()
  local closed = tracker.close(self.state, os.time())
  if closed then
    self:append(closed)
  end
  self:persistOpen()
  self:refresh({ away = true })
end

function obj:tick()
  local now = os.time()
  local obs = self:observe(now)
  local closed = tracker.observe(self.state, now, obs)
  if closed then
    self:append(closed)
  end
  self:persistOpen()
  self:refresh(obs)
end

--- Zyt:setOverride(class)
--- Method
--- Pin the class to "work" or "private" until the next lock, or pass nil to
--- let the rules decide again. Returns the status line.
function obj:setOverride(class)
  if class ~= "work" and class ~= "private" then
    class = nil
  end
  if class ~= self.override then
    -- The pin, and its end, are boundaries: what came before was decided
    -- one way, what follows is decided another, and the rows say which.
    self.override = class
    local closed = tracker.close(self.state, os.time())
    if closed then
      self:append(closed)
    end
  end
  self:tick()
  return self:statusJSON()
end

-- ---------------------------------------------------------------------------
-- The calendar

--- Ask the calendar about the whole window and bring the record into line with
--- it. Every `syncHours` and once shortly after a start, because a meeting that
--- was called off or moved leaves a row behind that is no longer true and
--- nothing else would ever take it out.
function obj:syncWindow()
  local settings = self.rules.meetings
  if not self.running or not settings.enabled or self.syncing then
    return
  end
  local now = os.time()
  -- An unlock is a reason to ask, and a screen unlocked twenty times in an
  -- afternoon is not twenty reasons. The timer is what keeps the window
  -- current; this only stops the asking from following every lock.
  if self.syncedAt and now - self.syncedAt < SYNC_FLOOR then
    return
  end
  self.syncedAt = now
  self.syncing = true
  local from = now - settings.lookbackDays * 86400
  local to = now + settings.lookaheadDays * 86400
  local command = ("%q meetings --json --from %d --to %d"):format(self.cli, from, to)
  local task = hs.task.new("/bin/zsh", function(code, out, err)
    self.syncing = false
    if code == SYNC_UNREACHABLE then
      self.logger.i("zyt meetings: " .. (tostring(err):gsub("%s+$", "")))
      return
    end
    if code ~= 0 then
      self.logger.e("zyt meetings: " .. tostring(err ~= "" and err or out))
      return
    end
    if err and err ~= "" then
      self.logger.w("zyt meetings: " .. err)
    end
    local ok, answer = pcall(hs.json.decode, out)
    if not ok or type(answer) ~= "table" then
      self.logger.e("zyt meetings said something that is not JSON")
      return
    end
    local told = self:syncMeetings(hs.json.encode({ from = from, to = to, events = answer.events or {} }))
    if told ~= "0 0" then
      self.logger.i("calendar sync: " .. told .. " (seconds added, rows removed)")
    end
  end, { "-lc", command })
  if not task:start() then
    self.syncing = false
    self.logger.e("zyt meetings could not be started")
  end
end

--- Zyt:syncMeetings(payload)
--- Method
--- Bring a window of the record into line with the calendar, from events handed
--- in as JSON: `{ from = seconds, to = seconds, events = { ... } }`. Writes the
--- meeting rows that are missing and takes out the ones the calendar no longer
--- says anything about, which is what a meeting that moved or was called off
--- leaves behind. Returns `added removed` as text, or `-1` when the payload is
--- not one.
---
--- The command line reads the calendar and calls this, so the record keeps one
--- writer.
function obj:syncMeetings(payload)
  local ok, body = pcall(hs.json.decode, payload)
  if not ok or type(body) ~= "table" then
    return "-1"
  end
  local from, to = tonumber(body.from), tonumber(body.to)
  if not from or not to or to <= from then
    return "-1"
  end
  local path = self.statePath .. "/intervals.csv"
  local rows = meetings.rows(readFile(path))
  -- Up to now, and no further. The segment that is open covers the same
  -- minutes from the other side, and that is not a reason to stop: a meeting
  -- somebody is sitting in at the keyboard is still a meeting, and the totals
  -- take the union. A meeting still going on gets the part of it that has
  -- happened, and the next round writes the rest.
  local add, drop = meetings.sync(self.rules.meetings, rows, body.events or {}, from, to, os.time())
  local removed = 0
  if #drop > 0 then
    local gone = {}
    for _, row in ipairs(drop) do
      gone[row.line] = true
    end
    local kept = {}
    for line in (readFile(path) or ""):gmatch("[^\n]+") do
      if gone[line] then
        removed = removed + 1
      else
        kept[#kept + 1] = line
      end
    end
    -- Written whole and renamed into place, so a file that is read while this
    -- happens is either the old one or the new one.
    local rewritten, err = writeAtomically(path, table.concat(kept, "\n") .. "\n")
    if not rewritten then
      -- The record is as it was, with those rows still in it. The next sync
      -- finds them again and takes them out then.
      self:complain("could not rewrite the record: " .. tostring(err))
      removed = 0
    end
    self.rows = nil
  end
  -- The days off travel in a file of their own, because they are no hours:
  -- the proposal reads them and leaves those days their own work.
  local known = readJSON(self.statePath .. "/days-off.json")
  local days =
    meetings.mergeDaysOff(type(known) == "table" and known.days or {}, meetings.daysOff(body.events or {}), from, to)
  local saved, err = writeAtomically(self.statePath .. "/days-off.json", hs.json.encode({ days = days }, true))
  if not saved then
    self:complain("could not write the days off: " .. tostring(err))
  end
  local written = 0
  for _, piece in ipairs(add) do
    local reached = self:append({
      start = clock.iso(piece.start),
      finish = clock.iso(piece.finish),
      seconds = piece.seconds,
      class = self.rules.meetings.class,
      source = meetings.SOURCE,
      app = "calendar",
    })
    -- Only a row that reached the disk is counted, and the first one that did
    -- not is the last one tried: the rest would each say the same thing, and
    -- the next sync finds them still missing.
    if not reached then
      break
    end
    written = written + piece.seconds
  end
  if written > 0 or removed > 0 then
    self:refresh()
  end
  return ("%d %d"):format(written, removed)
end

-- ---------------------------------------------------------------------------
-- Reading back

function obj:today()
  if not self.rows then
    self.rows = totals.parse(readFile(self.statePath .. "/intervals.csv"))
  end
  local now = os.time()
  local day = os.date("%Y-%m-%d", now)
  local sums = totals.forDay(self.rows, day)
  local open = self.state and self.state.open
  if open then
    local midnight = os.time({
      year = tonumber(day:sub(1, 4)),
      month = tonumber(day:sub(6, 7)),
      day = tonumber(day:sub(9, 10)),
      hour = 0,
    })
    local from = math.max(open.start, midnight)
    if now > from then
      sums[open.class] = sums[open.class] + (now - from)
    end
  end
  return sums
end

--- Zyt:status()
--- Method
--- What is running now and what today adds up to, as a table.
function obj:status()
  local open = self.state and self.state.open
  return {
    running = self.running,
    class = open and open.class or nil,
    source = open and open.source or nil,
    since = open and isoLocal(open.start) or nil,
    override = self.override,
    away = open == nil,
    today = self:today(),
    configPath = self.configPath,
    statePath = self.statePath,
  }
end

function obj:statusJSON()
  return hs.json.encode(self:status())
end

-- ---------------------------------------------------------------------------
-- Menu

function obj:copyReport()
  local out, ok = hs.execute(("%q week 2>&1"):format(self.cli), true)
  if ok then
    hs.pasteboard.setContents(out)
    hs.alert.show("zyt: this week's report is on the clipboard", 2)
  else
    self:complain("the report failed: " .. tostring(out))
  end
end

--- The week drawn as one HTML file and opened, the same as `zyt board`
--- ([ADR 0011](../../docs/adr/0011-the-board-is-one-file.md)). One line comes
--- back when it worked, the path it wrote, and there is nothing to say about a
--- page that is already on screen. Anything more than that line means the
--- browser would not take it, and then the path is the useful part.
function obj:showBoard()
  local out, ok = hs.execute(self:boardCommand(nil), true)
  out = (out or ""):gsub("%s+$", "")
  if not ok then
    self:complain("the board failed: " .. out)
    return
  end
  if out:find("\n") then
    hs.alert.show("zyt: " .. out, 4)
  end
  self:keepBoardFresh()
end

--- The command, and `ZYT_FROM_SPOON` with it. It tells the command line not to
--- ask Hammerspoon for anything: this process is inside Hammerspoon and waiting
--- for that one to finish, so the question would sit in the queue behind it.
--- `when` is the week or the day the board is of, empty for this week.
function obj:boardCommand(when, extra)
  local period = (when and when ~= "") and (" " .. ("%q"):format(when)) or ""
  return ("ZYT_FROM_SPOON=1 %q board%s%s 2>&1"):format(self.cli, period, extra or "")
end

--- The open board asks the browser to read it again every few minutes, which
--- only shows something new if the file has changed by then. This is the half
--- that changes it: the same command with the browser left alone, from the
--- first board of the session until Hammerspoon stops (ADR 0015). Asking again
--- for the period that is already being redrawn does nothing, so the menu and
--- the command line can both ask; asking for another one moves the timer to it,
--- because there is one live board and this is which week it is of. A run that
--- fails stops the timer rather than complaining every few minutes at somebody
--- who is not looking.
function obj:keepBoardFresh(when)
  when = when or ""
  if self.boardTimer and self.boardWhen == when then
    return
  end
  self:stopBoardRefresh()
  self.boardWhen = when
  local redraw = self:guarded("the board redraw", function()
    local out, ok = hs.execute(self:boardCommand(self.boardWhen, " --no-open"), true)
    if not ok then
      self:stopBoardRefresh()
      self:complain("the board stopped redrawing: " .. tostring(out))
    end
  end)
  self.boardTimer = hs.timer.new(BOARD_REWRITE_SECONDS, redraw, true):start()
end

--- Stop redrawing. The command line asks for this when it writes a snapshot
--- over the live file: that file is a week as it was, and a timer still running
--- would replace it with the current one a few minutes later.
function obj:stopBoardRefresh()
  if self.boardTimer then
    self.boardTimer:stop()
    self.boardTimer = nil
  end
  self.boardWhen = nil
end

function obj:openRules()
  ensureDirectory(self.configPath:match("^(.*)/[^/]+$"))
  if not hs.fs.attributes(self.configPath, "mode") then
    local ok, err = writeAtomically(self.configPath, "{\n}\n")
    if not ok then
      self:complain("could not create the rules file: " .. tostring(err))
    end
  end
  hs.execute(("open %q"):format(self.configPath))
end

--- Forgetting has two scopes, because "forget that" is usually about the window
--- in front and not about every answer ever given. The narrow one names what it
--- will drop, so there is nothing to find out by clicking it.
function obj:forgetMenu()
  local seen = self.seen or {}
  local items = {}
  if seen.key then
    items[#items + 1] = {
      title = ("Only for %s"):format(seen.about or "this window"),
      fn = function()
        self:forget(seen.key, seen.chat)
      end,
    }
  end
  if seen.chat and self.said[seen.chat] then
    items[#items + 1] = {
      title = ("Ask again about %s"):format(seen.chatAbout or "this chat"),
      fn = function()
        self.said[seen.chat] = nil
        self.asked[chatKey(seen.chat)] = nil
        self:tick()
      end,
    }
  end
  items[#items + 1] = {
    title = "All of them",
    fn = function()
      self:forget()
    end,
  }
  return items
end

function obj:menu()
  local today = self:today()
  local function choice(title, class)
    return {
      title = title,
      checked = self.override == class,
      fn = function()
        self:setOverride(class)
      end,
    }
  end
  local items = {
    choice("Work", "work"),
    choice("Private", "private"),
    choice("Auto", nil),
    { title = "-" },
    {
      title = ("Today  %s work · %s private"):format(totals.format(today.work), totals.format(today.private)),
      disabled = true,
    },
    {
      title = "Copy this week's report",
      fn = function()
        self:copyReport()
      end,
    },
    {
      title = "Show this week's board",
      fn = function()
        self:showBoard()
      end,
    },
    { title = "-" },
    {
      title = "Open the rules file",
      fn = function()
        self:openRules()
      end,
    },
    {
      title = "Reload the rules",
      fn = function()
        self:loadRules()
        self:tick()
      end,
    },
    {
      title = "Forget the answers, ask again",
      menu = self:forgetMenu(),
    },
  }
  items[#items + 1] = { title = "-" }
  items[#items + 1] = {
    title = "Quit zyt",
    fn = function()
      self:stop()
    end,
  }
  return items
end

function obj:refresh(obs)
  if not self.menubar then
    return
  end
  local labels = self.rules.labels
  local open = self.state.open
  local title = open and labels[open.class] or labels.away
  if self.override then
    title = "[" .. title .. "]"
  end
  self.menubar:setTitle(title)
  local what = open and (open.class .. " since " .. os.date("%H:%M", open.start) .. " (" .. open.source .. ")")
    or "away"
  if obs and obs.app and obs.app ~= "" then
    what = what .. " · " .. obs.app
  end
  self.menubar:setTooltip("zyt: " .. what)
end

-- ---------------------------------------------------------------------------
-- Lifecycle

function obj:watch()
  -- A switch to another application is looked at at once, so the menu-bar
  -- item changes when the window does and not up to a tick later.
  local A = hs.application.watcher
  self.appWatcher = A.new(function(_, event)
    if event == A.activated and self.running then
      self:tick()
    end
  end)
  self.appWatcher:start()

  local W = hs.caffeinate.watcher
  self.watcher = W.new(function(event)
    if event == W.screensDidLock or event == W.sessionDidResignActive then
      self.locked = true
      self:dismiss()
      self:closeNow()
    elseif event == W.screensDidUnlock or event == W.sessionDidBecomeActive then
      self.locked = false
      self.override = nil
      -- The answers about the chats survive: a conversation is work or private
      -- for its whole life, and a lunch break does not change that. A pin does
      -- not survive an unlock, because that is an answer about an hour.
      self:tick()
      self:syncWindow()
    elseif event == W.systemWillSleep then
      self.asleep = true
      self:closeNow()
    elseif event == W.systemDidWake then
      self.asleep = false
      self:tick()
      self:syncWindow()
    end
  end)
  self.watcher:start()
end

--- Zyt:start()
--- Method
--- Load the rules, pick up what a previous run left open, and start ticking.
function obj:start()
  if self.running then
    return self
  end
  ensureDirectory(self.statePath)
  self:loadRules()
  self:loadLearned()
  self.resolve = repo.resolver(repo.fs, 600, os.time)
  self.cwdOf = self.cwdOf or { iTerm2 = iterm2Path }
  self.paneOf = self.paneOf or { iTerm2 = iterm2Pane }
  local checkout = self.spoonPath .. "../scripts/zyt"
  if self.cli == "zyt" and hs.fs.attributes(checkout, "mode") then
    self.cli = checkout
  end

  self.state = tracker.new(self.rules, clock)
  local leftover = tracker.recover(self.state, self:readOpen())
  if leftover then
    self:append(leftover)
  end

  self.menubar = hs.menubar.new(true, "zyt")
  self.menubar:setMenu(function()
    return self:menu()
  end)
  self:watch()
  self:armTimer()
  if self.rules.meetings.enabled then
    -- Shortly after the start rather than at it, so a machine coming up has
    -- its network before the first question goes out.
    self.syncSoon = hs.timer.doAfter(60, function()
      self.syncSoon = nil
      self:syncWindow()
    end)
    local sync = self:guarded("the calendar sync", function()
      self:syncWindow()
    end)
    self.syncTimer = hs.timer.new(self.rules.meetings.syncHours * 3600, sync, true):start()
  end
  local previousShutdown = hs.shutdownCallback
  hs.shutdownCallback = function()
    if self.running then
      self:closeNow()
    end
    if previousShutdown then
      previousShutdown()
    end
  end

  self.running = true
  _G.zyt = self
  self:tick()
  return self
end

--- Zyt:stop()
--- Method
--- Close the open segment, stop the timer and the watcher, take the item out
--- of the menu bar.
function obj:stop()
  if not self.running then
    return self
  end
  self:closeNow()
  self:dismiss()
  for _, key in ipairs({ "timer", "syncTimer", "syncSoon", "boardTimer" }) do
    if self[key] then
      self[key]:stop()
      self[key] = nil
    end
  end
  for _, key in ipairs({ "watcher", "appWatcher" }) do
    if self[key] then
      self[key]:stop()
      self[key] = nil
    end
  end
  if self.menubar then
    self.menubar:delete()
    self.menubar = nil
  end
  self.running = false
  return self
end

--- Zyt:bindHotkeys(mapping)
--- Method
--- Keys for `work`, `private` and `auto`, in the usual Spoon shape.
function obj:bindHotkeys(mapping)
  local actions = {
    work = function()
      self:setOverride("work")
    end,
    private = function()
      self:setOverride("private")
    end,
    auto = function()
      self:setOverride(nil)
    end,
  }
  hs.spoons.bindHotkeysToSpec(actions, mapping)
  return self
end

return obj
