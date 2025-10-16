#!/usr/bin/env bash
set -Eeuo pipefail

# GLPI automated installation script
# - Generates random MariaDB root and GLPI user passwords if not provided
# - Installs Apache, PHP, MariaDB
# - Creates database and user for GLPI
# - Deploys GLPI under /var/www/glpi and configures Apache vhost
# - Attempts a non-interactive GLPI install if CLI is available
#
# Usage:
#   sudo bash install_glpi.sh [--glpi-version VERSION] [--fqdn host.domain] [--db-name glpidb] [--db-user glpi]
# Env overrides:
#   SQLROOTPWD, SQLGLPIPWD, GLPI_VERSION, GLPI_DB_NAME, GLPI_DB_USER, GLPI_FQDN

if [[ $(id -u) -ne 0 ]]; then
  echo "This script must be run as root (use sudo)." >&2
  exit 1
fi

GLPI_VERSION=${GLPI_VERSION:-10.0.15}
GLPI_DB_NAME=${GLPI_DB_NAME:-glpidb}
GLPI_DB_USER=${GLPI_DB_USER:-glpi}
GLPI_FQDN=${GLPI_FQDN:-glpi.local}

# Generate passwords if not provided
SQLROOTPWD=${SQLROOTPWD:-$(openssl rand -base64 48 | cut -c1-12)}
SQLGLPIPWD=${SQLGLPIPWD:-$(openssl rand -base64 48 | cut -c1-12)}

log() { printf "\n[%s] %s\n" "$(date +%H:%M:%S)" "$*"; }
fail() { echo "ERROR: $*" >&2; exit 1; }

# Detect OS family and package manager
OS_FAMILY="unknown"
if [[ -f /etc/os-release ]]; then
  . /etc/os-release
  case "${ID_LIKE:-$ID}" in
    *debian*|*ubuntu*) OS_FAMILY="debian" ;;
    *rhel*|*fedora*|*centos*|*rocky*|*almalinux*) OS_FAMILY="rhel" ;;
  esac
fi
[[ "$OS_FAMILY" != "unknown" ]] || fail "Unsupported OS. Need Debian/Ubuntu or RHEL-like."

log "Detected OS family: $OS_FAMILY"

install_dependencies_debian() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl ca-certificates lsb-release gnupg2 tzdata unzip tar
  apt-get install -y apache2 mariadb-server mariadb-client
  # PHP and extensions
  apt-get install -y php php-cli libapache2-mod-php php-mysql php-xml php-curl php-gd php-intl php-ldap php-imap php-zip php-bz2 php-apcu php-mbstring php-xmlrpc
  a2enmod php* rewrite headers expires || true
  systemctl enable --now apache2
  systemctl enable --now mariadb
}

install_dependencies_rhel() {
  dnf -y install epel-release || yum -y install epel-release || true
  (dnf -y install httpd mariadb-server mariadb php php-cli php-mysqlnd php-xml php-gd php-intl php-ldap php-imap php-zip php-bz2 php-pecl-apcu php-mbstring php-xmlrpc unzip tar curl ca-certificates || \
   yum -y install httpd mariadb-server mariadb php php-cli php-mysqlnd php-xml php-gd php-intl php-ldap php-imap php-zip php-bz2 php-pecl-apcu php-mbstring php-xmlrpc unzip tar curl ca-certificates)
  systemctl enable --now httpd
  systemctl enable --now mariadb
}

log "Installing dependencies..."
if [[ "$OS_FAMILY" == "debian" ]]; then
  install_dependencies_debian
  APACHE_USER="www-data"; APACHE_GROUP="www-data"; APACHE_SVC="apache2"; APACHE_CONF_DIR="/etc/apache2/sites-available"; APACHE_DOCROOT="/var/www"; APACHE_VHOST_CMD_ENABLE="a2ensite"
else
  install_dependencies_rhel
  APACHE_USER="apache"; APACHE_GROUP="apache"; APACHE_SVC="httpd"; APACHE_CONF_DIR="/etc/httpd/conf.d"; APACHE_DOCROOT="/var/www"; APACHE_VHOST_CMD_ENABLE=""
fi

# Secure MariaDB root account (skip if already secured)
log "Configuring MariaDB root password and security..."
mysql_secure() {
  mysql -u root -e "SELECT 1" >/dev/null 2>&1 && ROOT_HAS_NO_PWD=$? || ROOT_HAS_NO_PWD=$?
  if [[ $ROOT_HAS_NO_PWD -eq 0 ]]; then
    # Try without password; set one
    mysql -u root <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED BY '${SQLROOTPWD}';
FLUSH PRIVILEGES;
SQL
  else
    # Root already password-protected: try using provided SQLROOTPWD; if fails, abort with hint
    if ! mysql -u root -p"${SQLROOTPWD}" -e "SELECT 1" >/dev/null 2>&1; then
      fail "Cannot authenticate as MariaDB root. If root has an existing password, set SQLROOTPWD to that value and rerun."
    fi
  fi
}

