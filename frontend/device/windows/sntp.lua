-- A minimal SNTP client, used by the Windows time-sync path.
--
-- The Unix path in `plugins/timesync.koplugin/main.lua` shells out to busybox
-- `ntpd` or `ntpdate`; neither exists on Windows, so that half is reimplemented
-- here. The query is small enough that a dependency would be worse than the code.
--
-- Only the client half of SNTP is needed: send a 48-byte request, read the
-- transmit timestamp out of the reply. That is RFC 4330 mode 3 / mode 4.
--
-- Kept separate from `system_clock.lua` so that applying the result (a Windows
-- privilege dance) and fetching it (plain UDP) stay testable on their own.

local socket = require("socket")
local logger = require("logger")

local M = {}

-- Seconds between the SNTP epoch (1900-01-01) and the Unix epoch (1970-01-01).
local NTP_UNIX_DELTA = 2208988800

-- RFC 4330 recommends not trusting a server whose root delay/dispersion look
-- pathological; a reply this far from our own clock is almost certainly wrong.
local MAX_PLAUSIBLE_SKEW = 60 * 60 * 24 * 365

--- Read a 32-bit unsigned integer from a big-endian byte string.
local function be32(str, offset)
    local a, b, c, d = str:byte(offset, offset + 3)
    if not a then return nil end
    -- Multiply rather than shift: Lua 5.1 numbers are doubles, and `a * 2^24`
    -- stays exact for values below 2^53.
    return a * 16777216 + b * 65536 + c * 256 + d
end

--- Query `host` for the current time.
--
-- Returns the server's UTC time as a Unix timestamp, or nil plus a reason. The
-- caller shows the reason to the user, so it is written to be readable.
function M.query(host, timeout)
    host = host or "pool.ntp.org"
    timeout = timeout or 5

    -- Resolve first, then send to the address. `udp:sendto` with a hostname
    -- does its own lookup, but on Windows that path reported an empty error and
    -- no packets -- resolving explicitly works, and gives a clearer reason when
    -- the lookup is what failed.
    local ip, resolve_err = socket.dns.toip(host)
    if not ip then
        logger.warn("sntp: cannot resolve", host, resolve_err)
        return nil, "cannot resolve the time server name"
    end

    local udp, err = socket.udp()
    if not udp then
        logger.warn("sntp: cannot create UDP socket:", err)
        return nil, "cannot create a network socket"
    end
    udp:settimeout(timeout)

    -- The first byte carries: leap indicator 0 (2 bits), version 4 (3 bits),
    -- mode 3 = client (3 bits). Everything else stays zero in a request.
    local request = string.char(0x23) .. string.rep("\0", 47)

    local ok, send_err = udp:sendto(request, ip, 123)
    if not ok then
        udp:close()
        logger.warn("sntp: sendto failed:", send_err)
        return nil, "cannot reach the time server"
    end

    local reply, receive_err = udp:receive(48)
    udp:close()
    if not reply then
        logger.warn("sntp: no reply:", receive_err)
        return nil, "no reply from the time server"
    end
    if #reply < 48 then
        logger.warn("sntp: short reply:", #reply)
        return nil, "malformed reply from the time server"
    end

    -- Byte 0: leap indicator in the top two bits. 3 means the server's clock is
    -- unsynchronised, so its time must not be used.
    local first = reply:byte(1)
    local leap = math.floor(first / 64)
    local mode = first % 8
    if leap == 3 then
        logger.warn("sntp: server is unsynchronised")
        return nil, "the time server reports its clock is not synchronised"
    end
    if mode ~= 4 and mode ~= 5 then
        -- A mode-3 request should be answered with mode 4 (server) or 5
        -- (broadcast); anything else means the reply is not for us.
        logger.warn("sntp: unexpected reply mode:", mode)
        return nil, "unexpected reply from the time server"
    end

    -- The transmit timestamp is at bytes 41-48 (1-based here: 41..48).
    local seconds = be32(reply, 41)
    if not seconds then
        return nil, "malformed reply from the time server"
    end
    if seconds == 0 then
        logger.warn("sntp: server sent a zero timestamp")
        return nil, "the time server sent no time"
    end

    local unix_time = seconds - NTP_UNIX_DELTA

    -- Guard against a server handing back something absurd, which would set the
    -- clock to a nonsensical value. The comparison uses the local clock, so it
    -- only catches gross errors -- that is what it is for.
    local skew = math.abs(unix_time - os.time())
    if skew > MAX_PLAUSIBLE_SKEW then
        logger.warn("sntp: implausible time from server, skew:", skew)
        return nil, "the time server sent an implausible time"
    end

    return unix_time
end

return M
