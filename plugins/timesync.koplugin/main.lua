local Device = require("device")
local ffi = require("ffi")
local C = ffi.C
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
require("ffi/posix_h")

-- Two implementations, chosen once:
--
--   * Windows has no `ntpd`/`ntpdate` and no POSIX privileged clock, so it gets
--     its own pair of modules (an SNTP query, then `SetSystemTime`) in
--     `frontend/device/windows/`. Nothing below the `else` branch is used there.
--   * Every other platform keeps the `ntpd`/`ntpdate` route unchanged.
--
-- This is a plain branch rather than a rewrite of the Unix path so that the
-- platforms upstream supports keep exactly the code they had.
local is_windows = jit.os == "Windows"

local Snntp, SystemClock
if is_windows then
    Snntp = require("device/windows/sntp")
    SystemClock = require("device/windows/system_clock")
end

if not is_windows then
    -- We need to be root to be able to set the time (CAP_SYS_TIME)
    if C.getuid() ~= 0 then
        return { disabled = true, }
    end
end

local ntp_cmd
if not is_windows then
    -- Check if we have access to ntpd or ntpdate
    local ntpd = util.which("ntpd")
    if ntpd then
        -- Make sure it's actually busybox's implementation, as the syntax may otherwise differ...
        -- (Of particular note, Kobo ships busybox ntpd, but not ntpdate; and Kindle ships ntpdate and !busybox ntpd).
        local sym = lfs.symlinkattributes(ntpd)
        if sym and sym.mode == "link" and string.sub(sym.target, -7) == "busybox" then
            ntp_cmd = "ntpd -q -n -p pool.ntp.org"
        end
    end
    if not ntp_cmd and util.which("ntpdate") then
        ntp_cmd = "ntpdate pool.ntp.org"
    end
    if not ntp_cmd then
        return { disabled = true, }
    end
end

local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local T = require("ffi/util").template
local _ = require("gettext")
local NetworkMgr = require("ui/network/manager")

local TimeSync = WidgetContainer:extend{
    name = "timesync",
}

local function currentTime()
    local std_out = io.popen("date")
    if std_out then
        local result = std_out:read("*line")
        std_out:close()
        if result ~= nil then
            return T(_("New time is %1."), result)
        end
    end
    return _("Time synchronized.")
end

-- busybox ntpd and ntpdate both time out via alarm()/SIGALRM, so neither can give up if SIGALRM
-- is blocked in the mask we inherited -- and a mask survives execve(). sleep and SIGTERM still
-- work, hence an external watchdog, as in the ping CLI fall-back in Device:ping4.
local NTP_TIMEOUT = 30 -- seconds

local function runNTPClient()
    -- One-second steps so the watchdog exits with the client; `exit` carries the client's status.
    return os.execute(string.format([[
        %s &
        pid=$!
        (i=%d
            while [ $i -gt 0 ] && kill -0 $pid 2>/dev/null; do
                sleep 1
                i=$((i-1))
            done
            [ $i -eq 0 ] && kill $pid 2>/dev/null) &
        watchdog=$!
        wait $pid 2>/dev/null
        rc=$?
        kill $watchdog 2>/dev/null
        exit $rc
    ]], ntp_cmd, NTP_TIMEOUT))
end

local function syncNTP()
    local info = InfoMessage:new{
        text = _("Synchronizing time. This may take several seconds.")
    }
    UIManager:show(info)
    UIManager:forceRePaint()
    local txt
    if is_windows then
        -- No `ntpd`/`ntpdate` and no POSIX privileged clock: ask a server
        -- directly, then set the clock through `SetSystemTime`. Setting the
        -- clock needs an elevated process, and the reason reported back when it
        -- is not covers that case in words a user can act on.
        local unix_time, query_err = Snntp.query("pool.ntp.org")
        if not unix_time then
            txt = T(_("Failed to retrieve time from server: %1."), query_err)
        else
            local applied, apply_err = SystemClock.set_system_time(unix_time)
            if not applied then
                txt = T(_("Retrieved the time, but could not set the clock: %1."), apply_err)
            else
                local now = SystemClock.get_system_time()
                txt = now
                    and T(_("New time is %1."), os.date("%Y-%m-%d %H:%M:%S", now))
                    or _("Time synchronized.")
            end
        end
    elseif runNTPClient() ~= 0 then
        txt = _("Failed to retrieve time from server. Please check your network configuration.")
    else
        txt = currentTime()
        os.execute("hwclock -u -w")

        -- On Kindle, do it the native way, too, to make sure the native UI gets the memo...
        if Device:isKindle() and lfs.attributes("/usr/sbin/setdate", "mode") == "file" then
            os.execute(string.format("/usr/sbin/setdate '%d'", os.time()))
        end
    end
    UIManager:close(info)
    UIManager:show(InfoMessage:new{
        text = txt,
        timeout = 3,
    })
end

local menuItem = {
    text = _("Synchronize time"),
    keep_menu_open = true,
    callback = function()
        NetworkMgr:runWhenOnline(function() syncNTP() end)
    end
}

function TimeSync:init()
    self.ui.menu:registerToMainMenu(self)
end

function TimeSync:addToMainMenu(menu_items)
    menu_items.synchronize_time = menuItem
end

return TimeSync