mysql_secure

log "Creating database ${GLPI_DB_NAME} and user ${GLPI_DB_USER}..."
mysql -u root -p"${SQLROOTPWD}" <<SQL
CREATE DATABASE IF NOT EXISTS \`${GLPI_DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${GLPI_DB_USER}'@'localhost' IDENTIFIED BY '${SQLGLPIPWD}';
GRANT ALL PRIVILEGES ON \`${GLPI_DB_NAME}\`.* TO '${GLPI_DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL

# Download GLPI
GLPI_DIR="${APACHE_DOCROOT}/glpi"
log "Downloading GLPI ${GLPI_VERSION}..."
TMPDIR=$(mktemp -d)
cd "$TMPDIR"
GLPI_TARBALL="glpi-${GLPI_VERSION}.tgz"
curl -fsSL -o "$GLPI_TARBALL" "https://github.com/glpi-project/glpi/releases/download/${GLPI_VERSION}/glpi-${GLPI_VERSION}.tgz" || \
  curl -fsSL -o "$GLPI_TARBALL" "https://github.com/glpi-project/glpi/releases/latest/download/glpi-${GLPI_VERSION}.tgz"
tar xf "$GLPI_TARBALL"
mkdir -p "$GLPI_DIR"
rsync -a glpi/ "$GLPI_DIR" 2>/dev/null || cp -a glpi/* "$GLPI_DIR"/

# Set permissions
log "Setting permissions..."
chown -R ${APACHE_USER}:${APACHE_GROUP} "$GLPI_DIR"
find "$GLPI_DIR" -type d -exec chmod 755 {} +
find "$GLPI_DIR" -type f -exec chmod 644 {} +
chmod -R 750 "$GLPI_DIR"/files "$GLPI_DIR"/config || true

# Apache vhost
log "Configuring Apache vhost..."
if [[ "$OS_FAMILY" == "debian" ]]; then
  cat >"${APACHE_CONF_DIR}/glpi.conf" <<VHOST
<VirtualHost *:80>
    ServerName ${GLPI_FQDN}
    DocumentRoot ${GLPI_DIR}
    <Directory ${GLPI_DIR}>
        Require all granted
        AllowOverride All
        Options FollowSymLinks
    </Directory>
    ErrorLog \\${APACHE_DOCROOT}/glpi-error.log
    CustomLog \\${APACHE_DOCROOT}/glpi-access.log combined
</VirtualHost>
VHOST
  $APACHE_VHOST_CMD_ENABLE glpi.conf || true
  a2enmod rewrite || true
  systemctl reload ${APACHE_SVC}
else
  cat >"${APACHE_CONF_DIR}/glpi.conf" <<VHOST
<VirtualHost *:80>
    ServerName ${GLPI_FQDN}
    DocumentRoot ${GLPI_DIR}
    <Directory ${GLPI_DIR}>
        Require all granted
        AllowOverride All
        Options FollowSymLinks
    </Directory>
    ErrorLog logs/glpi-error.log
    CustomLog logs/glpi-access.log combined
</VirtualHost>
VHOST
  systemctl reload ${APACHE_SVC}
fi

# Attempt CLI install if available
log "Attempting GLPI CLI install (if supported)..."
if [[ -f "${GLPI_DIR}/bin/console" ]]; then
  sudo -u ${APACHE_USER} php "${GLPI_DIR}/bin/console" db:configure \
    --db-host=localhost \
    --db-port=3306 \
    --db-name="${GLPI_DB_NAME}" \
    --db-user="${GLPI_DB_USER}" \
    --db-password="${SQLGLPIPWD}" || true
  sudo -u ${APACHE_USER} php "${GLPI_DIR}/bin/console" glpi:database:install \
    --db-host=localhost \
    --db-port=3306 \
    --db-name="${GLPI_DB_NAME}" \
    --db-user="${GLPI_DB_USER}" \
    --db-password="${SQLGLPIPWD}" \
    --default-lang=fr_FR \
    --no-interaction || true
fi

# Output credentials
cat <<CREDS

Installation complete.

MariaDB root password (SQLROOTPWD): ${SQLROOTPWD}
GLPI DB user: ${GLPI_DB_USER}
GLPI DB password (SQLGLPIPWD): ${SQLGLPIPWD}
GLPI URL: http://${GLPI_FQDN}/

If CLI install did not finalize, open the URL to finish web installer.
CREDS

