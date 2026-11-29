#!/usr/bin/env python3
"""
把一个 Swift 文件登记进 Xcode 工程（不需要 Xcode）。

做四件事，每件都是确定性插入：
  1) PBXBuildFile    —— 编译项
  2) PBXFileReference—— 文件引用
  3) 目标 group 的 children
  4) 指定 target 的 PBXSourcesBuildPhase.files

幂等：文件已登记则直接退出。
改完打印 diff 摘要，编译正确性交给 CI 验证。

用法:
  python3 tools/pbxproj_add_file.py \
      --project boringNotch.xcodeproj/project.pbxproj \
      --file AIPanelView.swift \
      --group 1471639B2C5D362F0068B555 \
      --target boringNotch
"""

import argparse
import re
import sys
import uuid


def new_id():
    return uuid.uuid4().hex[:24].upper()


def find_braced_block(text, start_idx):
    """从 start_idx 处的 '{' 开始，返回匹配的 '}' 之后的位置。"""
    depth = 0
    i = start_idx
    while i < len(text):
        ch = text[i]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise ValueError('括号不匹配')


def target_sources_phase(text, target_name):
    """找到 target 对应 Sources 阶段的块 UUID。"""
    pat = re.compile(
        r'([0-9A-F]{24}) /\* ' + re.escape(target_name) + r' \*/ = \{\s*isa = PBXNativeTarget;',
        re.S,
    )
    m = pat.search(text)
    if not m:
        raise SystemExit(f'找不到 target: {target_name}')
    start = text.index('{', m.start())
    end = find_braced_block(text, start)
    block = text[start:end]

    phase_ids = re.findall(r'([0-9A-F]{24}) /\* [^*]*\*/', block)
    for pid in phase_ids:
        pm = re.search(re.escape(pid) + r' /\* ([^*]+) \*/ = \{\s*isa = PBXSourcesBuildPhase;', text)
        if pm:
            return pid, pm.group(1)
    raise SystemExit(f'target {target_name} 没有 PBXSourcesBuildPhase')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--project', required=True)
    ap.add_argument('--file', required=True, help='文件名，如 AIPanelView.swift')
    ap.add_argument('--group', required=True, help='目标 PBXGroup 的 24 位 ID')
    ap.add_argument('--target', required=True, help='PBXNativeTarget 名称')
    ap.add_argument('--dry-run', action='store_true')
    args = ap.parse_args()

    path = args.project
    text = open(path, encoding='utf-8').read()
    name = args.file

    if f'/* {name} */' in text:
        print(f'已登记，跳过：{name}')
        return 0

    file_ref = new_id()
    build_file = new_id()

    # 1) PBXBuildFile
    anchor = '/* Begin PBXBuildFile section */\n'
    if anchor not in text:
        raise SystemExit('找不到 PBXBuildFile section')
    entry = f'\t\t{build_file} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {file_ref} /* {name} */; }};\n'
    text = text.replace(anchor, anchor + entry, 1)

    # 2) PBXFileReference
    anchor = '/* Begin PBXFileReference section */\n'
    if anchor not in text:
        raise SystemExit('找不到 PBXFileReference section')
    entry = (f'\t\t{file_ref} /* {name} */ = {{isa = PBXFileReference; '
             f'lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = "<group>"; }};\n')
    text = text.replace(anchor, anchor + entry, 1)

    # 3) group children
    gm = re.search(r'\t\t' + args.group + r' /\* [^*]*\*/ = \{\s*isa = PBXGroup;\s*children = \(', text)
    if not gm:
        raise SystemExit(f'找不到 group: {args.group}')
    open_paren = text.index('(', gm.end() - 1)
    close_paren = text.index(');', open_paren)
    insert_at = text.rindex('\n', 0, close_paren) + 1
    text = text[:insert_at] + f'\t\t\t\t{file_ref} /* {name} */,\n' + text[insert_at:]

    # 4) sources phase
    phase_id, phase_name = target_sources_phase(text, args.target)
    pm = re.search(re.escape(phase_id) + r' /\* ' + re.escape(phase_name) +
                   r' \*/ = \{\s*isa = PBXSourcesBuildPhase;\s*buildActionMask = \d+;\s*files = \(', text)
    if not pm:
        pm = re.search(re.escape(phase_id) + r' /\* [^*]+ \*/ = \{\s*isa = PBXSourcesBuildPhase;\s*buildActionMask = \d+;\s*files = \(', text)
    if not pm:
        raise SystemExit('找不到 Sources 阶段的 files 列表')
    open_paren = text.index('(', pm.end() - 1)
    close_paren = text.index(');', open_paren)
    insert_at = text.rindex('\n', 0, close_paren) + 1
    text = text[:insert_at] + f'\t\t\t\t{build_file} /* {name} in Sources */,\n' + text[insert_at:]

    if args.dry_run:
        print(f'[dry-run] 将登记 {name} 到 group {args.group} / target {args.target}')
        print(f'  fileRef={file_ref} buildFile={build_file} phase={phase_id}')
        return 0

    open(path, 'w', encoding='utf-8').write(text)
    print(f'已登记 {name}')
    print(f'  fileRef={file_ref}  buildFile={build_file}  sourcesPhase={phase_id} ({phase_name})')
    print(f'  出现次数（应为 4）: {text.count(f"/* {name} */")}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
