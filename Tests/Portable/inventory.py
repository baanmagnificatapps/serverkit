"""Compare all compiled tests to the Objective-C sources, including secondary suites."""
import pathlib
import re
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parents[1] / 'ServerKitTests'
expected = set()
for source in root.glob('*.m'):
    for suite, implementation in re.findall(r'@implementation\s+(\w+)(.*?)@end', source.read_text(), re.S):
        for method in re.findall(r'^-\s*\(void\)\s*(test\w+)\s*\{', implementation, re.M):
            expected.add(f'{suite}/{method}')
actual = set()
for suite in sys.argv[2:]:
    result = subprocess.run([sys.argv[1], suite, '--list'], check=True, capture_output=True, text=True)
    actual.update(re.findall(r'^RUN (.+)$', result.stderr, re.M))
if not expected or actual != expected:
    sys.exit(f'Missing: {sorted(expected - actual)}. Unexpected: {sorted(actual - expected)}')
print(f'All {len(actual)} tests discovered.')
