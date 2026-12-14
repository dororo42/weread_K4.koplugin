local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Cookie = require("weread.lib.cookie")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local I18n = require("weread.lib.i18n")
local InputDialog = require("ui/widget/inputdialog")
local logger = require("weread.lib.logger").scoped("QRLogin")
local PluginUtil = require("weread.lib.plugin_util")
local QRMessage = require("ui/widget/qrmessage")
local T = require("ffi/util").template
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WeRead = require("weread.lib.protocol")

local function _(text)
    return I18n.tr(text)
end

-- 2026-12-14: device labels must not reseed KOReader's shared math.random.
local device_rng_state = (os.time() % 2147483646) + 1
local function device_random_31()
    device_rng_state = (16807 * device_rng_state) % 2147483647
    return math.floor((device_rng_state / 2147483647) * 0x80000000)
end

local BASE_URL = "https://weread.qq.com"
local SKILLS_PAGE_URL = BASE_URL .. "/r/weread-skills"
local LOGIN_UID_URL = BASE_URL .. "/api/auth/getLoginUid"
local LOGIN_INFO_URL = BASE_URL .. "/api/auth/getLoginInfo"
local USER_INFO_URL = BASE_URL .. "/api/userInfo"
local API_KEY_URL = BASE_URL .. "/api/skills/apikeyGet?only_show=1"
local LOGIN_SESSION_TIMEOUT_SECONDS = 300
-- K4 (2026-11-15): polling runs on the UI thread and every poll is a
-- synchronous request that freezes input handling (Back/exit) until it
-- finishes. Keep the poll budget small: a missed poll just retries on the
-- next 0.5s schedule tick, so failing fast costs one extra tick instead of
-- a multi-second UI freeze under slow network.
local POLL_BLOCK_TIMEOUT_SECONDS = 2
local POLL_TOTAL_TIMEOUT_SECONDS = 3

local QRLogin = {}
QRLogin.__index = QRLogin

-- B4 (2026-09-16, reMarkable official-client borrow): the official client
-- registers a stable device identity at login (deviceId / deviceType /
-- deviceName; WEREAD_DEVICE_NAME overridable) so the account's device list
-- shows a recognizable name and the user can revoke it. K4 mirrors that with
-- a stable, honest device name plus a random device id persisted once.
local DEVICE_ID_FILE_SUFFIX = "/weread_device_id"

