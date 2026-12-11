"""The canary restart waits out the coordinator's feed Cache-Control max-age.

The canary reads the signed feeds through its on-disk URLSession cache; a
restart within max-age of the HUP booted it on the prior release's
autotune-candidates next to the fresh CB policy and failed custody proof (c)
(epic 2530). These tests drive the extracted helper with a stubbed Pearl clock
and sleep, and check the restart call sites are held.
"""
import os
import re
import subprocess
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'catalog-content-release.sh'
TEXT = SCRIPT.read_text()


def function(name):
    start = TEXT.index(name + '() {')
    return TEXT[start:TEXT.index('\n}', start) + 2]


def hold(epoch, now, max_age=300):
    """Run canary_feed_cache_hold; returns (slept seconds or None, log)."""
    hold_seconds = 0 if max_age == 0 else max_age + 30
    code = '\n'.join([
        'set -euo pipefail',
        'remote_now() { [ -n "$FAKE_NOW" ] || return 1; echo "$FAKE_NOW"; }',
        'log() { printf "%s\\n" "$*"; }',
        'sleep() { printf "SLEPT %s\\n" "$1"; }',
        f'CANARY_FEED_MAX_AGE_SECONDS={max_age}',
        f'CANARY_FEED_HOLD_SECONDS={hold_seconds}',
        function('canary_feed_cache_hold'),
        'canary_feed_cache_hold "$1"',
    ])
    out = subprocess.run(['bash', '-c', code, 'hold', epoch],
                         env=dict(os.environ, FAKE_NOW=now),
                         capture_output=True, text=True, check=True).stdout
    slept = re.search(r'^SLEPT (\d+)$', out, re.M)
    return (int(slept.group(1)) if slept else None), out


class CanaryFeedCacheHoldTest(unittest.TestCase):
    def test_restart_right_after_the_hup_is_held_until_the_cache_expires(self):
        slept, out = hold('1000', '1005')
        self.assertEqual(slept, 325)  # 1000 + 300 + 30 - 1005
        self.assertIn('evidence (c): holding the canary restart 325s until pre-HUP feeds '
                      'leave its HTTP cache (max-age 300s)', out)

    def test_no_hold_once_max_age_plus_margin_has_passed(self):
        self.assertEqual(hold('1000', '1330'), (None, ''))
        self.assertEqual(hold('1000', '5000'), (None, ''))

    def test_partial_hold_for_the_remaining_window(self):
        self.assertEqual(hold('1000', '1200')[0], 130)

    def test_unreadable_clock_holds_the_full_window(self):
        self.assertEqual(hold('1000', '')[0], 330)
        self.assertEqual(hold('', '1005')[0], 330)

    def test_hold_never_exceeds_the_window_on_clock_skew(self):
        self.assertEqual(hold('9999', '1000')[0], 330)

    def test_max_age_zero_disables_the_hold(self):
        self.assertEqual(hold('1000', '1000', max_age=0), (None, ''))

    def test_canary_restarts_are_held_and_the_lease_covers_the_hold(self):
        ev_c = function('ev_c_canary')
        self.assertLess(ev_c.index('canary_feed_cache_hold "$T_PUBLISHED"'),
                        ev_c.index('canary_restart "$apply"'))
        rollback = function('ccr_after_rollback')
        self.assertLess(rollback.index('canary_feed_cache_hold "$T_RB_HUP"'),
                        rollback.index('canary_restart 0'))
        self.assertLess(TEXT.index('aa_publish\nCCR_ACTIVATED=1\nT_PUBLISHED="$(remote_now'),
                        TEXT.index('aa_post_activation_evidence ccr_evidence_hook'))
        lease = re.search(r'^_lease_need=\$\(\((.*)\)\)$', TEXT, re.M).group(1)
        self.assertIn('CANARY_FEED_HOLD_SECONDS', lease)
        self.assertIn('CANARY_FEED_HOLD_SECONDS', re.search(r'^export AA_LEASE_ROLLBACK_SECONDS=.*$', TEXT, re.M).group(0))

    def test_lane_is_frozen_in_favor_of_malibu_core(self):
        # Catalog releases ship from MalibuAI/malibu-core. Each frozen script
        # answers --help/-h with the notice and exit 0, and refuses every other
        # mode (exit 1) before reading any environment or touching a host.
        notice = 'frozen; catalog releases ship from MalibuAI/malibu-core'
        scripts = SCRIPT.parent
        frozen = {
            'catalog-content-release.sh': ('--preflight', '--deploy', '--host-check', '--recover-pricing-txn'),
            'renew-autotune-static-feed.sh': ('--deploy', '--live', '--detach', '--recover-pricing-txn'),
            'resign-autotune-static.sh': ('--previous-release-dir', '--activate-artifact-feed'),
            'publish-native-mtp-revocations.sh': ('--deploy', '--start', '--revoked'),
        }
        for name, modes in frozen.items():
            script = scripts / name
            for flag in ('--help', '-h'):
                result = subprocess.run(['bash', str(script), flag], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, (name, flag, result.stderr))
                self.assertIn(f'{name}: {notice}', result.stdout, (name, flag))
            for mode in ('', *modes):
                args = [mode, 'x'] if mode else []
                result = subprocess.run(['bash', str(script), *args],
                                        env=dict(os.environ, CATALOG_CANARY_FEED_MAX_AGE_SECONDS='5m'),
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 1, (name, mode))
                self.assertIn(f'{name}: {notice}', result.stderr, (name, mode))
                self.assertEqual(result.stdout, '', (name, mode))

if __name__ == '__main__':
    unittest.main()
