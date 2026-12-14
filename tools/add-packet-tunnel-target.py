#!/usr/bin/env python3
"""Add the PacketTunnel app-extension target to the Flutter Runner project.

Usage:
    python3 tools/add-packet-tunnel-target.py [path/to/project.pbxproj]

Default path is ios/Runner.xcodeproj/project.pbxproj relative to the repo root.
Re-runnable: a second run on an already-patched project is a no-op.

Adds, modelled on the SwiftUI project's pbxproj (ConcordiOS.xcodeproj):
- File refs + build files for the 5 PacketTunnel Swift sources, ConcordFFI.h,
  PacketTunnel Info.plist + entitlements, Runner.entitlements and
  ConcordTunnelPlugin.swift (Runner target).
- File ref for build/Frameworks/ConcordCore.framework (produced by CI before
  xcodebuild; see core/README.md), linked by the extension, embedded by the
  Runner so the extension can load it at @executable_path/../../Frameworks,
  and linked by the Runner itself (v0.1.4 link fix) so the in-app Core's
  concord_* symbols resolve at Runner link time.
- A PacketTunnel group, a PBXNativeTarget "PacketTunnel" (app-extension) with
  Sources + Frameworks phases and Debug/Release/Profile configs mirroring the
  SwiftUI extension target (bundle com.flclash.ios.sunny.PacketTunnel, deployment
  target 17.0, bridging header PacketTunnel/ConcordFFI.h).
- "Embed App Extensions" on the Runner target with PacketTunnel.appex, and
  the framework build file into the existing "Embed Frameworks" phase.
- CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements on the Runner configs.
- A PBXTargetDependency Runner -> PacketTunnel.

Only structural validation runs here (brace/paren balance, every referenced
ID defined exactly once, all referenced files exist on disk). The real proof
is xcodebuild on macOS CI.

2026-12-03 fix: insert_into_list used to match the anchor id anywhere in
the file (re.search, no ^ anchor), so for ids that are also *referenced*
inside the Runner target's buildPhases (e.g. the Sources phase id) it
matched the reference line and inserted into the Runner target's
`dependencies` list instead of the phase's `files` list. That put a
PBXBuildFile in a target's dependencies, which makes Xcode crash with
-[PBXBuildFile setOwner:]: unrecognized selector (CI run 46933787976),
and the dep then landed in the PacketTunnel target (self-dependency).
insert_into_list is now anchored to the object DEFINITION line (^ + id +
" = {") and bounded to that object's span, and the Runner buildPhases /
dependencies surgeries use insert_into_named_list, which appends to a
named list whether or not it is empty.
"""
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
PBXPROJ = (
    Path(sys.argv[1])
    if len(sys.argv) > 1
    else REPO_ROOT / "ios" / "Runner.xcodeproj" / "project.pbxproj"
)
IOS_DIR = PBXPROJ.parent.parent

# Files that must exist on disk before patching (relative to ios/).
REQUIRED = [
    "Runner/ConcordTunnelPlugin.swift",
    "Runner/Runner.entitlements",
    "PacketTunnel/PacketTunnelProvider.swift",
    "PacketTunnel/GeoSeed.swift",
    "PacketTunnel/MinimalConfig.swift",
    "PacketTunnel/ConfigStore.swift",
    "PacketTunnel/ConcordFFI.h",
    "PacketTunnel/Info.plist",
    "PacketTunnel/PacketTunnel.entitlements",
]

# Anchors of existing objects in the generated Flutter project.
RUNNER_TARGET = "97C146ED1CF9000F007C117D"
RUNNER_SOURCES = "97C146EA1CF9000F007C117D"
RUNNER_FRAMEWORKS = "97C146EB1CF9000F007C117D"
RUNNER_EMBED_FRAMEWORKS = "9705A1C41CF9048500538489"
RUNNER_CONFIG_LIST = "97C147051CF9000F007C117D"
# PBXBuildFile id for the Runner's ConcordCore.framework link (v0.1.4 link
# fix). Fixed, not allocated from IdGen: the main patch allocates C0C0DE
# ...001-...020, so ...021 is next on BOTH the fresh path and the
# already-patched path. A first-free-id scan would wrongly reuse ...004 /
# ...00F, which the main patch generates for pt_ssid/ssid but never emits
# as objects — the two paths would then disagree on the link file's id.
RUNNER_FRAMEWORK_LINK = "C0C0DE000000000000000021"
MAIN_GROUP = "97C146E51CF9000F007C117D"
RUNNER_GROUP = "97C146F01CF9000F007C117D"
PRODUCTS_GROUP = "97C146EF1CF9000F007C117D"
PROJECT_OBJECT = "97C146E61CF9000F007C117D"

