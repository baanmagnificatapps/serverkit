import os
import subprocess
import sys

def check(suite, code, message='', strict=False):
    env = dict(os.environ)
    env.pop('SK_REQUIRE_POSTGRES', None)
    if strict:
        env['SK_REQUIRE_POSTGRES'] = '1'
    proc = subprocess.run([sys.argv[1], suite], env=env, text=True, capture_output=True, timeout=10)
    if proc.returncode != code or message not in proc.stderr:
        sys.exit(f'{suite} returned {proc.returncode}\n{proc.stderr}')

check('SKHarnessPass', 0, '1 cases, 0 skipped, 0 failures')
check('SKHarnessFailure', 1, '3 cases, 0 skipped, 3 failures')
check('SKHarnessSkip', 0, '1 cases, 1 skipped, 0 failures')
check('SKHarnessSkip', 1, '1 cases, 0 skipped, 1 failures', strict=True)
check('MissingSuite', 2)
check('XCTestCase', 2)
