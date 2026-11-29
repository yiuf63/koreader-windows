-- Set the system clock on Windows.
--
-- This lives here, behind `jit.os == "Windows"`, so nothing in the shared code
-- path changes: `plugins/timesync.koplugin/main.lua` keeps its `ntpd`/`ntpdate`
-- route on every other platform, and only calls into this file on Windows.
--
-- Two things are needed and neither exists as a POSIX counterpart:
--
--   * a way to ask a time server for the current time, and
--   * a way to apply it to the wall clock.
--
-- The first is a plain SNTP query over UDP, which luasocket already provides.
-- The second is `SetSystemTime`, reached through FFI -- but it requires
-- `SeSystemtimePrivilege`, which is only held when the process is elevated.
-- A non-elevated process gets `ERROR_PRIVILEGE_NOT_HELD` (1314), which is
-- reported rather than hidden: the caller shows it to the user.
--
-- Note that `LookupPrivilegeValueA` and `AdjustTokenPrivileges` are in
-- `advapi32.dll` and are *not* in the process import table, so `ffi.C` cannot
-- resolve them. They are reached through a handle on that library instead.

local ffi = require("ffi")
local logger = require("logger")

local M = {}

ffi.cdef[[
    typedef struct {
        unsigned short wYear;
        unsigned short wMonth;
        unsigned short wDayOfWeek;
        unsigned short wDay;
        unsigned short wHour;
        unsigned short wMinute;
        unsigned short wSecond;
        unsigned short wMilliseconds;
    } SYSTEMTIME;

    typedef struct {
        unsigned long PrivilegeCount;
        // A Windows `LUID` is `DWORD LowPart; LONG HighPart;` -- two 32-bit
        // values, *not* a `long long`. Declaring it as one would impose 8-byte
        // alignment and make the struct 24 bytes instead of 16, so the API would
        // read the LUID from the wrong offset.
        unsigned long LuidLowPart;
        long LuidHighPart;
        unsigned long Attributes;
    } KO_TOKEN_PRIVILEGES;

    void *GetCurrentProcess(void);
    int OpenProcessToken(void *process, unsigned long access, void **token);
    int CloseHandle(void *handle);
    int SetSystemTime(const SYSTEMTIME *utc);
    int GetSystemTime(SYSTEMTIME *utc);
    int GetLocalTime(SYSTEMTIME *local);
    unsigned long GetLastError(void);
    int LookupPrivilegeValueA(const char *system, const char *name, void *luid);
    int AdjustTokenPrivileges(void *token, int disable_all, void *new_state,
                              unsigned long buf_len, void *prev_state,
                              unsigned long *ret_len);
]]

local TOKEN_ADJUST_PRIVILEGES = 0x0020
local TOKEN_QUERY = 0x0008
local SE_PRIVILEGE_ENABLED = 0x0002

local ERROR_NOT_ALL_ASSIGNED = 1300
local ERROR_PRIVILEGE_NOT_HELD = 1314

--- Windows error code for the last failed call.
local function last_error()
    return tonumber(ffi.C.GetLastError())
end

--- Turn an error code into something worth showing a user.
local function describe_error(code)
    if code == ERROR_PRIVILEGE_NOT_HELD or code == ERROR_NOT_ALL_ASSIGNED then
        -- Both mean the same thing to a user: the process may not set the clock.
        return "administrator privileges are required to set the system time"
    end
    return string.format("Windows error %d", code)
end