ID_RE = re.compile(r"\b[0-9A-F]{24}\b")


class IdGen:
    def __init__(self, text: str) -> None:
        self.used = set(ID_RE.findall(text))
        self.n = 0

    def new(self) -> str:
        while True:
            self.n += 1
            # 6-char hex prefix + 18 hex digits = 24 chars, the Xcode ID
            # length. The prefix must be hex-only (0-9A-F).
            cand = "C0C0DE" + f"{self.n:018X}"
            if cand not in self.used:
                self.used.add(cand)
                return cand


def insert_before_section(text: str, section: str, block: str) -> str:
    marker = f"/* End {section} section */"
    assert marker in text, f"missing section marker: {marker}"
    return text.replace(marker, block + marker, 1)


def object_span(text: str, anchor_id: str) -> tuple[int, int]:
    """Char offsets [start, end) of the object DEFINITION for anchor_id.

    Matches only the definition line (2 tabs + id + " = {"), never a bare
    reference to the id inside another object (those sit at 3-4 tabs, or
    after a key name). The comment after the id is optional: the project
    root group has none ("97C... = {").
    """
    m = re.search(
        r"(?m)^\t\t" + re.escape(anchor_id) + r"[^\n]*? = \{\n", text)
    assert m, f"object definition not found for {anchor_id}"
    close = re.search(r"(?m)^\t\t\};", text[m.end():])
    assert close, f"object close not found for {anchor_id}"
    return m.start(), m.end() + close.end()


def _insert_before_list_close(text: str, anchor_id: str, key_pat: str,
                              new_line: str) -> str:
    start, end = object_span(text, anchor_id)
    span = text[start:end]
    m = re.search(r"(?m)^\t\t\t" + key_pat + r" = \(\n", span)
    assert m, f"list {key_pat!r} not found in object {anchor_id}"
    close = re.search(r"(?m)^\t\t\t\);", span[m.end():])
    assert close, f"list close not found in object {anchor_id}"
    body = span[m.end():m.end() + close.start()]
    if new_line.strip() in body:
        return text
    ins = start + m.end() + close.start()
    return text[:ins] + new_line + text[ins:]


def insert_into_list(text: str, anchor_id: str, new_line: str) -> str:
    """Append new_line to the first list (files/children/targets/
    dependencies/buildConfigurations) of the object DEFINITION for
    anchor_id. Definition-anchored and object-bounded: a reference to the
    id elsewhere in the file cannot hijack the insertion."""
    return _insert_before_list_close(
        text, anchor_id,
        r"(?:files|children|targets|dependencies|buildConfigurations)",
        new_line)


def insert_into_named_list(text: str, anchor_id: str, key: str,
                           new_line: str) -> str:
    """Append new_line to the named list `key` of the object DEFINITION for
    anchor_id. The list need not be empty."""
    return _insert_before_list_close(text, anchor_id, re.escape(key), new_line)


def insert_before_in_named_list(text: str, anchor_id: str, key: str,
                                entry_marker: str, new_line: str) -> str:
    """Insert new_line into the named list `key` of the object DEFINITION
    for anchor_id, immediately BEFORE the entry whose line contains
    entry_marker. Definition-anchored and object-bounded, like
    insert_into_named_list. Used for the Runner buildPhases: the
    "Embed App Extensions" phase must come BEFORE Flutter's "Thin Binary"
    script phase, or Xcode reports a dependency cycle (CI run 47006858695).
    """
    start, end = object_span(text, anchor_id)
    span = text[start:end]
    m = re.search(r"(?m)^\t\t\t" + re.escape(key) + r" = \(\n", span)
    assert m, f"list {key!r} not found in object {anchor_id}"
    close = re.search(r"(?m)^\t\t\t\);", span[m.end():])
    assert close, f"list close not found in object {anchor_id}"
    body = span[m.end():m.end() + close.start()]
    if new_line.strip() in body:
        return text
    em = re.search(r"(?m)^\t\t\t\t[^\n]*" + re.escape(entry_marker) + r"[^\n]*\n",
                   body)
    assert em, f"entry {entry_marker!r} not found in {key} of {anchor_id}"
    ins = start + m.end() + em.start()
    return text[:ins] + new_line + text[ins:]


