#!/bin/bash
# =============================================================================
# Spotify -> Discord bridge: cloud VPS installer (Debian/Ubuntu, x86_64 or ARM).
# =============================================================================
# Run as root on a fresh VPS (RackNerd / Hetzner / any KVM Linux box):
#
#   curl -fsSL https://raw.githubusercontent.com/vaoan/PCSetup/main/spotify-discord/cloud/setup-cloud.sh -o setup-cloud.sh
#   DISCORD_BOT_TOKEN=... DISCORD_GUILD_ID=... DISCORD_VOICE_CHANNEL_ID=... bash setup-cloud.sh
#
# (Or run it without the env vars, then edit /etc/spotify-discord.env and
#  `systemctl restart spotify-discord-bot`.)
#
# After install, do the one-time Spotify login (see login-spotify-cloud.sh).
# Unlike the WSL host, a real VPS has clean outbound UDP, so Discord voice and
# the OAuth callback work without any networking tricks.
set -e

REPO_RAW="https://raw.githubusercontent.com/vaoan/PCSetup/main/spotify-discord"
APP_DIR="/opt/spotify-discord"
CONFIG_DIR="/root/.config/go-librespot"
FIFO="/tmp/spotify-discord.fifo"
ENV_FILE="/etc/spotify-discord.env"
BIN="/usr/local/bin/go-librespot"
YTDLP_BIN="/usr/local/bin/yt-dlp"
YT_COOKIES="/etc/spotify-discord/youtube-cookies.txt"

echo "[setup-cloud] Installing system dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y ffmpeg curl ca-certificates tar build-essential python3

# Stop needrestart (used by unattended-upgrades) from auto-restarting services on
# library updates — otherwise a security-update cycle bounces go-librespot and the
# bot mid-stream, dropping the playback session ("no sound"). 'l' = list only.
mkdir -p /etc/needrestart/conf.d
printf "%s\n" "\$nrconf{restart} = 'l';" > /etc/needrestart/conf.d/99-no-autorestart.conf

# -- Node.js 22 ---------------------------------------------------------------
NODE_MAJOR=0
command -v node >/dev/null 2>&1 && NODE_MAJOR=$(node -p "Number(process.versions.node.split('.')[0])" 2>/dev/null || echo 0)
if [ "$NODE_MAJOR" -lt 20 ]; then
    echo "[setup-cloud] Installing Node.js 22..."
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
    apt-get install -y nodejs
else
    echo "[setup-cloud] Node.js $(node --version) OK"
fi

# -- go-librespot (arch-aware) ------------------------------------------------
ARCH="$(uname -m)"
case "$ARCH" in
    x86_64)        GLR_ASSET="go-librespot_linux_x86_64.tar.gz" ;;
    aarch64|arm64) GLR_ASSET="go-librespot_linux_arm64.tar.gz" ;;
    *) echo "[setup-cloud] Unsupported arch: $ARCH"; exit 1 ;;
esac
echo "[setup-cloud] Installing go-librespot ($GLR_ASSET)..."
curl -fsSL "https://github.com/devgianlu/go-librespot/releases/latest/download/$GLR_ASSET" -o /tmp/glr.tar.gz
tar -xzf /tmp/glr.tar.gz -C /usr/local/bin go-librespot
chmod +x "$BIN"
rm -f /tmp/glr.tar.gz

# -- yt-dlp (YouTube source, see youtube.js) ----------------------------------
# The zipapp release (`yt-dlp`, runs on the python3 installed above), not the
# PyInstaller `yt-dlp_linux`: that one is a bootloader that forks the real
# Python process, which survived a kill of its parent and kept downloading
# (SD-018), and it unpacks itself on every start (~300 ms slower per run).
# `yt-dlp -U` replaces the zipapp in place, which the daily timer below relies
# on; YouTube changes often enough that a month-old yt-dlp stops working (SD-016).
YTDLP_ASSET="yt-dlp"
echo "[setup-cloud] Installing yt-dlp ($YTDLP_ASSET zipapp)..."
curl -fsSL "https://github.com/yt-dlp/yt-dlp/releases/latest/download/$YTDLP_ASSET" -o "$YTDLP_BIN"
chmod 755 "$YTDLP_BIN"

