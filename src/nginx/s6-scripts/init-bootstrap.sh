#!/bin/sh
# s6 oneshot: all one-time container setup, split out of the old bootstrap.sh.
# The long-running processes that used to be `&`/`exec` at the tail are now
# separate s6 longruns: php-fpm, nginx, nullmailer, ticket-reload. This script
# must finish (exit 0) before those start; a FATAL config error aborts the boot.
set -eu

echo "[NGINX] Find documentation for this Docker image at https://deb.myguard.nl/nginx-dockerized/"
echo "[NGINX] For information about the NGINX packages, please visit https://deb.myguard.nl/nginx-modules/"

# Timezone
if [ -n "${TZ:-}" ]; then
    rm -f /etc/timezone /etc/localtime
    echo "${TZ}" > /etc/timezone
    ln -s /usr/share/zoneinfo/${TZ} /etc/localtime
fi

# First-run config copy
if [ ! -f /etc/nginx/nginx.conf ]; then
    echo "[NGINX] Default configurations are being copied to /etc/nginx and /etc/modsecurity as no existing configs were found."
    cp -r /etc/nginx.orig/* /etc/nginx/
fi
# Refresh /etc/modsecurity from the image copy. A volume from an older image
# can hold an entry whose type has since changed (crs/plugins-enabled/empty was
# a directory; the CRS package now ships it as a symlink). cp -r refuses to
# replace a directory with a non-directory or the reverse, which aborts the
# boot, so drop such stale entries first and let the image copy win.
(cd /etc/modsecurity.orig && find . -mindepth 1) | while IFS= read -r p; do
    p="${p#./}"
    s="/etc/modsecurity.orig/$p"
    d="/etc/modsecurity/$p"
    [ -e "$d" ] || [ -L "$d" ] || continue
    s_dir=0; d_dir=0
    if [ -d "$s" ] && [ ! -L "$s" ]; then s_dir=1; fi
    if [ -d "$d" ] && [ ! -L "$d" ]; then d_dir=1; fi
    if [ "$s_dir" != "$d_dir" ]; then
        echo "[MODSEC] Replacing stale $d (type changed in the image)"
        rm -rf "${d:?}"
    fi
done
cp -r /etc/modsecurity.orig/* /etc/modsecurity/

# Healthz vhost: always (re)install, even when /etc/nginx is pre-seeded or
# bind-mounted (the first-run copy above is skipped once nginx.conf exists). The
# docker HEALTHCHECK and fpm-watch probe the /healthz, /fpm-status and /fpm-ping
# endpoints this vhost serves on loopback; a bind-mounted config that lacks it
# would report the container unhealthy forever.
if [ -f /etc/nginx.orig/sites-enabled/healthz ]; then
    mkdir -p /etc/nginx/sites-enabled
    cp /etc/nginx.orig/sites-enabled/healthz /etc/nginx/sites-enabled/healthz
fi

# Snakeoil fallback cert
if [ ! -f /etc/ssl/certs/ssl-cert-snakeoil.pem ] || [ ! -f /etc/ssl/private/ssl-cert-snakeoil.key ]; then
    if command -v make-ssl-cert >/dev/null 2>&1; then
        make-ssl-cert generate-default-snakeoil --force-overwrite 2>/dev/null || true
    fi
fi

# PHP-dependent setup
if [ -n "${PHPVERSION:-}" ]; then
    if [ ! -f /etc/nullmailer/defaultdomain ]; then
        echo "[NGINX] Default configurations are being copied to /etc/nullmailer as no existing configs were found."
        cp -r /etc/nullmailer.orig/* /etc/nullmailer
    fi
    find /var/spool/nullmailer -type f -name "core" -delete
    rm -f /var/spool/nullmailer/trigger
    /usr/bin/mkfifo /var/spool/nullmailer/trigger
    /bin/chmod 0622 /var/spool/nullmailer/trigger
    /bin/chown -R mail:mail /var/spool/nullmailer/ /etc/nullmailer

    if [ ! -x /run/php ]; then
        mkdir -p /run/php
        chown phpfpm:www-data /run/php
        chmod 750 /run/php
    fi

    # The phpfpm worker user must share the www-data group so it can write site
    # files owned <editor>:www-data (WP plugin/theme/core + translation updates).
    # Without this, WordPress's filesystem-method probe falls back to prompting
    # for FTP credentials. Idempotent.
    if id phpfpm >/dev/null 2>&1 && ! id -nG phpfpm | grep -qw www-data; then
        usermod -aG www-data phpfpm
    fi

    if [ ! -f /usr/bin/composer ]; then
        ( cd /tmp && php composer-setup.php --quiet && mv composer.phar /usr/bin/composer ) 2>/dev/null || true
    fi

    # Stable socket symlink for the healthz /fpm-ping probe. Points at the
    # primary (single-PHP) or highest (MULTI) www pool socket. The target need
    # not exist yet — nginx resolves the path at request time, after fpm starts.
    _hzver="${PHPVERSION}"
    if [ "${MODE:-}" = "MULTI" ]; then
        for v in 8.6:PHP86 8.5:PHP85 8.4:PHP84 8.3:PHP83 8.2:PHP82 8.1:PHP81 \
                 8.0:PHP80 7.4:PHP74 7.2:PHP72 5.6:PHP56; do
            ver="${v%%:*}"; var="${v##*:}"; eval "val=\${$var:-}"
            [ "${val}" = "YES" ] && { _hzver="${ver}"; break; }
        done
    fi
    ln -sf "/run/php/php${_hzver}-fpm.sock" /run/php/healthz-fpm.sock

    # PHP config copy (single + MULTI). Mirrors the old startphp() first-run copy.
    cp -rn /etc/php.orig/* /etc/php 2>/dev/null || true
    copy_php_cfg() {
        _v="$1"
        if [ ! -f "/etc/php/${_v}/fpm/php-fpm.conf" ]; then
            echo "[NGINX] Default PHP configurations are being copied to /etc/php/${_v}."
            mkdir -p "/etc/php/${_v}"
            cp -r "/etc/php.orig/${_v}/"* "/etc/php/${_v}" 2>/dev/null || true
        fi
        # Enforce a bounded master shutdown/reload wait, idempotently, EVERY boot
        # (even on a bind-mounted/pre-existing config copy_php_cfg leaves intact).
        # Without process_control_timeout (default 0) the master waits FOREVER for
        # a worker stuck in a syscall (e.g. a hung DNS recvfrom) to exit on a
        # reload/SIGTERM — the master then never respawns the pool and s6 cannot
        # restart it either (the down-signal is ignored). 10s lets a healthy
        # worker drain, then the master SIGKILLs stragglers and proceeds.
        # See [[reference-s6-fpm-supervision]] (2026-06-10 outage).
        # emergency_restart_*: if 10 children die abnormally (SIGSEGV/SIGBUS)
        # within 1m the master restarts itself — catches a crash-storm that
        # would otherwise leave a degraded pool. Complements the timeout above
        # (which handles HANGS); together they cover both worker failure modes.
        _conf="/etc/php/${_v}/fpm/php-fpm.conf"
        if [ -f "${_conf}" ]; then
            _set_global() {  # _set_global KEY VALUE — idempotent, in [global]
                if grep -qE "^[[:space:]]*;?[[:space:]]*$1[[:space:]]*=" "${_conf}"; then
                    sed -i -E "s|^[[:space:]]*;?[[:space:]]*$1[[:space:]]*=.*|$1 = $2|" "${_conf}"
                else
                    sed -i "/^\[global\]/a $1 = $2" "${_conf}"
                fi
            }
            _set_global process_control_timeout 10s
            _set_global emergency_restart_threshold 10
            _set_global emergency_restart_interval 1m
        fi
        /usr/local/sbin/snuffleupagus-secret || { echo "[NGINX] ---> FATAL: snuffleupagus-secret failed."; exit 1; }
        php-fpm${_v} -t || { echo "[NGINX] ---> FATAL: php-fpm${_v} -t failed."; exit 1; }
    }
    if [ "${MODE:-}" = "MULTI" ]; then
        SETPHP=0
        for v in 5.6:PHP56 7.2:PHP72 7.4:PHP74 8.0:PHP80 8.1:PHP81 \
                 8.2:PHP82 8.3:PHP83 8.4:PHP84 8.5:PHP85 8.6:PHP86; do
            ver="${v%%:*}"; var="${v##*:}"
            eval "val=\${$var:-}"
            [ "${val}" = "YES" ] && { copy_php_cfg "${ver}"; SETPHP=1; }
        done
        if [ "${SETPHP}" = 0 ]; then
            echo "[NGINX] ---> MULTI-PHP image but no PHPnn=YES env set. Aborting boot."
            exit 1
        fi
    else
        copy_php_cfg "${PHPVERSION}"
    fi
fi

# Refresh static helper files from .orig
[ -f /etc/nginx.orig/mime.types ] && cp -p /etc/nginx.orig/mime.types /etc/nginx/mime.types
[ -f /etc/nginx.orig/nginx.conf-packaged ] && cp -p /etc/nginx.orig/nginx.conf-packaged /etc/nginx/nginx.conf-packaged
[ -f /etc/nginx.orig/nginx.conf-original ] && cp -p /etc/nginx.orig/nginx.conf-original /etc/nginx/nginx.conf-original
if [ -d /etc/nginx.orig/scripts ] && [ -n "$(ls -A /etc/nginx.orig/scripts 2>/dev/null)" ]; then
    mkdir -p /etc/nginx/scripts
    cp -p /etc/nginx.orig/scripts/. /etc/nginx/scripts/ 2>/dev/null || cp -rp /etc/nginx.orig/scripts/* /etc/nginx/scripts/
fi
if [ -d /etc/nginx.orig/snippets ] && [ -n "$(ls -A /etc/nginx.orig/snippets 2>/dev/null)" ]; then
    mkdir -p /etc/nginx/snippets
    cp -rp /etc/nginx.orig/snippets/* /etc/nginx/snippets/
fi

# Modules sync + reorder
mkdir -p /etc/nginx/modules-available
rm -f /etc/nginx/modules-available/*
if [ -d /usr/share/nginx/modules-available ] && [ -n "$(ls -A /usr/share/nginx/modules-available 2>/dev/null)" ]; then
    cp -rp /usr/share/nginx/modules-available/* /etc/nginx/modules-available/
fi
chmod +x /etc/nginx/scripts/reorder-modules.sh
/etc/nginx/scripts/reorder-modules.sh

# NGX_MODULES default-all warning + lua strip
if [ -n "${MODULES:-}" ]; then NGX_MODULES="${MODULES}"; fi
if [ -z "${NGX_MODULES:-}" ]; then
    if [ ! -e "/etc/nginx/modules-enabled/.quiet" ]; then
        echo "[NGINX] ---> Without NGX_MODULES defined, all modules initialize; removing lua modules that need extra config."
        # Any priority: reorder-modules.sh links http-lua at 20. lua-upstream
        # resolves symbols from http-lua, so it cannot stay without it.
        for lua in mod-http-lua mod-http-lua-upstream mod-stream-lua; do
            rm -f /etc/nginx/modules-enabled/[0-9][0-9]-"$lua".conf
        done
    fi
fi

# Config validation gate — FATAL on failure
nginx -V 2>&1 | grep -v configure | grep -v SNI || true
echo "[NGINX] Verifying configurations using the command nginx -t"
if ! nginx -t; then
    echo "[NGINX] ---> FATAL: nginx -t failed — the configuration is invalid (see above). Aborting boot."
    exit 1
fi

# TLS session-ticket key (first generation; rotation in the ticket-reload longrun)
TICKET_KEY=/run/nginx/ticket.key
mkdir -p /run/nginx 2>/dev/null || true
if [ ! -f "${TICKET_KEY}" ]; then
    openssl rand 80 > "${TICKET_KEY}" 2>/dev/null && chmod 0600 "${TICKET_KEY}" || true
fi

# MALLOC selection → ld_preload file the nginx + php-fpm longruns source.
# Resolve allocator SONAMEs using this image's native loader cache.
case "${MALLOC:-jemalloc}" in
    mimalloc) malloc_lib=libmimalloc-secure.so.3 ;;
    none)     malloc_lib= ;;
    *)        malloc_lib=libjemalloc.so.2 ;;
esac
malloc_preload=
if [ -n "$malloc_lib" ]; then
    malloc_preload="$(ldconfig -p 2>/dev/null | awk -v lib="$malloc_lib" '$1 == lib { print $NF; exit }')"
fi
printf '%s' "$malloc_preload" > /run/nginx/ld_preload
# End allocator selection.

echo "[NGINX] init-bootstrap complete; handing off to s6-supervised services."
exit 0