def validate_structure(text: str, before: str) -> None:
    """Brace/paren balance, no duplicate object IDs, no dangling refs."""
    assert text.count("{") - before.count("{") == text.count("}") - before.count("}"), "brace imbalance in patch"
    assert text.count("(") - before.count("(") == text.count(")") - before.count(")"), "paren imbalance in patch"
    defined = re.findall(r"^\t\t([0-9A-F]{24}) ", text, re.MULTILINE)
    assert len(defined) == len(set(defined)), "duplicate object IDs"
    defined_set = set(defined)
    missing = sorted(
        {m for m in ID_RE.findall(text) if m not in defined_set}
    )
    assert not missing, f"referenced but undefined IDs: {missing}"


def find_framework_ref(text: str) -> str:
    """PBXFileReference id of build/Frameworks/ConcordCore.framework."""
    m = re.search(
        r"([0-9A-F]{24}) /\* ConcordCore\.framework \*/ = \{[^}]*?"
        r"path = build/Frameworks/ConcordCore\.framework;",
        text,
    )
    assert m, "ConcordCore.framework file ref not found"
    return m.group(1)


def patch_runner_framework_link(text: str, framework_ref_id: str,
                                ) -> tuple[str, int]:
    """Link ConcordCore.framework into the Runner target (v0.1.4 link fix).

    The v0.1.4 in-app Core made the Runner link libconcord_ios_ffi.a, but
    that crate is only a thin wrapper: it declares the real `concord_*`
    symbols as extern, and they live in ConcordCore.framework. The Runner
    EMBEDDED the framework (so the extension can load it from the app
    bundle) but never LINKED it, so the Runner link failed with undefined
    _concord_start, _concord_open_callback, _concord_send, _concord_close
    (CI run 47031932043). Fix: add the framework to the Runner's
    Frameworks phase and FRAMEWORK_SEARCH_PATHS to its 3 configs. No
    second embed — the framework stays embedded once in the app bundle,
    so the IPA size does not grow.
    Returns (text, added_object_count). Idempotent: a second call is a
    no-op (added == 0).
    """
    added = 0
    # 1. Is the framework already in the Runner's Frameworks phase?
    start, end = object_span(text, RUNNER_FRAMEWORKS)
    span = text[start:end]
    linked = False
    for bf_id in re.findall(r"([0-9A-F]{24}) /\* .*? in Frameworks \*/", span):
        m = re.search(
            re.escape(bf_id)
            + r" /\* .*? \*/ = \{isa = PBXBuildFile; fileRef = "
            + re.escape(framework_ref_id) + r"[^}]*\};",
            text,
        )
        if m:
            linked = True
            break
    if not linked:
        assert RUNNER_FRAMEWORK_LINK not in text, (
            f"{RUNNER_FRAMEWORK_LINK} already defined but not the Runner framework link")
        block = (
            f"\t\t{RUNNER_FRAMEWORK_LINK} /* ConcordCore.framework in Frameworks */ = "
            f"{{isa = PBXBuildFile; fileRef = {framework_ref_id} "
            f"/* ConcordCore.framework */; }};\n"
        )
        text = insert_before_section(text, "PBXBuildFile", block)
        text = insert_into_list(
            text, RUNNER_FRAMEWORKS,
            f"\t\t\t\t{RUNNER_FRAMEWORK_LINK} /* ConcordCore.framework in Frameworks */,\n",
        )
        added += 1
    # 2. FRAMEWORK_SEARCH_PATHS on the 3 Runner configs (alphabetical spot,
    #    right before HEADER_SEARCH_PATHS; falls back to the top of
    #    buildSettings when a config has no HEADER_SEARCH_PATHS yet).
    list_match = re.search(
        re.escape(RUNNER_CONFIG_LIST)
        + r" /\* Build configuration list for PBXNativeTarget \"Runner\" \*/ = \{\n"
        r"\t\t\tisa = XCConfigurationList;\n"
        r"\t\t\tbuildConfigurations = \(\n((?:.*?\n)*?)\t\t\t\);",
        text,
    )
    assert list_match, "Runner config list not found"
    runner_cfg_ids = ID_RE.findall(list_match.group(1))
    assert len(runner_cfg_ids) == 3, f"expected 3 Runner configs, got {runner_cfg_ids}"
    fsp = (
        "\t\t\t\tFRAMEWORK_SEARCH_PATHS = (\n"
        "\t\t\t\t\t\"$(inherited)\",\n"
        "\t\t\t\t\t\"$(SRCROOT)/build/Frameworks\",\n"
        "\t\t\t\t);\n"
    )
    for cfg_id in runner_cfg_ids:
        cstart, cend = object_span(text, cfg_id)
        cspan = text[cstart:cend]
        if "FRAMEWORK_SEARCH_PATHS" in cspan:
            continue
        anchor = re.search(r"(?m)^\t\t\t\tHEADER_SEARCH_PATHS = \(\n", cspan)
        if anchor:
            ins = cstart + anchor.start()
        else:
            bs = re.search(r"(?m)^\t\t\tbuildSettings = \{\n", cspan)
            assert bs, f"buildSettings not found in Runner config {cfg_id}"
            ins = cstart + bs.end()
        text = text[:ins] + fsp + text[ins:]
    return text, added


