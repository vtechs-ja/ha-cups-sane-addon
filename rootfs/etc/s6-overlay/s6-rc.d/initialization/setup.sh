set -euo pipefail

mkdir -p /data/scans /data/sane.d /tmp/scanservjs
CUPS_USER=$(bashio::config 'cups_username' 'print')
CUPS_PASS=$(bashio::config 'cups_password' '')
if ! id "$CUPS_USER" &>/dev/null; then
    useradd --groups=lp,lpadmin --create-home --home-dir="/home/$CUPS_USER" --shell=/usr/sbin/nologin "$CUPS_USER"
fi
if [[ -n "$CUPS_PASS" ]]; then
    printf '%s:%s\n' "$CUPS_USER" "$CUPS_PASS" | chpasswd
else
    bashio::log.warning 'Using default CUPS password; set cups_password in app configuration'
fi

if [[ ! -L /etc/cups ]]; then
    mkdir -p /data/cups
    cp -an /etc/cups/. /data/cups/
    rm -rf /etc/cups
    ln -s /data/cups /etc/cups
fi
if [[ ! -L /etc/sane.d ]]; then
    cp -an /etc/sane.d/. /data/sane.d/
    rm -rf /etc/sane.d
    ln -s /data/sane.d /etc/sane.d
fi

packages=()
case "$(bashio::config 'printer_support' 'full')" in
    common) packages+=(printer-driver-escpr printer-driver-splix openprinting-ppds) ;;
    full) packages+=(printer-driver-all-enforce openprinting-ppds hpijs-ppds hp-ppd hplip libsane-hpaio) ;;
esac
langs=''
if bashio::config.exists 'ocr_languages'; then
    langs=$(bashio::config 'ocr_languages[]')
fi
ocr_language=eng
for lang in $langs; do
    case "$lang" in
        deu|fra|spa|ita|por|nld|rus|jpn|ara|chi_sim|chi_tra) ;;
        *) continue ;;
    esac
    packages+=("tesseract-ocr-$lang")
    ocr_language="$ocr_language+$lang"
done
retry() {
    local max=3 delay=2 attempt=1
    while true; do
        if "$@"; then return 0; fi
        if ((attempt >= max)); then
            bashio::log.error "Command failed after ${max} attempts: $*"
            return 1
        fi
        bashio::log.warning "Attempt ${attempt}/${max} failed: $*; retrying in ${delay}s"
        sleep "$delay"
        delay=$((delay * 2))
        attempt=$((attempt + 1))
    done
}

check_network() {
    local host=deb.debian.org
    getent hosts "$host" >/dev/null 2>&1 || { bashio::log.warning "DNS lookup for $host failed"; return 1; }
    ping -c1 -W3 "$host" >/dev/null 2>&1 || bashio::log.debug "ping to $host failed (ICMP may be blocked)"
    curl -fsS --max-time 10 -o /dev/null "http://$host/debian/dists/bookworm/InRelease" \
        || wget -q --timeout=10 -O /dev/null "http://$host/debian/dists/bookworm/InRelease" \
        || { bashio::log.warning "HTTP check to $host failed"; return 1; }
}

if ((${#packages[@]})); then
    if retry check_network && retry apt update \
        && retry env DEBIAN_FRONTEND=noninteractive apt install -y --no-install-recommends -o Dpkg::Options::=--force-confold "${packages[@]}"; then
        apt clean
        rm -rf /var/lib/apt/lists/*
    else
        bashio::log.warning 'Could not install optional printer/OCR packages; continuing without them'
    fi
fi
hostname=$(bashio::info.hostname)
result=$(bashio::api.supervisor GET /core/api/config true || true)
internal=$(jq -r '.internal_url // empty' <<< "$result" | cut -d/ -f3 | cut -d: -f1 || true)
external=$(jq -r '.external_url // empty' <<< "$result" | cut -d/ -f3 | cut -d: -f1 || true)
config=$(jq --arg internal "$internal" --arg external "$external" --arg hostname "$hostname" --arg ocr_language "$ocr_language" '{internal: $internal, external: $external, hostname: $hostname, ocr_language: $ocr_language}' /data/options.json)
for pair in 'cupsd.conf:/etc/cups/cupsd.conf' 'avahi-daemon.conf:/etc/avahi/avahi-daemon.conf' 'sane.conf:/etc/sane.d/saned.conf' 'scanservjs.config.local.js:/etc/scanservjs/config.local.js'; do
    tempio -template "/usr/share/${pair%%:*}.tempio" -out "${pair#*:}" <<< "$config"
done

if [[ -f /data/sane.d/dll.conf ]] && ! grep -qx hpaio /data/sane.d/dll.conf; then
    printf '%s\n' hpaio >> /data/sane.d/dll.conf
fi
chown -R root:scanner /dev/bus/usb/ 2>/dev/null || true
chmod -R g+rw /dev/bus/usb/ 2>/dev/null || true
chown -R scanservjs:scanner /data/scans /tmp/scanservjs
chmod 750 /data/scans /tmp/scanservjs
rm -f /data/cups/cache/* /data/cups/remote.cache 2>/dev/null || true
