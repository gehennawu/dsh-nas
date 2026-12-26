"""Exercise the dsh Compose header budget with synthetic requests only."""
import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROBE = r'''
const http = require('node:http');
const server = http.createServer((req, res) => res.writeHead(200).end());
server.listen(0, '127.0.0.1', async () => {
  try {
    const statuses = [];
    for (const [length, size] of [[2226, 13700], [2796, 13700], [2796, 33000]]) {
      const options = {
        host: '127.0.0.1', port: server.address().port, agent: false,
        path: '/plugins/??'.padEnd(length, 'a'), headers: {'X-Test': 'x'.repeat(size)}
      };
      statuses.push(await new Promise((resolve, reject) => {
        http.get(options, res => {
          res.resume();
          resolve(res.statusCode);
        }).on('error', reject);
      }));
    }
    console.log(JSON.stringify(statuses));
  } finally { server.close(); }
});
'''


class HeaderBudgetTests(unittest.TestCase):
    def test_forward_auth_buffers_fit_combined_plugin_uri(self):
        compose = (ROOT / 'docker-compose.yml').read_text()
        auth = compose.split('\n  authelia:\n', 1)[1].split('\n    volumes:', 1)[0]
        for side in ('READ', 'WRITE'):
            self.assertIn(f'      - AUTHELIA_SERVER_BUFFERS_{side}=16384', auth.splitlines())

    @unittest.skipUnless(shutil.which('node'), 'Node.js required')
    def test_plugin_urls_fit_but_oversized_headers_still_fail(self):
        compose = (ROOT / 'docker-compose.yml').read_text()
        dsh = compose.split('\n  dsh:\n', 1)[1].split('\n    volumes:', 1)[0]
        options = re.findall(r'^      - NODE_OPTIONS=([^#\n]+)', dsh, re.M)
        self.assertLessEqual(len(options), 1)
        result = subprocess.run([shutil.which('node'), '-e', PROBE],
                                env={'NODE_OPTIONS': ''.join(options).strip()},
                                capture_output=True, text=True, timeout=10, check=True)
        self.assertEqual(json.loads(result.stdout), [200, 200, 431])
