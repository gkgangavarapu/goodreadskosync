--[[--
goodreadskosync - Goodreads KO Sync for KOReader.

This is the plugin entry point. It wires the identification resolver and the
sync engine to KOReader's reader lifecycle and menu. It contains no provider
specifics and no OPF parsing: those live in their own modules.

@module koplugin.goodreads.main
--]]

local AccountUI = require("goodreadskosync.ui.account")
local Auth = require("goodreadskosync.auth.manager")
local Constants = require("goodreadskosync.constants")
local Credentials = require("goodreadskosync.auth.credentials")
local IdentifyUI = require("goodreadskosync.ui.identify")
local InfoMessage = require("ui/widget/infomessage")
local LibraryUI = require("goodreadskosync.ui.library")
local Logging = require("goodreadskosync.logging")
local diag = Logging.diag
local Mappings = require("goodreadskosync.mappings")
local Metadata = require("goodreadskosync.metadata")
local Progress = require("goodreadskosync.sync.progress")
local PageMapper = require("goodreadskosync.sync.pagemapper")
local Queue = require("goodreadskosync.sync.queue")
local Resolver = require("goodreadskosync.resolver.resolver")
local SearchUI = require("goodreadskosync.ui.search")
local State = require("goodreadskosync.sync.state")
local Shelves = require("goodreadskosync.sync.shelves")
local Presets = require("goodreadskosync.sync.presets")
local StatusUI = require("goodreadskosync.ui.status")
local Storage = require("goodreadskosync.storage")
local Update = require("goodreadskosync.update")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Widgets = require("goodreadskosync.ui.widgets")
local throttle = require("goodreadskosync.sync.throttle")
local _ = require("gettext")
local Util = require("goodreadskosync.util")
local shortTitle = Util.shortTitle

local DEFAULT_SETTINGS = {
    -- Defaults mirror the "fastest" preset. applyPreset() overwrites the
    -- preset-controlled keys whenever the user picks a preset.
    auto_shelf = true,
    auto_progress = true,
    sync_on_open = true,
    sync_on_close = true,
    sync_interval = 900,
    track_mode = "time",
    track_percent_step = 5,
    mark_started_immediately = true,
    -- Save the password by default so the session does not have to be
    -- re-entered; the user can turn this off in Settings (which deletes it).
    remember_password = true,
    auto_link = false,
    update_progress_after_finished = false,
    auto_update_check = true,
    -- Where updates come from: "stable" (published releases) or "dev"
    -- (prereleases). Defaults to the channel this build was published on.
    update_channel = Constants.CHANNEL,
    conflict_policy = Constants.CONFLICT_POLICY.PREFER_LOCAL,
    completion_behavior = Constants.COMPLETION_BEHAVIOR.EXPLICIT_ONLY,
    sync_preset = "medium",
    logging = false,
    -- Occasional, low-key "support the project" toast after a successful sync.
    support_tips = true,
    -- Toast decoration: "symbols" | "none".
    toast_glyphs = "symbols",
    -- Browse page style: "reader" (clean, default) | "site" (inline site CSS).
    browse_style = "reader",
    -- Browser engine: "cre" (default fallback) | "netsurf" (opt-in dev engine).
    -- NetSurf is only used once its helper binary exists at browser_netsurf_bin.
    browser_engine = "cre",
    browser_netsurf_bin = "",
}

local Goodreads = WidgetContainer:extend{
    name = "goodreadskosync",
    is_doc_only = false,
}

--------------------------------------------------------------------------------
-- Settings
--------------------------------------------------------------------------------

function Goodreads:init()
    self.settings_store = Storage.open(Constants.STORAGE.SETTINGS)
    self.book_store = Storage.open(Constants.STORAGE.BOOK_SETTINGS)
    Logging.setEnabled(self:getSetting("logging") == true)
    Widgets.setGlyphStyle(self:getSetting("toast_glyphs"))
    self._provider = nil
    self._pending_online = {}
    self._sync_busy = false
    self._sync_queued = false
    self._timer = function() self:onSyncTimer() end
    self.page_mapper = PageMapper:new{ ui = self.ui }
    self._page_update = throttle(30, function(...) self:_onProgressChanged(...) end)
    -- A previous successful self-update left a backup; the new code is now
    -- running, so it is safe to remove. Guarded so it can never break loading.
    if self.path then pcall(Update.cleanupBackup, self.path) end
    -- New installs (or upgrades from a version without presets) start on the
    -- default preset, which writes every sync setting.
    if self.settings_store:get("sync_preset") == nil then
        self:applyPreset(Presets.DEFAULT)
    end
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:scheduleTimer()
    self:_maybeNetSurfSelfTest()
end

function Goodreads:getSetting(key)
    local value = self.settings_store:get(key)
    if value == nil then return DEFAULT_SETTINGS[key] end
    return value
end

function Goodreads:setSetting(key, value)
    self.settings_store:set(key, value)
    self.settings_store:flush()
    if key == "sync_interval" then self:scheduleTimer() end
end

-- Which update channel to follow: "stable" (published releases) or "dev"
-- (prereleases from the dev branch). Defaults to the channel this build was
-- published on; the user can switch it in Settings.
function Goodreads:updateChannel()
    local channel = self:getSetting("update_channel")
    if channel ~= "dev" and channel ~= "stable" then
        channel = Constants.CHANNEL
    end
    return channel
end

-- Apply a sync preset: it writes every setting the preset controls, so a
-- single choice defines all sync behaviour.
function Goodreads:applyPreset(id)
    local def = Presets.get(id)
    if not def then return end
    for key, value in pairs(def) do
        self:setSetting(key, value)
    end
    self:setSetting("sync_preset", id)
end

-- Per-book settings (sidecar-style, keyed by local book key).
function Goodreads:bookSetting(local_key, key, default)
    if not local_key then return default end
    local books = self.book_store:get("books", {})
    local entry = books[local_key]
    if not entry or entry[key] == nil then return default end
    return entry[key]
end

function Goodreads:setBookSetting(local_key, key, value)
    if not local_key then return end
    local books = self.book_store:get("books", {})
    books[local_key] = books[local_key] or {}
    books[local_key][key] = value
    self.book_store:set("books", books)
    self.book_store:flush()
end

function Goodreads:isBookSyncEnabled(local_key)
    return self:bookSetting(local_key, "sync", true) ~= false
end

function Goodreads:syncSettings()
    return {
        auto_shelf = self:getSetting("auto_shelf"),
        auto_progress = self:getSetting("auto_progress"),
        completion_behavior = self:getSetting("completion_behavior"),
        conflict_policy = self:getSetting("conflict_policy"),
    }
end

--------------------------------------------------------------------------------
-- Providers
--------------------------------------------------------------------------------

function Goodreads:getProviderList()
    return Auth.discover()
end

function Goodreads:getSelectedProviderId()
    return Auth.get_selected_id()
end

function Goodreads:getProvider()
    if self._provider then return self._provider end
    local provider = Auth.get_provider()
    self._provider = provider
    return provider
end

function Goodreads:selectProvider(id)
    Auth.set_selected_id(id)
    self._provider = nil
    Widgets.message(_("Provider changed."))
end

--------------------------------------------------------------------------------
-- Connectivity
--------------------------------------------------------------------------------

function Goodreads:isOnline()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr and type(NetworkMgr.isConnected) == "function" then
        return NetworkMgr:isConnected()
    end
    return true
end