def main() -> int:
    text = PBXPROJ.read_text()
    for rel in REQUIRED:
        assert (IOS_DIR / rel).is_file(), f"missing file on disk: ios/{rel}"
    if re.search(r"/\* PacketTunnel \*/ = \{\n\t\t\tisa = PBXNativeTarget;", text):
        # PacketTunnel target exists: the full patch is already applied.
        # Only the Runner framework-link follow-up (v0.1.4 link fix) may
        # still be missing — apply it idempotently.
        before = text
        text, added = patch_runner_framework_link(
            text, find_framework_ref(text))
        if added:
            validate_structure(text, before)
            backup = PBXPROJ.with_suffix(".pbxproj.bak")
            if not backup.exists():
                backup.write_text(before)
                print(f"backup written to {backup}")
            PBXPROJ.write_text(text)
            print(f"Runner framework link added ({added} new object); {PBXPROJ}")
        else:
            print("already patched: Runner already links ConcordCore.framework, nothing to do")
        return 0

    ids = IdGen(text)
    ref = {}
    for key in (
        # NOTE: "pt_ssid" id is still generated (keeps the C0C0DE numbering
        # stable) but unused since SsidDirectController was deleted 2026-12-03.
        "plugin_swift", "runner_ent", "pt_provider", "pt_ssid", "pt_geoseed",
        "pt_minimal", "pt_configstore", "pt_header", "pt_plist", "pt_ent",
        "framework", "appex",
    ):
        ref[key] = ids.new()
    bf = {}
    for key in (
        # NOTE: "ssid" id is still generated (keeps numbering stable) but
        # unused since SsidDirectController was deleted 2026-12-03.
        "plugin", "provider", "ssid", "geoseed", "minimal", "configstore",
        "framework_link", "framework_embed", "appex_embed",
    ):
        bf[key] = ids.new()
    pt_group = ids.new()
    pt_sources = ids.new()
    pt_frameworks = ids.new()
    pt_embed_appext = ids.new()
    pt_target = ids.new()
    pt_configlist = ids.new()
    pt_cfg = {name: ids.new() for name in ("Debug", "Release", "Profile")}
    pt_proxy = ids.new()
    pt_dep = ids.new()

    # --- PBXBuildFile ---
    buildfiles = [
        (bf["plugin"], "ConcordTunnelPlugin.swift in Sources",
         f"fileRef = {ref['plugin_swift']}"),
        (bf["provider"], "PacketTunnelProvider.swift in Sources",
         f"fileRef = {ref['pt_provider']}"),
        (bf["geoseed"], "GeoSeed.swift in Sources",
         f"fileRef = {ref['pt_geoseed']}"),
        (bf["minimal"], "MinimalConfig.swift in Sources",
         f"fileRef = {ref['pt_minimal']}"),
        (bf["configstore"], "ConfigStore.swift in Sources",
         f"fileRef = {ref['pt_configstore']}"),
        (bf["framework_link"], "ConcordCore.framework in Frameworks",
         f"fileRef = {ref['framework']}"),
        (bf["framework_embed"], "ConcordCore.framework in Embed Frameworks",
         f"fileRef = {ref['framework']}; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}"),
        (bf["appex_embed"], "PacketTunnel.appex in Embed App Extensions",
         f"fileRef = {ref['appex']}; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}"),
    ]
    block = "".join(
        f"\t\t{bid} /* {comment} */ = {{isa = PBXBuildFile; {attrs}; }};\n"
        for bid, comment, attrs in buildfiles
    )
    text = insert_before_section(text, "PBXBuildFile", block)

    # --- PBXContainerItemProxy ---
    block = (
        f"\t\t{pt_proxy} /* PBXContainerItemProxy */ = {{\n"
        f"\t\t\tisa = PBXContainerItemProxy;\n"
        f"\t\t\tcontainerPortal = {PROJECT_OBJECT} /* Project object */;\n"
        f"\t\t\tproxyType = 1;\n"
        f"\t\t\tremoteGlobalIDString = {pt_target};\n"
        f"\t\t\tremoteInfo = PacketTunnel;\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "PBXContainerItemProxy", block)

    # --- PBXCopyFilesBuildPhase: Embed App Extensions ---
    block = (
        f"\t\t{pt_embed_appext} /* Embed App Extensions */ = {{\n"
        f"\t\t\tisa = PBXCopyFilesBuildPhase;\n"
        f"\t\t\tbuildActionMask = 2147483647;\n"
        f"\t\t\tdstPath = \"\";\n"
        f"\t\t\tdstSubfolderSpec = 13;\n"
        f"\t\t\tfiles = (\n"
        f"\t\t\t\t{bf['appex_embed']} /* PacketTunnel.appex in Embed App Extensions */,\n"
        f"\t\t\t);\n"
        f"\t\t\tname = \"Embed App Extensions\";\n"
        f"\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "PBXCopyFilesBuildPhase", block)

    # --- PBXFileReference ---
    filerefs = [
        (ref["plugin_swift"], "ConcordTunnelPlugin.swift",
         "lastKnownFileType = sourcecode.swift; path = ConcordTunnelPlugin.swift"),
        (ref["runner_ent"], "Runner.entitlements",
         "lastKnownFileType = text.plist.entitlements; path = Runner.entitlements"),
        (ref["pt_provider"], "PacketTunnelProvider.swift",
         "lastKnownFileType = sourcecode.swift; path = PacketTunnelProvider.swift"),
        (ref["pt_geoseed"], "GeoSeed.swift",
         "lastKnownFileType = sourcecode.swift; path = GeoSeed.swift"),
        (ref["pt_minimal"], "MinimalConfig.swift",
         "lastKnownFileType = sourcecode.swift; path = MinimalConfig.swift"),
        (ref["pt_configstore"], "ConfigStore.swift",
         "lastKnownFileType = sourcecode.swift; path = ConfigStore.swift"),
        (ref["pt_header"], "ConcordFFI.h",
         "lastKnownFileType = sourcecode.c.h; path = ConcordFFI.h"),
        (ref["pt_plist"], "Info.plist",
         "lastKnownFileType = text.plist.xml; path = Info.plist"),
        (ref["pt_ent"], "PacketTunnel.entitlements",
         "lastKnownFileType = text.plist.entitlements; path = PacketTunnel.entitlements"),
        (ref["framework"], "ConcordCore.framework",
         "explicitFileType = wrapper.framework; path = build/Frameworks/ConcordCore.framework"),
        (ref["appex"], "PacketTunnel.appex",
         "explicitFileType = wrapper.app-extension; includeInIndex = 0; path = PacketTunnel.appex; sourceTree = BUILT_PRODUCTS_DIR"),
    ]
    block = "".join(
        f"\t\t{rid} /* {name} */ = {{isa = PBXFileReference; {attrs}; sourceTree = \"<group>\"; }};\n"
        if "sourceTree = BUILT_PRODUCTS_DIR" not in attrs
        else f"\t\t{rid} /* {name} */ = {{isa = PBXFileReference; {attrs}; }};\n"
        for rid, name, attrs in filerefs
    )
    text = insert_before_section(text, "PBXFileReference", block)

    # --- PBXFrameworksBuildPhase: the extension's link phase ---
    block = (
        f"\t\t{pt_frameworks} /* Frameworks */ = {{\n"
        f"\t\t\tisa = PBXFrameworksBuildPhase;\n"
        f"\t\t\tbuildActionMask = 2147483647;\n"
        f"\t\t\tfiles = (\n"
        f"\t\t\t\t{bf['framework_link']} /* ConcordCore.framework in Frameworks */,\n"
        f"\t\t\t);\n"
        f"\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "PBXFrameworksBuildPhase", block)

    # --- PBXGroup: PacketTunnel ---
    block = (
        f"\t\t{pt_group} /* PacketTunnel */ = {{\n"
        f"\t\t\tisa = PBXGroup;\n"
        f"\t\t\tchildren = (\n"
        f"\t\t\t\t{ref['pt_provider']} /* PacketTunnelProvider.swift */,\n"
        f"\t\t\t\t{ref['pt_geoseed']} /* GeoSeed.swift */,\n"
        f"\t\t\t\t{ref['pt_minimal']} /* MinimalConfig.swift */,\n"
        f"\t\t\t\t{ref['pt_configstore']} /* ConfigStore.swift */,\n"
        f"\t\t\t\t{ref['pt_header']} /* ConcordFFI.h */,\n"
        f"\t\t\t\t{ref['pt_plist']} /* Info.plist */,\n"
        f"\t\t\t\t{ref['pt_ent']} /* PacketTunnel.entitlements */,\n"
        f"\t\t\t);\n"
        f"\t\t\tpath = PacketTunnel;\n"
        f"\t\t\tsourceTree = \"<group>\";\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "PBXGroup", block)

    # --- PBXNativeTarget: PacketTunnel ---
    block = (
        f"\t\t{pt_target} /* PacketTunnel */ = {{\n"
        f"\t\t\tisa = PBXNativeTarget;\n"
        f"\t\t\tbuildConfigurationList = {pt_configlist} /* Build configuration list for PBXNativeTarget \"PacketTunnel\" */;\n"
        f"\t\t\tbuildPhases = (\n"
        f"\t\t\t\t{pt_sources} /* Sources */,\n"
        f"\t\t\t\t{pt_frameworks} /* Frameworks */,\n"
        f"\t\t\t);\n"
        f"\t\t\tbuildRules = (\n"
        f"\t\t\t);\n"
        f"\t\t\tdependencies = (\n"
        f"\t\t\t);\n"
        f"\t\t\tname = PacketTunnel;\n"
        f"\t\t\tproductName = PacketTunnel;\n"
        f"\t\t\tproductReference = {ref['appex']} /* PacketTunnel.appex */;\n"
        f"\t\t\tproductType = \"com.apple.product-type.app-extension\";\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "PBXNativeTarget", block)

    # --- PBXSourcesBuildPhase: the extension's 5 Swift files ---
    sources_lines = "".join(
        f"\t\t\t\t{bf[key]} /* {name} in Sources */,\n"
        for key, name in (
            ("provider", "PacketTunnelProvider.swift"),
            ("geoseed", "GeoSeed.swift"),
            ("minimal", "MinimalConfig.swift"),
            ("configstore", "ConfigStore.swift"),
        )
    )
    block = (
        f"\t\t{pt_sources} /* Sources */ = {{\n"
        f"\t\t\tisa = PBXSourcesBuildPhase;\n"
        f"\t\t\tbuildActionMask = 2147483647;\n"
        f"\t\t\tfiles = (\n"
        f"{sources_lines}"
        f"\t\t\t);\n"
        f"\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "PBXSourcesBuildPhase", block)

    # --- PBXTargetDependency: Runner -> PacketTunnel ---
    block = (
        f"\t\t{pt_dep} /* PBXTargetDependency */ = {{\n"
        f"\t\t\tisa = PBXTargetDependency;\n"
        f"\t\t\ttarget = {pt_target} /* PacketTunnel */;\n"
        f"\t\t\ttargetProxy = {pt_proxy} /* PBXContainerItemProxy */;\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "PBXTargetDependency", block)

    # --- XCBuildConfiguration: extension configs (SwiftUI-minimal set) ---
    ext_settings = (
        "CODE_SIGN_ENTITLEMENTS = PacketTunnel/PacketTunnel.entitlements; "
        "CODE_SIGN_STYLE = Automatic; "
        "CURRENT_PROJECT_VERSION = \"$(FLUTTER_BUILD_NUMBER)\"; "
        "FRAMEWORK_SEARCH_PATHS = (\"$(inherited)\", \"$(SRCROOT)/build/Frameworks\"); "
        "INFOPLIST_FILE = PacketTunnel/Info.plist; "
        "IPHONEOS_DEPLOYMENT_TARGET = 17.0; "
        "LD_RUNPATH_SEARCH_PATHS = (\"$(inherited)\", \"@executable_path/../../Frameworks\", \"@loader_path/../../Frameworks\"); "
        "LIBRARY_SEARCH_PATHS = (\"$(inherited)\", \"$(SRCROOT)/../rust/concord-ios-ffi/target/aarch64-apple-ios/release\"); "
        "MARKETING_VERSION = \"$(FLUTTER_BUILD_NAME)\"; "
        "OTHER_LDFLAGS = (\"$(inherited)\", \"-lconcord_ios_ffi\", \"-lc++\"); "
        "PRODUCT_BUNDLE_IDENTIFIER = com.flclash.ios.sunny.PacketTunnel; "
        "PRODUCT_NAME = \"$(TARGET_NAME)\"; "
        "SWIFT_OBJC_BRIDGING_HEADER = PacketTunnel/ConcordFFI.h; "
        "SWIFT_VERSION = 5.0; "
        "TARGETED_DEVICE_FAMILY = \"1,2\";"
    )
    block = "".join(
        f"\t\t{pt_cfg[name]} /* {name} */ = {{isa = XCBuildConfiguration; buildSettings = {{ {ext_settings} }}; name = {name}; }};\n"
        for name in ("Debug", "Release", "Profile")
    )
    text = insert_before_section(text, "XCBuildConfiguration", block)

    # --- XCConfigurationList: extension ---
    block = (
        f"\t\t{pt_configlist} /* Build configuration list for PBXNativeTarget \"PacketTunnel\" */ = {{\n"
        f"\t\t\tisa = XCConfigurationList;\n"
        f"\t\t\tbuildConfigurations = (\n"
        f"\t\t\t\t{pt_cfg['Debug']} /* Debug */,\n"
        f"\t\t\t\t{pt_cfg['Release']} /* Release */,\n"
        f"\t\t\t\t{pt_cfg['Profile']} /* Profile */,\n"
        f"\t\t\t);\n"
        f"\t\t\tdefaultConfigurationIsVisible = 0;\n"
        f"\t\t\tdefaultConfigurationName = Release;\n"
        f"\t\t}};\n"
    )
    text = insert_before_section(text, "XCConfigurationList", block)

    # --- Surgeries on existing objects ---
    # Runner Sources: add the plugin.
    text = insert_into_list(
        text, RUNNER_SOURCES,
        f"\t\t\t\t{bf['plugin']} /* ConcordTunnelPlugin.swift in Sources */,\n",
    )
    # Runner Embed Frameworks: add the framework (CodeSignOnCopy).
    text = insert_into_list(
        text, RUNNER_EMBED_FRAMEWORKS,
        f"\t\t\t\t{bf['framework_embed']} /* ConcordCore.framework in Embed Frameworks */,\n",
    )
    # Runner target: add "Embed App Extensions" phase + dependency.
    # Embed App Extensions MUST come before Flutter's "Thin Binary" script
    # phase, or Xcode reports a dependency cycle (CI run 47006858695).
    text = insert_before_in_named_list(
        text, RUNNER_TARGET, "buildPhases", "Thin Binary",
        f"\t\t\t\t{pt_embed_appext} /* Embed App Extensions */,\n",
    )
    text = insert_into_named_list(
        text, RUNNER_TARGET, "dependencies",
        f"\t\t\t\t{pt_dep} /* PBXTargetDependency */,\n",
    )
    # Project: add PacketTunnel to targets, and its TargetAttributes.
    text = insert_into_list(
        text, PROJECT_OBJECT,
        f"\t\t\t\t{pt_target} /* PacketTunnel */,\n",
    )
    anchor = "\t\t\t\t\t97C146ED1CF9000F007C117D = {\n\t\t\t\t\t\tCreatedOnToolsVersion = 7.3.1;\n\t\t\t\t\t\tLastSwiftMigration = 1100;\n\t\t\t\t\t};\n"
    assert anchor in text, "Runner TargetAttributes entry not found"
    text = text.replace(
        anchor,
        anchor
        + f"\t\t\t\t\t{pt_target} = {{\n"
        f"\t\t\t\t\t\tCreatedOnToolsVersion = 14.0;\n"
        f"\t\t\t\t\t}};\n",
        1,
    )
    # Groups: main group gets PacketTunnel group + framework ref;
    # Runner group gets plugin + entitlements; Products gets the appex.
    text = insert_into_list(
        text, MAIN_GROUP,
        f"\t\t\t\t{pt_group} /* PacketTunnel */,\n"
        f"\t\t\t\t{ref['framework']} /* ConcordCore.framework */,\n",
    )
    text = insert_into_list(
        text, RUNNER_GROUP,
        f"\t\t\t\t{ref['plugin_swift']} /* ConcordTunnelPlugin.swift */,\n"
        f"\t\t\t\t{ref['runner_ent']} /* Runner.entitlements */,\n",
    )
    text = insert_into_list(
        text, PRODUCTS_GROUP,
        f"\t\t\t\t{ref['appex']} /* PacketTunnel.appex */,\n",
    )
    # Runner configs: CODE_SIGN_ENTITLEMENTS, plus the FFI link settings
    # for the in-app Core (v0.1.4): the Runner links libconcord_ios_ffi.a
    # (thin wrapper) and finds ConcordFFI.h in ios/PacketTunnel. The real
    # concord_* symbols resolve from ConcordCore.framework, which the
    # Runner links via patch_runner_framework_link below (it only
    # EMBEDDED the framework before, so the Runner link failed with
    # undefined symbols — CI run 47031932043).
    # Inserted right after `buildSettings = {`, like the entitlements line;
    # Xcode re-sorts the keys on its next save.
    runner_ffi_settings = (
        "\\t\\t\\t\\tHEADER_SEARCH_PATHS = (\\\"$(inherited)\\\", "
        "\\\"$(SRCROOT)/PacketTunnel\\\");\\n"
        "\\t\\t\\t\\tLIBRARY_SEARCH_PATHS = (\\\"$(inherited)\\\", "
        "\\\"$(SRCROOT)/../rust/concord-ios-ffi/target/aarch64-apple-ios/release\\\");\\n"
        "\\t\\t\\t\\tOTHER_LDFLAGS = (\\\"$(inherited)\\\", "
        "\\\"-lconcord_ios_ffi\\\", \\\"-lc++\\\");\\n"
    )
    list_match = re.search(
        re.escape(RUNNER_CONFIG_LIST)
        + r" /\* Build configuration list for PBXNativeTarget \"Runner\" \*/ = \{\n"
        r"\t\t\tisa = XCConfigurationList;\n"
        r"\t\t\tbuildConfigurations = \(\n((?:.*?\n)*?)\t\t\t\);",
        text,
    )
    assert list_match, "Runner config list not found"
    runner_cfg_ids = ID_RE.findall(list_match.group(1))
    assert len(runner_cfg_ids) == 3, f"expected 3 Runner configs, got {runner_cfg_ids}"
    for cfg_id in runner_cfg_ids:
        pattern = re.compile(
            r"(\t\t" + cfg_id + r" /\* (?:Debug|Release|Profile) \*/ = \{\n"
            r"\t\t\tisa = XCBuildConfiguration;\n"
            r"(?:.*?\n)*?"
            r"\t\t\tbuildSettings = \{\n)",
        )
        match = pattern.search(text)
        assert match, f"Runner config {cfg_id} not found"
        text = (
            text[: match.end(1)]
            + "\t\t\t\tCODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements;\n"
            + runner_ffi_settings
            + text[match.end(1):]
        )

    # Runner framework link (v0.1.4 link fix): the Runner must link
    # ConcordCore.framework itself — linking only the thin FFI wrapper
    # leaves the concord_* symbols undefined (CI run 47031932043).
    # The link build file uses the fixed id RUNNER_FRAMEWORK_LINK
    # (...021), so the fresh path and the already-patched path produce
    # the same file.
    text, _runner_link_added = patch_runner_framework_link(
        text, ref["framework"])

    # --- Validation ---
    before = PBXPROJ.read_text()
    validate_structure(text, before)
    defined = re.findall(r"^\t\t([0-9A-F]{24}) ", text, re.MULTILINE)
    new_count = len(defined) - len(
        re.findall(r"^\t\t([0-9A-F]{24}) ", before, re.MULTILINE)
    )
    # Two ids (pt_ssid, ssid) are generated but define no object since
    # SsidDirectController was deleted 2026-12-03; they keep the C0C0DE
    # numbering stable so a re-run reproduces this file byte-identically.
    # _runner_link_added is 1 on the fresh path (the Runner framework link
    # build file uses the fixed id RUNNER_FRAMEWORK_LINK, not IdGen).
    assert new_count == ids.n - 2 + _runner_link_added, (
        f"expected {ids.n - 2 + _runner_link_added} new objects, got {new_count}"
    )

    backup = PBXPROJ.with_suffix(".pbxproj.bak")
    if not backup.exists():
        backup.write_text(before)
        print(f"backup written to {backup}")
    PBXPROJ.write_text(text)
    print(f"patched {PBXPROJ}")
    print(f"PacketTunnel target {pt_target}; config list {pt_configlist}")
    print(f"new objects: {new_count}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
