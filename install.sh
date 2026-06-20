#!/usr/bin/env bash
set -euo pipefail

# ============================================================
#  n8n Server — автоустановка одной командой (+ опциональный домен/HTTPS)
#  Ставит: Docker + PostgreSQL + n8n + fail2ban. Спрашивает имя проекта и домен.
#  Домен указан → автоматически nginx + Let's Encrypt (https). Нет → http по IP.
#
#  Запуск на свежем Ubuntu 22.04/24.04 (под root):
#    curl -fsSL <URL>/install.sh | sudo bash
# ============================================================

say(){ echo; echo "▶ $*"; }
ok(){  echo "  ✓ $*"; }
warn(){ echo "  ⚠ $*"; }
die(){ echo "  ✗ $*" >&2; exit 1; }

# ---------- 0. Проверки ----------
say "Шаг 0/6 — Проверки."
[ "$(id -u)" -eq 0 ] || die "Нужен root. Запусти через sudo."
. /etc/os-release 2>/dev/null || true
echo "  ОС: ${PRETTY_NAME:-неизвестно}"
case "${VERSION_ID:-}" in
  24.04|22.04) ok "Ubuntu поддерживается";;
  *) warn "Проверено на Ubuntu 22.04/24.04 — продолжаю, возможны нюансы.";;
esac
ping -c1 -W3 8.8.8.8 >/dev/null 2>&1 && ok "Интернет есть" || die "Нет интернета."
SERVER_IP="$(curl -fsS https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')"

# ---------- Вопросы пользователю (работает и через curl|bash, читаем с /dev/tty) ----------
RAND="n8n-$(openssl rand -hex 3 2>/dev/null || echo $RANDOM)"
PROJECT=""; DOMAIN=""; EMAIL=""
if [ -e /dev/tty ]; then
  printf "\n  Название проекта латиницей (Enter — выберу автоматически): " > /dev/tty
  read -r PROJECT < /dev/tty 2>/dev/null || PROJECT=""
  printf "  Домен для HTTPS (например n8n.site.com; Enter — пропустить, будет http по IP): " > /dev/tty
  read -r DOMAIN < /dev/tty 2>/dev/null || DOMAIN=""
fi
PROJECT="$(printf '%s' "${PROJECT:-$RAND}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed 's/-\{2,\}/-/g; s/^-//; s/-$//')"
[ -z "$PROJECT" ] && PROJECT="$RAND"
DOMAIN="$(printf '%s' "$DOMAIN" | tr -d ' ' | tr '[:upper:]' '[:lower:]')"
APP_DIR="/opt/$PROJECT"
ok "Проект: $PROJECT  (каталог $APP_DIR)"

# ---------- Решаем, делать ли HTTPS (домен + DNS + email) ----------
DO_HTTPS=0
if [ -n "$DOMAIN" ]; then
  if [ -e /dev/tty ]; then
    printf "  Email для сертификата Let's Encrypt: " > /dev/tty
    read -r EMAIL < /dev/tty 2>/dev/null || EMAIL=""
  fi
  DNS_IP="$(getent hosts "$DOMAIN" | awk '{print $1}' | head -1 || true)"
  if [ "$DNS_IP" = "$SERVER_IP" ] && [ -n "$EMAIL" ]; then
    DO_HTTPS=1; ok "Домен $DOMAIN указывает на сервер — включу HTTPS в конце."
  else
    warn "Домен пока не готов (DNS '$DOMAIN'->'${DNS_IP:-нет}', сервер '$SERVER_IP', email '${EMAIL:-нет}')."
    warn "Поставлю на http по IP. Включишь HTTPS позже — перезапусти с тем же доменом, когда A-запись будет на $SERVER_IP."
  fi
fi

# ---------- 1. Каталог + конфиги (секреты на сервере) ----------
say "Шаг 1/6 — Готовлю каталог и конфиги в $APP_DIR."
mkdir -p "$APP_DIR"; cd "$APP_DIR"
gen(){ openssl rand -base64 "$1" | tr -dc 'A-Za-z0-9' | head -c "$2"; }
setenv(){ if grep -q "^$1=" .env 2>/dev/null; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi; }
if [ ! -f .env ]; then
  cat > .env <<EOF
POSTGRES_USER=n8n
POSTGRES_DB=n8n
POSTGRES_PASSWORD=$(gen 48 32)
N8N_ENCRYPTION_KEY=$(gen 64 40)
N8N_HOST=localhost
N8N_PROTOCOL=http
N8N_SECURE_COOKIE=false
WEBHOOK_URL=
N8N_PUBLISH=0.0.0.0:5678:5678
TZ=Europe/Berlin
EOF
  chmod 600 .env
  ok "Сгенерированы секреты (пароль БД, ключ шифрования n8n) → .env"
  warn "Не теряй $APP_DIR/.env и НЕ меняй N8N_ENCRYPTION_KEY после первого старта."
else
  ok ".env уже существует — секреты сохранены, не трогаю"
fi

