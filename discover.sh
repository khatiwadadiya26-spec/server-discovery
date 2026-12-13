#!/usr/bin/env bash
# =============================================================================
# discover.sh - READ-ONLY discovery for migration (12-factor: Codebase,
# Config, Backing services).
# It only lists/inspects. It changes nothing. Env VALUES are never printed,
# only variable NAMES.
#
# Usage:  bash discover.sh
# Output: printed on screen AND saved to ./discovery-<host>-<date>.txt
# =============================================================================
set -u

SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
DIRS="/opt /srv /var/www /home"
OUT="discovery-$(hostname)-$(date +%F-%H%M).txt"
exec > >(tee "$OUT") 2>&1

sec()  { printf '\n\n################ %s ################\n' "$*"; }
sub()  { printf '\n--- %s ---\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

echo "Host: $(hostname) | Date: $(date) | User: $(id -un)"
echo "OS:   $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"

# =============================================================================
sec "1. CODEBASE"
# =============================================================================

sub "1a. Docker containers"
if have docker; then
  docker ps -a --format "table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}"

  sub "Compose projects"
  docker compose ls -a 2>/dev/null || echo "(docker compose not available)"

  sub "Docker volumes"
  docker volume ls

  sub "Per-container image details (name, tag, origin, registry?, built locally?)"
  for c in $(docker ps -a --format '{{.Names}}'); do
    echo
    echo "### Container: $c"
    img_name=$(docker inspect -f '{{.Config.Image}}' "$c")
    img_id=$(docker inspect -f '{{.Image}}' "$c")
    echo "Image name:tag    : $img_name"
    echo "Image ID          : $img_id"
    docker image inspect "$img_id" \
      --format 'Tags              : {{.RepoTags}}
Registry digests  : {{.RepoDigests}}
Image created     : {{.Created}}
Built-from parent : {{.Parent}}' 2>/dev/null
    digests=$(docker image inspect "$img_id" --format '{{len .RepoDigests}}' 2>/dev/null)
    if [ "${digests:-0}" = "0" ]; then
      echo "VERDICT           : NO registry digest -> image was probably BUILT LOCALLY on this server (or never pushed)"
    else
      echo "VERDICT           : Has registry digest -> image was PULLED from a registry (see digest above)"
    fi
    echo "Compose project   : $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c")"
    echo "Compose workdir   : $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c")"
    echo "Compose files     : $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$c")"
    echo "Restart policy    : $(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$c")"
    echo "Mounts:"
    docker inspect --format '{{range .Mounts}}   {{println .Type .Source "->" .Destination}}{{end}}' "$c"
    echo "Env var NAMES (values hidden):"
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" | sed -E 's/=.*//' | sed 's/^/   /' | sort -u
  done

  sub "All local images"
  docker images --format "table {{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.CreatedSince}}\t{{.Size}}"
else
  echo "Docker not installed."
fi

sub "1b. Running systemd services"
systemctl list-units --type=service --state=running --no-pager

sub "1c. Common application directories"
for d in /opt /srv /var/www /home; do
  echo; echo ">> $d"; $SUDO ls -lah "$d" 2>&1
done

sub "1d. Git repositories"
$SUDO find $DIRS -type d -name ".git" -prune -print 2>/dev/null | while read -r g; do
  r=$(dirname "$g")
  echo
  echo "### Repo: $r"
  G="$SUDO git -c safe.directory=* -C $r"
  echo "Remote(s)         : $($G remote -v 2>/dev/null | tr '\n' ' ')"
  echo "Branch            : $($G rev-parse --abbrev-ref HEAD 2>/dev/null)"
  echo "Deployed commit   : $($G log -1 --format='%h | %ad | %an | %s' --date=short 2>/dev/null)"
  echo "Nearest tag       : $($G describe --tags --always 2>/dev/null)"
  n=$($G status --porcelain 2>/dev/null | wc -l)
  echo "UNCOMMITTED files : $n   <-- if >0, server has changes never committed!"
  [ "$n" -gt 0 ] && $G status --short 2>/dev/null | head -20 | sed 's/^/     /'
  echo "Unpushed commits  : $($G log --oneline @{u}..HEAD 2>/dev/null | wc -l)"
done
echo
echo "(If nothing is listed above, no Git repos were found in: $DIRS)"

sub "1e. Dependency / build manifests (what the apps need)"
$SUDO find $DIRS -maxdepth 4 \
  \( -name node_modules -o -name vendor -o -name .git -o -name venv -o -name .venv \) -prune -o \
  -type f \( -name "Dockerfile*" -o -name "docker-compose*.y*ml" -o -name "compose.y*ml" \
  -o -name "requirements*.txt" -o -name "pyproject.toml" -o -name "Pipfile" \
  -o -name "package.json" -o -name "package-lock.json" -o -name "yarn.lock" \
  -o -name "composer.json" -o -name "Gemfile" -o -name "go.mod" -o -name "pom.xml" \
  -o -name "build.gradle" -o -name "Cargo.toml" \) -print 2>/dev/null

