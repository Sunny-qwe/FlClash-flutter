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
names = [
    'testTrafficSourcesCannotOverwriteEachOtherWhenNativeIDsCollide',
    'testCreditAndCancellationFollowOpeningCoreAcrossRouteChanges',
    'testStatsUsesMeasuredBytesAndPreservesOtherMetricsAndErrors',
    'testResidentMemoryIsReadFromThisProcess',
]
main = '\nXCTMain([testCase([\n' + ',\n'.join(
    f'  ("{name}", RunnerTests.{name})' for name in names
) + '\n])])\n'
with tempfile.TemporaryDirectory(prefix='ios-frame-router-') as directory:
    path = Path(directory)
    (path / 'main.swift').write_text(
        'import Foundation\nimport Darwin\nimport XCTest\n'
        + helper + '\nfinal class RunnerTests: XCTestCase {}\n' + cases + main
    )
    platform = subprocess.check_output(
        ['xcrun', '--sdk', 'macosx', '--show-sdk-platform-path'], text=True
    ).strip()
    frameworks = str(Path(platform) / 'Developer/Library/Frameworks')
    subprocess.run(['xcrun', '--sdk', 'macosx', 'swiftc',
                    '-F', frameworks, '-Xlinker', '-rpath', '-Xlinker', frameworks,
                    str(path / 'main.swift'),
                    '-o', str(path / 'router-tests')], check=True)
    subprocess.run([str(path / 'router-tests')], check=True)
