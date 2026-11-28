#!/bin/bash

# Voraussetzungen: curl wird fuer alles benoetigt
if ! command -v curl &> /dev/null; then
    echo "[INFO] Installiere fehlende Voraussetzungen (curl)..."
    sudo apt-get update && sudo apt-get install -y curl
fi

# Stoppe bei Fehlern
set -e

# Fortschrittsanzeige Funktion
echo_step() {
  echo -e "\n[ $1% ] $2"
}

# Funktion zur Installation nur wenn Paket fehlt
install_if_missing() {
  for pkg in "$@"; do
    if dpkg -s "$pkg" &> /dev/null; then
      echo "[INFO] Paket '$pkg' ist bereits installiert."
    else
      echo "[INFO] Installiere fehlendes Paket '$pkg'..."
      sudo apt install -y "$pkg"
    fi
  done
}

clear

echo "### Solarmanager Setup ###"
echo ""

### Alle Benutzereingaben am Anfang sammeln
IP_ADDR=$(hostname -I | awk '{print $1}')
if [ -z "$IP_ADDR" ]; then
  IP_ADDR="127.0.0.1"
fi

echo "Erkannte IP-Adresse: $IP_ADDR"
echo ""
echo "Unter welcher Adresse soll der Solarmanager erreichbar sein?"
echo "  Beispiele: solarmanager.local, 192.168.178.50, mein-solar.home"
echo ""
read -p "Hostname/IP [solarmanager.local]: " SERVER_HOST
SERVER_HOST="${SERVER_HOST:-solarmanager.local}"
echo ""
read -p "MariaDB Root-Passwort [solarmanager]: " DB_ROOT_PASSWORD
DB_ROOT_PASSWORD="${DB_ROOT_PASSWORD:-solarmanager}"

echo ""
echo "SSL/HTTPS-Konfiguration:"
echo "  1) Self-Signed-Zertifikat  (Standard, fuer lokales Netzwerk)"
echo "  2) Let's Encrypt           (nur fuer oeffentliche Domains, NICHT fuer .local)"
echo "  3) Kein SSL                (nur HTTP)"
echo ""
read -p "SSL-Modus [1]: " ssl_choice
ssl_choice=${ssl_choice:-1}

case "$ssl_choice" in
    2) ssl_mode="letsencrypt" ;;
    3) ssl_mode="none" ;;
    *) ssl_mode="selfsigned" ;;
esac

