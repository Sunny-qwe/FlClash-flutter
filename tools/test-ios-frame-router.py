#!/usr/bin/env python3
"""Run the production frame router's XCTest cases without Flutter/NE signing.

The router is embedded in Runner's already-registered Swift source. Extract
that exact type, not a test implementation, and compile it with Darwin/XCTest.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'ios/Runner/ConcordTunnelPlugin.swift').read_text()
tests = (root / 'ios/RunnerTests/RunnerTests.swift').read_text()
helper = source[source.index('final class CoreFrameRouter {'):]
cases = tests[tests.index('extension RunnerTests {'):]
with tempfile.TemporaryDirectory(prefix='ios-frame-router-') as directory:
    path = Path(directory)
    (path / 'Package.swift').write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "FrameRouterChecks", targets: [
    .testTarget(name: "FrameRouterChecks", path: "Tests")
])
''')
    (path / 'Tests').mkdir()
    (path / 'Tests/FrameRouterTests.swift').write_text(
        'import Foundation\nimport Darwin\nimport XCTest\n'
        + helper + '\nfinal class RunnerTests: XCTestCase {}\n' + cases
    )
    subprocess.run(['xcrun', 'swift', 'test', '--package-path', str(path)], check=True)