# -- YouTube cookies (SD-015) --------------------------------------------------
# YouTube answers almost every request from a datacenter IP with "Sign in to
# confirm you're not a bot"; a cookies.txt from a signed-in account gets past
# it. Pass YOUTUBE_COOKIES_B64=... (GitHub Secrets / .secrets). An existing
# file is kept: the bot writes refreshed cookies back to it, so it is usually
# newer than the secret. Replace it with cloud/set-youtube-cookies.ps1.
mkdir -p -m 700 "$(dirname "$YT_COOKIES")"
# A failed decode must not leave a half-written file behind (SD-021): the bot
# would report cookies as installed, and the `! -s` above would never retry.
if [ -n "${YOUTUBE_COOKIES_B64:-}" ] && [ ! -s "$YT_COOKIES" ]; then
    if (umask 077; echo "$YOUTUBE_COOKIES_B64" | base64 -d > "$YT_COOKIES.tmp") 2>/dev/null && [ -s "$YT_COOKIES.tmp" ]; then
        chmod 600 "$YT_COOKIES.tmp" && mv -f "$YT_COOKIES.tmp" "$YT_COOKIES"
        echo "[setup-cloud] Installed YouTube cookies."
    else
        rm -f "$YT_COOKIES.tmp"
        echo "[setup-cloud] Could not decode YOUTUBE_COOKIES_B64; YouTube will mostly be blocked."
    fi
fi

# -- Restore saved go-librespot credentials (skip OAuth on rebuild) -----------
# Pass SPOTIFY_GO_LIBRESPOT_STATE_B64=... (from GitHub Secrets / .secrets) to
# drop the reusable Spotify credentials straight in — no login step needed.
mkdir -p "$CONFIG_DIR"
# Decoded to a temp file and moved into place only when it really holds a
# credential blob (SD-021). Decoding straight into state.json left an empty or
# partial file on a bad secret: the `! -f` test then skipped every later
# restore, and the first-run check below took it for "credentials present".
if [ -n "${SPOTIFY_GO_LIBRESPOT_STATE_B64:-}" ] && [ ! -f "$CONFIG_DIR/state.json" ]; then
    if (umask 077; echo "$SPOTIFY_GO_LIBRESPOT_STATE_B64" | base64 -d > "$CONFIG_DIR/state.json.tmp") 2>/dev/null &&
       grep -q '"data":"' "$CONFIG_DIR/state.json.tmp"; then
        mv -f "$CONFIG_DIR/state.json.tmp" "$CONFIG_DIR/state.json"
        echo "[setup-cloud] Restored saved Spotify credentials (no login needed)."
    else
        rm -f "$CONFIG_DIR/state.json.tmp"
        echo "[setup-cloud] Could not decode SPOTIFY_GO_LIBRESPOT_STATE_B64; will need login."
    fi
fi

# -- App files (from the repo, so the VPS needs no local checkout) ------------
echo "[setup-cloud] Fetching bot + config from GitHub..."
mkdir -p "$APP_DIR" "$CONFIG_DIR"
curl -fsSL "$REPO_RAW/bot.js"       -o "$APP_DIR/bot.js"
curl -fsSL "$REPO_RAW/dj.js"        -o "$APP_DIR/dj.js"
curl -fsSL "$REPO_RAW/accounts.js"  -o "$APP_DIR/accounts.js"
curl -fsSL "$REPO_RAW/youtube.js"   -o "$APP_DIR/youtube.js"
curl -fsSL "$REPO_RAW/package.json" -o "$APP_DIR/package.json"
curl -fsSL "$REPO_RAW/config.yml"   -o "$CONFIG_DIR/config.yml"
echo "[setup-cloud] Installing npm dependencies..."
( cd "$APP_DIR" && npm install --omit=dev --no-audit --no-fund )

# -- Environment file ---------------------------------------------------------
if [ ! -f "$ENV_FILE" ] || [ -n "${DISCORD_BOT_TOKEN:-}" ]; then
    cat > "$ENV_FILE" << ENVEOF
DISCORD_BOT_TOKEN=${DISCORD_BOT_TOKEN:-replace_me}
DISCORD_GUILD_ID=${DISCORD_GUILD_ID:-replace_me}
DISCORD_VOICE_CHANNEL_ID=${DISCORD_VOICE_CHANNEL_ID:-}
SPOTIFY_FIFO=$FIFO
SPOTIFY_PIPE_RATE=44100
SPOTIFY_CLIENT_ID=${SPOTIFY_CLIENT_ID:-}
SPOTIFY_CLIENT_SECRET=${SPOTIFY_CLIENT_SECRET:-}
ENVEOF
    chmod 600 "$ENV_FILE"
    echo "[setup-cloud] Wrote $ENV_FILE"
fi

