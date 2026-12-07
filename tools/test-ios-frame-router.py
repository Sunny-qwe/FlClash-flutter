#!/usr/bin/env python3
"""Compile and run the real iOS Foundation helpers with macOS XCTest.

No Flutter/NetworkExtension signing is needed. The router, controller and
profile-script evaluator helpers are extracted verbatim from the registered
Runner source; every test file is kept whole, with only its unavailable
app-module import removed. Other helpers are copied unchanged. A missing Xcode
toolchain is an explicit failure, never a source-scan substitute for running
Swift.
"""
from pathlib import Path
import argparse
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PRODUCTION = (
    "ios/Runner/SharedStateStore.swift",
    "ios/Runner/TunnelStartOptions.swift",
    "ios/CoreRPCMailbox.swift",
    "ios/TunnelBootSetup.swift",
)
TESTS = (
    "ios/RunnerTests/RunnerTests.swift",
    "ios/RunnerTests/OutboundProbeBridgeTests.swift",
    "ios/RunnerTests/CoreRPCMailboxTests.swift",
    "ios/RunnerTests/TunnelBootSetupTests.swift",
)
PACKAGE = '''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "FrameRouterChecks", platforms: [.macOS(.v12)], targets: [
    .testTarget(name: "FrameRouterChecks", path: "Tests")
])
'''


def materialize(path: Path) -> None:
    tests = path / "Tests"
    tests.mkdir(parents=True, exist_ok=True)
    (path / "Package.swift").write_text(PACKAGE)
    source = (ROOT / "ios/Runner/ConcordTunnelPlugin.swift").read_text()
    marker = "final class CoreFrameRouter {"
    if source.count(marker) != 1:
        raise RuntimeError("Expected exactly one production CoreFrameRouter")
    # Darwin is required by the real task_info resident-memory implementation.
    (tests / "ProductionFrameRouter.swift").write_text(
        "import Foundation\n#if canImport(Darwin)\nimport Darwin\n#endif\n"
        + source[source.index(marker):]
    )
    # The profile-script tests call ConcordTunnelPlugin.evaluateProfileScript,
    # which lives on the Flutter plugin class (Flutter/NetworkExtension) and
    # cannot be compiled on macOS. The evaluator itself only uses
    # JavaScriptCore, so extract it verbatim into a shim of the same name.
    evaluator_marker = "  struct ScriptEvaluationError: Error, Equatable {"
    if source.count(evaluator_marker) != 1:
        raise RuntimeError("Expected exactly one production ScriptEvaluationError")
    evaluator_end = "\n  private func appGroupContainer()"
    start = source.index(evaluator_marker)
    end = source.index(evaluator_end, start)
    (tests / "ProductionScriptEvaluator.swift").write_text(
        "import Foundation\nimport JavaScriptCore\n\nenum ConcordTunnelPlugin {\n"
        + source[start:end]
        + "\n}\n"
    )
    for name in PRODUCTION:
        shutil.copyfile(ROOT / name, tests / Path(name).name)
    for name in TESTS:
        contents = (ROOT / name).read_text()
        contents = re.sub(r"^@testable import Runner\s*$", "", contents,
                          flags=re.MULTILINE)
        (tests / Path(name).name).write_text(contents)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package-dir", type=Path,
                        help="Keep the generated SwiftPM package for host inspection")
    args = parser.parse_args()
    xcrun = shutil.which("xcrun")
    if xcrun is None:
        print("ERROR: xcrun is unavailable; Swift XCTest was NOT compiled or run. "
              "Run this script on a macOS host with Xcode/Command Line Tools.",
              file=sys.stderr)
        return 2
    subprocess.run([xcrun, "--find", "swift"], check=True)
    if args.package_dir:
        path = args.package_dir.resolve()
        if path.exists() and any(path.iterdir()):
            parser.error("--package-dir must be absent or empty")
        materialize(path)
        subprocess.run([xcrun, "swift", "test", "--package-path", str(path)], check=True)
    else:
        with tempfile.TemporaryDirectory(prefix="ios-frame-router-") as directory:
            path = Path(directory)
            materialize(path)
            subprocess.run([xcrun, "swift", "test", "--package-path", str(path)], check=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