cat > docker-compose.yml <<'COMPOSE'
services:
  postgres:
    image: postgres:16
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
    volumes:
      - postgres-data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 10s
      timeout: 5s
      retries: 5
  n8n:
    image: docker.n8n.io/n8nio/n8n:latest
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
    environment:
      DB_TYPE: postgresdb
      DB_POSTGRESDB_HOST: postgres
      DB_POSTGRESDB_PORT: 5432
      DB_POSTGRESDB_DATABASE: ${POSTGRES_DB}
      DB_POSTGRESDB_USER: ${POSTGRES_USER}
      DB_POSTGRESDB_PASSWORD: ${POSTGRES_PASSWORD}
      N8N_ENCRYPTION_KEY: ${N8N_ENCRYPTION_KEY}
      N8N_HOST: ${N8N_HOST:-localhost}
      N8N_PORT: 5678
      N8N_PROTOCOL: ${N8N_PROTOCOL:-http}
      N8N_SECURE_COOKIE: ${N8N_SECURE_COOKIE:-false}
      WEBHOOK_URL: ${WEBHOOK_URL:-}
      GENERIC_TIMEZONE: ${TZ:-UTC}
    ports:
      - "${N8N_PUBLISH:-0.0.0.0:5678:5678}"
    volumes:
      - n8n-data:/home/node/.n8n
volumes:
  postgres-data:
  n8n-data:
COMPOSE
ok "docker-compose.yml записан"

# ---------- 2. Система ----------
say "Шаг 2/6 — Обновляю систему (пара минут)."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y -qq && apt-get upgrade -y -qq
apt-get install -y -qq ca-certificates curl openssl
ok "Система обновлена"

# ---------- 3. Docker ----------
say "Шаг 3/6 — Ставлю Docker."
if command -v docker >/dev/null 2>&1; then ok "Docker уже установлен"; else
  curl -fsSL https://get.docker.com | sh >/dev/null 2>&1 && ok "Docker установлен"
fi
docker compose version >/dev/null 2>&1 || apt-get install -y -qq docker-compose-plugin
ok "Docker Compose готов"

# ---------- 4. fail2ban ----------
say "Шаг 4/6 — Ставлю fail2ban (тихая защита SSH)."
apt-get install -y -qq fail2ban && systemctl enable --now fail2ban >/dev/null 2>&1 && ok "fail2ban активен"

# ---------- 5. Запуск стека ----------
say "Шаг 5/6 — Поднимаю PostgreSQL + n8n."
docker compose pull -q
docker compose up -d
ok "Контейнеры запущены"

# ---------- 6. Ожидание ----------
say "Шаг 6/6 — Жду готовности n8n (до 2 минут)."
UP=0
for i in $(seq 1 24); do
  if curl -fsS "http://127.0.0.1:5678/healthz" >/dev/null 2>&1; then ok "n8n отвечает"; UP=1; break; fi
  sleep 5
done
[ "$UP" -eq 1 ] || warn "n8n пока не ответил. Проверь:  cd $APP_DIR && docker compose logs n8n"

# ---------- HTTPS (если домен готов) ----------
if [ "$DO_HTTPS" -eq 1 ]; then
  say "Домен — настраиваю HTTPS для $DOMAIN."
  set +e
  apt-get install -y -qq nginx certbot python3-certbot-nginx
  cat >/etc/nginx/sites-available/n8n <<NGINX
server {
    listen 80;
    server_name ${DOMAIN};
    client_max_body_size 50M;
    location / {
        proxy_pass http://127.0.0.1:5678;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 600s;
    }
}
NGINX
  ln -sf /etc/nginx/sites-available/n8n /etc/nginx/sites-enabled/n8n
  rm -f /etc/nginx/sites-enabled/default
  nginx -t && systemctl reload nginx
  if certbot --nginx -d "$DOMAIN" --redirect --agree-tos -m "$EMAIL" --no-eff-email -n; then
    setenv N8N_HOST "$DOMAIN"
    setenv N8N_PROTOCOL "https"
    setenv N8N_SECURE_COOKIE "true"
    setenv WEBHOOK_URL "https://$DOMAIN/"
    setenv N8N_PUBLISH "127.0.0.1:5678:5678"
    docker compose up -d
    ok "HTTPS активен"
  else
    warn "Сертификат не выпустился (проверь DNS и порт 80). n8n остаётся на http://$SERVER_IP:5678."
    DO_HTTPS=0
  fi
  set -e
fi

# ---------- Итог ----------
say "Готово!"
if [ "$DO_HTTPS" -eq 1 ]; then ADDR="https://$DOMAIN"; else ADDR="http://$SERVER_IP:5678"; fi
echo
echo "  ┌──────────────────────────────────────────────"
echo "  │  n8n доступен:  $ADDR"
echo "  │  Открой в браузере и создай первый аккаунт (это твой логин+пароль)."
echo "  └──────────────────────────────────────────────"
echo
echo "  Проект: $PROJECT   Файлы: $APP_DIR   (.env с секретами — сохрани копию)"
[ "$DO_HTTPS" -eq 1 ] || echo "  HTTPS не включён. Хочешь https — перезапусти команду и укажи домен (A-запись на $SERVER_IP)."
echo
ok "Установка завершена."