-- Run `callback` now if online; otherwise ask KOReader to bring Wi-Fi up (which
-- may prompt) and run the action automatically once the connection is back.
-- We run the action ourselves on NetworkConnected rather than trusting a single
-- KOReader callback, so the action is never silently dropped.
function Goodreads:runWhenOnline(callback)
    if self:isOnline() then
        callback()
        return true
    end
    self._pending_online = self._pending_online or {}
    table.insert(self._pending_online, callback)

    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then
        local deferred = true
        if type(NetworkMgr.willRerunWhenOnline) == "function" then
            -- No-op callback: we run the real action on NetworkConnected.
            deferred = NetworkMgr:willRerunWhenOnline(function() end)
        elseif type(NetworkMgr.beforeWifiAction) == "function" then
            NetworkMgr:beforeWifiAction()
        end
        -- If it turned out we were online after all, run the action now.
        if deferred == false and self:isOnline() then
            self:_runPendingOnline()
        end
    end
    return false
end

-- Run (and clear) the actions deferred until the network is back.
function Goodreads:_runPendingOnline()
    if not self:isOnline() then return end
    local pending = self._pending_online
    if not pending or #pending == 0 then return end
    self._pending_online = {}
    for _, callback in ipairs(pending) do
        pcall(callback)
    end
end

--------------------------------------------------------------------------------
-- Current document helpers
--------------------------------------------------------------------------------

-- True when the open document is one of our own "Browse Goodreads" HTML files.
-- Those are not books: they must never be identified, mapped, or synced.
function Goodreads:isBrowseDocument()
    local doc = self.ui and self.ui.document
    if not doc then return false end
    local path = doc.file or (doc.getFilePath and doc:getFilePath())
    if type(path) ~= "string" then return false end
    return path:lower():find("goodreadskosync/browse", 1, true) ~= nil
end

function Goodreads:hasDocument()
    return self.ui and self.ui.document ~= nil and not self:isBrowseDocument()
end

-- Which local browser engine to use. CRE is always available; NetSurf is
-- opt-in and silently falls back to CRE when its helper binary is missing.
-- Nothing switches engines automatically: the user picks it in Settings.
function Goodreads:resolveBrowserEngine()
    local Host = require("goodreadskosync.browser.host")
    return Host.resolve(self:getSetting("browser_engine"), self:_netsurfBin())
end

-- Path to the native NetSurf helper (setting, env override, or device default).
function Goodreads:_netsurfBin()
    local bin = self:getSetting("browser_netsurf_bin")
    if not bin or bin == "" then
        bin = os.getenv("GRK_NETSURF_BIN")
            or "/mnt/us/koreader/goodreadskosync/bin/netsurf_render"
    end
    return bin
end

-- Cookie header for the NetSurf helper. Supplied by the Goodreads integration
-- layer (env override during headless testing); never touches sync state.
function Goodreads:_netsurfCookieHeader()
    local override = os.getenv("GRK_GR_COOKIES")
    if override and override ~= "" then return override end
    return nil
end

-- Open the generic browser view backed by the NetSurf engine. CRE is untouched.
function Goodreads:openNetSurfBrowser(url)
    local Host = require("goodreadskosync.browser.host")
    local Platform = require("goodreadskosync.browser.platform")
    local NetSurfBrowser = require("goodreadskosync.ui.netsurf_browser")
    local view = NetSurfBrowser:new{
        ctx = {
            engine_name = Host.NETSURF,
            bin = self:_netsurfBin(),
            cookie_file = Storage.getBaseDir() .. "/netsurf-cookies.txt",
            platform = Platform.new(),
        },
    }
    local ok, err = view:load(url or "https://www.goodreads.com/", self:_netsurfCookieHeader())
    if not ok then
        Widgets.message(string.format(_("NetSurf unavailable: %s"), tostring(err)), 5)
        return nil
    end
    UIManager:show(view)
    return view
end

