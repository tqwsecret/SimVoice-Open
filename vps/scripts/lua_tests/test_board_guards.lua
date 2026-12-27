-- 对时跳变不误重启；按键不进日志；挂断事件丢失时去电记录要收尾；USB 错位字节不卡住。
-- 用法：在仓库根目录 lua vps/scripts/lua_tests/test_board_guards.lua
package.path = 'air/8000-china/?.lua;' .. package.path
local ticks, wall, logs, timers, reboots, calls = 0, 1000, {}, {}, 0, {}
local function record(...)
    local parts = {}
    for i = 1, select('#', ...) do parts[i] = tostring((select(i, ...))) end
    logs[#logs + 1] = table.concat(parts, ' ')
end
log = {info=record, warn=record, error=record}
local real_time = os.time
os.time = function() return wall end
mcu = {ticks=function() return ticks end}
fskv = {get=function() end, set=function() return true end}
socket = {LWIP_GP=1, dft=function() return 1 end, localIP=function() return '10.0.0.2' end}
voip = {AUDIO_MODE_BRIDGE=1, setAudioMode=function() return true end}
cc = {AUDIO_MODE_BRIDGE_PCM=2, init=function() return true end, accept=function() end, hangUp=function() end,
      dial=function() return true end}
local events, callback, starts = {}, nil, 0
sys = {
    taskInit=function(fn, ...)
        local co = coroutine.create(fn)   -- wait 会让出，测试里不再恢复
        assert(coroutine.resume(co, ...))
    end,
    wait=function(ms) if ms == 3000 then return end coroutine.yield() end,
    timerStart=function(fn, ms) timers[#timers + 1] = {fn=fn, ms=ms}; return #timers end,
    timerStop=function() end, publish=function() end,
    subscribe=function(name, fn) events[name] = fn end,
}
package.loaded.config = {SIP_ENABLE=true, SIP_PASSWORD='dummy-password-for-test', SIP_USERNAME='1001', SIP_SERVER='us.example.com'}
package.loaded.sms_transport = {busy=function() return false end}
package.loaded.app_sms = {reboot_when_idle=function() reboots = reboots + 1 end,
    call=function(id, number, state) calls[#calls + 1] = state end}
package.loaded.exsip = {on=function(fn) callback = fn end, init=function() return true end,
    start=function() starts = starts + 1; return true end, stop=function() return true end,
    accept=function() end, hangUp=function() end, fail=function() end}
local bridge = require 'voice_bridge'
assert(bridge.init())
local function tick(seconds)
    ticks, wall = ticks + seconds * 1000, wall + seconds
    local timer
    for i = #timers, 1, -1 do if timers[i].ms == 10000 then timer = table.remove(timers, i); break end end
    assert(timer, 'watchdog must stay scheduled')
    timer.fn()
end
for _ = 1, 4 do tick(10) end
assert(starts == 2, 'soft restart after 20 s without registration')
wall = wall + 800000000                       -- 对时：从出厂时间跳到现在
tick(10)
assert(reboots == 0, 'a clock jump must not count as 3 minutes offline')
for _ = 1, 18 do if reboots == 0 then tick(10) end end
assert(reboots == 1, 'a real 3 minute outage still reboots')
print('PASS: watchdog ignores clock jumps')

-- 去电：挂断事件一直不来，15 秒后收尾并上报结束。
package.loaded.voice_bridge, timers = nil, {}
bridge = require 'voice_bridge'
assert(bridge.init())
callback('register', 'ok', {})
callback('call', 'incoming', {uri='sip:simvoice-+8613800138000@x'})
assert(bridge.busy() and calls[1] == 'ringing')
callback('dtmf', 'rx', {digit='7'})
for _, line in ipairs(logs) do assert(not line:match('DTMF.*7'), 'digit leaked: ' .. line) end
callback('call', 'ended', {})
tick(10); tick(10); tick(10)
assert(not bridge.busy() and calls[#calls] == 'ended', 'lost hangup event must still close the record')
print('PASS: digits stay out of the log, lost hangup closes the record')

-- USB：长度不可能的帧头跳过，后面的正常帧照收。
uart = {VUART_0=1, NONE=0, setup=function() return true end, write=function() end}
local feed, chunks = nil, {}
uart.on = function(_, _, fn) feed = fn end
uart.read = function() return table.remove(chunks, 1) end
local transport = require 'usb_transport'
local got = {}
transport.on_frame(function(kind, payload) got[#got + 1] = payload end)
assert(transport.start())
chunks = {'\xA5\x5A\xFF\xFFjunk', '\xA5\x5C\x00\x02ok'}
feed(1)
assert(#got == 1 and got[1] == 'ok', 'bogus length must not swallow the next frame')
print('PASS: usb framing resync')
os.time = real_time
