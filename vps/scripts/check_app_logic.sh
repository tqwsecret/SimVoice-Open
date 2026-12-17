#!/usr/bin/env bash
# App 里两段纯逻辑的测试：服务器时间解析、号码统一写法（联系人匹配）。
# 直接从 SimVoiceApp.swift 里取出这两段编译运行，测的就是 App 用的那份代码。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
python3 - "$ROOT/app/ios/SimVoice/SimVoiceApp.swift" "$work/main.swift" <<'PY'
import sys
source = open(sys.argv[1], encoding='utf-8').read()
def block(head):
    start = source.index(head)
    return source[start:source.index('\n}\n', start) + 3]
tests = r'''
var failed = 0
func check(_ ok: Bool, _ name: String) { if !ok { failed += 1; print("FAIL", name) } }
let plain = ISO8601DateFormatter()
for text in ["2026-12-16T01:02:03+00:00", "2024-02-29T23:59:59+00:00", "1970-01-01T00:00:00+00:00"] {
    check(ServerTime.parse(text) == plain.date(from: text), text)
}
check(ServerTime.parse("2026-12-16T01:02:03Z") == plain.date(from: "2026-12-16T01:02:03Z"), "Z")
let micro = ServerTime.parse("2026-12-16T01:02:03.250000+00:00")!
check(abs(micro.timeIntervalSince(plain.date(from: "2026-12-16T01:02:03Z")!) - 0.25) < 0.00001, "小数秒")
for bad in ["", "2026-12-16", "abcd-12-16T01:02:03", "2026/12/16T01:02:03Z"] { check(ServerTime.parse(bad) == nil, "坏时间 " + bad) }

/// 通讯录里存 saved，来电 / 短信显示 incoming，能不能对上
func same(_ saved: String, _ incoming: String) -> Bool {
    let index = Set(PhoneKey.keys(saved, loose: true))
    return PhoneKey.keys(incoming).contains { index.contains($0) }
}
check(same("13800138000", "+8613800138000"), "大陆手机不带国家码")
check(same("+8613800138000", "13800138000"), "大陆手机反过来")
check(same("+86 138-0013-8000", "8613800138000"), "带空格横线")
check(same("008613800138000", "+8613800138000"), "00 开头")
check(same("4165550100", "+14165550100"), "北美 10 位")
check(same("+14165550100", "4165550100"), "北美反过来")
check(same("02112345678", "+862112345678"), "座机区号")
check(same("10086", "10086"), "短号")
check(same("14165550100", "+14165550100"), "北美带 1 存的")
check(!same("+14165550100", "14165550100"), "不带加号的 11 位有歧义，不猜")
check(!same("10086", "+8610086"), "短号不当成国际号")
check(!same("13800138000", "+8613800138001"), "差一位不是同一个人")
check(!same("+14165550100", "+864165550100"), "不同国家不混")
check(!same("Bank", "Bankk"), "字母发件人")
check(same("Bank", "Bank"), "字母发件人相同")
print(failed == 0 ? "OK" : "\(failed) 项不通过")
exit(failed == 0 ? 0 : 1)
'''
open(sys.argv[2], 'w', encoding='utf-8').write('import Foundation\n' + block('enum ServerTime {') + block('enum PhoneKey {') + tests)
PY
xcrun swiftc -o "$work/run" "$work/main.swift" && "$work/run"