-- Headless self-test (development only): exercises the full path inside KOReader.
-- Enabled by GRK_NETSURF_SELFTEST=1; never runs for normal users.
function Goodreads:_runNetSurfSelfTest()
    local Host = require("goodreadskosync.browser.host")
    local Platform = require("goodreadskosync.browser.platform")
    local NetSurfBrowser = require("goodreadskosync.ui.netsurf_browser")
    local Frame = require("goodreadskosync.browse.frame")
    local platform = Platform.new()
    local url = os.getenv("GRK_NETSURF_URL") or "https://example.com/"
    local outdir = os.getenv("GRK_NETSURF_OUT") or "/tmp"
    local function log(...)
        io.write("SELFTEST ", table.concat({ ... }, " "), "\n")
    end
    local resolved, reason = Host.resolve(Host.NETSURF, self:_netsurfBin())
    log("engine=" .. tostring(resolved) .. " reason=" .. tostring(reason))
    local view = NetSurfBrowser:new{
        ctx = {
            engine_name = Host.NETSURF,
            bin = self:_netsurfBin(),
            cookie_file = Storage.getBaseDir() .. "/netsurf-cookies.txt",
            platform = platform,
        },
    }
    local util = require("ffi/util")
    local t0 = util.gettime()
    local ok, err = view:load(url, self:_netsurfCookieHeader())
    local dt = (util.gettime() - t0) * 1000
    if not ok then log("load FAILED " .. tostring(err)); os.exit(1) end
    local f = view.last_frame
    log(string.format("render title=%q url=%q w=%d h=%d scroll_h=%d hits=%d first_ms=%.0f",
        tostring(view.title), tostring(view.url), f.width, f.height,
        view.scroll_h, #view.hits, dt))
    platform:write(outdir .. "/netsurf-selftest.pgm",
        Frame.to_pgm(f.width, f.height, f.bitmap))
    if view.hits[1] then
        local h = view.hits[1]
        local before = view.url
        view:onTap(nil, { pos = { x = h.x + 1, y = h.y + 1 } })
        log("tap href=" .. tostring(h.href) .. " -> " .. tostring(view.url)
            .. " changed=" .. tostring(view.url ~= before))
    end
    view:goBack()
    log("back -> " .. tostring(view.url))
    view:goForward()
    log("forward -> " .. tostring(view.url))
    view:reload()
    log("reload -> " .. tostring(view.url) .. " hits=" .. tostring(#view.hits))
    if view.engine then
        view.engine:scroll(0, 200)
        view:_update()
        log("scroll scroll_y=" .. tostring(view.scroll_y)
            .. " scroll_h=" .. tostring(view.scroll_h))
    end
    os.exit(0)
end

function Goodreads:_maybeNetSurfSelfTest()
    if os.getenv("GRK_NETSURF_SELFTEST") ~= "1" then return end
    UIManager:scheduleIn(1, function()
        local ok, err = pcall(function() self:_runNetSurfSelfTest() end)
        if not ok then io.write("SELFTEST ERROR " .. tostring(err) .. "\n") end
        os.exit(0)
    end)
end

function Goodreads:currentMetadata()
    return Metadata.fromDocument(self.ui)
end

function Goodreads:currentIdentity()
    local metadata, filename = self:currentMetadata()
    return Resolver.identify(metadata, filename), metadata, filename
end

function Goodreads:currentPercent()
    return Progress.toWhole(Progress.fromReader(self.ui))
end

function Goodreads:currentStatus()
    return Progress.isComplete(self.ui) and "complete" or "reading"
end

function Goodreads:currentMapping()
    local identity = self:currentIdentity()
    return Mappings.get(identity.local_key), identity
end

--------------------------------------------------------------------------------
-- Identification
--------------------------------------------------------------------------------

function Goodreads:identifyCurrent(opts)
    opts = opts or {}
    if self:isBrowseDocument() then return nil end
    if not self:hasDocument() then
        Widgets.message(_("Open a book first."))
        return nil
    end
    -- A confirmed mapping needs no network; only a search does.
    local identity = self:currentIdentity()
    if not opts.ignore_mapping and Mappings.get(identity.local_key) then
        return self:_identifyCurrent(opts)
    end
    return self:runWhenOnline(function() return self:_identifyCurrent(opts) end)
end

-- The single manual-linking entry point: prompt for a title/author/ISBN/
-- Goodreads ID, search, then let the user pick the right match. Used by "find
-- manually", the "couldn't link it" screen, and the candidate list.
function Goodreads:promptFindBook()
    if not self:hasDocument() then
        Widgets.message(_("Open a book first."))
        return
    end
    SearchUI.manual(function(query)
        self:identifyCurrent({
            ignore_mapping = true,
            no_cache = true,
            choose = true,
            query = query,
        })
    end)
end

function Goodreads:_identifyCurrent(opts)
    opts = opts or {}
    if not self:hasDocument() then
        Widgets.message(_("Open a book first."))
        return nil
    end
    local metadata, filename = self:currentMetadata()
    local identity = Resolver.identify(metadata, filename)
    local provider = self:getProvider()

    -- Resolve off the UI thread (search is the slow part); handle the result
    -- back on the UI thread.
    self:runAsync(function()
        local completed, result = self:runInBackground(nil, function()
            return Resolver.resolve({
                metadata = metadata,
                filename = filename,
                provider = provider,
                mappings = Mappings,
                ignore_mapping = opts.ignore_mapping,
                no_cache = opts.no_cache,
                query = opts.query,
            })
        end)
        if completed == false then return end
        self:_handleResolution(result, identity, metadata, filename, opts.choose)
    end)
    return nil
end

-- Decide what to do with a resolution result. By default we link the
-- highest-probability match automatically and show a small toast; the user can
-- always change it from the menu. With `choose`, always present the candidate
-- list instead of auto-linking.
function Goodreads:_handleResolution(result, identity, metadata, filename, choose)
    if not result then
        Widgets.notify(_("Search failed · try again"), 3, "warn")
        return
    end

    local has_candidates = result.candidates and #result.candidates > 0

    if choose then
        if has_candidates then
            IdentifyUI.showCandidates(identity, result.candidates, function(candidate)
                self:confirmMapping(result, candidate)
            end, function() self:promptFindBook() end, { ambiguous = result.ambiguous })
        else
            self:showUnidentified(identity, metadata, filename)
        end
        return
    end

    if result.status == "auto" then
        self:linkCandidate(result, result.selected)
    elseif result.status == "mapped" then
        Widgets.notify(_("Already linked"), 3, "book")
    elseif (result.status == "confirm" or result.status == "manual")
        and has_candidates then
        -- Several editions of one work (or a near tie) must not be linked
        -- silently: the user picks. `auto_link` only covers a clear result.
        if self:getSetting("auto_link") and not result.ambiguous then
            self:linkCandidate(result, result.candidates[1])
        else
            IdentifyUI.showCandidates(identity, result.candidates, function(candidate)
                self:confirmMapping(result, candidate)
            end, function() self:promptFindBook() end, { ambiguous = result.ambiguous })
        end
    elseif result.status == "error" then
        Widgets.notify(_("No network · will retry"), 3, "warn")
    else
        -- Nothing was found (or no confident match): offer to link it manually,
        -- with a short instruction and an input, unless the user snoozed it.
        if self:isIdentifySnoozed(identity.local_key) then
            return
        end
        self:showUnidentified(identity, metadata, filename)
    end
end

-- Whether the user asked to be reminded later about linking this book.
function Goodreads:isIdentifySnoozed(local_key)
    if not local_key then return false end
    local until_at = self:bookSetting(local_key, "identify_snooze_until")
    return type(until_at) == "number" and until_at > os.time()
end

function Goodreads:snoozeIdentify(identity)
    if identity and identity.local_key then
        self:setBookSetting(identity.local_key, "identify_snooze_until", os.time() + 60 * 60)
    end
    Widgets.notify(_("Will ask again in an hour"), 3, "clock")
end

-- Link a chosen candidate and notify quietly.
function Goodreads:linkCandidate(result, candidate)
    if not candidate then return end
    local record = Resolver.buildMapping(result.local_key, result.identity, candidate)
    Mappings.put(result.local_key, record)
    if candidate.pages then
        self:setBookSetting(result.local_key, "pages", candidate.pages)
    end
    local linked_title = shortTitle(candidate.title)
    Widgets.notify(linked_title
        and string.format(_("%s · Linked"), linked_title)
        or _("Linked to Goodreads"), 3, "link")
    -- Newly linked book: sync at once so it appears on Goodreads right away.
    -- When enabled, also start it as Currently Reading for an immediate effect.
    self:syncSilently({
        force_remote = true,
        start_reading = self:getSetting("mark_started_immediately") ~= false,
    })
end

function Goodreads:showUnidentified(identity, metadata, filename)
    IdentifyUI.showUnidentified(identity, {
        find_manually = function() self:promptFindBook() end,
        find = function() self:searchManual(metadata, filename, nil) end,
        snooze = function() self:snoozeIdentify(identity) end,
        cancel = function() end,
    })
end

function Goodreads:searchManual(metadata, filename, query)
    self:runWhenOnline(function() self:_searchManual(metadata, filename, query) end)
end

function Goodreads:_searchManual(metadata, filename, query)
    local provider = self:getProvider()
    if not provider then
        Widgets.message(_("No provider available."))
        return
    end
    local result = Resolver.resolve({
        metadata = metadata,
        filename = filename,
        provider = provider,
        ignore_mapping = true,
        no_cache = true,
        query = query,
    })
    local identity = result.identity
    if result.candidates and #result.candidates > 0 then
        IdentifyUI.showCandidates(identity, result.candidates, function(candidate)
            self:confirmMapping(result, candidate)
        end, function() self:promptFindBook() end, { ambiguous = result.ambiguous })
    else
        Widgets.message(_("No matches found."))
    end
end

function Goodreads:confirmMapping(result, candidate)
    self:linkCandidate(result, candidate)
end

function Goodreads:forgetMapping()
    local identity = self:currentIdentity()
    if Mappings.forget(identity.local_key) then
        State.set(identity.local_key, State.default(identity.local_key))
        Widgets.message(_("Mapping forgotten."))
    else
        Widgets.message(_("No mapping to forget."))
    end
end

-- Rating is only ever submitted on explicit user action.
function Goodreads:rateCurrentBook()
    local mapping = self:currentMapping()
    if not mapping or not mapping.goodreads_id then
        Widgets.notify(_("Not linked yet"), 3, "warn")
        return
    end
    Widgets.starDialog(_("Rate this book on Goodreads"), function(stars)
        self:submitRating(stars)
    end)
end

function Goodreads:submitRating(stars)
    local mapping, identity = self:currentMapping()
    if not mapping or not mapping.goodreads_id then return end
    -- Local-first: queue the rating; the background drain posts it.
    Queue.enqueue({
        operation = "rating",
        book_id = mapping.goodreads_id,
        local_key = identity and identity.local_key,
        payload = { type = "rating", rating = stars },
    })
    local t = shortTitle(mapping.title)
    Widgets.notify(t
        and string.format(_("%s · Rated %d stars"), t, stars)
        or string.format(_("Rated %d stars"), stars), 3, "star")
    self:processQueue()
end


-- Sync orchestration lives in sync/controller.lua (mixed in as methods).
for name, fn in pairs(require("goodreadskosync.sync.controller")) do
    Goodreads[name] = fn
end

--------------------------------------------------------------------------------
-- Status / account / diagnostics UI
--------------------------------------------------------------------------------

function Goodreads:showStatus()
    local mapping, identity = self:currentMapping()
    local state = State.get(identity.local_key)
    StatusUI.show({
        title = identity.title,
        author = identity.primary_author,
        goodreads_title = mapping and mapping.title,
        percent = self:currentPercent(),
        cloud_percent = state.last_successful_percent,
        shelf = state.shelf,
        rating = state.rating,
        last_sync = state.last_sync_at,
        status_text = mapping and _("Linked") or _("Not linked"),
    }, {
        sync_now = function() self:syncNow() end,
        rate = function() self:rateCurrentBook() end,
        change_book = function() self:promptFindBook() end,
    })
end

-- One-time friendly onboarding.
function Goodreads:maybeOnboard()
    if self:getSetting("onboarded") then return end
    self:setSetting("onboarded", true)
    Widgets.notify(_("Ready · sign in from Menu → More → Account"), 6, "success")
end

-- After a book is finished, mention rating once per book (toast only).
function Goodreads:maybePromptRating(summary)
    if not summary or not summary.completed or not summary.local_key then return end
    if self:bookSetting(summary.local_key, "rating_prompted") then return end
    self:setBookSetting(summary.local_key, "rating_prompted", true)
    local t = shortTitle(summary.title)
    Widgets.notify(t and string.format(_("%s · finished, rate it"), t)
        or _("Finished · rate it"), 4)
end

function Goodreads:showAccount()
    local provider = self:getProvider()
    local session = Auth.get_session()
    local account
    if provider then account = provider:get_account() end
    AccountUI.show({
        provider = provider and provider:get_display_name() or _("none"),
        account = account,
        state = session.state,
        user_id = session.user_id,
        has_saved = Credentials.has(),
    }, {
        login = function() self:login() end,
        login_saved = function() self:loginWithSaved() end,
        logout = function() self:logout() end,
        forget_credentials = function() self:forgetCredentials() end,
        test = function() self:testConnection() end,
        change_provider = function() self:showProviderChooser() end,
    })
end

function Goodreads:login()
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local saved = Credentials.load()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Log in to Goodreads"),
        fields = {
            { text = saved and saved.email or "", hint = _("Email") },
            { text = saved and saved.password or "", hint = _("Password"), text_type = "password" },
        },
        buttons = { {
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Log in"),
                callback = function()
                    local fields = dialog:getFields()
                    UIManager:close(dialog)
                    self:performLogin(fields[1], fields[2])
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Goodreads:loginWithSaved()
    local saved = Credentials.load()
    if not saved then
        self:login()
        return
    end
    self:performLogin(saved.email, saved.password)
end

function Goodreads:forgetCredentials()
    Credentials.clear()
    Widgets.message(_("Saved password forgotten."))
end

function Goodreads:performLogin(email, password)
    self:runWhenOnline(function() self:_performLogin(email, password) end)
end

function Goodreads:_performLogin(email, password)
    local attempts = 3

    local function finish(ok, account, result)
        if ok and self:getSetting("remember_password") then
            Credentials.save(email, password)
        end
        self:handleLoginResult(ok, account, result)

        if ok then
            -- Logged in: make the current book reflect it right away.
            self:syncSilently({ force_remote = true })
        end

        -- Offer to remember the password (single login entry; no separate
        -- "log in with saved password" option).
        if ok and not self:getSetting("remember_password") and not Credentials.has() then
            Widgets.confirm(
                _("Save your password so you don't have to type it again?\n\nIt is stored on this device in plain text."),
                function()
                    self:setSetting("remember_password", true)
                    Credentials.save(email, password)
                    Widgets.message(_("Password saved."))
                end,
                _("Save password"))
        end
    end

    local function is_transient(result)
        if type(result) ~= "table" then return false end
        return result.error == Constants.ERROR.NETWORK_ERROR
            or result.error == Constants.ERROR.SERVER_ERROR
            or result.error == Constants.ERROR.INVALID_RESPONSE
    end

    -- Login is a multi-request round-trip and is genuinely hit or
    -- miss; retry transient failures a few times, showing progress. Each
    -- attempt runs off the UI thread and uses KOReader's own dismissable
    -- progress widget, which stays visible until the attempt completes.
    local function attempt(n)
        self:runAsync(function()
            local status = string.format(
                _("Signing in to Goodreads… (attempt %d of %d)"), n, attempts)
            local completed, ok, account, result = self:runInBackground(status, function()
                return Auth.login(email, password, { attempts = 1 })
            end)
            if completed == false then return end

            -- Success, or a challenge the user must handle: stop retrying.
            if ok or (result and (result.needs_challenge or result.needs_otp
                or result.needs_new_password)) then
                finish(ok, account, result)
                return
            end

            if is_transient(result) and n < attempts then
                local wait = 2 * n
                Logging.trace("login: attempt", n, "failed",
                    tostring(result and result.error), "- retrying in", wait, "s")
                Widgets.message(string.format(
                    _("Attempt %d of %d failed. Retrying in %d s…"), n, attempts, wait),
                    math.max(wait, 3))
                UIManager:scheduleIn(wait, function() attempt(n + 1) end)
            else
                finish(false, account, result)
            end
        end)
    end

    attempt(1)
end

-- Submit an OTP off the UI thread, prompting for Wi-Fi if needed.
function Goodreads:submitOtp(otp)
    self:runWhenOnline(function()
        self:runAsync(function()
            local completed, ok, account, result = self:runInBackground(
                _("Verifying code…"),
                function() return Auth.submit_otp(otp) end)
            if completed == false then return end
            self:handleLoginResult(ok, account, result)
        end)
    end)
end

-- Submit a challenge answer off the UI thread, prompting for Wi-Fi if needed.
function Goodreads:submitChallenge(answer)
    self:runWhenOnline(function()
        self:runAsync(function()
            local completed, ok, account, result = self:runInBackground(
                _("Submitting…"),
                function() return Auth.submit_challenge(answer) end)
            if completed == false then return end
            self:handleLoginResult(ok, account, result)
        end)
    end)
end

-- Submit the new password after Amazon's password-reset OTP step.
function Goodreads:submitNewPassword(password)
    self:runWhenOnline(function()
        self:runAsync(function()
            local completed, ok, account, result = self:runInBackground(
                _("Setting new password…"),
                function() return Auth.submit_new_password(password) end)
            if completed == false then return end
            if ok and self:getSetting("remember_password") and result and result.email then
                Credentials.save(result.email, password)
            end
            self:handleLoginResult(ok, account, result)
        end)
    end)
end

function Goodreads:promptOtp(sent_to)
    local InputDialog = require("ui/widget/inputdialog")
    local title = _("Enter the verification code")
    if sent_to then
        title = string.format(_("Check your email (%s) for the OTP, then enter it below"), sent_to)
    end
    local dialog
    dialog = InputDialog:new{
        title = title,
        buttons = { {
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Submit"),
                callback = function()
                    local otp = dialog:getInputText()
                    UIManager:close(dialog)
                    self:submitOtp(otp)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Goodreads:promptNewPassword()
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Set a new Goodreads password"),
        fields = {
            { text = "", hint = _("New password (not used elsewhere)"), text_type = "password" },
            { text = "", hint = _("Confirm new password"), text_type = "password" },
        },
        buttons = { {
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Continue"),
                callback = function()
                    local fields = dialog:getFields()
                    UIManager:close(dialog)
                    if not fields[1] or fields[1] == "" then
                        Widgets.message(_("Enter a new password."))
                        return
                    end
                    if fields[1] ~= fields[2] then
                        Widgets.message(_("The passwords do not match."))
                        return
                    end
                    self:submitNewPassword(fields[1])
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Goodreads:handleLoginResult(ok, account, result)
    if ok then
        Widgets.message(string.format(_("Login successful — signed in as %s."),
            account and (account.username or account.id) or _("unknown")), 5)
        return
    end
    if result and result.needs_challenge then
        self:showChallenge(result)
    elseif result and result.needs_new_password then
        self:promptNewPassword()
    elseif result and result.needs_otp then
        self:promptOtp(result and result.otp_sent_to)
    else
        self:reportLoginFailure(result)
    end
end

-- Fetch and display the challenge image, then ask the user to type it.
function Goodreads:showChallenge(result)
    local ctx = result and result.ctx
    local challenge = result and result.challenge
    if not ctx or not challenge or not challenge.image_url then
        self:reportLoginFailure({ error = Constants.ERROR.SIGNIN_BLOCKED, stage = "challenge" })
        return
    end

    local Http = require("goodreadskosync.goodreads.http")
    local http = ctx.http
    if type(http) == "table" and type(http.get) ~= "function" then
        local saved = http
        http = Http:new{
            cookies = saved.cookies or "",
            csrf_token = saved.csrf_token,
            user_id = saved.user_id,
            base_url = saved.base_url,
            timeout = saved.timeout,
            max_hops = saved.max_hops,
        }
        http.csrf_at = saved.csrf_at
        ctx.http = http
    end
    -- Resolve relative image URLs against the page the challenge came from,
    -- not the provider base.
    local base = ctx.challenge_url or http.base_url
    local url = Http.absolute(base, challenge.image_url)
    local resp = http:get(url, { follow = true, detect_auth = false })
    if resp.error or not resp.body or resp.body == "" then
        Widgets.message(_("Could not load the verification image."), 5)
        return
    end

    local ext = url:match("%.png") and "png" or "jpg"
    local path = Storage.getBaseDir() .. "/challenge." .. ext
    local file = io.open(path, "wb")
    if file then
        file:write(resp.body)
        file:close()
    end

    local ImageViewer = require("ui/widget/imageviewer")
    local viewer
    viewer = ImageViewer:new{
        image = path,
        caption = _("Type these characters, then tap to continue"),
    }
    local orig_onClose = viewer.onClose
    local chained = false
    viewer.onClose = function(this)
        orig_onClose(this)
        if not chained then
            chained = true
            self:promptChallenge()
        end
    end
    UIManager:show(viewer)
end

function Goodreads:promptChallenge()
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Enter the characters shown"),
        input = "",
        buttons = { {
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Submit"),
                callback = function()
                    local answer = dialog:getInputText()
                    UIManager:close(dialog)
                    self:submitChallenge(answer)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Goodreads:reportLoginFailure(result)
    local error = result and result.error
    local stage = result and result.stage
    Logging.warn("login failed: stage=", tostring(stage), "error=", tostring(error))
    if error == Constants.ERROR.SIGNIN_BLOCKED then
        Widgets.message(_("Login failed: Goodreads is asking for a check that can't be completed here. Please try again later, or on another network."), 10)
    elseif error == Constants.ERROR.INVALID_CREDENTIALS then
        Widgets.message(_("Login failed: check your email and password."), 8)
    elseif error == Constants.ERROR.NETWORK_ERROR then
        Widgets.message(_("Login failed: no network connection. Check Wi-Fi and try again."), 8)
    elseif error == Constants.ERROR.SERVER_ERROR
        or error == Constants.ERROR.INVALID_RESPONSE then
        Widgets.message(_("Login failed: Goodreads didn't respond properly. Please try again in a little while."), 10)
    else
        Widgets.message(string.format(
            _("Login failed (%s: %s). Please try again in a little while."),
            tostring(stage or "?"), tostring(error or "?")), 10)
    end
end

function Goodreads:logout()
    Auth.logout()
    self._provider = nil
    if not self:getSetting("remember_password") then
        Credentials.clear()
    end
    Widgets.message(_("Logged out."))
end

function Goodreads:testConnection()
    self:runWhenOnline(function() self:_testConnection() end)
end

function Goodreads:_testConnection()
    self:runAsync(function()
        local completed, ok, err = self:runInBackground(
            _("Testing Goodreads connection…"),
            function() return Auth.validate_session() end)
        if completed == false then return end
        if ok then
            Widgets.message(_("Connection OK."))
        elseif err == Constants.ERROR.AUTH_REQUIRED then
            Widgets.message(_("Goodreads login has expired. Please log in again."), 6)
        elseif err == Constants.ERROR.SIGNIN_BLOCKED then
            Widgets.message(_("Connection blocked by a Goodreads sign-in check."), 6)
        else
            Widgets.message(_("Connection failed."), 5)
        end
    end)
end

function Goodreads:showProviderChooser()
    local dialog
    local buttons = {}
    for _i, entry in ipairs(self:getProviderList()) do
        local id = entry.id
        buttons[#buttons + 1] = { {
            text = string.format("%s%s", entry.name,
                entry.available and "" or _(" (unavailable)")),
            enabled = entry.available,
            callback = function()
                UIManager:close(dialog)
                self:selectProvider(id)
            end,
        } }
    end
    buttons[#buttons + 1] = { {
        text = _("Cancel"),
        callback = function() UIManager:close(dialog) end,
    } }
    dialog = require("ui/widget/buttondialog"):new{
        title = _("Choose provider"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function Goodreads:showDiagnostics()
    local provider = self:getProvider()
    local available = false
    if provider then available = provider:is_available() end
    local session = Auth.get_session()
    local last = Auth.get_last_login()
    local lines = {
        Logging.diagnosticSummary({
            plugin_version = Constants.VERSION,
            provider = provider and provider:get_id() or "none",
            provider_available = tostring(available),
            queue_size = Queue.size(),
            mappings_count = Mappings.count(),
        }),
        string.format("session_state=%s", tostring(session.state)),
    }
    if last then
        lines[#lines + 1] = string.format("last_login_ok=%s stage=%s error=%s",
            tostring(last.ok), tostring(last.stage), tostring(last.error))
    end
    local last_error = self:getSetting("last_sync_error")
    if last_error and last_error ~= "" then
        lines[#lines + 1] = string.format("last_sync_error=%s", tostring(last_error))
    end
    lines[#lines + 1] = "login_log=" .. self:diagnosticLogPath()
    UIManager:show(InfoMessage:new{
        text = table.concat(lines, "\n"),
        timeout = 20,
    })
end

-- Requeue failed operations so they are tried again now (or when back online).
function Goodreads:retryFailedSyncs()
    local n = Queue.retryFailed()
    if n == 0 then
        Widgets.message(_("No failed syncs to retry."))
        return
    end
    if not self:isOnline() then
        Widgets.notify(string.format(
            _("%d to retry · will sync when online"), n), 4)
        return
    end
    Widgets.notify(string.format(_("Retrying %d…"), n), 3)
    self:processQueue()
end

function Goodreads:showQueue()
    local pending = Queue.due()
    local failed = Queue.failed()
    local lines = { _("Waiting to sync"), "" }
    local failed_label = _("failed")
    for _, op in ipairs(pending) do
        lines[#lines + 1] = string.format("• %s", op.operation)
    end
    for _, op in ipairs(failed) do
        lines[#lines + 1] = string.format("• %s - %s", op.operation,
            op.last_error or failed_label)
    end
    if #pending == 0 and #failed == 0 then
        lines[#lines + 1] = _("Nothing is waiting.")
    end

    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local buttons = {}
    if #pending > 0 then
        buttons[#buttons + 1] = { {
            text = _("Sync now"),
            callback = function()
                UIManager:close(dialog)
                self:syncNow()
            end,
        } }
    end
    if #failed > 0 then
        buttons[#buttons + 1] = { {
            text = _("Retry failed"),
            callback = function()
                UIManager:close(dialog)
                self:retryFailedSyncs()
            end,
        } }
        buttons[#buttons + 1] = { {
            text = _("Clear failed syncs"),
            callback = function()
                UIManager:close(dialog)
                Queue.clearFailed()
                Widgets.notify(_("Failed syncs cleared."))
            end,
        } }
    end
    buttons[#buttons + 1] = { {
        text = _("Close"),
        callback = function() UIManager:close(dialog) end,
    } }
    dialog = ButtonDialog:new{
        title = table.concat(lines, "\n"),
        buttons = buttons,
        width_factor = 0.9,
    }
    UIManager:show(dialog)
end

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

function Goodreads:onReaderReady()
    diag("event: onReaderReady")
    if self.page_mapper then self.page_mapper:cachePageMap() end
    self:registerHighlight()
    self:registerBrowseLinkHook()
    self:maybeCheckForUpdates()

    if not self:getSetting("sync_on_open") then return end
    UIManager:nextTick(function()
        if not self:hasDocument() then return end
        if not Auth.is_authenticated() then
            self:maybeOnboard()
            -- Only ask to sign in when we actually know the session expired.
            if Auth.session_expired() then
                self:promptLoginOnOpen()
            end
            return
        end
        local mapping = self:currentMapping()
        if mapping and mapping.goodreads_id then
            self:syncSilently({ force_remote = true })
        else
            local identity = self:currentIdentity()
            if self:isIdentifySnoozed(identity.local_key) then
                return
            end
            if self:isOnline() then
                -- Link automatically to the best match and show a small toast.
                self:identifyCurrent()
            elseif self:getSetting("auto_link") then
                -- Offline: defer linking (onNetworkConnected/onResume will do
                -- it) and let the user know it will happen.
                local t = shortTitle(identity.title)
                Widgets.notify(t and string.format(_("%s · will link when online"), t)
                    or _("Offline · will link when online"), 3)
            end
        end
    end)
end

function Goodreads:onUpdatePos()
    if self.page_mapper then self.page_mapper:cachePageMap() end
end

-- Track-by-percent / track-by-pages: throttled progress checks on page turns.
function Goodreads:onPageUpdate(_)
    if not self:getSetting("auto_progress") then return end
    if (self:getSetting("track_mode") or "time") == "time" then return end
    if not Auth.is_authenticated() then return end
    local mapping, identity = self:currentMapping()
    if not mapping or not mapping.goodreads_id then return end
    self._page_update(identity.local_key)
end

function Goodreads:_onProgressChanged(local_key)
    local mapping = Mappings.get(local_key)
    if not mapping then return end
    local percent = self:currentPercent()
    if not percent then return end
    local state = State.get(local_key)
    local mode = self:getSetting("track_mode") or "time"
    local should = false
    if mode == "percent" then
        local step = tonumber(self:getSetting("track_percent_step")) or 1
        local last = state.last_successful_percent or 0
        should = math.abs(percent - last) >= step
    elseif mode == "pages" then
        local step = tonumber(self:getSetting("track_page_step")) or 5
        local mapped = self:_mappedPage(local_key)
        local last = state.last_successful_page or 0
        should = mapped and math.abs(mapped - last) >= step
    end
    if should then self:syncSilently() end
end

-- Notes feature (highlight integration + note posting) lives in ui/notes.lua.
for name, fn in pairs(require("goodreadskosync.ui.notes")) do
    Goodreads[name] = fn
end

-- Reading Challenge / stats UI lives in ui/reading.lua.
for name, fn in pairs(require("goodreadskosync.ui.reading")) do
    Goodreads[name] = fn
end

-- On-device Goodreads reader lives in ui/browser.lua.
for name, fn in pairs(require("goodreadskosync.ui.browser")) do
    Goodreads[name] = fn
end

-- Connection doctor + diagnostic-log export live in ui/diagnostics.lua.
for name, fn in pairs(require("goodreadskosync.ui.diagnostics")) do
    Goodreads[name] = fn
end

-- Turn a GitHub release body into short plain text for the update prompt.
function Goodreads:formatReleaseNotes(text)
    if type(text) ~= "string" or text == "" then return nil end
    text = text:gsub("\r\n", "\n")
    text = text:gsub("^#+%s*", "")
    text = text:gsub("\n#+%s*", "\n")
    text = text:gsub("%*%*", "")
    text = text:gsub("`", "")
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return nil end
    if #text > 600 then text = text:sub(1, 600) .. "…" end
    return text
end

function Goodreads:checkForUpdates(manual)
    self:runWhenOnline(function()
        self:runAsync(function()
            local completed, info, err = self:runInBackground(
                manual and _("Checking for updates…") or nil,
                function()
                    local ok, a, b = pcall(Update.check, { channel = self:updateChannel() })
                    if not ok then return nil, tostring(a) end
                    return a, b
                end)
            if completed == false then return end
            if not info then
                Logging.trace("update: check failed", tostring(err))
                if manual then
                    Widgets.notify(string.format(
                        _("Couldn't check for updates (%s)."), tostring(err or "?")), 5)
                end
                return
            end
            self:setSetting("update_last_check", os.time())
            if not Update.is_newer(info.version, Constants.VERSION) then
                -- Clear any previously known update so the menu label is honest.
                self:setSetting("update_available_version", nil)
                if manual then Widgets.notify(_("You're up to date."), 3, "success") end
                return
            end
            -- Remember the available version so the Version menu item can tell
            -- the user to tap it, even between checks.
            self:setSetting("update_available_version", info.version)
            local msg = string.format(_("Goodreads KO Sync %s is available."), info.version)
            local notes = self:formatReleaseNotes(info.notes)
            if notes then msg = msg .. "\n\n" .. notes end
            msg = msg .. "\n\n" .. _("Download and install now? KOReader will need a restart.")
            Widgets.confirm(
                msg,
                function() self:installUpdate(info) end,
                _("Update"))
        end)
    end)
end

function Goodreads:installUpdate(info)
    local plugin_dir = self.path
    if not plugin_dir or not Update.isWritable(plugin_dir) then
        Widgets.message(_("This install location is read-only; please update manually."), 6)
        return
    end
    self:runAsync(function()
        local completed, ok, err = self:runInBackground(
            _("Downloading update…"),
            function()
                local ran, res, reason = pcall(Update.install, info, plugin_dir)
                if not ran then return false, tostring(res) end
                return res, reason
            end)
        if completed == false then return end
        if ok then
            self:setSetting("update_available_version", nil)
            UIManager:askForRestart(_("Goodreads KO Sync updated. Restart KOReader to apply."))
        else
            Widgets.message(string.format(_("Update failed: %s"), tostring(err)), 6)
        end
    end)
end

-- Daily, silent background check (only asks if a newer version exists).
function Goodreads:maybeCheckForUpdates()
    if not self:getSetting("auto_update_check") then return end
    local last = tonumber(self:getSetting("update_last_check")) or 0
    if os.time() - last < Constants.UPDATE_CHECK_INTERVAL then return end
    if not self:isOnline() then return end
    UIManager:scheduleIn(30, function() self:checkForUpdates(false) end)
end

-- Friendly nudge when a book is opened while signed out (once per session,
-- toast only — signing in stays a manual action from the menu).
function Goodreads:promptLoginOnOpen()
    if self._login_prompted then return end
    self._login_prompted = true
        Widgets.notify(_("Session expired · sign in from Menu → More → Account"), 6)
end

-- Build a progress payload that preserves the chosen unit (percent or pages).
function Goodreads:progressPayload(local_key)
    local percent = self:currentPercent()
    if percent == nil then return nil end
    local payload = { type = "progress", percent = percent, value = percent, unit = "percent" }
    if (self:getSetting("track_mode") or "time") == "pages" then
        local mapped = self:_mappedPage(local_key)
        if mapped then
            payload.value = mapped
            payload.unit = "pages"
        end
    end
    return payload
end

function Goodreads:onCloseDocument()
    diag("event: onCloseDocument")
    -- Capture progress before the document is torn down, then queue a final sync.
    if not self:getSetting("sync_on_close") then
        diag("onCloseDocument: sync_on_close off -> skip")
        return
    end
    if not self:hasDocument() then return end
    local mapping, identity = self:currentMapping()
    if not mapping or not mapping.goodreads_id then return end
    local payload = self:progressPayload(identity.local_key)
    if not payload then return end
    if Progress.shouldSync(State.get(identity.local_key), payload.percent) then
        diag("onCloseDocument: queue progress pct=", tostring(payload.percent),
            " key=", tostring(identity.local_key))
        Queue.enqueue({
            operation = "progress",
            book_id = mapping.goodreads_id,
            local_key = identity.local_key,
            payload = payload,
        })
    end
    if self:currentStatus() == "complete" then
        Queue.enqueue({
            operation = "shelf",
            book_id = mapping.goodreads_id,
            payload = { type = "shelf", shelf = Constants.SHELF.READ },
        })
    end
    State.patch(identity.local_key, { last_local_percent = payload.percent })

    if not self:isOnline() then
        local t = shortTitle(mapping.title or identity.title)
        if t then
            Widgets.notify(string.format(_("%s · Progress %d%% saved offline"), t, payload.percent), 3)
        else
            Widgets.notify(_("Saved offline · will sync when connected"), 3)
        end
    end

    -- Flush only a small queue on close. A long batch (e.g. many notes) must
    -- not run while the reader is tearing down; the rest drains on the next
    -- resume, reconnect, or timer tick.
    local pending = Queue.due()
    if #pending <= (Constants.QUEUE_CLOSE_FLUSH_MAX or 2) then
        diag("onCloseDocument: flush queue (", tostring(#pending), ")")
        self:processQueue()
    else
        diag("onCloseDocument: ", tostring(#pending), " queued -> defer flush")
    end
end

function Goodreads:onSuspend()
    diag("event: onSuspend")
    if self:hasDocument() then
        local mapping, identity = self:currentMapping()
        if mapping and mapping.goodreads_id then
            local payload = self:progressPayload(identity.local_key)
            if payload and Progress.shouldSync(State.get(identity.local_key), payload.percent) then
                diag("onSuspend: queue progress pct=", tostring(payload.percent))
                Queue.enqueue({
                    operation = "progress",
                    book_id = mapping.goodreads_id,
                    local_key = identity.local_key,
                    payload = payload,
                })
            end
        end
    end
end

function Goodreads:onResume()
    diag("event: onResume")
    self:maybeIdentifyOnReconnect()
    -- One flush path only: an engine run also flushes the queue, so a separate
    -- processQueue() here would send the same pending progress twice.
    local mapping = self:currentMapping()
    if self:hasDocument() and mapping and mapping.goodreads_id and self:isOnline() then
        self:syncSilently()
    else
        self:processQueue()
    end
    self:_runPendingOnline()
end

-- Flush the queue, link if needed, and push the open book's progress as soon
-- as connectivity returns, so nothing read offline waits for a checkpoint.
function Goodreads:onNetworkConnected()
    diag("event: onNetworkConnected")
    self:maybeIdentifyOnReconnect()
    local mapping = self:currentMapping()
    if self:hasDocument() and mapping and mapping.goodreads_id and self:isOnline() then
        self:syncSilently()
    else
        self:processQueue()
    end
    self:_runPendingOnline()
end

-- Deferred linking: when connectivity returns, identify/link the currently
-- open book if it is still unmapped. Only when Auto-link is on, so we never
-- pop a candidate dialog out of nowhere while reading.
function Goodreads:maybeIdentifyOnReconnect()
    if not self:hasDocument() then return end
    if not self:isOnline() then return end
    if not Auth.is_authenticated() then return end
    if not self:getSetting("auto_link") then return end
    local mapping = self:currentMapping()
    if mapping and mapping.goodreads_id then return end
    local identity = self:currentIdentity()
    if self:isIdentifySnoozed(identity.local_key) then return end
    self:identifyCurrent({ no_cache = true })
end

-- React when KOReader book status/metadata changes (e.g. the file-manager
-- book-info dialog). The event name differs across KOReader versions.
function Goodreads:onInvalidateMetadataCache(file)
    self:_onBookMetadataChanged(file)
end

function Goodreads:onDocSettingsItemsChanged(file, doc_settings)
    self:_onBookMetadataChanged(file, doc_settings)
end

function Goodreads:_onBookMetadataChanged(file, _doc_settings)
    if not file or not self:hasDocument() then return end
    if self.ui.document.file ~= file then return end
    self:syncSilently()
end

-- Set the Goodreads shelf for the current book (manual action). Local state is
-- updated optimistically so the chooser reflects the choice immediately.
function Goodreads:setShelf(shelf)
    if not Shelves.isValid(shelf) then return end
    local mapping, identity = self:currentMapping()
    if not mapping or not mapping.goodreads_id then
        Widgets.notify(_("Not linked yet"))
        return
    end
    local local_key = identity.local_key

    local patch = {
        shelf = shelf,
        last_pushed_shelf = shelf,
        remote_shelf = shelf,
        remote_shelf_at = os.time(),
    }
    if shelf == Constants.SHELF.WANT_TO_READ then
        -- Keep Want to Read until reading genuinely resumes: only move to
        -- Currently Reading once progress passes where it was when set (>1%).
        patch.override_shelf = Constants.SHELF.WANT_TO_READ
        patch.override_baseline_percent = self:currentPercent() or 0
    elseif shelf == Constants.SHELF.READ then
        patch.override_shelf = Constants.SHELF.READ
        patch.override_baseline_percent = nil
    elseif shelf == Constants.SHELF.DID_NOT_FINISH then
        -- Sticky: a Did Not Finish book stays put until changed manually.
        patch.override_shelf = Constants.SHELF.DID_NOT_FINISH
        patch.override_baseline_percent = nil
    else
        patch.override_shelf = nil
        patch.override_baseline_percent = nil
    end
    State.patch(local_key, patch)

    -- Local-first: queue the shelf change; the background drain posts it.
    Queue.enqueue({
        operation = "shelf",
        book_id = mapping.goodreads_id,
        local_key = local_key,
        payload = { type = "shelf", shelf = shelf },
    })
    local t = shortTitle(mapping.title)
    local verb = Shelves.VERB[shelf] or _(Shelves.label(shelf))
    Widgets.notify(t and string.format("%s · %s", t, verb) or verb, 3, "book")
    self:processQueue()
end

-- End of book: mark Read when the user opted into automatic completion.
function Goodreads:onEndOfBook()
    if not self:getSetting("auto_shelf") then return end
    if self:getSetting("completion_behavior")
        ~= Constants.COMPLETION_BEHAVIOR.PERCENT_99 then
        return
    end
    if not Auth.is_authenticated() then return end
    local mapping = self:currentMapping()
    if not mapping or not mapping.goodreads_id then return end
    Queue.enqueue({
        operation = "shelf",
        book_id = mapping.goodreads_id,
        payload = { type = "shelf", shelf = Constants.SHELF.READ },
    })
    self:processQueue()
end

function Goodreads:onFlushSettings()
    if self.settings_store then self.settings_store:flush() end
end

function Goodreads:onCloseWidget()
    if self._timer then
        UIManager:unschedule(self._timer)
        self._timer = nil
    end
    self._timer_scheduled = false
    self._provider = nil
    self:unregisterHighlight()
end

--------------------------------------------------------------------------------
-- Menu
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- Shelves browser (opened from the plugin menu)
--------------------------------------------------------------------------------

function Goodreads:showLibrary()
    local ok, err = pcall(LibraryUI.show, self)
    if not ok then
        Logging.error("library: show failed:", tostring(err))
        Logging.trace("library: show failed:", tostring(err))
        Widgets.message(_("Couldn't open the shelves."), 4)
    end
end

-- Persistent cache of the shelves loaded from Goodreads, so the browser opens
-- instantly and does not re-fetch until the user asks to refresh.
local function library_store()
    return Storage.open("library_cache")
end

-- Read-only view of the cached library (never does network I/O). Falls back to
-- the plugin's own linked books.
function Goodreads:cachedLibraryData()
    if self._library_cache then return self._library_cache end
    local ok, cached = pcall(function() return library_store():get("data") end)
    if ok and type(cached) == "table" and type(cached.shelves) == "table"
        and #cached.shelves > 0 then
        self._library_cache = cached
        return cached
    end
    return self:localLibraryData()
end

-- Fetch the library from the provider and cache it.
-- { shelves = {slug,name,custom,count,books}, full = bool }
function Goodreads:libraryData()
    local provider = self:getProvider()
    if provider and provider.get_library then
        local shelves = provider:get_library()
        if type(shelves) == "table" and #shelves > 0 then
            local data = { shelves = shelves, full = true, saved_at = os.time() }
            self:persistLibrary(data)
            return data
        end
    end
    return self:localLibraryData()
end

-- Persist a library structure (shelves plus any loaded books) to disk.
function Goodreads:persistLibrary(data)
    if type(data) ~= "table" or not data.full then return end
    self._library_cache = data
    pcall(function()
        local s = library_store()
        s:set("data", data)
        s:flush()
    end)
end

-- The four default shelves built only from our own linked books. Never does
-- any network I/O, so it always succeeds and can be used as a fallback.
function Goodreads:localLibraryData()
    local shelves = {
        { slug = "currently-reading", name = _("Currently Reading"), books = {} },
        { slug = "read", name = _("Read"), books = {} },
        { slug = "to-read", name = _("Want to Read"), books = {} },
        { slug = "did-not-finish", name = _("Did Not Finish"), books = {} },
    }
    local by_slug = {}
    for i = 1, #shelves do by_slug[shelves[i].slug] = shelves[i] end
    local slug_for = {
        [Constants.SHELF.CURRENTLY_READING] = "currently-reading",
        [Constants.SHELF.READ] = "read",
        [Constants.SHELF.WANT_TO_READ] = "to-read",
        [Constants.SHELF.DID_NOT_FINISH] = "did-not-finish",
    }
    for local_key, mapping in pairs(Mappings.all()) do
        if mapping.goodreads_id then
            local canonical = State.get(local_key).shelf or Constants.SHELF.WANT_TO_READ
            local slug = slug_for[canonical] or "to-read"
            local s = by_slug[slug]
            s.books[#s.books + 1] = {
                goodreads_id = tostring(mapping.goodreads_id),
                title = mapping.title or local_key,
            }
        end
    end
    return { shelves = shelves, full = false }
end

-- One page of books for a single shelf (used by the shelves browser), cached.
function Goodreads:loadShelf(shelf)
    local provider = self:getProvider()
    if not provider or not provider.get_shelf_books then return nil end
    local books = provider:get_shelf_books(shelf, 1)
    if type(books) == "table" and self._library_cache then
        shelf.books = books
        self:persistLibrary(self._library_cache)
    end
    return books
end

-- Pin our entry into the "Tools" list so it isn't buried under "More tools".
-- Mirrors how well-known plugins inject into KOReader's menu order tables.
local function injectIntoToolsMenu()
    local menu_orders = {
        "ui/elements/reader_menu_order",
        "ui/elements/filemanager_menu_order",
    }
    local function contains(tbl, target)
        if type(tbl) ~= "table" then return false end
        for _, val in pairs(tbl) do
            if val == target then
                return true
            elseif type(val) == "table" and contains(val, target) then
                return true
            end
        end
        return false
    end
    for _, path in ipairs(menu_orders) do
        local ok, order = pcall(require, path)
        if ok and type(order) == "table" and type(order.tools) == "table" then
            if not contains(order, "goodreads") then
                table.insert(order.tools, 3, "goodreads")
            end
        end
    end
end

function Goodreads:addToMainMenu(menu_items)
    injectIntoToolsMenu()
    -- The native, browser-free Goodreads UI is the single entry point on every
    -- channel: all actions (sync, status, this book, reading, account, settings,
    -- support, …) live inside it. The classic action list is folded into its
    -- Menu tab, so nothing is lost.
    menu_items.goodreads = {
        text_func = function()
            local label = Auth.is_authenticated()
                and _("Goodreads KO Sync")
                or _("Goodreads KO Sync — sign in")
            -- Show how fresh the data is, so the entry doubles as a status line.
            local at = tonumber(self:getSetting("last_sync_at"))
            if at then
                local elapsed = os.time() - at
                if elapsed < 60 then
                    label = label .. " · " .. _("synced just now")
                elseif elapsed < 3600 then
                    label = label .. " · " .. string.format(_("synced %d min ago"),
                        math.floor(elapsed / 60))
                elseif elapsed < 24 * 3600 then
                    label = label .. " · " .. string.format(_("synced %d h ago"),
                        math.floor(elapsed / 3600))
                else
                    label = label .. " · " .. string.format(_("synced %d days ago"),
                        math.floor(elapsed / (24 * 3600)))
                end
            end
            return label
        end,
        sorting_hint = "tools",
        callback = function()
            require("goodreadskosync.ui.native").show(self)
        end,
    }
    -- Also reachable straight from the reader menu, so supporting the project
    -- does not require opening the plugin window first.
    menu_items.goodreads_support = {
        text = _("Support Goodreads KO Sync"),
        sorting_hint = "tools",
        callback = function()
            require("goodreadskosync.ui.support").show()
        end,
    }
end

-- Account submenu, rebuilt each time it is opened so it reflects the current
-- sign-in state (Log in when signed out, Log out when signed in).
-- Menu construction lives in ui/menu.lua.
for name, fn in pairs(require("goodreadskosync.ui.menu")) do
    Goodreads[name] = fn
end

-- Exposed for tests/diagnostics without instantiating KOReader.
Goodreads.DEFAULT_SETTINGS = DEFAULT_SETTINGS

return Goodreads
