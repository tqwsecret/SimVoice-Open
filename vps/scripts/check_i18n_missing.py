#!/usr/bin/env python3
"""查 App 里写了 L("…") / lang.t("…") 却没进翻译表的中文：英文界面会直接露出中文。
参数：翻译表所在的 swift 文件，其余 swift 文件。带 \\( 插值的也报：插值后的整句永远查不到翻译。"""
import re
import sys

sources = [open(path, encoding='utf-8').read() for path in sys.argv[1:]]
text = sources[0]
begin = text.index('static let dict: [String: String] = [')
table = text[begin:text.index('\n    ]', begin)]
keys = set(re.findall(r'"((?:[^"\\]|\\.)*)"\s*:\s*"', table))
missing = []
for source in sources:
    for match in re.finditer(r'(?:\bL|\.t)\(\s*"((?:[^"\\]|\\.)*)"(?:\s*,\s*"((?:[^"\\]|\\.)*)")?', source):
        key, named = match.groups()
        if re.search(r'[一-鿿]', key) and (named or key) not in keys and key not in keys:
            missing.append(named or key)
    # 提示文字先存中文、显示时才翻译的写法
    for match in re.finditer(r'(?:flash\(|\bnotice = |\bfailure = |\bstatus = |\bcallText = )([^\n]*)', source):
        for key in re.findall(r'"((?:[^"\\]|\\.)*)"', match.group(1)):
            if re.search(r'[一-鿿]', key) and key not in keys:
                missing.append(key)
for item in dict.fromkeys(missing):
    print(item)
