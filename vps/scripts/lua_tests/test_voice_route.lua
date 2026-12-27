-- Verify route switches preserve the initialized cellular audio backend.
package.path = 'air/8000-china/?.lua;' .. package.path
local config={SIP_ENABLE=true,SIP_PASSWORD='dummy-password-for-test',SIP_USERNAME='1001',SIP_SERVER='us.example.com'}
package.loaded.config=config
package.loaded.sms_transport={busy=function() return false end}
local cc_inits, sip_starts, sip_stops, sip_config, callback = 0,0,0
local events={}
log={info=function() end,warn=function() end}
sys={taskInit=function() end,timerStart=function() return 1 end,timerStop=function() end,
    subscribe=function(name,fn) events[name]=fn end,publish=function() end}
mcu={ticks=function() return 12345 end}
socket={LWIP_GP=1,dft=function() return 1 end,localIP=function() return '10.0.0.2' end}
voip={AUDIO_MODE_BRIDGE=1,setAudioMode=function() return true end}
cc={AUDIO_MODE_BRIDGE_PCM=2,init=function() cc_inits=cc_inits+1; return true end,
    accept=function() end,hangUp=function() end}
local stop_ok=true
package.loaded.exsip={on=function(fn) callback=fn end,
    init=function(c) sip_config=c; return true end,
    start=function() sip_starts=sip_starts+1; return true end,
    stop=function() sip_stops=sip_stops+1; return stop_ok end}
local bridge=require 'voice_bridge'
assert(bridge.init()); assert(cc_inits==1)
callback('register','ok',{}); assert(bridge.sip_up())
assert(bridge.switch_server('hk.example.com'))
assert(config.SIP_SERVER=='hk.example.com' and sip_config.sip_server_addr=='hk.example.com')
assert(not bridge.sip_up() and cc_inits==1 and sip_stops==1 and sip_starts==2)
assert(sip_config.rotate_local_port and sip_config.local_port>=20000)
assert(bridge.switch_server('us.example.com')); assert(cc_inits==1 and sip_starts==3)
stop_ok=false
assert(not bridge.switch_server('hk.example.com'))
assert(config.SIP_SERVER=='us.example.com' and sip_starts==3, 'failed stop must not start a second SIP client')
events.CC_IND('INCOMINGCALL')
assert(not bridge.switch_server('hk.example.com'), 'never switch while cellular call rings')
print('PASS: hot route switch, reverse switch, single CC initialization, failed-stop guard, busy-call guard')
-- 国内卡拨号：固话补回区号的 0；手机、短服务号、400、950 / 956～959 开头的长服务号不补。
mobile={imsi=function() return '460001234567890' end,simid=function() return 0 end}
for input, want in pairs({['+862155550100']='02155550100', ['+8695533']='95533', ['+8695040123456']='95040123456',
        ['+8695512345678']='095512345678', ['+864001234567']='4001234567', ['+8613800138000']='13800138000'}) do
    assert(bridge.formatNumber(input)==want, input..' -> '..tostring(bridge.formatNumber(input)))
