#!/usr/bin/env python3
"""Cross-component regressions using real drivers and a strictly offline CLI."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tarfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / 'plugins/cc-codex-triage/scripts'
FAKE = '''#!/usr/bin/env python3
import json,os,pathlib,subprocess,sys,time
if '--version' in sys.argv: print('codex-cli test'); sys.exit(0)
sys.stdin.read()
pathlib.Path(os.environ['CALLS']).write_text(json.dumps(sys.argv))
if os.environ.get('CHILD'):
 subprocess.Popen([sys.executable,'-c',"import time,pathlib; time.sleep(3); pathlib.Path("+repr(os.environ['CHILD'])+").write_text('survived')"])
 pathlib.Path(os.environ['READY']).write_text(str(os.getpid()))
 time.sleep(30)
pathlib.Path(sys.argv[sys.argv.index('-o')+1]).write_text(os.environ.get('VERDICT','APPROVE')+'\\n')
print(json.dumps({'type':'thread.started','thread_id':'11111111-1111-4111-8111-111111111111'}))
print(json.dumps({'type':'turn.completed','usage':{'input_tokens':12,'output_tokens':3}}))
'''

# The Bash tool runs the user's shell, which on macOS is zsh.
SHELLS = [argv for argv in (['bash', '-c'], ['zsh', '-f', '-c']) if shutil.which(argv[0])]


def recipe(document, extra=''):
    """The first bash block of a command, with `extra` appended to its dispatch as the text says."""
    text = (SCRIPTS.parent/document).read_text().split('```bash\n', 1)[1].split('```', 1)[0]
    return text.replace(' <<<', f' {extra} <<<') if extra else text


class ProductIntegrity(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = self.root / 'repo'
        self.repo.mkdir()
        binary = self.root / 'bin'
        binary.mkdir()
        (binary / 'codex').write_text(FAKE)
        (binary / 'codex').chmod(0o755)
        self.env = dict(os.environ, PATH=str(binary)+':'+os.environ['PATH'],
                        CLAUDE_PROJECT_DIR=str(self.repo), CALLS=str(self.root/'calls'),
                        TMPDIR=str(self.root))
        for args in [('init','-q','-b','main'), ('config','user.name','test'),
                     ('config','user.email','test@example.invalid')]:
            self.git(*args)
        (self.repo/'spec.md').write_text('VALUE must be 1\n')
        (self.repo/'subject.py').write_text('VALUE = 1\n')
        self.git('add','spec.md','subject.py'); self.git('commit','-qm','base')
        self.base = self.git('rev-parse','HEAD').stdout.strip()
        (self.repo/'subject.py').write_text('VALUE = 2\n')
        self.git('commit','-qam','candidate')
        self.head = self.git('rev-parse','HEAD').stdout.strip()
        footer = self.run_cmd(['bash', SCRIPTS/'review-state.sh', 'footer', 'review']).stdout
        self.prompt = f'REQUIRED_REVIEW\nBASE_SHA: {self.base}\nCANDIDATE_SHA: {self.head}\nSPEC_PATH: spec.md\nReview the full candidate.\n{footer}'
        self.sd = self.repo/'.git/cc-codex-triage/threads'

    def run_cmd(self, args, prompt=None):
        return subprocess.run([str(x) for x in args], cwd=self.repo, env=self.env,
                              input=prompt, text=True, capture_output=True, timeout=20)

    def git(self, *args):
        p=self.run_cmd(['git',*args]); self.assertEqual(p.returncode,0,p.stderr); return p

    def gate(self, *args):
        return self.run_cmd(['bash',SCRIPTS/'review-state.sh',*args])

    def begin(self):
        p=self.gate('begin','review','--base',self.base,'--spec','spec.md','--cap','3')
        self.assertEqual(p.returncode,0,p.stderr)
        return re.search(r'claim=([a-f0-9]+)',p.stdout)[1]

    def dispatch(self, *args, prompt=None):
        return self.run_cmd(['bash',SCRIPTS/'codex-thread.sh','review',*args], prompt or self.prompt)

    def approve(self):
        claim=self.begin(); p=self.dispatch('--strict')
        self.assertEqual(p.returncode,0,p.stderr)
        p=self.gate('record','review',claim); self.assertEqual(p.returncode,0,p.stderr)
        self.assertEqual(self.gate('check','review').returncode,0)

    def test_first_claim_can_resume_after_interruption(self):
        hook = self.root/'interrupt.sh'
        hook.write_text('exit 92\n')
        args = ('begin', 'review', '--base', self.base, '--spec', 'spec.md', '--cap', '1')
        self.env['CC_REVIEW_STATE_TEST_AFTER_LOOP_HOOK'] = str(hook)
        self.assertEqual(self.gate(*args).returncode, 92)
        del self.env['CC_REVIEW_STATE_TEST_AFTER_LOOP_HOOK']
        # The journal alone survives a crash before the first loop rename.
        (self.sd/'review.review-loop').unlink()
        retry = self.gate(*args[:-2])
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertIn('attempt=1/1', retry.stdout)
        self.assertIn('PENDING', self.gate(*args).stderr)

    def test_default_seven_and_repeated_renewal(self):
        args = ('begin', 'review', '--base', self.base, '--spec', 'spec.md')
        self.env['VERDICT'] = 'subject.py:1 fix this\nREQUEST_CHANGES'
        for renewal in (1, 2):
            # The second renewal is the owner's own call and says so; the first may name anyone.
            owner = "Иван (on-call), #14" if renewal == 1 else "owner: Иван (on-call), #14"
            for n in range(1, 8):
                claim = self.gate(*args)
                self.assertIn(f'attempt={n}/7', claim.stdout, claim.stderr)
                self.assertEqual(self.dispatch().returncode, 0)
                self.assertEqual(self.gate('record', 'review', re.search(r'claim=(\w+)', claim.stdout)[1]).returncode, 10)
            self.assertIn('CAP_REACHED', self.gate(*args).stderr)
            renewed = self.gate('renew', 'review', '--by', owner)
            self.assertEqual(renewed.returncode, 0, renewed.stderr)
            self.assertTrue(renewed.stdout.startswith('RENEWED review:'), renewed.stdout)
            loop = (self.sd/'review.review-loop').read_text()
            self.assertIn(f'renewals={renewal}\n', loop)
            self.assertIn(f'renewed_by={owner}\n', loop)
            self.assertEqual(self.gate('advisory-check', 'review').returncode, 10)
        claim = self.gate(*args)
        self.assertIn('attempt=1/7', claim.stdout, claim.stderr)

    def test_missing_loop_cannot_reissue_rounds(self):
        token = self.begin()
        self.env['VERDICT'] = 'REQUEST_CHANGES'
        self.assertEqual(self.dispatch().returncode, 0)
        self.assertIn('NO_FINDINGS', self.gate('record', 'review', token).stderr)
        (self.sd/'review.review-loop').unlink()
        retry = self.gate('begin', 'review', '--base', self.base, '--spec', 'spec.md')
        self.assertIn('INVALID_CLAIM_STATE', retry.stderr)
        self.assertFalse((self.sd/'review.review-loop').exists())

    def test_finding_locations_preserve_unicode_and_ignore_numeric_endpoints(self):
        record = self.root/'reply.log'
        (self.repo/'café').write_text('menu\n')
        self.git('add', 'café'); self.git('commit', '-qm', 'menu')
        for reply, expected in [('café:1', 0), ('cafe\u0301:1', 0), ('Could not connect to 127.0.0.1:5432.', 10)]:
            with self.subTest(reply=reply):
                record.write_text(f'REPLY:\n  {reply}\n  REQUEST_CHANGES\n---\n')
                output = self.run_cmd(['python3', SCRIPTS/'finding-location.py', record, 'HEAD'])
                self.assertEqual(output.returncode, expected, output.stderr)

    def test_default_review_name_keeps_legacy_contract(self):
        self.git('checkout', '-qb', 'feature/billing')
        old = 'review-feature-billing'
        args = ('--base', self.base, '--spec', 'spec.md')
        result = self.gate('begin', old, *args, '--cap', '1')
        token = re.search(r'claim=(\w+)', result.stdout)[1]
        self.env['VERDICT'] = 'subject.py:1 fix\nREQUEST_CHANGES'
        self.assertEqual(self.run_cmd([SCRIPTS/'codex-thread.sh', old], self.prompt).returncode, 0)
        self.assertIn('CAP_REACHED', self.gate('record', old, token).stderr)
        name = self.run_cmd([SCRIPTS/'thread-name.sh', 'review'])
        self.assertEqual(name.stdout.strip(), old, name.stderr)
        self.assertIn('CAP_REACHED', self.gate('begin', name.stdout.strip(), *args).stderr)
        self.git('checkout', '-qb', 'feature-billing')
        ambiguous = self.run_cmd([SCRIPTS/'thread-name.sh', 'review'])
        self.assertEqual((ambiguous.returncode, ambiguous.stdout), (8, ''))
        self.assertIn(old, ambiguous.stderr)

    def test_seventh_round_can_approve_and_older_cap_stays_pinned(self):
        args = ('--base', self.base, '--spec', 'spec.md')
        for cap in ['0','8']:
            self.assertEqual(self.gate('begin', 'bad', *args, '--cap', cap).returncode, 1)
        for cap in [3, 5, 6, 7]:
            thread = 'cap-' + str(cap)
            claim = self.gate('begin', thread, *args, '--cap', str(cap))
            token = re.search(r'claim=(\w+)', claim.stdout)[1]
            self.assertIn('ABORTED', self.gate('abort', thread, 'dispatch-failure', token).stderr)
            rounds = cap if cap in (3, 7) else 1
            for n in range(1, rounds+1):
                claim = self.gate('begin', thread, *args)
                self.assertIn(f'attempt={n}/{cap}', claim.stdout)
                self.env['VERDICT'] = 'APPROVE' if n == 7 or cap in (5, 6) else 'subject.py:1 finding\nREQUEST_CHANGES'
                result = self.run_cmd([SCRIPTS/'codex-thread.sh', thread], self.prompt)
                self.assertEqual(result.returncode, 0, result.stderr)
                token = re.search(r'claim=(\w+)', claim.stdout)[1]
                self.gate('record', thread, token)
            if cap == 3:
                self.assertIn('CAP_REACHED', self.gate('begin', thread, *args).stderr)
            else:
                self.assertEqual(self.gate('check', thread).returncode, 0)
            # One contract per base and spec: the next cap needs this thread retired.
            self.assertEqual(self.gate('reset', thread).returncode, 0)

    def test_no_findings_returns_the_attempt(self):
        args = ('begin', 'review', '--base', self.base, '--spec', 'spec.md', '--cap', '1')
        self.env['VERDICT'] = 'REQUEST_CHANGES'
        claim = self.gate(*args)
        self.assertEqual(self.dispatch().returncode, 0)
        self.assertIn('NO_FINDINGS', self.gate('record', 'review', re.search(r'claim=(\w+)', claim.stdout)[1]).stderr)
        for script in ['codex-thread.sh', 'dispatch.sh']:
            refused = self.run_cmd([SCRIPTS/script, 'review'], 'follow up')
            self.assertEqual(refused.returncode, 10, refused.stderr)
            self.assertIn('REQUIRED_THREAD_RESERVED', refused.stderr)
        self.assertEqual(self.gate('mode', 'review').stdout.strip(), 'required')
        again = self.gate(*args)
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertIn('attempt=1/1', again.stdout)

    def test_watch_handoff_keeps_worker_and_stdout(self):
        barrier = self.root/'release'
        calls = self.root/'launches'
        program = FAKE.replace('sys.stdin.read()', """sys.stdin.read()
