"""Guard the PHP version and Composer phases that broke the daily images."""

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def cms_vips_matches_base(source):
    version = re.search(r'^FROM\s+\S+:deb-php([\d.]+)$', source, re.MULTILINE)[1]
    packages = re.findall(r'^\s+(php\S*-vips)\s+\\$', source, re.MULTILINE)
    return packages == [f'php{version}-vips']


class DailyPhpToolsTest(unittest.TestCase):
    def test_cms_vips_keeps_php_alternative_on_base_version(self):
        source = (ROOT / 'src/docker-cms/Dockerfile-deb').read_text()
        self.assertTrue(cms_vips_matches_base(source))
        for bad in ('php-vips', 'php8.6-vips'):
            with self.subTest(package=bad):
                self.assertFalse(cms_vips_matches_base(source.replace('php8.5-vips', bad)))

    def test_quota_patch_preserves_php_variables(self):
        source = (ROOT / 'src/roundcube/Dockerfile').read_text().splitlines()
        start = next(i for i, line in enumerate(source)
                     if 'sed -ri' in line and 'percent' in line)
        command = '\n'.join(source[start:start + 2]).removesuffix(';\\')
        with tempfile.TemporaryDirectory() as tmp:
            plugin = Path(tmp) / 'plugins/quota/quota.php'
            plugin.parent.mkdir(parents=True)
            original = "$args['percent'] >= $percent\nuntouched\n"
            expected = "($args['percent'] ?? 0) >= $percent\nuntouched\n"
            plugin.write_text(original)
            subprocess.run(['sh', '-ec', command], cwd=tmp,
                           env={'args': 'wrong', 'percent': 'wrong'}, check=True)
            self.assertEqual(plugin.read_text(), expected)
            # Applying the guard again must leave the existing guard intact.
            subprocess.run(['sh', '-ec', command], cwd=tmp,
                           env={'args': 'wrong', 'percent': 'wrong'}, check=True)
            self.assertEqual(plugin.read_text(), expected)

    def test_roundcube_autoload_is_generated_with_installer_paths_initialized(self):
        source = (ROOT / 'src/roundcube/Dockerfile').read_text()
        require = re.search(r'composer -n require.*?;', source, re.DOTALL)[0]
        self.assertIn('--classmap-authoritative', require)
        self.assertIn('--update-no-dev', require)
        self.assertNotIn('--no-plugins', require)
        self.assertNotRegex(source, re.compile(r'^\s+composer .*dump-autoload', re.MULTILINE))
        self.assertIn('require "vendor/autoload.php"', source)


if __name__ == '__main__':
    unittest.main()
