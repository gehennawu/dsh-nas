"""Real local Git repositories; no production files, Docker or network."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ('caddy/Caddyfile', 'authelia/configuration.yml', 'authelia/users_database.yml')
PIN = 'ARG DSH_VERSION=0.4.0-alpha.2\n'


class UpdateScriptTests(unittest.TestCase):
    def run_cmd(self, *args, cwd=None, check=True):
        return subprocess.run(args, cwd=cwd or self.nas, env=self.env, text=True,
                              capture_output=True, check=check, timeout=20)

    def git(self, *args, cwd=None):
        return self.run_cmd('git', *args, cwd=cwd).stdout.strip()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.env = dict(HOME=str(root), PATH=os.defpath, GIT_CONFIG_NOSYSTEM='1',
                        GIT_AUTHOR_NAME='test', GIT_AUTHOR_EMAIL='test@example.invalid',
                        GIT_COMMITTER_NAME='test', GIT_COMMITTER_EMAIL='test@example.invalid')
        self.origin = root / 'origin'
        self.nas = root / 'nas'
        self.origin.mkdir()
        self.git('init', '-q', cwd=self.origin)
        self.git('symbolic-ref', 'HEAD', 'refs/heads/main', cwd=self.origin)
        shutil.copy2(ROOT / 'deploy.sh', self.origin / 'deploy.sh')
        for name in (*CONFIG, 'sample', 'other'):
            p = self.origin / name
            p.parent.mkdir(exist_ok=True)
            p.write_text('old\n')
        (self.origin / 'Dockerfile').write_text('ARG DSH_VERSION=0.1.0-rc.8\n')
        self.publish()
        self.git('clone', '-q', str(self.origin), str(self.nas), cwd=root)
        self.git('branch', '-m', 'nas-local')
        self.old = self.git('rev-parse', 'HEAD')
        (self.nas / 'Dockerfile').write_text(PIN)
        self.git('update-index', '--skip-worktree', *CONFIG)
        for name in (*CONFIG, 'caddy/Caddyfile.pwa-bak', '.env'):
            (self.nas / name).write_text('local only\n')
        for name in (*CONFIG, 'sample', 'new-file'):
            (self.origin / name).write_text('new\n')
        (self.origin / 'Dockerfile').write_text('# upstream\nARG DSH_VERSION=1.0.0\n')
        with (self.origin / 'deploy.sh').open('a') as f:
            f.write('\n# new script\n')
        self.publish()

    def publish(self):
        self.git('add', '.', cwd=self.origin)
        self.git('commit', '-qm', 'fixture', cwd=self.origin)
        self.target = self.git('rev-parse', 'HEAD', cwd=self.origin)

    def update(self, success):
        result = self.run_cmd('bash', './deploy.sh', 'update-script', check=False)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertEqual(self.git('rev-parse', 'HEAD'), self.target if success else self.old)
        for name in (*CONFIG, 'caddy/Caddyfile.pwa-bak', '.env'):
            self.assertEqual((self.nas / name).read_text(), 'local only\n')
        for name in CONFIG:
            self.assertTrue(self.git('ls-files', '-v', name).startswith('S '))
        return result

    def test_matches_staged_and_preserves_lock_and_configs(self):
        shutil.copy2(self.origin / 'deploy.sh', self.nas / 'deploy.sh')
        self.git('add', 'deploy.sh')
        self.update(True)
        self.assertEqual(self.git('write-tree'), self.git('rev-parse', 'HEAD^{tree}'))
        self.assertEqual((self.nas / 'Dockerfile').read_text(), '# upstream\n' + PIN)
        self.assertEqual((self.nas / 'sample').read_text(), 'new\n')
        self.assertIn('最新', self.update(True).stdout)

    def test_staged_conflict(self):
        (self.nas / 'sample').write_text('staged\n')
        self.git('add', 'sample')
        before = self.git('write-tree')
        self.update(False)
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN)
        self.assertEqual(self.git('write-tree'), before)

    def test_unstaged_conflict(self):
        (self.nas / 'sample').write_text('manual\n')
        self.update(False)
        self.assertEqual((self.nas / 'sample').read_text(), 'manual\n')
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN)

    def test_untracked_collision(self):
        (self.nas / 'new-file').write_text('mine\n')
        self.update(False)
        self.assertEqual((self.nas / 'new-file').read_text(), 'mine\n')
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN)

    def test_manual_docker_edits(self):
        (self.nas / 'Dockerfile').write_text(PIN + '# manual\n')
        self.update(False)
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN + '# manual\n')

    def test_ref_failure_restores_worktree_and_index(self):
        (self.nas / '.git/refs/heads/nas-local.lock').touch()
        before = self.git('write-tree')
        self.update(False)
        self.assertEqual(self.git('write-tree'), before)
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN)
        self.assertFalse((self.nas / 'new-file').exists())
        self.assertEqual((self.nas / 'sample').read_text(), 'old\n')
        self.assertEqual((self.nas / 'deploy.sh').read_bytes(), (ROOT / 'deploy.sh').read_bytes())

    def test_unmarked_config_preserved(self):
        self.git('update-index', '--no-skip-worktree', *CONFIG)
        self.update(True)

    def test_diverged_branch(self):
        self.git('commit', '--allow-empty', '-qm', 'local')
        self.old = self.git('rev-parse', 'HEAD')
        self.update(False)
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN)

    def test_missing_upstream_pin(self):
        (self.origin / 'Dockerfile').write_text('# unknown layout\n')
        self.publish()
        self.update(False)
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN)

    def test_only_templates_change(self):
        self.git('restore', '--source=' + self.old, '--worktree', '--', 'Dockerfile',
                 'sample', 'deploy.sh', 'new-file', cwd=self.origin)
        self.publish()
        self.update(True)
        self.assertEqual((self.nas / 'Dockerfile').read_text(), PIN)