# -- systemd services ---------------------------------------------------------
cat > /etc/systemd/system/go-librespot.service << SERVICEEOF
[Unit]
Description=go-librespot Spotify Connect device (Discord)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=HOME=/root
ExecStartPre=/bin/sh -c '[ -p $FIFO ] || mkfifo $FIFO'
ExecStart=$BIN --config_dir $CONFIG_DIR
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICEEOF

cat > /etc/systemd/system/spotify-discord-bot.service << SERVICEEOF
[Unit]
Description=Spotify to Discord voice bridge bot
After=network-online.target go-librespot.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=$ENV_FILE
ExecStartPre=/bin/sh -c '[ -p $FIFO ] || mkfifo $FIFO'
WorkingDirectory=$APP_DIR
ExecStart=/usr/bin/node $APP_DIR/bot.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICEEOF

systemctl daemon-reload
systemctl enable go-librespot spotify-discord-bot >/dev/null 2>&1 || true

# -- go-librespot self-healing watchdog ---------------------------------------
# Replaces the original dealer-only watchdog. It repairs the whole known failure
# set (see spotify-discord/FAILURES.md) and escalates from "restart" to "upgrade
# the binary" when a restart provably cannot help — which is the case for the
# login5 auth bug (SD-001), where the fault is compiled into the binary.
#
# The old watchdog greped for ONE string (dealer pong loss). It therefore sat
# idle through a two-week outage in which every play returned HTTP 500, because
# that failure logs entirely different lines. Do not narrow this back down.
mkdir -p /var/lib/golibrespot-heal/work
curl -fsSL "$REPO_RAW/cloud/golibrespot-heal.sh" -o /usr/local/bin/golibrespot-heal.sh
chmod +x /usr/local/bin/golibrespot-heal.sh
# The old script is superseded; leave no stale copy for a timer to find.
rm -f /usr/local/bin/golibrespot-watchdog.sh
cat > /etc/systemd/system/golibrespot-watchdog.service <<'WD'
[Unit]
Description=go-librespot self-healing watchdog
[Service]
Type=oneshot
ExecStart=/usr/local/bin/golibrespot-heal.sh
WD
cat > /etc/systemd/system/golibrespot-watchdog.timer <<'WD'
[Unit]
Description=Run the go-librespot watchdog every 2 minutes
[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
[Install]
WantedBy=timers.target
WD
systemctl daemon-reload
systemctl enable golibrespot-watchdog.timer >/dev/null 2>&1 || true

# -- yt-dlp daily self-update (SD-016) ----------------------------------------
# Safe while a track streams: the updater writes the new zipapp to a temp file
# and renames it over the old one, so a running yt-dlp keeps the file it opened.
cat > /etc/systemd/system/yt-dlp-update.service << WD
[Unit]
Description=Update yt-dlp (YouTube source for the Discord bridge)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$YTDLP_BIN --update-to stable
WD
cat > /etc/systemd/system/yt-dlp-update.timer <<'WD'
[Unit]
Description=Update yt-dlp daily
[Timer]
OnBootSec=15min
OnUnitActiveSec=1d
RandomizedDelaySec=1h
[Install]
WantedBy=timers.target
WD
systemctl daemon-reload
systemctl enable --now yt-dlp-update.timer >/dev/null 2>&1 || true

# -- First-run check ----------------------------------------------------------
if ls "$CONFIG_DIR"/*.json >/dev/null 2>&1; then
    systemctl restart go-librespot spotify-discord-bot
    echo "[setup-cloud] Services restarted (credentials present)."
else
    systemctl start go-librespot 2>/dev/null || true
    echo ""
    echo "[setup-cloud] ============================================================"
    echo "  ONE-TIME SPOTIFY LOGIN REQUIRED"
    echo "  From YOUR computer, SSH in with a tunnel for the OAuth callback:"
    echo ""
    echo "    ssh -L 8898:localhost:8898 root@<this-vps-ip>"
    echo ""
    echo "  Then on the VPS run:"
    echo "    bash <(curl -fsSL $REPO_RAW/cloud/login-spotify-cloud.sh)"
    echo "  and open the printed URL in your local browser."
    echo "[setup-cloud] ============================================================"
fi

if grep -q 'replace_me' "$ENV_FILE" 2>/dev/null; then
    echo ""
    echo "[setup-cloud] NOTE: edit $ENV_FILE (DISCORD_BOT_TOKEN / GUILD_ID / VOICE_CHANNEL_ID),"
    echo "  then: systemctl restart spotify-discord-bot"
fi

echo ""
echo "[setup-cloud] Done. Logs: journalctl -u go-librespot -u spotify-discord-bot -f"
