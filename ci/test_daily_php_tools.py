"""Guard the PHP version and Composer phases that broke the daily images."""

import json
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
    def test_php_fpm_uses_image_rulebooks_before_composer(self):
        context = ROOT / 'src/php-fpm'
        profiles = {path.stem for path in (context / 'snuffleupagus').glob('*.rules')}
        self.assertEqual(profiles, {
            'mcp-agent', 'php-relax', 'roundcube', 'wordpress-lax', 'wordpress-strict',
        })
        dockerfiles = sorted(context.glob('Dockerfile-*-*'))
        self.assertTrue(dockerfiles)
        for path in dockerfiles:
            with self.subTest(dockerfile=path.name):
                source = path.read_text()
                composer_layer = next(
                    layer for layer in source.split('\nRUN ')
                    if '/usr/bin/php composer-setup.php' in layer
                )
                policy = composer_layer.index('cli/conf.d/99-snuffleupagus-cli.ini')
                render = composer_layer.index('/usr/local/sbin/snuffleupagus-secret')
                composer = composer_layer.index('/usr/bin/php composer-setup.php')
                reset = composer_layer.index(r'sp\.global\.secret_key')
                self.assertLess(policy, render)
                self.assertLess(render, composer)
                self.assertLess(composer, reset)
                self.assertIn('list("file,php,phar,https");', composer_layer)
                self.assertIn('sp.configuration_file=%s/cli.rules', composer_layer)
                self.assertIn('php-snuffleupagus/wordpress-strict.rules', source)
                self.assertIn('php-snuffleupagus/mcp-agent.rules', source)

    def test_application_images_set_cli_policy_before_composer(self):
        roundcube = (ROOT / 'src/roundcube/Dockerfile').read_text()
        self.assertLess(roundcube.index('cli/conf.d/99-snuffleupagus-cli.ini'),
                        roundcube.index('php /tmp/composer-setup.php'))
        create_directory = 'install -d -m 0755 "/etc/php/${PHPVERSION}/php-snuffleupagus"'
        self.assertLess(roundcube.index(create_directory),
                        roundcube.index('mv /usr/local/share/roundcube/roundcube.rules'))

        vimbadmin = (ROOT / 'src/vimbadmin/Dockerfile').read_text()
        self.assertLess(vimbadmin.index('phpdismod -v 8.5 -s cli snuffleupagus'),
                        vimbadmin.index('php /tmp/c.php'))
        self.assertIn('php_admin_value[sp.configuration_file]', vimbadmin)
        self.assertIn('vimbadmin-strict.list', vimbadmin)

    def test_roundcube_build_runs_the_rule_check(self):
        source = (ROOT / 'src/roundcube/Dockerfile').read_text()
        step = source.index('sh /mnt/check-rules.sh')
        self.assertLess(source.index('USER roundcube:roundcube'), step)
        self.assertNotIn('COPY check-rules.sh', source)
        self.assertTrue((ROOT / 'src/roundcube/check-rules.sh').is_file())

    def test_roundcube_backports_only_the_old_html5_constraint(self):
        source = (ROOT / 'src/roundcube/Dockerfile').read_text()
        command = next(line.strip().removesuffix(';\\').strip()
                       for line in source.splitlines()
                       if line.lstrip().startswith('sed ') and 'masterminds/html5' in line)
        self.assertLess(source.index(command), source.index('composer -n update'))
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / 'composer.json'
            for constraint, expected in (('~2.9.0', '^2.9'), ('^2.12', '^2.12'), ('^3', '^3')):
                with self.subTest(constraint=constraint):
                    requirements = {'masterminds/html5': constraint, 'other/html5': '~2.9.0'}
                    manifest.write_text(json.dumps({'require': requirements}))
                    subprocess.run(['sh', '-ec', command], cwd=tmp, check=True)
                    requirements['masterminds/html5'] = expected
                    self.assertEqual(json.loads(manifest.read_text()), {'require': requirements})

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
        resolve = source.index('composer -n update --no-dev --no-scripts --no-install')
        self.assertLess(resolve, source.index('rm -rf vendor', resolve))
        self.assertLess(source.index('rm -rf vendor', resolve), source.index(require))
        self.assertIn('--classmap-authoritative', require)
        self.assertIn('--update-no-dev', require)
        self.assertNotIn('--no-plugins', require)
        self.assertNotRegex(source, re.compile(r'^\s+composer .*dump-autoload', re.MULTILINE))
        self.assertIn('require "vendor/autoload.php"', source)


if __name__ == '__main__':
    unittest.main()