end
print('PASS: China dialing prefixes')
-- 拨出时运营商在接通前放声音：只传声音，不接听；接通后才接听。来电不走这条。
do
    local calls, now = {}, 1000
    local function n(name) return calls[name] or 0 end
    local function hit(name) return function() calls[name]=(calls[name] or 0)+1; return true end end
    local real_time=os.time
    os.time=function(t) if t then return real_time(t) end return now end
    package.loaded.voice_bridge=nil
    package.loaded.app_sms={call=function(_,_,state) calls[state]=(calls[state] or 0)+1 end}
    local lib=package.loaded.exsip
    lib.progress, lib.accept, lib.hangUp, lib.fail, lib.dial = hit'progress', hit'accept', hit'sip_hangup', hit'fail', hit'sip_dial'
    cc.dial, cc.hangUp, cc.accept = hit'cc_dial', hit'cc_hangup', hit'cc_accept'
    local b=require 'voice_bridge'
    assert(b.init()); callback('register','ok',{})
    assert(sip_config.early_media==true)
    local function dial() calls={}; callback('call','incoming',{uri='sip:simvoice-+8613800138000@1.2.3.4'}); assert(n'cc_dial'==1) end
    local function stats(tx) callback('voip','stats',{tx_packets=tx,rx_packets=tx,rx_lost=0}); now=now+5 end
    -- 对方关机：放完提示音，运营商挂断。
    dial(); events.CC_IND('AUDIO_START')
    assert(n'progress'==1 and n'accept'==0 and n'answered'==0, 'carrier prompt must reach the App without answering')
    callback('media','ready',{}); stats(10); stats(10); stats(10)
    assert(n'cc_hangup'==0, 'stall watchdog must not cut a call before it is answered')
    events.CC_IND('DISCONNECTED'); assert(n'sip_hangup'==1 and n'ended'==1); callback('call','ended',{}); assert(not b.busy())
    -- 有彩铃再接起；接通后声音真的停住仍要挂断。
    dial(); events.CC_IND('AUDIO_START'); stats(10); stats(10); events.CC_IND('CONNECTED')
    assert(n'accept'==1 and n'answered'==1)
    callback('call','connected',{}); stats(300); stats(550); assert(n'cc_hangup'==0)
    stats(550); assert(n'cc_hangup'==1, 'stall watchdog must still work after answer')
    events.CC_IND('DISCONNECTED'); callback('call','ended',{}); assert(not b.busy())
    -- 接通前没有声音：和以前一样，不发 183。
    dial(); events.CC_IND('CONNECTED'); assert(n'progress'==0 and n'accept'==1)
    events.CC_IND('AUDIO_START'); assert(n'progress'==0)
    events.CC_IND('DISCONNECTED'); callback('call','ended',{}); assert(not b.busy())
    -- App 先挂了，迟到的声音不能再发 183。
    dial(); callback('call','ended',{}); events.CC_IND('AUDIO_START'); assert(n'progress'==0 and n'cc_hangup'==1)
    events.CC_IND('DISCONNECTED'); assert(not b.busy())
    -- 来电照旧。
    calls={}; events.CC_IND('INCOMINGCALL'); callback('call','connected',{}); events.CC_IND('AUDIO_START')
    assert(n'sip_dial'==1 and n'cc_accept'==1 and n'progress'==0)
    events.CC_IND('DISCONNECTED'); callback('call','ended',{}); assert(not b.busy())
    -- 真机情形：接通前模块不报 AUDIO_START，只有下行帧数在涨，也要把声音传给 App（只发一次 183）。
    local timers, start, frames = {}, sys.timerStart, 0
    sys.timerStart=function(fn,ms) if ms==500 then timers[#timers+1]=fn end return 1 end
    local function tick(add) frames=frames+add; local fn=table.remove(timers); if fn then fn() end end
    local function finish() events.CC_IND('DISCONNECTED'); callback('call','ended',{}); assert(not b.busy()); timers={} end
    cc.bridgePcmStats=function() return {dl_pushed=frames} end
    frames=900; dial(); tick(0); assert(n'progress'==0, 'frames left from the last call are not audio')
    frames=0; tick(0); tick(0); assert(n'progress'==0, 'no audio: keep the normal ringback')
    tick(25); assert(n'progress'==1 and n'accept'==0 and n'answered'==0); assert(#timers==0)
    events.CC_IND('CONNECTED'); assert(n'accept'==1); events.CC_IND('AUDIO_START'); assert(n'progress'==1); finish()
    -- 没声音就接通、App 先挂、统计接口出错或没有这个接口：都不发 183，通话不受影响。
    dial(); tick(0); events.CC_IND('CONNECTED'); tick(25); assert(n'progress'==0 and n'accept'==1 and #timers==0); finish()
    dial(); tick(0); callback('call','ended',{}); tick(25); assert(n'progress'==0 and #timers==0); finish()
    cc.bridgePcmStats=function() error('boom') end; dial(); tick(25); tick(25); assert(n'progress'==0); finish()
    cc.bridgePcmStats=nil; dial(); tick(25); tick(25); assert(n'progress'==0); finish()
    sys.timerStart=start
    os.time=real_time
end
print('PASS: outbound carrier early audio is relayed without answering')