sub "1f. Runtimes installed"
for t in python3 pip3 node npm php ruby java go dotnet; do
  have "$t" && echo "$t: $($t --version 2>&1 | head -1)"
done

# =============================================================================
sec "2. CONFIG"
# =============================================================================

sub "2a. .env files found"
ENVFILES=$($SUDO find $DIRS -type f \( -name ".env" -o -name ".env.*" -o -name "*.env" \) \
  -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null)
echo "${ENVFILES:-(none found)}"

sub "2b. Variable NAMES in each .env file (values are NOT shown)"
echo "$ENVFILES" | while read -r f; do
  [ -z "$f" ] && continue
  echo; echo ">> $f   (perms: $($SUDO stat -c '%a %U:%G' "$f"))"
  $SUDO sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/   \2/p' "$f" | sort -u
done

sub "2c. Custom systemd units (user, workdir, env files, start command)"
for u in $(systemctl list-units --type=service --state=running --no-legend --plain | awk '{print $1}'); do
  fp=$(systemctl show "$u" -p FragmentPath --value)
  case "$fp" in
    /etc/systemd/system/*|/usr/local/lib/systemd/*|/run/systemd/system/*)
      echo; echo "### $u"
      systemctl show "$u" -p FragmentPath -p User -p WorkingDirectory -p EnvironmentFiles -p ExecStart --no-pager
      ;;
  esac
done

sub "2d. Reverse proxies (Caddy / Nginx)"
echo "Active state:"
for s in caddy nginx apache2 httpd haproxy traefik; do
  printf '   %-8s %s\n' "$s" "$(systemctl is-active $s 2>/dev/null)"
done
echo; echo "Config files:"
$SUDO find /etc/caddy /etc/nginx -maxdepth 4 -type f -print 2>/dev/null
echo; echo "Routing rules (domains -> upstreams):"
$SUDO grep -rnE '^\s*(server_name|proxy_pass|root|reverse_proxy|fastcgi_pass|listen|file_server|[a-zA-Z0-9.*-]+\.[a-z]{2,}\s*\{)' \
  /etc/caddy /etc/nginx 2>/dev/null | grep -v '^\S*:[0-9]*:\s*#' | head -150

sub "2e. Listening ports"
$SUDO ss -lntup

# =============================================================================
sec "3. BACKING SERVICES (databases, caches)"
# =============================================================================

sub "3a. Database software running as systemd services"
systemctl list-units --type=service --all --no-pager | grep -Ei 'postgres|mysql|mariadb|mongo|redis|rabbit|memcache|elastic' \
  || echo "(no DB services found in systemd)"

sub "3b. Database ports (5432 pg, 3306 mysql, 27017 mongo, 6379 redis, 5672 rabbit, 11211 memcached, 9200 elastic)"
$SUDO ss -lntup | grep -E ':(5432|3306|27017|6379|5672|11211|9200)\b' || echo "(none listening)"

sub "3c. Database data directories on host"
for p in /var/lib/postgresql /var/lib/mysql /var/lib/mongodb /var/lib/redis /var/lib/rabbitmq; do
  [ -d "$p" ] && { echo ">> $p  (size: $($SUDO du -sh "$p" 2>/dev/null | cut -f1))"; }
done

sub "3d. Docker database containers and their storage"
if have docker; then
  DBC=$(docker ps -a --format '{{.Names}} {{.Image}}' | grep -Ei 'postgres|mysql|mariadb|mongo|redis|rabbit|memcache|elastic' | awk '{print $1}')
  if [ -z "$DBC" ]; then
    echo "(no database containers found)"
  else
    for c in $DBC; do
      echo; echo "### $c  (image: $(docker inspect -f '{{.Config.Image}}' "$c"))"
      docker inspect --format '{{range .Mounts}}{{println .Type .Source "->" .Destination}}{{end}}' "$c"
    done
  fi
fi

sub "3e. Client-side hints: DB-related var NAMES in .env files (values hidden)"
echo "$ENVFILES" | while read -r f; do
  [ -z "$f" ] && continue
  hits=$($SUDO sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\2/p' "$f" \
        | grep -Ei 'DB|DATABASE|POSTGRES|MYSQL|MONGO|REDIS|HOST|PORT|S3|SMTP|MAIL|BUCKET|API' | sort -u)
  [ -n "$hits" ] && { echo ">> $f"; echo "$hits" | sed 's/^/   /'; }
done

echo
echo "================ DONE. Report saved to: $(pwd)/$OUT ================"