if [ "$ssl_mode" = "letsencrypt" ]; then
    if [[ "$SERVER_HOST" == *.local ]] || [[ "$SERVER_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ "$SERVER_HOST" == localhost ]]; then
        echo "[FEHLER] Let's Encrypt funktioniert nur mit oeffentlichen Domains (z.B. mein-solar.de)."
        echo "         '$SERVER_HOST' ist eine lokale Adresse. Bitte Self-Signed (1) oder Kein SSL (3) waehlen."
        exit 1
    fi
    read -p "E-Mail-Adresse fuer Let's Encrypt: " le_email
    if [ -z "$le_email" ]; then
        echo "[FEHLER] E-Mail-Adresse ist fuer Let's Encrypt erforderlich."
        exit 1
    fi
fi

echo ""
echo "[INFO] Hostname:      $SERVER_HOST"
echo "[INFO] DB-Passwort:   $DB_ROOT_PASSWORD"
echo "[INFO] SSL-Modus:     $ssl_mode"
echo ""
echo "Starte Installation..."


### 15% Hostname und mDNS (Avahi) einrichten
echo_step 15 "Hostname und mDNS einrichten..."
if [[ "$SERVER_HOST" == *.local ]]; then
  install_if_missing avahi-daemon
  sudo systemctl enable avahi-daemon
  sudo systemctl start avahi-daemon
  echo "[OK] mDNS aktiv - '$SERVER_HOST' im Netzwerk erreichbar."
else
  echo "[INFO] Kein .local-Hostname - mDNS wird nicht eingerichtet."
fi

### 20% Apache, PHP, MariaDB Installation
echo_step 20 "Installiere Apache, PHP, MariaDB und notwendige Pakete..."
install_if_missing apache2 php libapache2-mod-php mariadb-server php-mysql debconf-utils ufw

### 30% phpMyAdmin Installation
echo_step 30 "Installiere und konfiguriere phpMyAdmin..."
echo "phpmyadmin phpmyadmin/dbconfig-install boolean true" | sudo debconf-set-selections
echo "phpmyadmin phpmyadmin/app-password-confirm password $DB_ROOT_PASSWORD" | sudo debconf-set-selections
echo "phpmyadmin phpmyadmin/mysql/admin-pass password $DB_ROOT_PASSWORD" | sudo debconf-set-selections
echo "phpmyadmin phpmyadmin/mysql/app-pass password $DB_ROOT_PASSWORD" | sudo debconf-set-selections
echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2" | sudo debconf-set-selections
install_if_missing phpmyadmin

### 40% MariaDB User Setup
echo_step 40 "MariaDB Root- und pi-User einrichten..."

SQL_FILE=$(mktemp)
cat > "$SQL_FILE" <<SQLEOF
CREATE USER IF NOT EXISTS 'pi'@'%' IDENTIFIED BY '$DB_ROOT_PASSWORD';
GRANT ALL PRIVILEGES ON *.* TO 'pi'@'%' WITH GRANT OPTION;
GRANT ALL PRIVILEGES ON *.* TO 'root'@'%' IDENTIFIED BY '$DB_ROOT_PASSWORD' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQLEOF

# set -e deaktivieren, da der erste Versuch fehlschlagen darf
set +e
sudo mysql < "$SQL_FILE" > /dev/null 2>&1
if [ $? -ne 0 ]; then
  sudo mysql -u root -p"$DB_ROOT_PASSWORD" < "$SQL_FILE" > /dev/null 2>&1
  if [ $? -ne 0 ]; then
    echo "[FEHLER] MariaDB-Zugang fehlgeschlagen. Bitte Passwort pruefen."
    rm -f "$SQL_FILE"
    exit 1
  fi
fi
set -e
rm -f "$SQL_FILE"
echo "[OK] MariaDB User eingerichtet."

### 50% MariaDB Konfiguration
echo_step 50 "Erlaube externen Zugriff auf MariaDB..."
sudo sed -i 's/^bind-address\s*=.*/#bind-address = 127.0.0.1/' /etc/mysql/mariadb.conf.d/50-server.cnf
sudo systemctl restart mariadb

### 55% Firewall Konfiguration
echo_step 55 "Firewall konfigurieren und Ports freigeben..."
sudo ufw allow 22/tcp
sudo ufw allow 80/tcp
sudo ufw allow 90/tcp
if [ "$ssl_mode" != "none" ]; then
    sudo ufw allow 443/tcp
    sudo ufw allow 453/tcp
fi
sudo ufw allow 3306/tcp
sudo ufw allow 5000/tcp
sudo ufw --force enable
sudo ufw reload

### 60% Apache Module aktivieren
echo_step 60 "Apache Module aktivieren..."
if ! grep -q 'Include /etc/phpmyadmin/apache.conf' /etc/apache2/apache2.conf; then
  sudo bash -c "echo 'Include /etc/phpmyadmin/apache.conf' >> /etc/apache2/apache2.conf"
fi
sudo a2enmod rewrite
sudo a2enmod proxy
sudo a2enmod proxy_http
if [ "$ssl_mode" != "none" ]; then
    sudo a2enmod ssl
    sudo a2enmod headers
fi

### 63% SSL-Zertifikat generieren/beschaffen
if [ "$ssl_mode" = "selfsigned" ]; then
    echo_step 63 "Self-Signed SSL-Zertifikat generieren..."
    CERT_DIR="/etc/ssl/solarmanager"
    CERT_FILE="$CERT_DIR/solarmanager.crt"
    KEY_FILE="$CERT_DIR/solarmanager.key"

    echo "[INFO] Generiere Self-Signed-Zertifikat (10 Jahre) fuer '$SERVER_HOST'..."
    sudo mkdir -p "$CERT_DIR"

    # SubjectAltName je nach Eingabe (IP oder DNS)
    SAN_ENTRIES="DNS:localhost,IP:$IP_ADDR"
    if [[ "$SERVER_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      SAN_ENTRIES="IP:$SERVER_HOST,DNS:localhost"
    else
      SAN_ENTRIES="DNS:$SERVER_HOST,DNS:localhost,IP:$IP_ADDR"
    fi

    sudo openssl req -x509 -nodes -days 3650 \
      -newkey rsa:2048 \
      -keyout "$KEY_FILE" \
      -out "$CERT_FILE" \
      -subj "/CN=$SERVER_HOST" \
      -addext "subjectAltName=$SAN_ENTRIES"
    sudo chmod 600 "$KEY_FILE"
    sudo chmod 644 "$CERT_FILE"
    echo "[OK] Self-Signed Zertifikat generiert."

elif [ "$ssl_mode" = "letsencrypt" ]; then
    echo_step 63 "Let's Encrypt Zertifikat beschaffen..."
    install_if_missing certbot

    # Temporaeren HTTP-VirtualHost fuer certbot-Challenge einrichten
    sudo tee /etc/apache2/sites-available/solarmanager-http-temp.conf > /dev/null <<EOF
<VirtualHost *:80>
    ServerName $SERVER_HOST
    DocumentRoot /var/www/html
</VirtualHost>
EOF
    sudo a2ensite solarmanager-http-temp.conf > /dev/null 2>&1
    sudo a2dissite 000-default.conf > /dev/null 2>&1
    sudo systemctl restart apache2

    echo "[INFO] Fordere Let's Encrypt Zertifikat fuer '$SERVER_HOST' an..."
    sudo certbot certonly --webroot -w /var/www/html \
        -d "$SERVER_HOST" \
        --non-interactive --agree-tos --email "$le_email"

    CERT_FILE="/etc/letsencrypt/live/$SERVER_HOST/fullchain.pem"
    KEY_FILE="/etc/letsencrypt/live/$SERVER_HOST/privkey.pem"

    # Temporaere Site entfernen
    sudo a2dissite solarmanager-http-temp.conf > /dev/null 2>&1
    sudo rm -f /etc/apache2/sites-available/solarmanager-http-temp.conf

    # Auto-Renewal Timer aktivieren
    if systemctl list-unit-files | grep -q certbot.timer; then
        sudo systemctl enable certbot.timer
        sudo systemctl start certbot.timer
    fi

    echo "[OK] Let's Encrypt Zertifikat beschafft."
else
    echo_step 63 "Kein SSL - ueberspringe Zertifikat-Generierung."
fi

### 66% Apache VirtualHosts einrichten
echo_step 66 "Apache VirtualHosts einrichten..."

# HTTPS VirtualHosts nur bei aktiviertem SSL
if [ "$ssl_mode" != "none" ]; then
    # HTTPS Frontend (Port 443)
    sudo tee /etc/apache2/sites-available/solarmanager-ssl.conf > /dev/null <<EOF
<VirtualHost *:443>
    ServerName $SERVER_HOST
    DocumentRoot /var/www/html

    SSLEngine on
    SSLCertificateFile $CERT_FILE
    SSLCertificateKeyFile $KEY_FILE

    Header always set Strict-Transport-Security "max-age=31536000; includeSubDomains"

    <Directory "/var/www/html">
        RewriteEngine on
        RewriteCond %{REQUEST_FILENAME} -f [OR]
        RewriteCond %{REQUEST_FILENAME} -d
        RewriteRule ^ - [L]
        RewriteRule ^ index.html [L]
    </Directory>

    ErrorLog \${APACHE_LOG_DIR}/solarmanager-ssl-error.log
    CustomLog \${APACHE_LOG_DIR}/solarmanager-ssl-access.log common
</VirtualHost>
EOF

    # HTTPS Backend-API (Port 453)
    sudo tee /etc/apache2/sites-available/solarmanager-api-ssl.conf > /dev/null <<EOF
<VirtualHost *:453>
    ServerName $SERVER_HOST
    ProxyPreserveHost On
    ProxyPass / http://localhost:5000/
    ProxyPassReverse / http://localhost:5000/

    SSLEngine on
    SSLCertificateFile $CERT_FILE
    SSLCertificateKeyFile $KEY_FILE

    Header always set Strict-Transport-Security "max-age=31536000; includeSubDomains"

    ErrorLog \${APACHE_LOG_DIR}/solarmanager-api-ssl-error.log
    CustomLog \${APACHE_LOG_DIR}/solarmanager-api-ssl-access.log common
</VirtualHost>
EOF
fi

# HTTP Frontend (Port 80)
sudo tee /etc/apache2/sites-available/solarmanager-redirect.conf > /dev/null <<EOF
<VirtualHost *:80>
    ServerName $SERVER_HOST
    DocumentRoot /var/www/html

    <Directory "/var/www/html">
        RewriteEngine on
        RewriteCond %{REQUEST_FILENAME} -f [OR]
        RewriteCond %{REQUEST_FILENAME} -d
        RewriteRule ^ - [L]
        RewriteRule ^ index.html [L]
    </Directory>

    ErrorLog \${APACHE_LOG_DIR}/solarmanager-error.log
    CustomLog \${APACHE_LOG_DIR}/solarmanager-access.log common
</VirtualHost>
EOF

# HTTP Backend-API (Port 90)
sudo tee /etc/apache2/sites-available/solarmanager-api-redirect.conf > /dev/null <<EOF
<VirtualHost *:90>
    ServerName $SERVER_HOST
    ProxyPreserveHost On
    ProxyPass / http://localhost:5000/
    ProxyPassReverse / http://localhost:5000/

    ErrorLog \${APACHE_LOG_DIR}/solarmanager-api-error.log
    CustomLog \${APACHE_LOG_DIR}/solarmanager-api-access.log common
</VirtualHost>
EOF

# Ports eintragen
if [ "$ssl_mode" != "none" ]; then
    if ! grep -q 'Listen 443' /etc/apache2/ports.conf; then
      sudo bash -c "echo 'Listen 443' >> /etc/apache2/ports.conf"
    fi
    if ! grep -q 'Listen 453' /etc/apache2/ports.conf; then
      sudo bash -c "echo 'Listen 453' >> /etc/apache2/ports.conf"
    fi
fi
if ! grep -q 'Listen 90' /etc/apache2/ports.conf; then
  sudo bash -c "echo 'Listen 90' >> /etc/apache2/ports.conf"
fi

# Alte Sites deaktivieren, neue aktivieren
sudo a2dissite 000-default.conf 2>/dev/null || true
sudo a2dissite solarmanager.conf 2>/dev/null || true
if [ "$ssl_mode" != "none" ]; then
    sudo a2ensite solarmanager-ssl.conf
    sudo a2ensite solarmanager-api-ssl.conf
fi
sudo a2ensite solarmanager-redirect.conf
sudo a2ensite solarmanager-api-redirect.conf
sudo systemctl restart apache2

# Shared Library laden - vor der .NET-Installation, die sie nutzt. Immer frisch von GitHub,
# die Kopie daneben ist nur der Rueckfall (sie kann von einem frueheren Lauf stammen).
LIB_DIR="$(dirname "$0")"
if curl -fsSL "https://raw.githubusercontent.com/BBessler/Solarmanager/${SM_SKRIPT_REF:-main}/install/lib_solarmanager.sh" \
        -o "$LIB_DIR/lib_solarmanager.sh.neu"; then
    mv -f "$LIB_DIR/lib_solarmanager.sh.neu" "$LIB_DIR/lib_solarmanager.sh"
else
    rm -f "$LIB_DIR/lib_solarmanager.sh.neu"
fi
if [ ! -f "$LIB_DIR/lib_solarmanager.sh" ]; then
    echo "[FEHLER] Bibliothek lib_solarmanager.sh fehlt und ist nicht ladbar."
    exit 1
fi
. "$LIB_DIR/lib_solarmanager.sh"

### 80% .NET Core und Python Installation
echo_step 80 "Installiere .NET Core und Python APIs..."
# Die .NET-Laufzeit folgt in Schritt 83 - welche, steht im heruntergeladenen Backend-Release.
install_if_missing python3 python3-pip python3-dev build-essential libffi-dev libjpeg-dev zlib1g-dev libicu-dev
sudo pip3 install hyundai-kia-connect-api bimmer_connected --break-system-packages

### 83% GitHub Releases herunterladen
echo_step 83 "Lade Solarmanager Backend und Frontend von GitHub herunter..."

WEB_DIR="/var/www/html"

# Die Shared Library ist schon geladen (vor der .NET-Installation, Schritt 80 %).
sm_fetch_releases || exit 1

# Backend herunterladen
BACKEND_INFO=$(sm_get_latest "backend-" "stable")
BACKEND_TAG=$(echo "$BACKEND_INFO" | cut -d'|' -f1)
BACKEND_URL=$(echo "$BACKEND_INFO" | cut -d'|' -f2)
echo "[INFO] Lade Backend $BACKEND_TAG herunter..."
BACKEND_ARCHIV="/tmp/sm-backend-$$.tar.gz"
sm_download "$BACKEND_URL" "$BACKEND_ARCHIV" || exit 1

# ASP.NET Core Runtime, die dieses Release braucht (runtimeconfig im Archiv), ueber Microsofts
# dotnet-install.sh nach /opt/dotnet mit Link /usr/local/bin/dotnet - derselbe Ort wie frueher mit
# dem Fremdskript dotnet9pi. Nur die Laufzeit, kein SDK (Backend-Issue #403). Ohne lesbare
# runtimeconfig gilt die aktuelle Hauptversion 10.0, damit nie ein Pi ohne Laufzeit dasteht.
DOTNET_BENOETIGT=$(sm_dotnet_kanal_aus_archiv "$BACKEND_ARCHIV")
if ! sm_dotnet_laufzeit_sicherstellen true "${DOTNET_BENOETIGT:-10.0}"; then
    rm -f "$BACKEND_ARCHIV"
    echo "[FEHLER] .NET-Laufzeit konnte nicht installiert werden - Installation abgebrochen."
    exit 1
fi

sm_extract "$BACKEND_ARCHIV" "$WEB_DIR/backend" "true" || { rm -f "$BACKEND_ARCHIV"; exit 1; }
rm -f "$BACKEND_ARCHIV"
echo "[OK] Backend $BACKEND_TAG installiert."

# Frontend herunterladen
FRONTEND_INFO=$(sm_get_latest "frontend-" "stable")
FRONTEND_TAG=$(echo "$FRONTEND_INFO" | cut -d'|' -f1)
FRONTEND_URL=$(echo "$FRONTEND_INFO" | cut -d'|' -f2)
echo "[INFO] Lade Frontend $FRONTEND_TAG herunter..."
sm_download_and_extract "$FRONTEND_URL" "$WEB_DIR" "true" || exit 1
echo "[OK] Frontend $FRONTEND_TAG installiert."

### 84% Frontend-Konfiguration anpassen
echo_step 84 "Frontend Backend-URL konfigurieren..."
if [ "$ssl_mode" = "letsencrypt" ]; then
    FRONTEND_API_URL="https://$SERVER_HOST:453/"
elif [ "$ssl_mode" = "selfsigned" ]; then
    FRONTEND_API_URL="https://$IP_ADDR:453/"
else
    FRONTEND_API_URL="http://$IP_ADDR:90/"
fi
sudo tee "$WEB_DIR/config.json" > /dev/null <<EOF
{
  "API_URL": "${FRONTEND_API_URL}",
  "APP_ENV": "production"
}
EOF
echo "[OK] Frontend config.json auf '${FRONTEND_API_URL}' gesetzt."

### 85% Rechte setzen
echo_step 85 "Setze Rechte für /var/www/html..."
sudo chown -R pi:pi "$WEB_DIR"
sudo find "$WEB_DIR" -type d -exec chmod 755 {} \;
sudo find "$WEB_DIR" -type f -exec chmod 644 {} \;

### 90% Erstelle Solarmanager Service
echo_step 90 "Solarmanager Service erstellen..."
sudo tee /etc/systemd/system/solarmanager.service > /dev/null <<EOF
[Unit]
Description=Solarmanager
[Service]
WorkingDirectory=/var/www/html/backend/
ExecStart=dotnet /var/www/html/backend/Solarmanager.dll
StandardOutput=inherit
StandardError=inherit
Restart=always
KillSignal=SIGINT
User=pi
TimeoutSec=1800
Environment=ASPNETCORE_ENVIRONMENT=Production
Environment=DOTNET_PRINT_TELEMETRY_MESSAGE=false
Environment=ASPNETCORE_URLS="http://*:5000"
[Install]
WantedBy=multi-user.target
EOF

sudo systemctl enable solarmanager.service
sudo systemctl start solarmanager.service

echo "[INFO] Warte auf Backend-Start..."
if sm_health_check "http://localhost:5000/healthz" 60; then
    echo ""
    echo "[OK] Backend ist bereit."
else
    echo "[WARNUNG] Backend antwortet noch nicht. Bitte manuell pruefen: sudo systemctl status solarmanager.service"
fi

### 95% Apache Benutzerrechte
echo_step 95 "Apache Benutzerrechte setzen..."
sudo usermod -a -G www-data pi

### 97% Solardb-Datenbank erstellen und importieren (nur bei SQL-Datei und Zustimmung)
echo_step 99 "Prüfe auf vorhandene SQL-Datei und frage nach Datenbank-Wiederherstellung..."

DB_NAME="solardb"
DB_USER="root"
DB_PASS="$DB_ROOT_PASSWORD"
SQL_FILE="solardb.sql"

echo "[INFO] Erstelle Datenbank '$DB_NAME' (falls nicht vorhanden)..."
sudo mysql -u root -p"$DB_ROOT_PASSWORD" -e "CREATE DATABASE IF NOT EXISTS $DB_NAME;"

if [ -f "$SQL_FILE" ]; then
  echo "[INFO] SQL-Datei gefunden: $SQL_FILE"
  read -p "Möchten Sie die Datenbank '$DB_NAME' aus '$SQL_FILE' wiederherstellen? (j/n): " antwort
  if [[ "$antwort" =~ ^[Jj]$ ]]; then

    echo "[INFO] Importiere SQL-Daten..."
    sudo mysql -u root -p"$DB_ROOT_PASSWORD" "$DB_NAME" < "$SQL_FILE"

    if [ $? -eq 0 ]; then
      echo "[OK] Datenbank '$DB_NAME' erfolgreich importiert."
    else
      echo "[FEHLER] Fehler beim Import der SQL-Datei."
    fi
  else
    echo "[INFO] Datenbank-Wiederherstellung abgebrochen durch Benutzer."
  fi
else
  echo "[INFO] Keine SQL-Datei gefunden – Datenbank-Wiederherstellung übersprungen."
fi

### 100% Abschluss
echo_step 100 "Setup abschließen..."


clear
echo "### Einrichtung abgeschlossen! ###"
echo "Backend und Frontend wurden automatisch heruntergeladen und eingerichtet."
echo ""
echo "Zugriff:"
if [ "$ssl_mode" = "none" ]; then
    echo "  Frontend:    http://$SERVER_HOST"
    echo "  Backend-API: http://$SERVER_HOST:90"
elif [ "$ssl_mode" = "letsencrypt" ]; then
    echo "  Frontend:    https://$SERVER_HOST"
    echo "  Backend-API: https://$SERVER_HOST:453"
    echo "  (HTTP-Zugriff weiterhin moeglich auf Port 80/90)"
else
    echo "  Frontend:    https://$SERVER_HOST (HTTP: http://$SERVER_HOST)"
    echo "  Backend-API: https://$SERVER_HOST:453 (HTTP: http://$SERVER_HOST:90)"
fi
echo "  phpMyAdmin:  http://$SERVER_HOST/phpmyadmin"
echo ""
echo "Nuetzliche Befehle:"
echo "  sudo systemctl restart solarmanager.service   # Backend neu starten"
echo "  sudo systemctl status solarmanager.service     # Status pruefen"
echo ""
if [ "$ssl_mode" = "selfsigned" ]; then
    echo "HINWEIS: Self-Signed-Zertifikat - Browser-Warnung beim ersten Zugriff bestaetigen."
elif [ "$ssl_mode" = "letsencrypt" ]; then
    echo "HINWEIS: Let's Encrypt Zertifikat wird automatisch erneuert (certbot.timer)."
fi