with open(os.environ['LAUNCHES'], 'a') as out: print('call', file=out)
while not pathlib.Path(os.environ['RELEASE']).exists(): time.sleep(.05)""")
        (self.root/'bin/codex').write_text(program)
        self.env.update(CC_DISPATCH_WAIT='0', CC_DETACH_WATCH_TIMEOUT='0',
                        LAUNCHES=str(calls), RELEASE=str(barrier), VERDICT='first line\nsecond line')
        route = [SCRIPTS/'dispatch.sh']
        try:
            start = self.run_cmd([*route, 'slow'], 'question')
            self.assertEqual((start.returncode, start.stdout), (20, ''), start.stderr)
            pid, offset = re.search(r'--watch slow (\d+) (\d+)', start.stderr).groups()
            watch = [*route, '--watch', 'slow', pid, offset]
            waiting = self.run_cmd(watch)
            self.assertEqual((waiting.returncode, waiting.stdout), (20, ''), waiting.stderr)
        finally:
            barrier.touch()
        self.env['CC_DETACH_WATCH_TIMEOUT'] = '10'
        landed = self.run_cmd(watch)
        self.assertEqual(landed.returncode, 0, landed.stderr)
        self.assertEqual(landed.stdout, self.env['VERDICT']+'\n')
        self.assertEqual(calls.read_text().splitlines(), ['call'])
        unknown = self.run_cmd([*route, '--watch', 'slow', '999999999', offset])
        self.assertEqual((unknown.returncode, unknown.stdout), (21, ''))
        for rc in (3, 4, 5):
            (self.sd/'slow.detach-status').write_text(f'pid={pid}\nrc={rc}\n')
            failed = self.run_cmd(watch)
            self.assertEqual((failed.returncode, failed.stdout), (rc, ''))
            self.assertIn('FAILED', failed.stderr)

    def test_wrapper_preserves_preflight_diagnostics(self):
        self.begin()
        route = [SCRIPTS/'dispatch.sh', 'review']
        wrong = self.run_cmd(route, 'incorrect header')
        self.assertEqual(wrong.returncode, 14)
        self.assertIn('nothing was dispatched', wrong.stderr)
        (self.sd/'review.active').write_text(str(os.getpid()))
        busy = self.run_cmd(route, self.prompt)
        self.assertEqual(busy.returncode, 10)
        self.assertNotIn('nothing was dispatched', busy.stderr)
        self.env['CLAUDE_PROJECT_DIR'] = str(self.root/'missing')
        invalid = self.run_cmd(route, self.prompt)
        self.assertEqual(invalid.returncode, 7)
        self.assertNotIn('nothing was dispatched', invalid.stderr)
        self.assertFalse((self.root/'calls').exists())

    def test_record_keeps_the_reply_when_parser_is_unavailable(self):
        claim = self.begin()
        self.env['VERDICT'] = 'subject.py:1 finding\nREQUEST_CHANGES'
        self.assertEqual(self.dispatch().returncode, 0)
        broken = self.root/'bin/python3'
        broken.write_text('#!/bin/sh\nexit 127\n')
        broken.chmod(0o755)
        result = self.gate('record', 'review', claim)
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertIn('status=PENDING', (self.sd/'review.review-state').read_text())
        broken.unlink()
        self.assertIn('REQUEST_CHANGES', self.gate('record', 'review', claim).stderr)

    def test_failed_first_dispatch_keeps_a_resolvable_contract(self):
        args = ('begin', 'review', '--base', self.base, '--spec', 'spec.md', '--cap', '1')
        claim = self.gate(*args)
        token = re.search(r'claim=(\w+)', claim.stdout)[1]
        binary = self.root/'bin/codex'
        binary.write_text(FAKE.replace('sys.stdin.read()', 'sys.stdin.read(); sys.exit(3)'))
        self.assertEqual(self.dispatch().returncode, 3)
        self.assertIn('ABORTED', self.gate('abort', 'review', 'dispatch-failure', token).stderr)
        again = self.gate(*args)
        self.assertIn('attempt=1/1', again.stdout, again.stderr)
        self.assertFalse((self.sd/'review.id').exists())
        result = self.run_cmd([SCRIPTS/'thread-index.sh', '--resolve'])
        self.assertEqual(result.stdout.strip(), 'review', result.stderr)

    def test_reply_resumes_known_plan_and_status_shows_log_activity(self):
        self.assertEqual(self.dispatch().returncode, 0)
        name = 'plan-legacy'
        self.env.update(CLAUDE_PLUGIN_ROOT=str(SCRIPTS.parent), THREAD=name, ONESHOT='',
                        PROMPT='Review the design', REPLY_TEXT='Here is the clarification')
        self.assertEqual(self.run_cmd(['bash','-c',recipe('commands/plan.md')]).returncode, 0)
        self.assertEqual(self.run_cmd([SCRIPTS/'thread-index.sh','--resolve',name]).stdout.strip(), name)
        self.assertEqual(self.run_cmd(['bash','-c',recipe('commands/reply.md')]).returncode, 0)
        self.assertEqual((self.sd/'review.rounds').read_text().strip(), '1')
        self.assertEqual((self.sd/(name+'.rounds')).read_text().strip(), '2')
        os.utime(self.sd/(name+'.id'), (946684800, 946684800))
        os.utime(self.sd/(name+'.log'), (1577836800, 1577836800))
        for script in ['thread-index.sh', 'status.sh']:
            rows = self.run_cmd([SCRIPTS/script]).stdout.splitlines()
            row = next(r for r in rows if name in r)
            self.assertRegex(row, '2019|2020')

    def test_changed_input_never_reaches_callee_or_earns_approval(self):
        claim=self.begin()
        (self.repo/'subject.py').write_text('VALUE = 1\n')
        self.assertNotEqual(self.dispatch('--strict').returncode,0)
        self.assertFalse((self.root/'calls').exists())
        (self.repo/'subject.py').write_text('VALUE = 2\n')
        self.assertNotEqual(self.gate('record','review',claim).returncode,0)
        self.assertNotEqual(self.gate('check','review').returncode,0)

    def test_later_negative_reply_revokes_approval_preserving_history(self):
        self.approve(); session=(self.sd/'review.id').read_text()
        self.assertEqual(self.dispatch('--require-existing', prompt='ordinary reply').returncode, 10)
        self.assertEqual(self.gate('check', 'review').returncode, 0)
        claim=self.begin()
        self.env['VERDICT']='subject.py:1 finding\nREQUEST_CHANGES'
        p=self.dispatch('--require-existing')
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertIn('REQUEST_CHANGES',p.stdout)
        self.assertEqual(self.gate('record','review',claim).returncode,10)
        self.assertNotEqual(self.gate('check','review').returncode,0)
        self.assertEqual((self.sd/'review.id').read_text(),session)
        self.assertIn('APPROVE',(self.sd/'review.log').read_text())
        self.assertIn('REQUEST_CHANGES',(self.sd/'review.log').read_text())

    def test_branch_and_detached_names_are_distinct(self):
        names = []
        for branch in ['feature/billing', 'feature-billing', 'detached']:
            self.git('checkout', '-qb', branch)
            names.append(self.run_cmd([SCRIPTS/'thread-name.sh', 'plan']).stdout.strip())
        for sha in [self.base, self.head]:
            self.git('checkout', '--detach', sha)
            names.append(self.run_cmd([SCRIPTS/'thread-name.sh', 'plan']).stdout.strip())
        self.assertEqual(len(set(names)), 5, names)

    def test_first_lease_status_and_reply_choice(self):
        self.sd.mkdir(parents=True)
        (self.sd/'ask.active').write_text(str(os.getpid()))
        (self.sd/'dead.active').write_text('999999999')
        for script in ['thread-index.sh', 'status.sh']:
            result = self.run_cmd([SCRIPTS/script])
            self.assertIn('ask', result.stdout)
            self.assertNotIn('dead', result.stdout)
        (self.sd/'ask.active').unlink()
        self.assertEqual(self.run_cmd([SCRIPTS/'codex-thread.sh', 'ask'], 'question').returncode, 0)
        def resolve(*names):
            return self.run_cmd([SCRIPTS/'thread-index.sh', '--resolve', *names])
        self.assertEqual(resolve().stdout.strip(), 'ask')
        self.assertEqual(self.dispatch().returncode, 0)
        self.assertEqual(resolve().returncode, 8)
        self.assertEqual(resolve('ask').stdout.strip(), 'ask')
        self.assertEqual(resolve('missing').returncode, 6)
        self.assertEqual(self.run_cmd([SCRIPTS/'codex-thread.sh', '.legacy-topic'], 'history').returncode, 0)
        self.assertEqual(resolve('.legacy-topic').stdout.strip(), '.legacy-topic')

    def test_controls_apply_to_resumed_conversation(self):
        self.assertEqual(self.dispatch().returncode,0)
        p=self.dispatch('--read-only','--model','test-model','--effort','high')
        self.assertEqual(p.returncode,0,p.stderr)
        args=json.loads((self.root/'calls').read_text())
        for flag,value in [('-s','read-only'),('-m','test-model'),('-c','model_reasoning_effort=high')]:
            self.assertEqual(args[args.index(flag)+1],value)
            self.assertLess(args.index(flag),args.index('resume'))
        usage=json.loads((self.sd/'review.last-usage.json').read_text())
        self.assertEqual(usage['model_requested'],'test-model')
        self.assertEqual(usage['effort_requested'],'high')
        self.assertEqual(usage['usage']['input_tokens'],12)
        self.assertIsNone(usage['cost_usd'])

    def test_cancellation_stops_grandchild(self):
        marker=self.root/'child';ready=self.root/'ready'
        self.env.update(CHILD=str(marker),READY=str(ready))
        with open(self.root/'out','w') as out:
            p=subprocess.Popen(['bash',str(SCRIPTS/'codex-thread.sh'),'review'],cwd=self.repo,
                               env=self.env,stdin=subprocess.PIPE,stdout=out,stderr=out,text=True)
            p.stdin.write('offline cancellation test\n');p.stdin.close()
            deadline=time.monotonic()+8
            while not ready.exists() and time.monotonic()<deadline: time.sleep(.05)
            self.assertTrue(ready.exists())
            p.terminate();self.assertEqual(p.wait(timeout=8),143)
        time.sleep(3.2)
        self.assertFalse(marker.exists(),'callee grandchild survived cancellation')
        self.assertFalse((self.sd/'review.active').exists())

    def test_unusable_python_fails_before_dispatch_or_state_changes(self):
        self.approve()
        before = {p.name: p.read_bytes() for p in self.sd.iterdir()}
        (self.root/'calls').unlink()
        interpreter = self.root/'bin/python3'
        interpreter.write_text('#!/bin/sh\necho "broken interpreter" >&2\nexit 127\n')
        interpreter.chmod(0o755)
        for flags in [(), ('--oneshot',), ('--detach',)]:
            with self.subTest(flags=flags):
                p = self.dispatch(*flags)
                self.assertEqual(p.returncode, 2, p.stderr)
                self.assertIn('Python 3.8+', p.stderr)
                self.assertNotIn('codex exec FAILED', p.stderr)
                self.assertFalse((self.root/'calls').exists())
                self.assertEqual({p.name: p.read_bytes() for p in self.sd.iterdir()}, before)
        p = self.run_cmd(['bash', SCRIPTS/'codex-thread.sh', 'fresh'], 'hello')
        self.assertEqual(p.returncode, 2, p.stderr)
        self.assertEqual({p.name: p.read_bytes() for p in self.sd.iterdir()}, before)
        # The long-call wrapper must not retry the same missing dependency.
        self.env['PY_PROBES'] = str(self.root/'python-probes')
        interpreter.write_text('#!/bin/sh\necho probe >> "$PY_PROBES"\nexit 127\n')
        p = self.run_cmd(['bash', SCRIPTS/'dispatch.sh', 'runtime-check'], self.prompt)
        self.assertEqual(p.returncode, 2, p.stderr)
        self.assertEqual((self.root/'python-probes').read_text().splitlines(), ['probe'])
        self.assertEqual({p.name: p.read_bytes() for p in self.sd.iterdir()}, before)
        # Git-local maintenance needs no reviewer runtime and remains available.
        self.assertEqual(self.dispatch('--reset-only').returncode, 0)

    def test_driver_checks_the_claim_again_under_the_lease(self):
        token = self.begin()
        self.assertEqual(self.dispatch('--strict').returncode, 0)
        second = self.dispatch('--strict')
        self.assertEqual(second.returncode, 10, second.stderr)
        self.assertIn('ROUND_COMPLETED', second.stderr)
        self.assertEqual((self.sd/'review.rounds').read_text().strip(), '1')
        self.assertEqual(self.gate('record', 'review', token).returncode, 0)

    def test_approval_publication_is_retryable(self):
        token = self.begin()
        self.assertEqual(self.dispatch('--strict').returncode, 0)
        shim = self.root/'bin/mv'
        shim.write_text('#!/bin/bash\ncase "$*" in *review.approved) exit 1 ;; esac\nexec /bin/mv "$@"\n')
        shim.chmod(0o755)
        self.assertEqual(self.gate('record', 'review', token).returncode, 7)
        self.assertEqual(self.gate('check', 'review').returncode, 10)
        shim.unlink()
        self.assertEqual(self.gate('record', 'review', token).returncode, 0)
        self.assertEqual(self.gate('check', 'review').returncode, 0)

    def test_strict_rejection_records_incomplete_receipt_without_approval(self):
        claim = self.begin()
        (self.root/'bin/codex').write_text(FAKE.replace('sys.stdin.read()',
            "sys.stdin.read()\npathlib.Path('subject.py').write_text('VALUE = 3\\n')"))
        p = self.dispatch('--strict')
        self.assertEqual(p.returncode, 5, p.stderr)
        self.assertIn('status=started', (self.sd/'review.dispatch-receipt').read_text())
        (self.repo/'subject.py').write_text('VALUE = 2\n')
        p = self.gate('abort', 'review', 'dispatch-failure', claim)
        self.assertEqual(p.returncode, 10, p.stderr)
        self.assertIn('ROUND_COMPLETED', p.stderr)
        p = self.gate('record', 'review', claim)
        self.assertEqual(p.returncode, 11, p.stderr)
        self.assertIn('dispatch_incomplete', p.stderr)
        self.assertNotEqual(self.gate('check', 'review').returncode, 0)

    def test_corrupt_claim_does_not_destroy_the_loop_and_saved_state_can_recover(self):
        claim = self.begin()
        candidate = self.sd/'review.candidate'
        saved = candidate.read_text()
        loop = (self.sd/'review.review-loop').read_bytes()
        candidate.write_text(saved.replace(claim, 'not-a-valid-token'))
        p = self.gate('record', 'review', claim)
        self.assertEqual(p.returncode, 10, p.stderr)
        self.assertIn('INVALID_CLAIM_STATE', p.stderr)
        self.assertEqual((self.sd/'review.review-loop').read_bytes(), loop)
        self.assertNotEqual(self.gate('check', 'review').returncode, 0)
        # Restore a known intact snapshot, rather than inventing replacement fields.
        candidate.write_text(saved)
        self.assertEqual(self.dispatch('--strict').returncode, 0)
        self.assertEqual(self.gate('record', 'review', claim).returncode, 0)
        self.assertEqual(self.gate('check', 'review').returncode, 0)
        self.assertEqual((self.sd/'review.review-loop').read_bytes(), loop)

    def test_standalone_maintenance_reports_broken_python_without_touching_state(self):
        context = self.root/'standalone'; context.mkdir()
        self.env.update(CLAUDE_PROJECT_DIR=str(context), XDG_STATE_HOME=str(self.root/'state'))
        self.assertEqual(self.dispatch().returncode, 0)
        p = self.run_cmd(['bash', SCRIPTS/'state-dir.sh', '--read-only'])
        self.assertEqual(p.returncode, 0, p.stderr)
        state = Path(p.stdout.strip())
        before = {p.name: p.read_bytes() for p in state.iterdir()}
        (self.root/'calls').unlink()
        interpreter = self.root/'bin/python3'
        interpreter.write_text('#!/bin/sh\necho "broken interpreter" >&2\nexit 127\n')
        interpreter.chmod(0o755)
        for script, args in [('codex-thread.sh', ['review', '--reset-only']),
                             ('status.sh', []), ('thread-index.sh', []),
                             ('state-dir.sh', ['--read-only'])]:
            with self.subTest(script=script):
                p = self.run_cmd(['bash', SCRIPTS/script, *args])
                self.assertEqual(p.returncode, 2, p.stderr)
                self.assertIn('Python', p.stderr)
                self.assertIn('standalone thread state', p.stderr)
                self.assertFalse((self.root/'calls').exists())
                self.assertEqual({p.name: p.read_bytes() for p in state.iterdir()}, before)
                self.assertEqual(list(context.iterdir()), [])

    def test_complete_receipt_for_another_claim_remains_mismatched(self):
        claim = self.begin()
        self.assertEqual(self.dispatch('--strict').returncode, 0)
        receipt = self.sd/'review.dispatch-receipt'
        receipt.write_text(receipt.read_text().replace(claim, '0'*len(claim)))
        p = self.gate('record', 'review', claim)
        self.assertEqual(p.returncode, 11, p.stderr)
        self.assertIn('dispatch_candidate_mismatch', p.stderr)
        self.assertNotEqual(self.gate('check', 'review').returncode, 0)

    def test_status_reports_retained_archives_without_changing_them(self):
        self.assertEqual(self.dispatch().returncode, 0)
        self.assertEqual(self.dispatch('--reset-only').returncode, 0)
        archives = list(self.sd.glob('review.archive.*'))
        self.assertEqual(len(archives), 1)
        before = {p.name: p.read_bytes() for p in self.sd.iterdir()}
        p = self.run_cmd(['bash', SCRIPTS/'status.sh'])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn(f'Archives: 1 file(s), {archives[0].stat().st_size} bytes', p.stdout)
        self.assertIn(str(self.sd), p.stdout)
        self.assertEqual({p.name: p.read_bytes() for p in self.sd.iterdir()}, before)


    def test_research_recipe_preserves_search_read_only_and_conversation(self):
        self.git('checkout','-qb','feature/research')
        self.env.update(CLAUDE_PLUGIN_ROOT=str(SCRIPTS.parent),PROMPT='Compare recovery approaches.',
                        VERDICT='Recommendation with sources; no review verdict.')
        for resumed in [False,True]:
            p=self.run_cmd(['bash','-c',recipe('commands/research.md')])
            self.assertEqual(p.returncode,0,p.stderr)
            args=json.loads((self.root/'calls').read_text())
            self.assertIn('web_search="live"',args)
            self.assertEqual(args[args.index('-s')+1],'read-only')
            self.assertEqual('resume' in args,resumed)
            if resumed:
                self.assertLess(args.index('web_search="live"'),args.index('resume'))
            self.assertIn('Recommendation with sources',p.stdout)
        thread=self.run_cmd([SCRIPTS/'thread-name.sh', 'research']).stdout.strip()
        self.assertEqual((self.sd/(thread+'.rounds')).read_text().strip(),'2')
        self.assertTrue((self.sd/(thread+'.id')).is_file())
        self.assertFalse((self.sd/(thread+'.candidate')).exists())
        self.assertFalse((self.sd/(thread+'.approved')).exists())
        self.assertEqual(self.git('status','--porcelain').stdout,'')

    def test_every_dispatch_recipe_runs_in_the_users_shell(self):
        # The published recipe is the producer; the fake CLI's recorded argv is the checker.
        self.git('checkout','-qb','feature/controls')
        self.env.update(CLAUDE_PLUGIN_ROOT=str(SCRIPTS.parent), ONESHOT='', BACKGROUND='',
                        **dict.fromkeys(('PROMPT','QUESTION','OPENING','REPLY_TEXT'),'Compare approaches.'))
        for shell in SHELLS:
            for command in ('ask','plan','review','research','debate','thread','reply'):
                with self.subTest(shell=shell[0], command=command):
                    self.env['THREAD'] = 'controls' if command == 'reply' else f'{command}-{shell[0]}'
                    if command == 'reply':
                        self.run_cmd(['bash',SCRIPTS/'codex-thread.sh','controls'],'open')
                    p=self.run_cmd([*shell,recipe(f'commands/{command}.md')])
                    self.assertEqual(p.returncode,0,p.stderr)
                    args=json.loads((self.root/'calls').read_text())
                    self.assertNotIn('-m',args)
                    self.assertFalse(any(a.startswith('model_reasoning_effort=') for a in args))
                    p=self.run_cmd([*shell,recipe(f'commands/{command}.md','--model test-model --effort high')])
                    self.assertEqual(p.returncode,0,p.stderr)
                    args=json.loads((self.root/'calls').read_text())
                    self.assertEqual(args[args.index('-m')+1],'test-model')
                    self.assertIn('model_reasoning_effort=high',args)
                    self.assertLess(args.index('-m'),args.index('resume'))
                    self.run_cmd(['bash',SCRIPTS/'codex-thread.sh','controls','--reset-only'])

    def test_required_review_recipes_run_in_the_users_shell(self):
        steps=(SCRIPTS.parent/'skills/codex-triage/references/required-review.md').read_text().split('## Outcomes')[0]
        begin,dispatch,abort,record=[b.split('```',1)[0] for b in steps.split('```bash\n')[1:]]
        for shell in SHELLS:
            with self.subTest(shell=shell[0]):
                self.env.update(CLAUDE_PLUGIN_ROOT=str(SCRIPTS.parent),THREAD=f'review-{shell[0]}',BASE=self.base,
                                SPEC_PATH='spec.md',PROMPT='Review the full candidate.')
                def claim():
                    p=self.run_cmd([*shell,begin.rstrip()+' --cap 3'])
                    self.assertEqual(p.returncode,0,p.stderr)
                    self.assertIn('attempt=1/3',p.stdout)
                    self.env['CLAIM_TOKEN']=re.search(r'claim=([a-f0-9]+)',p.stdout)[1]
                claim()
                p=self.run_cmd([*shell,abort]); self.assertIn('ABORTED',p.stderr)
                claim()
                p=self.run_cmd([*shell,dispatch]); self.assertEqual(p.returncode,0,p.stderr)
                p=self.run_cmd([*shell,record]); self.assertEqual(p.returncode,0,p.stderr)
                self.assertIn('CC_CODEX_REQUIRED_REVIEW APPROVE',p.stdout)
                self.gate('reset',self.env['THREAD'])

    def test_research_recipe_leaves_required_thread_approval_untouched(self):
        self.approve()
        prior=(self.root/'calls').read_bytes()
        self.env.update(CLAUDE_PLUGIN_ROOT=str(SCRIPTS.parent),THREAD='review',PROMPT='Research a question.')
        p=self.run_cmd(['bash','-c',recipe('commands/research.md')])
        self.assertNotEqual(p.returncode,0)
        self.assertEqual((self.root/'calls').read_bytes(),prior)
        self.assertEqual(self.gate('check','review').returncode,0)

    def test_standalone_research_resume_inspect_and_reset(self):
        context=self.root/'general-research'; context.mkdir()
        self.env.update(CLAUDE_PROJECT_DIR=str(context),XDG_STATE_HOME=str(self.root/'state'),
                        CLAUDE_PLUGIN_ROOT=str(SCRIPTS.parent),PROMPT='Research an unrelated general question.',
                        VERDICT='Evidence and limitations.')
        for resumed in [False,True]:
            p=self.run_cmd(['bash','-c',recipe('commands/research.md')])
            self.assertEqual(p.returncode,0,p.stderr)
            args=json.loads((self.root/'calls').read_text())
            self.assertIn('--skip-git-repo-check',args)
            self.assertEqual('resume' in args,resumed)
            self.assertEqual(Path(args[args.index('-C')+1]).resolve(),context.resolve())
        state=self.run_cmd(['bash',SCRIPTS/'state-dir.sh','--read-only'])
        self.assertEqual(state.returncode,0,state.stderr)
        self.sd=Path(state.stdout.strip());thread='research-general-research'
        for script in ['thread-index.sh','status.sh']:
            p=self.run_cmd(['bash',SCRIPTS/script])
            self.assertEqual(p.returncode,0,p.stderr); self.assertIn(thread,p.stdout)
        required=self.gate('begin',thread,'--base','HEAD','--spec','spec.md','--cap','3')
        self.assertEqual(required.returncode,7)
        self.assertIn('required review needs a Git repository',required.stderr)
        p=self.run_cmd(['bash',SCRIPTS/'codex-thread.sh',thread,'--reset-only'])
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertFalse((self.sd/(thread+'.id')).exists())
        self.assertEqual(len(list(self.sd.glob(thread+'.archive.*'))),1)
        self.assertEqual(list(context.iterdir()),[])
        self.env['CLAUDE_PROJECT_DIR']=str(self.root)
        other=self.run_cmd(['bash',SCRIPTS/'state-dir.sh','--read-only'])
        self.assertNotEqual(other.stdout,state.stdout)
        self.assertFalse(Path(other.stdout.strip()).exists())

    def test_debate_recipe_runs_outside_git(self):
        context=self.root/'general-debate';context.mkdir()
        self.env.update(CLAUDE_PROJECT_DIR=str(context),XDG_STATE_HOME=str(self.root/'state'),
                        CLAUDE_PLUGIN_ROOT=str(SCRIPTS.parent),THREAD='debate-topic',OPENING='Compare these positions.')
        p=self.run_cmd(['bash','-c',recipe('commands/debate.md',"--topic 'Two options'")]);self.assertEqual(p.returncode,0,p.stderr)
        args=json.loads((self.root/'calls').read_text())
        index = self.run_cmd([SCRIPTS/'thread-index.sh', '--tsv'])
        self.assertIn('debate-topic\tTwo options\t1\t', index.stdout)
        self.assertIn('--skip-git-repo-check',args)
        self.assertEqual(args[args.index('-s')+1],'read-only')
        self.assertEqual(list(context.iterdir()),[])

    def test_reset_archives_session_and_log_before_clearing(self):
        self.approve()
        session=(self.sd/'review.id').read_bytes()
        log=(self.sd/'review.log').read_bytes()
        p=self.run_cmd(['bash',SCRIPTS/'codex-thread.sh','review','--reset-only'])
        self.assertEqual(p.returncode,0,p.stderr)
        archives=list(self.sd.glob('review.archive.*'))
        self.assertEqual(len(archives),1)
        self.assertTrue(archives[0].is_file())
        with tarfile.open(archives[0]) as archive:
            self.assertEqual(archive.extractfile('review.id').read(),session)
            self.assertEqual(archive.extractfile('review.log').read(),log)
        self.assertFalse((self.sd/'review.id').exists())
        self.assertNotEqual(self.gate('check','review').returncode,0)


class Workflows(unittest.TestCase):
    # Not a YAML parser: a step's one-line keys and a literal `run: |` body. Any other block scalar
    # (folded `>`, a block `if:`) is refused rather than read wrongly.
    @staticmethod
    def fields(block):
        lines=(' '*8+block).split('\n')
        found={}
        for i,line in enumerate(lines):
            key=re.fullmatch(r' {8}(\w[\w-]*): (.*)',line)
            if not key:
                continue
            value=key[2].strip()
            if value[:1] in ('|','>'):
                if (key[1],value)!=('run','|'):
                    found.setdefault('unsupported',[]).append(f'{key[1]}: {value}')
                body=[]
                for more in lines[i+1:]:
                    if more.strip() and not more.startswith(' '*9):
                        break
                    body.append(more.strip())
                value='\n'.join(body).strip()
            found[key[1]]=value
        return found

    @classmethod
    def jobs(cls,text):
        for job in re.split(r'(?m)^ {4}steps:\n',text)[1:]:
            blocks=re.split(r'(?m)^ {6}- ',re.split(r'(?m)^ {0,3}\S',job,maxsplit=1)[0])[1:]
            yield [cls.fields(block) for block in blocks]

    def test_every_job_running_the_suite_installs_one_claude_cli_first(self):
        pins={}
        for f in sorted((SCRIPTS.parents[2]/'.github/workflows').glob('*.yml')):
            for n,steps in enumerate(self.jobs(f.read_text())):
                for step in steps:
                    self.assertNotIn('unsupported',step,f'{f.name}: write {step.get("unsupported")} as one line or `run: |`')
                suite=[i for i,step in enumerate(steps) if 'bash tests/run.sh' in step.get('run','').splitlines()]
                if not suite:
                    continue
                install=[step for step in steps[:suite[0]]
                         if re.fullmatch(r'npm install -g @anthropic-ai/claude-code@\S+',step.get('run',''))]
                self.assertEqual(len(install),1,f'{f.name} must install the Claude Code CLI once before the suite')
                self.assertEqual(install[0].get('if'),steps[suite[0]].get('if'),f'{f.name} must install whenever the suite runs')
                pins[f.name,n]=install[0]['run'].rsplit('@',1)[1]
        self.assertGreaterEqual(len({name for name,_ in pins}),2,pins)
        self.assertEqual(len(set(pins.values())),1,pins)

if __name__ == '__main__':
    unittest.main()