--- Enable `SeSystemtimePrivilege` on the current process.
--
-- Returns true on success, or false plus a user-facing reason. A process started
-- normally (not elevated) gets `ERROR_NOT_ALL_ASSIGNED`, which is the expected
-- and reportable failure rather than a bug.
local function enable_systemtime_privilege()
    -- `pcall` returns the status *and* the handle, so both have to be read:
    -- assigning only the first binds `advapi32` to the boolean.
    local loaded, advapi32 = pcall(ffi.load, "advapi32")
    if not loaded then
        logger.warn("timesync: cannot load advapi32:", advapi32)
        return false, "cannot load advapi32.dll"
    end

    local token = ffi.new("void*[1]")
    if ffi.C.OpenProcessToken(ffi.C.GetCurrentProcess(),
            TOKEN_ADJUST_PRIVILEGES + TOKEN_QUERY, token) == 0 then
        local code = last_error()
        logger.warn("timesync: OpenProcessToken failed:", code)
        return false, describe_error(code)
    end

    local ok, reason

    -- Matches `KO_TOKEN_PRIVILEGES`'s LUID spelling: two 32-bit halves.
    local luid = ffi.new("KO_TOKEN_PRIVILEGES")
    if advapi32.LookupPrivilegeValueA(nil, "SeSystemtimePrivilege", luid) == 0 then
        local code = last_error()
        logger.warn("timesync: LookupPrivilegeValueA failed:", code)
        ok, reason = false, describe_error(code)
    else
        local privileges = ffi.new("KO_TOKEN_PRIVILEGES")
        privileges.PrivilegeCount = 1
        privileges.LuidLowPart = luid.LuidLowPart
        privileges.LuidHighPart = luid.LuidHighPart
        privileges.Attributes = SE_PRIVILEGE_ENABLED

        -- A successful `AdjustTokenPrivileges` is not enough on its own: when a
        -- privilege cannot be granted it still returns success, and the reason
        -- only shows up in `GetLastError`. Both have to be checked.
        local adjusted = advapi32.AdjustTokenPrivileges(token[0], 0, privileges,
            0, nil, nil)
        local code = last_error()
        if adjusted == 0 then
            logger.warn("timesync: AdjustTokenPrivileges failed:", code)
            ok, reason = false, describe_error(code)
        elseif code ~= 0 then
            logger.warn("timesync: AdjustTokenPrivileges not assigned:", code)
            ok, reason = false, describe_error(code)
        else
            ok = true
        end
    end

    ffi.C.CloseHandle(token[0])
    return ok, reason
end

--- Apply a Unix timestamp to the Windows wall clock.
--
-- `unix_seconds` is UTC seconds since the epoch, which is what an SNTP reply
-- carries once its 1900-based value is rebased. Returns true, or false plus a
-- user-facing reason.
function M.set_system_time(unix_seconds)
    local can, reason = enable_systemtime_privilege()
    if not can then
        return false, reason
    end

    -- `SYSTEMTIME` wants UTC broken into fields. `os.date("!*t")` yields UTC,
    -- and the `!` matters: without it this would convert to local time and the
    -- clock would be set off by the timezone offset.
    local t = os.date("!*t", unix_seconds)
    if not t then
        return false, "cannot convert the received time"
    end

    local st = ffi.new("SYSTEMTIME")
    st.wYear = t.year
    st.wMonth = t.month
    st.wDay = t.day
    st.wHour = t.hour
    st.wMinute = t.min
    st.wSecond = t.sec
    st.wMilliseconds = 0
    -- `wDayOfWeek` is documented as ignored by `SetSystemTime`; left as zero.

    if ffi.C.SetSystemTime(st) == 0 then
        local code = last_error()
        logger.warn("timesync: SetSystemTime failed:", code)
        return false, describe_error(code)
    end

    return true
end

--- Read the current system time as a Unix timestamp.
--
-- Used to report the new time after a successful sync, without shelling out to
-- `date` (which the Unix path uses, but which is not a Windows command).
--
-- `GetLocalTime`, not `GetSystemTime`: `os.time` reads a broken-down table as
-- *local* time, so handing it UTC fields would shift by the timezone offset.
function M.get_system_time()
    local st = ffi.new("SYSTEMTIME")
    if ffi.C.GetLocalTime(st) == 0 then
        return nil
    end
    return os.time{
        year = st.wYear, month = st.wMonth, day = st.wDay,
        hour = st.wHour, min = st.wMinute, sec = st.wSecond,
        isdst = false,
    }
end

return M