-- Lazy device-id bootstrap: the id is generated once and stored in the
-- plugin data dir; the name is fixed and honest (no official-client
-- impersonation -- K4's web fingerprint must stay self-consistent).
function QRLogin._device_id_file(settings)
    local data_dir = settings.data_dir
    if not data_dir and DataStorage and DataStorage.getFullDataDir then
        data_dir = DataStorage.getFullDataDir(DataStorage)
        if type(data_dir) == "string" and data_dir ~= "" then
            data_dir = data_dir .. "/weread"
        end
    end
    return tostring(data_dir or "") .. DEVICE_ID_FILE_SUFFIX
end

function QRLogin.get_device_identity(settings)
    local file = QRLogin._device_id_file(settings)
    if file == DEVICE_ID_FILE_SUFFIX then
        return nil
    end
    local fh = io.open(file, "r")
    if fh then
        local existing = fh:read("*l")
        fh:close()
        if existing and existing ~= "" then
            return { id = existing, name = "Kindle K4 - weread_K4" }
        end
    end
    -- Module-local PRNG: enough for a non-security device label and it does
    -- not disturb KOReader's shared random state.
    local parts = {}
    for _i = 1, 4 do
        parts[#parts + 1] = string.format("%08x", device_random_31())
    end
    local device_id = table.concat(parts, "-")
    local wfh = io.open(file, "w")
    if wfh then
        wfh:write(device_id, "\n")
        wfh:close()
    end
    return { id = device_id, name = "Kindle K4 - weread_K4" }
end


local function header_value(headers, name)
    if type(headers) ~= "table" or type(name) ~= "string" then
        return nil
    end
    local target = name:lower()
    for key, value in pairs(headers) do
        if type(key) == "string" and key:lower() == target then
            return value
        end
    end
    return nil
end

local function deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    local copy = {}
    for key, item in pairs(value) do
        copy[key] = deepcopy(item)
    end
    return copy
end

local function merge_response_cookies(cookies, headers)
    local set_cookie = header_value(headers, "set-cookie")
    if set_cookie then
        return Cookie.merge_set_cookie(cookies or {}, set_cookie)
    end
    return cookies or {}
end

local function error_text(err)
    local text = tostring(err):gsub("[%c]+", " ")
    if #text > 300 then
        return text:sub(1, 300) .. "..."
    end
    return text
end

local function pacing_wait_seconds(err)
    local seconds = error_text(err):match("weread_pacing_wait:(%d+):")
    return tonumber(seconds)
end

local function is_timeout_error(err)
    local text = tostring(err or ""):lower()
    return text:find("timeout", 1, true) ~= nil
        or text:find("wantread", 1, true) ~= nil
end

local function sleep_seconds(seconds)
    local ok_socket, socket = pcall(require, "socket")
    if ok_socket and socket.sleep then
        socket.sleep(seconds)
    end
end

function QRLogin:new(host, client, settings)
    return setmetatable({
        host = host,
        client = client,
        settings = settings,
        generation = 0,
        login_cookies = nil,
        qr_dialog = nil,
        programmatic_close = false,
        started_at = nil,
    }, self)
end

function QRLogin:_request_json(url, opts, stage)
    opts = opts or {}
    stage = stage or "request"
    opts.url = url
    opts.skip_cookie = true
    local text, code, headers, status = self.client:request(opts)
    if not code then
        return nil, headers, status or "request failed"
    end
    if code < 200 or code >= 300 then
        local request_headers = opts.headers or {}
        local cookie_header = header_value(request_headers, "cookie")
        local vid_header = header_value(request_headers, "x-vid")
        local skey_header = header_value(request_headers, "x-skey")
        logger.warn(
            stage, "rejected:", "HTTP", tostring(code),
            "cookie_bytes=", tostring(#tostring(cookie_header or "")),
            "x_vid_bytes=", tostring(#tostring(vid_header or "")),
            "x_skey_bytes=", tostring(#tostring(skey_header or ""))
        )
        error(stage .. " failed: HTTP " .. tostring(code))
    end
    local data = self.client:decode_http_json(text, {
        method = opts.method or "GET",
        url = url,
        code = code,
        headers = headers,
    })
    if type(data) ~= "table" then
        error("WeRead returned an invalid JSON response")
    end
    return data, headers
end

function QRLogin:_begin_protocol()
    -- B5 (upstream 317ade4 borrow): pre-heat the login page with a stable
    -- wr_fp cookie so each device keeps its own web session — a second
    -- device's login no longer invalidates the first one's (-2012 class).
    local login_cookies = {}
    if self.settings and type(self.settings.get_device_fingerprint) == "function" then
        local ok_fp, fp = pcall(self.settings.get_device_fingerprint, self.settings)
        if ok_fp and type(fp) == "string" and fp ~= "" then
            login_cookies.wr_fp = fp
        end
    end
    local _, page_code, page_headers = self.client:request_follow({
        url = SKILLS_PAGE_URL,
        method = "GET",
        skip_cookie = true,
        maxredirects = 5,
        timeout = { 10, 20 },
        headers = {
            ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ["Referer"] = BASE_URL .. "/",
        },
    })
    login_cookies = merge_response_cookies(login_cookies, page_headers)
    if not page_code or page_code < 200 or page_code >= 300 then
        error("Unable to open WeRead login page (HTTP " .. tostring(page_code) .. ")")
    end

    local headers = {
        ["Accept"] = "application/json, text/plain, */*",
        ["Referer"] = SKILLS_PAGE_URL,
    }
    local cookie_header = Cookie.to_header(login_cookies)
    if cookie_header ~= "" then
        headers["Cookie"] = cookie_header
    end

    local data, response_headers = self:_request_json(LOGIN_UID_URL, {
        method = "GET",
        timeout = { 10, 20 },
        headers = headers,
    }, "getLoginUid")
    login_cookies = merge_response_cookies(login_cookies, response_headers)
    if type(data.uid) ~= "string" or data.uid == "" then
        -- B5 (2026-09-16, reMarkable official-client borrow): the official
        -- client treats "HTTP 200 but empty uid" as a captive portal hit
        -- ("doRequestUid got empty UID (captive portal?)"). The JSON body of
        -- a hijacked portal response is missing uid, so an empty uid here is
        -- the same signature. K4 users on phone hotspots / public WiFi hit
        -- this; a specific message beats the generic one.
        self.last_login_error_kind = "captive_portal"
        error("The network appears to require authentication (captive portal). Check the WiFi you are connected to.")
    end
    self.last_login_error_kind = nil

    self.login_cookies = login_cookies
    return data.uid
end

function QRLogin:_poll_protocol(uid, otp)
    if type(uid) ~= "string" or uid == "" then
        error("Missing QR login UID")
    end

    -- Upstream PR #167 (2026-09-19 port): always emit "&otp=" and append the
    -- urlencoded value only when present. The previous shape produced a bare
    -- "&otp" (no "=") on every empty-otp poll — the normal path right after
    -- the QR is displayed — which some server/CDN paths reject, causing
    -- intermittent scan-login failures.
    local url = LOGIN_INFO_URL .. "?uid=" .. WeRead.urlencode(uid) .. "&otp="
    if type(otp) == "string" and otp ~= "" then
        url = url .. WeRead.urlencode(otp)
    end

    local headers = {
        ["Accept"] = "application/json, text/plain, */*",
        ["Referer"] = SKILLS_PAGE_URL,
    }
    local cookie_header = Cookie.to_header(self.login_cookies or {})
    if cookie_header ~= "" then
        headers["Cookie"] = cookie_header
    end

    local data, response_headers, request_error = self:_request_json(url, {
        method = "GET",
        timeout = { POLL_BLOCK_TIMEOUT_SECONDS, POLL_TOTAL_TIMEOUT_SECONDS },
        headers = headers,
    }, "getLoginInfo")
    if not data then
        -- U17-1 (2026-11-10, upstream v1.7.0 PR #181): no HTTP status means
        -- the socket failed. A closed/reset connection used to raise here,
        -- and _poll() then tore down the whole QR session with "QR login
        -- failed" — one weak-network blip forced a fresh login. Keep polling
        -- until LOGIN_SESSION_TIMEOUT_SECONDS expires instead. Both the QR
        -- poll and the OTP verification path share this helper.
        logger.dbg("getLoginInfo transport pending:", tostring(request_error))
        return { transport_pending = true }
    end
    self.login_cookies = merge_response_cookies(self.login_cookies, response_headers)
    return data
end

function QRLogin:_authenticated_get(url, cookies, web_login_vid, access_token, stage)
    for attempt = 1, 3 do
        local ok, data, response_headers = pcall(function()
            return self:_request_json(url, {
                method = "GET",
                timeout = { 10, 20 },
                headers = {
                    ["Accept"] = "application/json, text/plain, */*",
                    ["Referer"] = SKILLS_PAGE_URL,
                    ["Cookie"] = Cookie.to_header(cookies),
                    ["X-Vid"] = web_login_vid,
                    ["X-Skey"] = access_token,
                },
            }, stage)
        end)
        if ok then
            return data, merge_response_cookies(cookies, response_headers)
        end
        local retryable = tostring(data):find("HTTP 401", 1, true) ~= nil
        if not retryable or attempt == 3 then
            error(data)
        end
        logger.warn(stage, "temporarily unauthorized; retrying:", tostring(attempt))
        sleep_seconds(0.5)
    end
end

function QRLogin:_complete_protocol(login_result, generation)
    if type(login_result) ~= "table" or login_result.succeed ~= true then
        error("QR login has not succeeded")
    end

    local web_login_vid = tostring(login_result.webLoginVid or "")
    local access_token = tostring(login_result.accessToken or "")
    local refresh_token = tostring(login_result.refreshToken or "")
    if web_login_vid == "" or access_token == "" then
        error("QR login response is missing account credentials")
    end

    -- A QR login represents a complete account switch. Build a fresh jar from
    -- this login session so credentials from a previously signed-in account
    -- cannot leak into the new session.
    local cookies = deepcopy(self.login_cookies or {})
    cookies.wr_vid = web_login_vid
    cookies.wr_skey = access_token
    cookies.wr_ql = "0"
    if refresh_token ~= "" then
        cookies.wr_rt = WeRead.urlencode(refresh_token)
    end

    local user_url = USER_INFO_URL .. "?userVid=" .. WeRead.urlencode(web_login_vid)
    local user_info
    user_info, cookies = self:_authenticated_get(
        user_url,
        cookies,
        web_login_vid,
        access_token,
        "userInfo"
    )

    local api_result
    local api_key = ""
    for attempt = 1, 3 do
        api_result, cookies = self:_authenticated_get(
            API_KEY_URL,
            cookies,
            web_login_vid,
            access_token,
            "apikeyGet"
        )
        api_key = type(api_result.apikey) == "string" and api_result.apikey or ""
        if api_key ~= "" then
            break
        end
        if attempt < 3 then
            sleep_seconds(0.5)
        end
    end
    if api_key == "" then
        error(_("No official API key was returned. This account has not enabled WeRead Skill.\n\nOpen WeRead app → Me → Settings → WeRead Skill → Get API Key, then scan again."))
    end
    if generation ~= self.generation then
        error("QR login was cancelled")
    end

    -- B4 (2026-09-16, reMarkable official-client borrow): keep a stable,
    -- honest device identity in the account record for diagnostics (the
    -- official client registers deviceId/deviceName at login; K4's Skill-API
    -- flow has no /weblogin call to attach them to, so they live in the
    -- account metadata instead).
    local device_identity = QRLogin.get_device_identity(self.settings)
    local account = {
        name = type(user_info.name) == "string" and user_info.name or "",
        user_vid = web_login_vid,
        login_method = "qr",
        login_time = os.time(),
        device_id = device_identity and device_identity.id or "",
        device_name = device_identity and device_identity.name or "",
    }
    self.settings:update_auth({
        cookies = cookies,
        api_key = api_key,
        wr_ticket = "",
        wr_wrpa = "",
        account = account,
    }, { replace_cookies = true })
    self.login_cookies = nil
    return account
end

-- v9.10 (2026-11-10): the key legend used to be a centered InfoMessage
-- toast — both it and the 72%-viewport QR are screen-centered, so the text
-- sat on top of the code and blocked scanning for its whole lifetime.
-- Anchor a small non-modal bar to the screen bottom instead. K4 key fix
-- (2026-11-12): this bar has no key bindings and never consumes key events,
-- but as the TOPMOST window it still blocks sendEvent's delivery — keys go
-- to the topmost non-toast window only, unconsumed events are dropped
-- (device uimanager.lua v2026.07.1), so a window shown after the QR dialog
-- would silence Back/Menu. Callers must show the QR dialog AFTER this bar.
-- Hidden from _close_qr_dialog — the single funnel every close path
-- (dismiss, cancel, poll failure, completion) already goes through.
function QRLogin:_show_qr_hint(text)
    self:_hide_qr_hint()
    if not Device:hasKeys() then
        return
    end
    local hint = BottomContainer:new{
        dimen = Geom:new{
            w = Device.screen:getWidth(),
            h = Device.screen:getHeight(),
        },
        FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 1,
            padding = 2,
            TextWidget:new{
                text = text,
                face = Font:getFace("smallinfofont"),
            },
        },
    }
    self.qr_hint = hint
    -- show() without a refreshtype drops the refresh (uimanager.lua:1123,
    -- v2026.07.1): the bar is painted into the framebuffer but never reaches
    -- the e-ink panel. Refresh just the legend strip, non-flashing.
    UIManager:show(hint, "ui", hint:contentRange())
end

function QRLogin:_hide_qr_hint()
    if not self.qr_hint then
        return
    end
    pcall(function()
        UIManager:close(self.qr_hint)
    end)
    self.qr_hint = nil
end

function QRLogin:_close_qr_dialog(programmatic)
    local dialog = self.qr_dialog
    if not dialog then
        return
    end
    self.qr_dialog = nil
    self:_hide_qr_hint()
    self.programmatic_close = programmatic == true
    UIManager:close(dialog)
    self.programmatic_close = false
end

function QRLogin:cancel()
    self.generation = self.generation + 1
    self.login_cookies = nil
    self.started_at = nil
    self:_close_qr_dialog(true)
end

function QRLogin:start()
    -- V2 §7.4: show an actionable risk notice once per process before the
    -- first login/network request. It is transient so K4 users keep the
    -- documented Back/Menu exit path and no extra confirmation is required.
    if not self._risk_notice_shown then
        self._risk_notice_shown = true
        self.host:showTransientInfo(_(
            "Third-party WeRead plugins may risk account suspension. "
            .. "Use the official app or Kindle browser web reader if you need a supported path."), 6)
    end
    if not self.host:isNetworkOnline() then
        self.host:showOffline(_("QR login"))
        return
    end

    self:cancel()
    local generation = self.generation
    self.started_at = os.time()
    self.host:showBusy(_("Getting login QR code..."))
    self.host:runOnlineTask(_("QR login"), function()
        local ok, uid_or_error = pcall(function()
            return self:_begin_protocol()
        end)
        self.host:closeBusy()
        if generation ~= self.generation then
            return
        end
        if not ok then
            logger.err("get login UID failed:", error_text(uid_or_error))
            self.host:showInfo(T(_("QR login failed:\n%1"), error_text(uid_or_error)))
            return
        end
        self:_show_qr(uid_or_error, generation)
    end)
end

function QRLogin:_show_qr(uid, generation)
    local screen_width = Device.screen:getWidth()
    local screen_height = Device.screen:getHeight()
    local qr_size = math.floor(math.min(screen_width, screen_height) * 0.72)
    local dialog

    -- 2026-11-08: QRMessage is a modal InputContainer whose init() swallows
    -- EVERY key (AnyKeyPressed only closes the widget). On the non-touch K4
    -- the converged weread-only menu — and with it "Exit KOReader" — is
    -- unreachable while the QR is shown; first-run / cookie-renewal also have
    -- no open document, so the ReaderUI menu wraps do not exist there either.
    -- Without scanning, the user was stuck until the 300s timeout. Replace the
    -- catch-all with two explicit physical-key exits and advertise them.
    local function dismiss(show_message)
        if self.qr_dialog ~= dialog then
            return
        end
        if self.programmatic_close or generation ~= self.generation then
            return
        end
        -- cancel() bumps the generation: every queued 0.5s poll becomes a no-op.
        self:cancel()
        if show_message ~= false then
            self.host:showTransientInfo(_("QR login cancelled."), 2)
        end
    end

    dialog = QRMessage:new{
        text = BASE_URL .. "/web/confirm?uid=" .. WeRead.urlencode(uid),
        -- Keep the frame smaller than the viewport so it stays a popup.
        width = qr_size,
        height = qr_size,
        dismiss_callback = dismiss,
        scale_factor = 0.9,
    }

    if Device:hasKeys() then
        -- Same two-level shape KOReader core uses (readermenu.lua:79):
        -- { { "<key>" } }; Device.input.group.Back is the { "Back" } array.
        dialog.key_events = {
            Close = { Device.input.group.Back },
            ExitApp = { { "Menu" } },
        }
        dialog.onClose = function(_widget)
            dismiss()
            return true
        end
        dialog.onExitApp = function(_widget)
            -- Cancel first (drop cookies, stop polling), then use the same
            -- native Exit event the converged menu broadcasts. Require on
            -- demand so specs that stub fewer KOReader modules still load.
            dismiss(false)
            local Event = require("ui/event")
            UIManager:broadcastEvent(Event:new("Exit"))
            return true
        end
    end

    self.qr_dialog = dialog
    -- U17-2 (2026-11-10, upstream v1.7.0 PR #201): render AFTER the
    -- surrounding UI has settled. Showing the modal immediately can leave
    -- part of the QR code clipped on Kindle's first E-Ink refresh. The
    -- generation/dialog guard makes the deferred render a no-op after any
    -- cancel/complete path (v9.9's cancel() bumps the generation).
    UIManager:scheduleIn(0.2, function()
        if generation ~= self.generation or self.qr_dialog ~= dialog then
            return
        end
        -- K4 key fix (2026-11-12): the legend must be shown BEFORE the
        -- dialog. UIManager:sendEvent (device v2026.07.1) gives key events
        -- to the topmost non-toast window and drops them there when
        -- unconsumed — only is_always_active widgets below ever see them.
        -- v9.10 showed this bar after the dialog, making it topmost and
        -- silently blocking the 366b1f9 Back/Menu exits. The QR dialog
        -- must always be the last window shown here.
        self:_show_qr_hint(_("Please scan within 5 minutes. The dialog will close automatically on timeout."))
        UIManager:show(dialog)
        self.host:refreshUI()
    end)

    UIManager:scheduleIn(0.5, function()
        if generation == self.generation and self.qr_dialog == dialog then
            self:_poll(uid, generation)
        end
    end)
end

function QRLogin:_schedule_poll(uid, generation, delay)
    -- A timer tick is NOT an HTTP request. The in-flight/cooldown checks in
    -- _poll decide whether a request actually happens; pacing waits reschedule
    -- the tick instead of forcing a request every 0.5s.
    UIManager:scheduleIn(delay or 0.5, function()
        if generation == self.generation and self.qr_dialog then
            self:_poll(uid, generation)
        end
    end)
end

function QRLogin:_poll(uid, generation, otp)
    if os.time() - (self.started_at or os.time()) > LOGIN_SESSION_TIMEOUT_SECONDS then
        -- 2026-11-15 (user decision): expire silently. The hint bar already
        -- states the 5-minute limit up front, so no popup here; key handling
        -- on K4 can lag several seconds behind polling, making "press Back
        -- to cancel" unreliable — auto-close is the primary exit path.
        self:_close_qr_dialog(true)
        self:cancel()
        return
    end

    if self._poll_in_flight then
        return
    end
    self._poll_in_flight = true
    local ok, result = pcall(function()
        return self:_poll_protocol(uid, otp or "")
    end)
    self._poll_in_flight = false
    if generation ~= self.generation then
        return
    end
    if not ok then
        -- BUG-15: transport-level pacing waits are not failures. Respect the
        -- shared cooldown by scheduling the next TICK after the requested
        -- delay; no HTTP request is made during that window.
        local wait = pacing_wait_seconds(result)
        if wait then
            logger.dbg("QR poll deferred by pacing:", tostring(wait))
            self:_schedule_poll(uid, generation, math.max(0.5, wait))
            return
        end
        -- BUG-15 (2026-12-13): the real Client raises transport errors (it
        -- does not return data=nil). The existing return-shape guard handled
        -- "closed"/reset, but a thrown "connection reset" still reached the
        -- fatal branch. Reuse the project's shared transient classifier;
        -- the hard 5-minute session timeout above still bounds retries.
        local transient = is_timeout_error(result)
            or (PluginUtil and type(PluginUtil.is_transient_transport_error)
                == "function" and PluginUtil.is_transient_transport_error(result))
        if transient then
            logger.dbg("QR poll transport pending:", error_text(result))
            self:_schedule_poll(uid, generation)
            return
        end
        self:_close_qr_dialog(true)
        self:cancel()
        logger.err("login polling failed:", error_text(result))
        self.host:showInfo(T(_("QR login failed:\n%1"), error_text(result)))
        return
    end
    if result.transport_pending then
        self:_schedule_poll(uid, generation)
        return
    end
    if result.succeed == true then
        self:_close_qr_dialog(true)
        self:_complete(result, generation)
        return
    end

    local logic_code = tostring(result.logicCode or "")
    if logic_code == "NEED_OTP" then
        self:_close_qr_dialog(true)
        self:_show_otp(uid, generation)
    elseif logic_code == "LOGIN_TIMEOUT" then
        self:_close_qr_dialog(true)
        self:cancel()
        self.host:showInfo(_("The QR code has expired. Please try again."))
    elseif logic_code == "OTP_EXPIRED" then
        self:_close_qr_dialog(true)
        self:cancel()
        self.host:showInfo(_("The verification code has expired. Please try again."))
    elseif logic_code == "OTP_NOT_MATCH" then
        self:_close_qr_dialog(true)
        self:_show_otp(uid, generation, _("Incorrect verification code."))
    else
        self:_close_qr_dialog(true)
        self:cancel()
        local message = logic_code ~= "" and logic_code or _("Unknown login response")
        self.host:showInfo(T(_("QR login failed:\n%1"), message))
    end
end

function QRLogin:_show_otp(uid, generation, error_message)
    local description = _("Enter the four-digit verification code shown on your phone.")
    if error_message and error_message ~= "" then
        description = error_message .. "\n\n" .. description
    end

    local dialog
    dialog = InputDialog:new{
        title = _("Verification code required"),
        input = "",
        input_type = "text",
        description = description,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        self:cancel()
                    end,
                },
                {
                    text = _("Verify"),
                    is_enter_default = true,
                    callback = function()
                        local otp = tostring(dialog:getInputText() or "")
                            :gsub("^%s+", ""):gsub("%s+$", "")
                        if not otp:match("^%d%d%d%d$") then
                            self.host:showInfo(_("The verification code must contain four digits."))
                            return
                        end
                        UIManager:close(dialog)
                        self.host:showBusy(_("Verifying login..."))
                        self.host:runOnlineTask(_("QR login"), function()
                            if self._poll_in_flight then
                                self.host:closeBusy()
                                return
                            end
                            self._poll_in_flight = true
                            local ok, result = pcall(function()
                                return self:_poll_protocol(uid, otp)
                            end)
                            self._poll_in_flight = false
                            self.host:closeBusy()
                            if generation ~= self.generation then
                                return
                            end
                            if not ok then
                                local wait = pacing_wait_seconds(result)
                                if wait then
                                    self:_show_otp(uid, generation,
                                        _("Verification deferred. Please retry shortly."))
                                elseif is_timeout_error(result) then
                                    self:_show_otp(uid, generation, _("Verification timed out. Please try again."))
                                else
                                    logger.err("OTP verification failed:", error_text(result))
                                    self:cancel()
                                    self.host:showInfo(T(_("QR login failed:\n%1"), error_text(result)))
                                end
                            elseif result.transport_pending then
                                self:_show_otp(uid, generation, _("Verification timed out. Please try again."))
                            elseif result.succeed == true then
                                self:_complete(result, generation)
                            else
                                local code = tostring(result.logicCode or "")
                                if code == "OTP_NOT_MATCH" or code == "NEED_OTP" then
                                    self:_show_otp(uid, generation, _("Incorrect verification code."))
                                elseif code == "OTP_EXPIRED" then
                                    self:cancel()
                                    self.host:showInfo(_("The verification code has expired. Please try again."))
                                else
                                    self:cancel()
                                    local message = code ~= "" and code or _("Unknown login response")
                                    self.host:showInfo(T(_("QR login failed:\n%1"), message))
                                end
                            end
                        end)
                    end,
                },
            },
        },
    }
    self.host:showInputDialog(dialog)
end

function QRLogin:_complete(login_result, generation)
    self.host:showBusy(_("Completing WeRead login..."))
    self.host:runOnlineTask(_("QR login"), function()
        local ok, account_or_error = pcall(function()
            return self:_complete_protocol(login_result, generation)
        end)
        self.host:closeBusy()
        if generation ~= self.generation then
            return
        end
        if not ok then
            logger.err("complete login failed:", error_text(account_or_error))
            self:cancel()
            self.host:showInfo(T(_("QR login failed:\n%1"), error_text(account_or_error)))
            return
        end

        local account_name = account_or_error.name
        if type(account_name) ~= "string" or account_name == "" then
            account_name = _("Unknown account")
        end
        logger.info("login completed")
        -- P1-C/P2-F (2026-09-18): a fresh login re-arms the reading-time
        -- report — clears the failure-streak pause and the latched
        -- expired-session state, so the next tick reports normally.
        if self.host.read_report
                and type(self.host.read_report.reset_failure_streak) == "function" then
            pcall(self.host.read_report.reset_failure_streak,
                self.host.read_report, "relogin")
        end
        -- 2026-11-10 (device K5): the account-clear that precedes a
        -- deliberate re-login stops the report entirely; completion must
        -- re-arm it, or reading time keeps accumulating with no tick until
        -- the next document open. maybe_start is a no-op without a live
        -- book target (e.g. shelf-context login).
        if self.host.read_report
                and type(self.host.read_report.maybe_start) == "function" then
            pcall(self.host.read_report.maybe_start,
                self.host.read_report, "relogin")
        end
        -- 2026-11-10 (device K5): unconditional footer-hint teardown. The
        -- restore edge can miss a relogin — the streak reset clears the
        -- latched state BEFORE any later accepted report could flip the
        -- was_session_expired guard, leaving the persisted hint stuck on
        -- the footer. hide() is nil-safe (no snapshot / no footer ->
        -- no-op); require on demand so leaner spec stubs still load.
        local ok_hint, LoginHint = pcall(require, "weread/ui/login_hint")
        if ok_hint and type(LoginHint.hide) == "function" then
            pcall(LoginHint.hide, self.host.ui)
        end
        self.host:refreshLoginMenu()
        self.host:showInfo(T(
            _("WeRead login successful.\n\nAccount: %1\nCookie: %2\nOfficial API key: %3"),
            account_name,
            _("configured"),
            _("configured")
        ))
    end)
end

return QRLogin
