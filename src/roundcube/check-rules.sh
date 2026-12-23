#!/bin/sh
# Build-time check of the strict Snuffleupagus rulebook; not part of the image.
#
# PHP refuses every request when it cannot parse the rulebook, so a syntax
# change in Snuffleupagus turns the whole site into HTTP 502 while the build
# still passes. This runs Roundcube and a set of small scripts with the real
# rules and fails the build when the result differs from what is expected.
#
# Usage: check-rules.sh <rulebook> [roundcube dir]
set -eu
rules="$1"
app="${2:-/var/www/html}"
dir="$(mktemp -d)"
srv=
trap '[ -z "$srv" ] || kill "$srv" 2>/dev/null || true; rm -rf "$dir"' EXIT
rc=0

fail() { echo "BUILD FAIL: $*" >&2; rc=1; }

# ---- the login page, without a database ----
mkdir "$dir/config"
cat > "$dir/config/config.inc.php" <<'PHP'
<?php
$config = [
    'db_dsnw' => 'mysql://check@127.0.0.1:1/check',
    'session_storage' => 'php',
    'log_driver' => 'stdout',
    'des_key' => 'build-check-only-24-char',
    'temp_dir' => sys_get_temp_dir(),
    'plugins' => [],
];
PHP
addr=127.0.0.1:8099
(cd "$app" && RCUBE_CONFIG_PATH="$dir/config/:config/" exec php \
    -d sp.configuration_file="$rules" -d session.save_path="$dir" \
    -S "$addr" -t public_html) > "$dir/server.log" 2>&1 &
srv=$!
code=000
for _ in $(seq 1 30); do
    code=$(curl -s -m 20 -o "$dir/page" -w '%{http_code}' "http://$addr/") || true
    [ "$code" = 000 ] || break
    kill -0 "$srv" 2>/dev/null || break
    sleep 1
done
if [ "$code" != 200 ] || ! grep -q 'name="_user"' "$dir/page"; then
    fail "login page with $rules: HTTP $code"
    tail -n 20 "$dir/server.log" >&2
    exit 1
fi

# ---- what the rules must allow and block ----
echo '<?php return 1;' > "$dir/inc.php"
mkdir -p "$dir/a/b/c"

# probe <allow|block> <description> <php code>; $d is the scratch directory
probe() {
    # shellcheck disable=SC2016 # $d is a PHP variable
    printf '<?php $d = "%s"; %s echo "DONE";\n' "$dir" "$3" > "$dir/probe.php"
    out=$(php -d sp.configuration_file="$rules" -d allow_url_include=1 \
        "$dir/probe.php" 2>&1 < /dev/null) || true
    case "$out" in *DONE*) got=allow ;; *) got=block ;; esac
    # A block counts only when a rule caused it.
    if [ "$got" = block ]; then
        case "$out" in *snuffleupagus*) ;; *) got=error ;; esac
    fi
    [ "$got" = "$1" ] || { fail "$2: want $1, got $got"; echo "$out" | tail -n 5 >&2; }
}
# The PHP code is literal: the shell must not expand its variables.
# shellcheck disable=SC2016
{
probe allow "include a local file" 'include "$d/inc.php";'
probe allow "include two levels up" 'include "$d/a/b/../../inc.php";'
probe block "include data:" 'include "data://text/plain,x";'
probe block "include php://input" 'include "php://input";'
probe block "include three levels up" 'include "$d/a/b/c/../../../inc.php";'
probe block "include /proc" 'include "/proc/self/environ";'
probe block "shell_exec" 'shell_exec("id");'
probe block "proc_open" 'proc_open("id", [], $pipes);'
probe allow "write a temporary file" 'file_put_contents("$d/w.txt", "x");'
probe block "write a .php file" 'file_put_contents("$d/w.php", "x");'
probe block "open a .php file for writing" 'fopen("$d/w.php", "w");'
probe allow "open a .php file for reading" 'fopen("$d/inc.php", "r");'
probe block "write PHP code" '$f = fopen("$d/w.txt", "w"); fwrite($f, "<?php x");'
probe allow "log to php://stdout" 'file_put_contents("php://stdout", "x", FILE_APPEND);'
probe block "write to php://filter" 'file_put_contents("php://filter/write=string.rot13/resource=$d/w.txt", "x");'
probe allow "ini_set memory_limit" 'ini_set("memory_limit", "64M");'
probe block "ini_set include_path" 'ini_set("include_path", "/tmp");'
probe allow "putenv KRB5CCNAME" 'putenv("KRB5CCNAME=x");'
probe block "putenv LD_PRELOAD" 'putenv("LD_PRELOAD=x");'
probe block "chmod 0777" 'chmod("$d/inc.php", 0777);'
probe allow "curl with TLS verification" '$c = curl_init("https://x"); curl_setopt($c, CURLOPT_SSL_VERIFYPEER, true); curl_setopt($c, CURLOPT_SSL_VERIFYHOST, 2);'
probe block "curl without TLS verification" '$c = curl_init("https://x"); curl_setopt($c, CURLOPT_SSL_VERIFYPEER, false);'
probe block "curl file://" 'curl_init("file:///etc/passwd");'
probe allow "eval a template condition" 'eval("return (1 == 1);");'
probe block "eval with base64_decode" 'eval("return base64_decode(\"eA==\");");'
probe allow "unserialize an array" 'unserialize("a:1:{i:0;i:1;}");'
probe block "unserialize a gadget class" 'unserialize("O:13:\"SplFileObject\":0:{}");'
}

[ "$rc" -ne 0 ] || echo "Snuffleupagus rules: login page and all probes as expected"
exit "$rc"
