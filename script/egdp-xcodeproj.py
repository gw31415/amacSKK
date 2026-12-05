#!/usr/bin/env python3
"""上流の macSKK.xcodeproj から EGDP 版の macSKK-EGDP.xcodeproj を作る。

フォークは上流の project.pbxproj・xcconfig・entitlements・テストプランを変えない
(リベースで衝突させないため)。代わりにこのスクリプトが写しを作り、そこへ
フォークで足したファイルと entitlements の指定を書き込む。ビルドとテストは
macSKK-EGDP.xcodeproj で行う。

    python3 script/egdp-xcodeproj.py
    xcodebuild -project macSKK-EGDP.xcodeproj -scheme macSKK ...

上流の pbxproj の形が変わって差し込む場所が見つからなければ、止まって知らせる。
"""

import pathlib
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "macSKK.xcodeproj"
DST = ROOT / "macSKK-EGDP.xcodeproj"
NAME = "macSKK-EGDP"

# (ファイル名, アプリ側か) 。テスト側は macSKKTests に入る
FILES = [
    ("EGDPDict.swift", True),
    ("TOMLConfig.swift", True),
    ("EGDPDictTests.swift", False),
    ("TOMLConfigTests.swift", False),
]
# 権限を足した entitlements (neoskkd のソケットと ~/.config/macskk)
ENTITLEMENTS = "macSKK/macSKK-EGDP.entitlements"
# 既にあるファイルの行の後ろに差し込む
APP_ANCHOR = "UserDict.swift"
TEST_ANCHOR = "UserDictTests.swift"


def die(msg):
    sys.exit(f"egdp-xcodeproj: {msg}")


def insert_after(text, pattern, lines, what):
    """pattern にちょうど 1 回合う行の後ろに lines を差し込む。"""
    found = list(re.finditer(pattern, text, re.M))
    if len(found) != 1:
        die(f"{what} の差し込み先が {len(found)} 箇所あります (pattern: {pattern})")
    end = found[0].end()
    return text[:end] + "".join("\n" + line for line in lines) + text[end:]


def patch_pbxproj(text):
    for i, (name, app) in enumerate(FILES):
        file_id = f"E6D0E6D0{2 * i + 1:016X}"
        build_id = f"E6D0E6D0{2 * i + 2:016X}"
        anchor = re.escape(APP_ANCHOR if app else TEST_ANCHOR)
        indent2, indent4 = "\t\t", "\t\t\t\t"
        text = insert_after(
            text, rf"^\t\t\w+ /\* {anchor} in Sources \*/ = \{{isa = PBXBuildFile;.*$",
            [f"{indent2}{build_id} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {file_id} /* {name} */; }};"],
            f"{name} の PBXBuildFile")
        text = insert_after(
            text, rf"^\t\t\w+ /\* {anchor} \*/ = \{{isa = PBXFileReference;.*$",
            [f'{indent2}{file_id} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = "<group>"; }};'],
            f"{name} の PBXFileReference")
        text = insert_after(
            text, rf"^\t\t\t\t\w+ /\* {anchor} \*/,$",
            [f"{indent4}{file_id} /* {name} */,"],
            f"{name} のグループ")
        text = insert_after(
            text, rf"^\t\t\t\t\w+ /\* {anchor} in Sources \*/,$",
            [f"{indent4}{build_id} /* {name} in Sources */,"],
            f"{name} の Sources")
    # macSKK ターゲットの Debug と Release (macSKK.xcconfig を元にする設定) で entitlements を差し替える
    pattern = r"^\t\t\tbaseConfigurationReference = \w+ /\* macSKK\.xcconfig \*/;\n\t\t\tbuildSettings = \{$"
    count = len(re.findall(pattern, text, re.M))
    if count != 2:
        die(f"macSKK.xcconfig を使う設定が {count} 個あります (2 個のはず)")
    text = re.sub(pattern, lambda m: m.group(0) + f"\n\t\t\t\tMACSKK_ENTITLEMENTS = {ENTITLEMENTS};", text, flags=re.M)
    return text


def main():
    if DST.exists():
        shutil.rmtree(DST)
    shutil.copytree(SRC, DST, ignore=shutil.ignore_patterns("xcuserdata"))
    pbxproj = DST / "project.pbxproj"
    pbxproj.write_text(patch_pbxproj(pbxproj.read_text()))

    # スキームとテストプランは写しのプロジェクトを指すようにする
    plans = []
    for scheme in (DST / "xcshareddata" / "xcschemes").glob("*.xcscheme"):
        text = scheme.read_text()
        plans += re.findall(r'"container:([^"/]+)\.xctestplan"', text)
        text = text.replace('"container:macSKK.xcodeproj"', f'"container:{NAME}.xcodeproj"')
        text = re.sub(r'"container:([^"/]+)\.xctestplan"', rf'"container:\1-EGDP.xctestplan"', text)
        scheme.write_text(text)
    generated = [DST.name]
    for plan in sorted(set(plans)):
        src = ROOT / f"{plan}.xctestplan"
        dst = ROOT / f"{plan}-EGDP.xctestplan"
        dst.write_text(src.read_text().replace('"container:macSKK.xcodeproj"', f'"container:{NAME}.xcodeproj"'))
        generated.append(dst.name)

    # 作ったものを Git に載せない (上流の .gitignore は変えない)
    try:
        exclude = pathlib.Path(subprocess.run(
            ["git", "rev-parse", "--git-path", "info/exclude"], cwd=ROOT,
            capture_output=True, text=True, check=True).stdout.strip())
        if not exclude.is_absolute():
            exclude = ROOT / exclude
        lines = exclude.read_text().splitlines() if exclude.exists() else []
        missing = [f"/{g}" for g in generated if f"/{g}" not in lines]
        if missing:
            exclude.parent.mkdir(parents=True, exist_ok=True)
            exclude.write_text("\n".join(lines + missing) + "\n")
    except (OSError, subprocess.CalledProcessError):
        pass
    print(f"egdp-xcodeproj: {', '.join(generated)} を作りました")


if __name__ == "__main__":
    main()
